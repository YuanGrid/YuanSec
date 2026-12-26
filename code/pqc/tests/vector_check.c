/*
 * 软件设备模拟器的正确性检查：FIPS 202 已知答案 + NIST ACVP ML-KEM / ML-DSA 测试向量 + 国密标准示例
 *
 * 用法：vector_check <vectors.txt>（由 vector_convert.py 从 ACVP JSON 生成）
 * 经 device_simulate() 按硬件的请求格式执行 keygen / encaps / decaps，比较输出；
 * ek / dk 检查向量用主机侧的 kem_check_encaps_key / kem_check_decaps_key。
 * ML-DSA：ACVP 的 pure / preHash、external / internal、externalMu、确定性 / 随机 rnd 全部覆盖；
 * 消息代表 μ 由测试自己按 FIPS 204 Algorithm 2 / 3 算（M′ = 0x00 或 0x01‖len(ctx)‖ctx[‖OID‖PH(消息)]，
 * μ = SHAKE256(tr‖M′, 64)，tr = SHAKE256(pk, 64)），和 provider 的做法一致，引擎只收到 μ。
 * 国密（不依赖铜锁，和铜锁的随机交叉比对在 cross_check.c）：
 *   SM3 GB/T 32905 附录 A；SM4 GB/T 32907 附录 A（含 100 万次迭代）、draft-ribose-cfrg-sm4 的 CBC / CTR、RFC 8998 的 GCM / CCM、
 *   GB/T 17964-2021 和 IEEE 1619-2007 的 XTS（含密文挪用）；
 *   SM2 GB/T 32918.5 附录 A（签名）和附录 C（加密，用 keygen / scalar_mul 两个操作加主机侧 KDF 拼出来），
 *   以及 RETRY / INPUT 边界、回环、CAPABILITY、国密的错误路径。
 * 全部通过返回 0。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "block_cipher.h"
#include "device_request.h"
#include "device_simulator.h"
#include "elliptic_curve.h"
#include "lattice_encapsulation.h"
#include "lattice_signature.h"
#include "message_digest.h"
#include "sponge_function.h"

static int failures;

static size_t from_hex(uint8_t *out, size_t cap, const char *hex)
{
    size_t n = strlen(hex) / 2, i;
    unsigned int v;

    if (n > cap)
        return (size_t)-1;
    for (i = 0; i < n; i++) {
        if (sscanf(hex + 2 * i, "%2x", &v) != 1)
            return (size_t)-1;
        out[i] = (uint8_t)v;
    }
    return n;
}

static void expect_hex(const char *what, const uint8_t *got, size_t len, const char *want_hex)
{
    uint8_t want[256];

    if (from_hex(want, sizeof(want), want_hex) != len || memcmp(got, want, len) != 0) {
        printf("FAIL %s\n", what);
        failures++;
    }
}

/* FIPS 202 已知答案（"" 和 "abc"） */
static void sponge_self_test(void)
{
    uint8_t out[64];
    struct sponge_state s;

    sha3_256(out, (const uint8_t *)"abc", 3);
    expect_hex("SHA3-256(abc)", out, 32, "3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532");
    sha3_512(out, (const uint8_t *)"abc", 3);
    expect_hex("SHA3-512(abc)", out, 64,
               "b751850b1a57168a5693cd924b6b096e08f621827444f70d884f5d0240d2712e"
               "10e116e9192af3c91a7ec57647e3934057340b4cf408d5a56592f8274eec53f0");
    shake256(out, 32, (const uint8_t *)"", 0);
    expect_hex("SHAKE256('')", out, 32, "46b9dd2b0ba88d13233b3feb743eeb243fcd52ea62b81b82b50c27646ed5762f");
    sponge_init(&s, SPONGE_RATE_SHAKE128, 0x1f);
    sponge_squeeze(&s, out, 16);
    sponge_squeeze(&s, out + 16, 16);       /* 分两次挤出，检查增量接口 */
    expect_hex("SHAKE128('')", out, 32, "7f9c2ba4e88f827d616045507605853ed73b8093f6efbc88eb1a6eacfa66ef26");
}

/* 错误路径：返回正确的错误码，并且不留下任何输出（out_len = 0，输出缓冲清零） */
static void error_path_check(void)
{
    static uint8_t in[YPQC_BUFFER_MAX + 1], out[8192];
    static const struct {
        const char *what;
        uint32_t opcode;
        size_t in_len, out_cap;
        uint32_t want;
    } cases[] = {
        { "unknown algorithm", YPQC_OPCODE(YPQC_OP_KEYGEN, 0x7e), 64, 8192, YPQC_ERR_ALGORITHM },
        { "ML-DSA sign input short", YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_ML_DSA_65), 4032 + 64 + 31, 8192,
          YPQC_ERR_LENGTH },
        { "ML-DSA sign output short", YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_ML_DSA_44), 2560 + 96, 2419, YPQC_ERR_LENGTH },
        { "ML-DSA verify input short", YPQC_OPCODE(YPQC_OP_VERIFY, YPQC_ALG_ML_DSA_87), 2592 + 64 + 4626, 1,
          YPQC_ERR_LENGTH },
        { "ML-DSA keygen output short", YPQC_OPCODE(YPQC_OP_KEYGEN, YPQC_ALG_ML_DSA_44), 32, 1312 + 2559,
          YPQC_ERR_LENGTH },
        { "ML-DSA encaps", YPQC_OPCODE(YPQC_OP_ENCAPS, YPQC_ALG_ML_DSA_65), 64, 8192, YPQC_ERR_OPCODE },
        { "unknown operation", YPQC_OPCODE(0x09, YPQC_ALG_ML_KEM_768), 64, 8192, YPQC_ERR_OPCODE },
        { "sign on ML-KEM", YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_ML_KEM_768), 64, 8192, YPQC_ERR_OPCODE },
        { "keygen seed 63 bytes", YPQC_OPCODE(YPQC_OP_KEYGEN, YPQC_ALG_ML_KEM_768), 63, 8192, YPQC_ERR_LENGTH },
        { "keygen output too small", YPQC_OPCODE(YPQC_OP_KEYGEN, YPQC_ALG_ML_KEM_768), 64, 3583, YPQC_ERR_LENGTH },
        { "encaps wrong input", YPQC_OPCODE(YPQC_OP_ENCAPS, YPQC_ALG_ML_KEM_768), 1184, 8192, YPQC_ERR_LENGTH },
        { "decaps wrong input", YPQC_OPCODE(YPQC_OP_DECAPS, YPQC_ALG_ML_KEM_768), 2400 + 1087, 8192, YPQC_ERR_LENGTH },
        { "input over 64KB", YPQC_OPCODE(YPQC_OP_KEYGEN, YPQC_ALG_ML_KEM_768), YPQC_BUFFER_MAX + 1, 8192, YPQC_ERR_LENGTH },
        { "HMAC-SM3 not yet", YPQC_OPCODE(YPQC_OP_DIGEST, YPQC_ALG_HMAC_SM3), 64, 8192, YPQC_ERR_ALGORITHM },
        { "SM2 sign 127 bytes", YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_SM2), 127, 8192, YPQC_ERR_LENGTH },
        { "SM2 sign output 63", YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_SM2), 128, 63, YPQC_ERR_LENGTH },
        { "SM2 sign d = 0", YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_SM2), 128, 8192, YPQC_ERR_INPUT },
        { "SM2 keygen d = 0", YPQC_OPCODE(YPQC_OP_KEYGEN, YPQC_ALG_SM2), 32, 8192, YPQC_ERR_INPUT },
        { "SM2 verify P = (0, 0)", YPQC_OPCODE(YPQC_OP_VERIFY, YPQC_ALG_SM2), 160, 8192, YPQC_ERR_INPUT },
        { "SM2 decaps", YPQC_OPCODE(YPQC_OP_DECAPS, YPQC_ALG_SM2), 32, 8192, YPQC_ERR_OPCODE },
        { "SM4 header short", YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_GCM), 63, 8192, YPQC_ERR_LENGTH },
        { "SM4-ECB 15 bytes", YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_ECB), 64 + 15, 8192, YPQC_ERR_LENGTH },
        { "SM4-CBC 17 bytes", YPQC_OPCODE(YPQC_OP_DECRYPT, YPQC_ALG_SM4_CBC), 64 + 17, 8192, YPQC_ERR_LENGTH },
        { "SM4-CTR output short", YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_CTR), 64 + 100, 99, YPQC_ERR_LENGTH },
        { "SM4-GCM no room for tag", YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_GCM), 64 + 32, 47, YPQC_ERR_LENGTH },
        { "SM4-CCM tag_len 0", YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_CCM), 64 + 16, 128, YPQC_ERR_LENGTH },
        { "SM4-CCM iv_len 6", YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_CCM), 64 + 16, 128, YPQC_ERR_LENGTH },
        { "SM4-CCM no room for tag", YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_CCM), 64 + 32, 47, YPQC_ERR_LENGTH },
        { "SM4-XTS 15 bytes", YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_XTS), 64 + 15, 8192, YPQC_ERR_LENGTH },
        { "SM4-XTS with aad", YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_XTS), 64 + 16, 8192, YPQC_ERR_LENGTH },
        { "SM4-XTS bad standard", YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_XTS), 64 + 16, 8192, YPQC_ERR_INPUT },
        { "SM4 keygen", YPQC_OPCODE(YPQC_OP_KEYGEN, YPQC_ALG_SM4_CTR), 64, 8192, YPQC_ERR_OPCODE },
        { "SM3 output 31", YPQC_OPCODE(YPQC_OP_DIGEST, YPQC_ALG_SM3), 64, 31, YPQC_ERR_LENGTH },
        { "SM3 encrypt", YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM3), 64, 8192, YPQC_ERR_OPCODE },
        { "loopback output short", YPQC_OPCODE(YPQC_OP_ECHO, YPQC_ALG_LOOPBACK), 65, 64, YPQC_ERR_LENGTH },
        { "loopback op 2", YPQC_OPCODE(0x02, YPQC_ALG_LOOPBACK), 64, 8192, YPQC_ERR_OPCODE },
    };
    size_t i, j, out_len;
    uint32_t err;
    int dirty;

    for (i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        memset(in, 0, sizeof(in));
        in[YPQC_SM4_TAG_LEN_OFFSET] = 12;   /* CCM 默认 tag_len = 12，单测时由 want 决定是否改 */
        if (strcmp(cases[i].what, "SM4-CCM tag_len 0") == 0)
            in[YPQC_SM4_TAG_LEN_OFFSET] = 0;
        if (strcmp(cases[i].what, "SM4-CCM iv_len 6") == 0)
            in[YPQC_SM4_IV_LEN_OFFSET] = 6;
        if (strcmp(cases[i].what, "SM4-CCM no room for tag") == 0) {
            in[YPQC_SM4_IV_LEN_OFFSET] = 12;
            in[YPQC_SM4_TAG_LEN_OFFSET] = 16;
        }
        if (strcmp(cases[i].what, "SM4-XTS bad standard") == 0)
            in[YPQC_SM4_XTS_STD_OFFSET] = 2;
        if (strcmp(cases[i].what, "SM4-XTS with aad") == 0)
            in[YPQC_SM4_AAD_LEN_OFFSET] = 1;
        memset(out, 0xaa, sizeof(out));
        out_len = 12345;
        err = device_simulate(cases[i].opcode, in, cases[i].in_len, out, cases[i].out_cap, &out_len, NULL);
        for (dirty = 0, j = 0; j < cases[i].out_cap; j++)
            dirty |= out[j] != 0;
        if (err != cases[i].want || out_len != 0 || dirty) {
            printf("FAIL error path: %s (err 0x%02x, out_len %zu, output %s)\n", cases[i].what, err, out_len,
                   dirty ? "not wiped" : "wiped");
            failures++;
        }
    }
}

/* ================================================================ 国密标准示例 */

static int national_pass, national_total;

static void national_record(const char *what, int ok)
{
    national_total++;
    if (ok) {
        national_pass++;
    } else {
        printf("FAIL %s\n", what);
        failures++;
    }
}

static void national_expect(const char *what, const uint8_t *got, size_t len, const char *want_hex)
{
    uint8_t want[256];

    national_record(what, from_hex(want, sizeof(want), want_hex) == len && memcmp(got, want, len) == 0);
}

/* 执行一条请求，只比较错误码 */
static int request(uint32_t opcode, const uint8_t *in, size_t in_len, uint8_t *out, size_t out_cap,
                   size_t *out_len, uint32_t want_err)
{
    uint32_t err = device_simulate(opcode, in, in_len, out, out_cap, out_len, NULL);

    return err == want_err;
}

static int request_hex(uint32_t opcode, const uint8_t *in, size_t in_len, const char *want_hex)
{
    static uint8_t out[YPQC_BUFFER_MAX], want[YPQC_BUFFER_MAX];
    size_t out_len, want_len = from_hex(want, sizeof(want), want_hex);

    return request(opcode, in, in_len, out, sizeof(out), &out_len, YPQC_ERR_NONE)
           && out_len == want_len && memcmp(out, want, want_len) == 0;
}

static void sm3_standard(void)
{
    static const char abcd16[] = "abcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcd";

    national_record("SM3 GB/T 32905 A.1 (abc)",
                    request_hex(YPQC_OPCODE(YPQC_OP_DIGEST, YPQC_ALG_SM3), (const uint8_t *)"abc", 3,
                                "66c7f0f462eeedd9d1f2d46bdc10e4e24167c4875cf2f7a2297da02b8f4ba8e0"));
    national_record("SM3 GB/T 32905 A.2 (abcd x16)",
                    request_hex(YPQC_OPCODE(YPQC_OP_DIGEST, YPQC_ALG_SM3), (const uint8_t *)abcd16, 64,
                                "debe9ff92275b8a138604889c18e5a4d6fdb70e5387e5765293dcba39c0c5732"));
    national_record("SM3 empty message",
                    request_hex(YPQC_OPCODE(YPQC_OP_DIGEST, YPQC_ALG_SM3), NULL, 0,
                                "1ab21d8355cfa17f8e61194831e81a8f22bec8c728fefb747ed035eb5082aa2b"));
}

/* SM4 请求：64 字节头（key、iv、aad_len）‖ AAD 补零到 16 的倍数 ‖ 数据 */
static size_t sm4_request(uint8_t *buf, const char *key, const char *iv, const char *aad, const char *data)
{
    size_t aad_len = 0, n;

    memset(buf, 0, YPQC_SM4_HEADER_BYTES);
    from_hex(buf, 16, key);
    if (iv != NULL)
        from_hex(buf + 16, 16, iv);
    if (aad != NULL) {
        aad_len = from_hex(buf + YPQC_SM4_HEADER_BYTES, 4096, aad);
        memset(buf + YPQC_SM4_HEADER_BYTES + aad_len, 0xee, ((aad_len + 15) & ~(size_t)15) - aad_len);
    }
    buf[32] = (uint8_t)aad_len;
    buf[33] = (uint8_t)(aad_len >> 8);
    n = YPQC_SM4_HEADER_BYTES + ((aad_len + 15) & ~(size_t)15);
    return n + from_hex(buf + n, 8192, data);
}

static void sm4_standard(void)
{
    static const char key[] = "0123456789abcdeffedcba9876543210";
    static const char p2[] = "0123456789abcdeffedcba98765432100123456789abcdeffedcba9876543210";
    static const char pctr[] = "aaaaaaaaaaaaaaaabbbbbbbbbbbbbbbbccccccccccccccccdddddddddddddddd"
                               "eeeeeeeeeeeeeeeeffffffffffffffffeeeeeeeeeeeeeeeeaaaaaaaaaaaaaaaa";
    static const char cgcm[] = "17f399f08c67d5ee19d0dc9969c4bb7d5fd46fd3756489069157b282bb200735"
                               "d82710ca5c22f0ccfa7cbf93d496ac15a56834cbcf98c397b4024a2691233b8d";
    static uint8_t buf[16384];
    uint8_t blk[16], k16[16];
    struct sm4_key ks;
    size_t n;
    unsigned int i;

    n = sm4_request(buf, key, NULL, NULL, key);
    national_record("SM4 GB/T 32907 A.1 encrypt",
                    request_hex(YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_ECB), buf, n, "681edf34d206965e86b3e94f536e4246"));
    n = sm4_request(buf, key, NULL, NULL, "681edf34d206965e86b3e94f536e4246");
    national_record("SM4 GB/T 32907 A.1 decrypt", request_hex(YPQC_OPCODE(YPQC_OP_DECRYPT, YPQC_ALG_SM4_ECB), buf, n, key));

    from_hex(k16, 16, key);         /* A.2：同一密钥对明文迭代加密 100 万次 */
    memcpy(blk, k16, 16);
    sm4_set_key(&ks, k16);
    for (i = 0; i < 1000000; i++)
        sm4_encrypt_block(&ks, blk, blk);
    national_expect("SM4 GB/T 32907 A.2 (1,000,000 iterations)", blk, 16, "595298c7c6fd271f0402f804c33d3f66");

    n = sm4_request(buf, key, key, NULL, p2);
    national_record("SM4-CBC draft-ribose encrypt",
                    request_hex(YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_CBC), buf, n,
                                "2677f46b09c122cc975533105bd4a22af6125f7275ce552c3a2bbcf533de8a3b"));
    n = sm4_request(buf, key, key, NULL, "2677f46b09c122cc975533105bd4a22af6125f7275ce552c3a2bbcf533de8a3b");
    national_record("SM4-CBC draft-ribose decrypt", request_hex(YPQC_OPCODE(YPQC_OP_DECRYPT, YPQC_ALG_SM4_CBC), buf, n, p2));
    n = sm4_request(buf, key, key, NULL, pctr);
    national_record("SM4-CTR draft-ribose",
                    request_hex(YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_CTR), buf, n,
                                "c2b4759e78ac3cf43d0852f4e8d5f9fd7256e8a5fcb65a350ee00630912e4449"
                                "2a0b17e1b85b060d0fba612d8a95831638b361fd5ffacd942f081485a83ca35d"));

    /* RFC 8998 A.1：IV 00001234567800000000abcd（12 字节）→ J0 = IV‖00000001；AAD 20 字节，补零字节填 0xee 检查屏蔽 */
    n = sm4_request(buf, key, "00001234567800000000abcd00000001", "feedfacedeadbeeffeedfacedeadbeefabaddad2", pctr);
    {
        char want[512];

        snprintf(want, sizeof(want), "%s%s", cgcm, "83de3541e4c2b58177e065a9bf7b62ec");
        national_record("SM4-GCM RFC 8998 encrypt", request_hex(YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_GCM), buf, n, want));
        n = sm4_request(buf, key, "00001234567800000000abcd00000001", "feedfacedeadbeeffeedfacedeadbeefabaddad2", cgcm);
        snprintf(want, sizeof(want), "%s%s", pctr, "83de3541e4c2b58177e065a9bf7b62ec");
        national_record("SM4-GCM RFC 8998 decrypt (tag recomputed)",
                        request_hex(YPQC_OPCODE(YPQC_OP_DECRYPT, YPQC_ALG_SM4_GCM), buf, n, want));
    }

    /* 长度为 0：ECB 输出为空，GCM 只有 tag */
    n = sm4_request(buf, key, NULL, NULL, "");
    national_record("SM4-ECB empty", request_hex(YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_ECB), buf, n, ""));

    /* GCM 计数器 inc32 回绕：J0 低 32 位 = fffffffe，三个数据块的计数块应为 …ffffffff、…00000000、…00000001，高 96 位不进位 */
    {
        static const char j0[] = "000102030405060708090a0bfffffffe";
        static const char ctr[3][33] = { "000102030405060708090a0bffffffff", "000102030405060708090a0b00000000",
                                         "000102030405060708090a0b00000001" };
        uint8_t out[64], stream[16], cb[16];
        size_t out_len;
        int ok;

        n = sm4_request(buf, key, j0, NULL, "000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000");
        ok = request(YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_GCM), buf, n, out, sizeof(out), &out_len, YPQC_ERR_NONE)
             && out_len == 48 + 16;
        for (i = 0; i < 3 && ok; i++) {
            from_hex(cb, 16, ctr[i]);
            sm4_encrypt_block(&ks, cb, stream);
            ok = memcmp(out + 16 * i, stream, 16) == 0;
        }
        national_record("SM4-GCM inc32 wraps without carry", ok);
    }

    /* AAD 长度超出输入、非 GCM 带 AAD */
    n = sm4_request(buf, key, NULL, NULL, "00112233445566778899aabbccddeeff");
    buf[32] = 17;                   /* roundup16(17) = 32 > 16 */
    {
        uint8_t out[64];
        size_t out_len;

        national_record("SM4-GCM aad_len beyond input",
                        request(YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_GCM), buf, n, out, sizeof(out), &out_len,
                                YPQC_ERR_LENGTH));
        buf[32] = 1;
        national_record("SM4-CTR with aad_len != 0",
                        request(YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_CTR), buf, n, out, sizeof(out), &out_len,
                                YPQC_ERR_LENGTH));
    }
    /* SM4-CCM RFC 8998 向量（铜锁 evpciph_sm4.txt）：12 字节 nonce，20 字节 AAD，16 字节 tag */
    {
        static const char ccm_iv[] = "00001234567800000000abcd";
        static const char ccm_aad[] = "feedfacedeadbeeffeedfacedeadbeefabaddad2";
        static const char ccm_ct[] = "48af93501fa62adbcd414cce6034d895dda1bf8f132f042098661572e7483094"
                                     "fd12e518ce062c98acee28d95df4416bed31a2f04476c18bb40c84a74b97dc5b";
        static const char ccm_tag[] = "16842d4fa186f56ab33256971fa110f4";
        char want[1024];

        n = sm4_request(buf, key, NULL, ccm_aad, pctr);
        from_hex(buf + 16, 16, ccm_iv);   /* 12 字节 nonce，后面补 0 */
        buf[16 + 12] = buf[16 + 13] = buf[16 + 14] = buf[16 + 15] = 0;
        buf[YPQC_SM4_IV_LEN_OFFSET] = 12;
        buf[YPQC_SM4_TAG_LEN_OFFSET] = 16;
        snprintf(want, sizeof(want), "%s%s", ccm_ct, ccm_tag);
        national_record("SM4-CCM RFC 8998 encrypt",
                        request_hex(YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_CCM), buf, n, want));
        n = sm4_request(buf, key, NULL, ccm_aad, ccm_ct);
        from_hex(buf + 16, 16, ccm_iv);
        buf[16 + 12] = buf[16 + 13] = buf[16 + 14] = buf[16 + 15] = 0;
        buf[YPQC_SM4_IV_LEN_OFFSET] = 12;
        buf[YPQC_SM4_TAG_LEN_OFFSET] = 16;
        snprintf(want, sizeof(want), "%s%s", pctr, ccm_tag);
        national_record("SM4-CCM RFC 8998 decrypt (tag recomputed)",
                        request_hex(YPQC_OPCODE(YPQC_OP_DECRYPT, YPQC_ALG_SM4_CCM), buf, n, want));

        /* tag_len = 12（OpenSSL 默认）：同一密钥 / nonce / AAD / 明文的 tag 是 16 字节 tag 的前 12 字节吗？
           不是——tag 长度写进 B0 的 flags，MAC 覆盖范围不同，用铜锁交叉比对覆盖（cross_check）。这里只测往返和 tag 前缀一致 */
        n = sm4_request(buf, key, NULL, ccm_aad, pctr);
        from_hex(buf + 16, 16, ccm_iv);
        buf[16 + 12] = buf[16 + 13] = buf[16 + 14] = buf[16 + 15] = 0;
        buf[YPQC_SM4_IV_LEN_OFFSET] = 12;
        buf[YPQC_SM4_TAG_LEN_OFFSET] = 12;
        {
            static uint8_t out[2048], back[2048], req2[2048], ptb[1024];
            size_t out_len, back_len, data_len = n - YPQC_SM4_HEADER_BYTES - 32, ok;

            from_hex(ptb, sizeof(ptb), pctr);
            ok = request(YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_CCM), buf, n, out, sizeof(out), &out_len,
                         YPQC_ERR_NONE)
                 && out_len == data_len + 12;
            if (ok) {
                memcpy(req2, buf, YPQC_SM4_HEADER_BYTES + 32);
                memcpy(req2 + YPQC_SM4_HEADER_BYTES + 32, out, data_len);
                ok = request(YPQC_OPCODE(YPQC_OP_DECRYPT, YPQC_ALG_SM4_CCM), req2, n, back, sizeof(back),
                             &back_len, YPQC_ERR_NONE)
                     && back_len == data_len + 12 && memcmp(back, ptb, data_len) == 0
                     && memcmp(back + data_len, out + data_len, 12) == 0;
            }
            national_record("SM4-CCM tag_len 12 encrypt/decrypt round trip", ok);
        }
    }

    /* SM4-XTS GB/T 17964-2021 / IEEE 1619-2007 向量（铜锁 evpciph_sm4.txt） */
    {
        static const char xts_key[] = "2b7e151628aed2a6abf7158809cf4f3c000102030405060708090a0b0c0d0e0f";
        static const char xts_iv[] = "f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff";
        static const char xts_pt[] = "6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51"
                                    "30c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17";
        static const char xts_gb[] = "e9538251c71d7b80bbe4483fef497bd12c5c581bd6242fc51e08964fb4f60fdb"
                                     "0ba42f63499279213d318d2c11f6886e903be7f93a1b3479";
        static const char xts_ieee[] = "e9538251c71d7b80bbe4483fef497bd1b3db1a3e60408c575d63ff7db39f8326"
                                       "0869f9e2585fec9f0b863bf8fd784b8627d16c0db6d2cfc7";
        char want[512];

        {
            uint8_t xk[32];

            from_hex(xk, sizeof(xk), xts_key);
            memset(buf, 0, YPQC_SM4_HEADER_BYTES);
            memcpy(buf, xk, 16);
            memcpy(buf + YPQC_SM4_XTS_KEY2_OFFSET, xk + 16, 16);
        }
        from_hex(buf + 16, 16, xts_iv);
        buf[YPQC_SM4_XTS_STD_OFFSET] = YPQC_SM4_XTS_GB;
        n = YPQC_SM4_HEADER_BYTES + from_hex(buf + YPQC_SM4_HEADER_BYTES, 8192, xts_pt);
        national_record("SM4-XTS GB/T 17964-2021 encrypt",
                        request_hex(YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_XTS), buf, n, xts_gb));
        n = YPQC_SM4_HEADER_BYTES + from_hex(buf + YPQC_SM4_HEADER_BYTES, 8192, xts_gb);
        national_record("SM4-XTS GB/T 17964-2021 decrypt",
                        request_hex(YPQC_OPCODE(YPQC_OP_DECRYPT, YPQC_ALG_SM4_XTS), buf, n, xts_pt));

        buf[YPQC_SM4_XTS_STD_OFFSET] = YPQC_SM4_XTS_IEEE;
        n = YPQC_SM4_HEADER_BYTES + from_hex(buf + YPQC_SM4_HEADER_BYTES, 8192, xts_pt);
        national_record("SM4-XTS IEEE 1619-2007 encrypt",
                        request_hex(YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_XTS), buf, n, xts_ieee));
        n = YPQC_SM4_HEADER_BYTES + from_hex(buf + YPQC_SM4_HEADER_BYTES, 8192, xts_ieee);
        national_record("SM4-XTS IEEE 1619-2007 decrypt",
                        request_hex(YPQC_OPCODE(YPQC_OP_DECRYPT, YPQC_ALG_SM4_XTS), buf, n, xts_pt));

        /* 另一条 17 字节向量（含密文挪用 CTS），未指定 XTSStandard，按默认 GB */
        {
            static const char k2[] = "fffefdfcfbfaf9f8f7f6f5f4f3f2f1f0bfbebdbcbbbab9b8b7b6b5b4b3b2b1b0";
            static const char iv2[] = "9a785634120000000000000000000000";
            static const char pt2[] = "000102030405060708090a0b0c0d0e0f10";
            static const char ct2[] = "9e52443a35410ca0ba5637b94c0766f469";

            uint8_t xk[32];

            from_hex(xk, sizeof(xk), k2);
            memset(buf, 0, YPQC_SM4_HEADER_BYTES);
            memcpy(buf, xk, 16);
            memcpy(buf + YPQC_SM4_XTS_KEY2_OFFSET, xk + 16, 16);
            from_hex(buf + 16, 16, iv2);
            buf[YPQC_SM4_XTS_STD_OFFSET] = YPQC_SM4_XTS_GB;
            n = YPQC_SM4_HEADER_BYTES + from_hex(buf + YPQC_SM4_HEADER_BYTES, 8192, pt2);
            snprintf(want, sizeof(want), "%s", ct2);
            national_record("SM4-XTS GB/T 17964 17-byte ciphertext stealing",
                            request_hex(YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_XTS), buf, n, want));
        }
    }
    secure_wipe(&ks, sizeof(ks));
}

/* 32 字节大端整数 r = a − b mod n（测试里构造边界输入用） */
static void be_sub_mod(uint8_t r[32], const uint8_t a[32], const uint8_t b[32], const uint8_t n[32])
{
    int i, v, borrow = 0, carry = 0;
    uint8_t t[32];

    for (i = 31; i >= 0; i--) {
        v = a[i] - b[i] - borrow;
        borrow = v < 0;
        t[i] = (uint8_t)(v + (borrow ? 256 : 0));
    }
    if (borrow)
        for (i = 31; i >= 0; i--) {
            v = t[i] + n[i] + carry;
            carry = v > 255;
            t[i] = (uint8_t)v;
        }
    memcpy(r, t, 32);
}

/* GB/T 32918.4 §5.4.3 KDF：SM3(Z‖ct) 拼接，ct 从 1 开始的 32 位大端计数 */
static void sm2_kdf(uint8_t *out, size_t len, const uint8_t *z, size_t z_len)
{
    struct sm3_state s;
    uint8_t ct[4], h[32];
    uint32_t i;
    size_t off, n;

    for (i = 1, off = 0; off < len; i++, off += n) {
        ct[0] = (uint8_t)(i >> 24);
        ct[1] = (uint8_t)(i >> 16);
        ct[2] = (uint8_t)(i >> 8);
        ct[3] = (uint8_t)i;
        sm3_init(&s);
        sm3_update(&s, z, z_len);
        sm3_update(&s, ct, 4);
        sm3_final(&s, h);
        n = len - off < 32 ? len - off : 32;
        memcpy(out + off, h, n);
    }
}

static void sm2_standard(void)
{
    static const char d_hex[] = "3945208f7b2144b13f36e38ac6d39f95889393692860b51a42fb81ef4df7c5b8";
    static const char k_hex[] = "59276e27d506861a16680f3ad9c02dccef3cc1fa3cdbe4ce6d54b80deac1bc21";
    static const char n_hex[] = "fffffffeffffffffffffffffffffffff7203df6b21c6052b53bbf40939d54123";
    static const char abgg[] =  /* a‖b‖xG‖yG */
        "fffffffeffffffffffffffffffffffffffffffff00000000fffffffffffffffc"
        "28e9fa9e9d9f5e344d5a9e4bcf6509a7f39789f515ab8f92ddbcbd414d940e93"
        "32c4ae2c1f1981195f9904466a39c9948fe30bbff2660be1715a4589334c74c7"
        "bc3736a2f4f6779c59bdcee36b692153d0a9877cc62a474002df32e52139f0a0";
    static const char msg_enc[] = "encryption standard";
    uint8_t d[32], k[32], n[32], pub[64], dinv[32], z[32], e[32], in[256], out[256], c1[64], x2y2[64], t[64], h[32];
    size_t out_len, len;
    struct sm3_state s;
    unsigned int i;

    from_hex(d, 32, d_hex);
    from_hex(k, 32, k_hex);
    from_hex(n, 32, n_hex);

    /* 公钥 P = [d]G */
    national_record("SM2 keygen GB/T 32918.5 A",
                    request(YPQC_OPCODE(YPQC_OP_KEYGEN, YPQC_ALG_SM2), d, 32, pub, sizeof(pub), &out_len, YPQC_ERR_NONE)
                    && out_len == 64);
    national_expect("SM2 public key GB/T 32918.5 A", pub, 64,
               "09f9df311e5421a150dd7d161e4bc5c672179fad1833fc076bb08ff356f35020"
               "ccea490ce26775a52dc6ea718cc1aa600aed05fbf35e084a6632f6072da9ad13");

    /* Z = SM3(ENTL‖ID‖a‖b‖xG‖yG‖xA‖yA)，默认 ID 1234567812345678（GM/T 0009），e = SM3(Z‖M) */
    from_hex(in, sizeof(in), abgg);
    sm3_init(&s);
    sm3_update(&s, (const uint8_t *)"\x00\x80" "1234567812345678", 18);
    sm3_update(&s, in, 128);
    sm3_update(&s, pub, 64);
    sm3_final(&s, z);
    national_expect("SM2 Z_A GB/T 32918.5 A", z, 32, "b2e14c5c79c6df5b85f4fe7ed8db7a262b9da7e07ccb0ea9f4747b8ccda8a4f3");
    sm3_init(&s);
    sm3_update(&s, z, 32);
    sm3_update(&s, (const uint8_t *)"message digest", 14);
    sm3_final(&s, e);
    national_expect("SM2 e GB/T 32918.5 A", e, 32, "f0b43e94ba45accaace692ed534382eb17e6ab5a19ce7b31f4486fdfc0d28640");

    /* 签名：d‖dinv‖e‖k → r‖s */
    national_record("SM2 sign setup (1+d)^-1", sm2_sign_setup(d, dinv) == YPQC_ERR_NONE);
    memcpy(in, d, 32);
    memcpy(in + 32, dinv, 32);
    memcpy(in + 64, e, 32);
    memcpy(in + 96, k, 32);
    national_record("SM2 sign GB/T 32918.5 A",
                    request_hex(YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_SM2), in, 128,
                                "f5a03b0648d2c4630eeac513e1bb81a15944da3827d5b74143ac7eaceee720b3"
                                "b1b6aa29df212fd8763182bc0d421ca1bb9038fd1f7f42d4840b69c485bbc1aa"));

    /* 验签：P‖e‖r‖s → 1；改 e 的一位 → 0；r = 0、s = n → 0（不是错误） */
    memcpy(in, pub, 64);
    memcpy(in + 64, e, 32);
    from_hex(in + 96, 64, "f5a03b0648d2c4630eeac513e1bb81a15944da3827d5b74143ac7eaceee720b3"
                          "b1b6aa29df212fd8763182bc0d421ca1bb9038fd1f7f42d4840b69c485bbc1aa");
    national_record("SM2 verify GB/T 32918.5 A", request_hex(YPQC_OPCODE(YPQC_OP_VERIFY, YPQC_ALG_SM2), in, 160, "01"));
    in[64] ^= 1;
    national_record("SM2 verify tampered e", request_hex(YPQC_OPCODE(YPQC_OP_VERIFY, YPQC_ALG_SM2), in, 160, "00"));
    in[64] ^= 1;
    memcpy(t, in + 96, 64);
    memset(in + 96, 0, 32);
    national_record("SM2 verify r = 0", request_hex(YPQC_OPCODE(YPQC_OP_VERIFY, YPQC_ALG_SM2), in, 160, "00"));
    memcpy(in + 96, t, 32);
    memcpy(in + 128, n, 32);
    national_record("SM2 verify s = n", request_hex(YPQC_OPCODE(YPQC_OP_VERIFY, YPQC_ALG_SM2), in, 160, "00"));
    in[63] ^= 1;                    /* 公钥 y 改一位，不在曲线上 */
    national_record("SM2 verify P off curve",
                    request(YPQC_OPCODE(YPQC_OP_VERIFY, YPQC_ALG_SM2), in, 160, out, sizeof(out), &out_len, YPQC_ERR_INPUT));

    /* 加密（附录 C）：C1 = [k]G（用 keygen 操作），(x2, y2) = [k]P_B，C2 = M ⊕ KDF(x2‖y2)，C3 = SM3(x2‖M‖y2) */
    national_record("SM2 encrypt C1 = [k]G",
                    request(YPQC_OPCODE(YPQC_OP_KEYGEN, YPQC_ALG_SM2), k, 32, c1, sizeof(c1), &out_len, YPQC_ERR_NONE));
    national_expect("SM2 C1 GB/T 32918.5 C", c1, 64,
               "04ebfc718e8d1798620432268e77feb6415e2ede0e073c0f4f640ecd2e149a73"
               "e858f9d81e5430a57b36daab8f950a3c64e6ee6a63094d99283aff767e124df0");
    memcpy(in, k, 32);
    memcpy(in + 32, pub, 64);
    national_record("SM2 encrypt [k]P_B",
                    request(YPQC_OPCODE(YPQC_OP_SCALAR_MUL, YPQC_ALG_SM2), in, 96, x2y2, sizeof(x2y2), &out_len,
                            YPQC_ERR_NONE));
    len = strlen(msg_enc);
    sm2_kdf(t, len, x2y2, 64);
    for (i = 0; i < len; i++)
        t[i] ^= (uint8_t)msg_enc[i];
    national_expect("SM2 C2 GB/T 32918.5 C", t, len, "21886ca989ca9c7d58087307ca93092d651efa");
    sm3_init(&s);
    sm3_update(&s, x2y2, 32);
    sm3_update(&s, (const uint8_t *)msg_enc, len);
    sm3_update(&s, x2y2 + 32, 32);
    sm3_final(&s, h);
    national_expect("SM2 C3 GB/T 32918.5 C", h, 32, "59983c18f809e262923c53aec295d30383b54e39d609d160afcb1908d0bd8766");
    /* 解密：[d_B]C1 = (x2, y2) */
    memcpy(in, d, 32);
    memcpy(in + 32, c1, 64);
    national_record("SM2 decrypt [d]C1 == [k]P_B",
                    request(YPQC_OPCODE(YPQC_OP_SCALAR_MUL, YPQC_ALG_SM2), in, 96, out, sizeof(out), &out_len, YPQC_ERR_NONE)
                    && memcmp(out, x2y2, 64) == 0);

    /* RETRY：e = n − x₁ 使 r = 0；e = n − k − x₁ 使 r + k = n */
    memcpy(in, d, 32);
    memcpy(in + 32, dinv, 32);
    memcpy(in + 96, k, 32);
    be_sub_mod(in + 64, n, c1, n);
    national_record("SM2 sign r = 0 -> RETRY",
                    request(YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_SM2), in, 128, out, sizeof(out), &out_len, YPQC_ERR_RETRY)
                    && out_len == 0);
    be_sub_mod(in + 64, n, k, n);
    be_sub_mod(in + 64, in + 64, c1, n);
    national_record("SM2 sign r + k = n -> RETRY",
                    request(YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_SM2), in, 128, out, sizeof(out), &out_len, YPQC_ERR_RETRY));

    /* INPUT：dinv 不配对、d = n − 1、k = 0、k = n */
    memcpy(in + 64, e, 32);
    in[32 + 31] ^= 1;
    national_record("SM2 sign wrong dinv -> INPUT",
                    request(YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_SM2), in, 128, out, sizeof(out), &out_len, YPQC_ERR_INPUT));
    in[32 + 31] ^= 1;
    memcpy(t, n, 32);
    t[31] -= 1;                     /* n − 1（n 的末字节 0x23，不借位） */
    national_record("SM2 sign setup d = n-1 rejected", sm2_sign_setup(t, out) == YPQC_ERR_INPUT);
    memcpy(in, t, 32);
    national_record("SM2 sign d = n-1 -> INPUT",
                    request(YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_SM2), in, 128, out, sizeof(out), &out_len, YPQC_ERR_INPUT));
    memcpy(in, d, 32);
    memset(in + 96, 0, 32);
    national_record("SM2 sign k = 0 -> INPUT",
                    request(YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_SM2), in, 128, out, sizeof(out), &out_len, YPQC_ERR_INPUT));
    memcpy(in + 96, n, 32);
    national_record("SM2 sign k = n -> INPUT",
                    request(YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_SM2), in, 128, out, sizeof(out), &out_len, YPQC_ERR_INPUT));
    national_record("SM2 keygen d = n-1 accepted (ECDH key)",
                    request(YPQC_OPCODE(YPQC_OP_KEYGEN, YPQC_ALG_SM2), t, 32, out, sizeof(out), &out_len, YPQC_ERR_NONE));

    /* scalar_mul：P 的 x ≥ p、P 不在曲线上 */
    memcpy(in, k, 32);
    memset(in + 32, 0xff, 32);
    memcpy(in + 64, pub + 32, 32);
    national_record("SM2 scalar_mul x >= p -> INPUT",
                    request(YPQC_OPCODE(YPQC_OP_SCALAR_MUL, YPQC_ALG_SM2), in, 96, out, sizeof(out), &out_len,
                            YPQC_ERR_INPUT));
    memcpy(in + 32, pub, 64);
    in[95] ^= 0x80;
    national_record("SM2 scalar_mul off curve -> INPUT",
                    request(YPQC_OPCODE(YPQC_OP_SCALAR_MUL, YPQC_ALG_SM2), in, 96, out, sizeof(out), &out_len,
                            YPQC_ERR_INPUT));
    secure_wipe(dinv, sizeof(dinv));
}

static void loopback_and_capability(void)
{
    uint8_t in[100], out[100];
    uint32_t cap[YPQC_CAPABILITY_WORDS];
    size_t out_len, i;

    for (i = 0; i < sizeof(in); i++)
        in[i] = (uint8_t)(i * 7 + 1);
    national_record("loopback 0x7F echo",
                    request(YPQC_OPCODE(YPQC_OP_ECHO, YPQC_ALG_LOOPBACK), in, sizeof(in), out, sizeof(out), &out_len,
                            YPQC_ERR_NONE) && out_len == sizeof(in) && memcmp(in, out, sizeof(in)) == 0);
    device_capability(cap);
    national_record("CAPABILITY bitmap",
                    cap[0] == 0x000e000eu && cap[1] == 0x007e0002u && cap[2] == 0x00000002u && cap[3] == 0x80000000u);
}

struct tally {
    const char *kind;
    int pass, fail;
};

static struct tally tallies[] = {
    { "keygen", 0, 0 }, { "encaps", 0, 0 }, { "decaps", 0, 0 }, { "ekcheck", 0, 0 }, { "dkcheck", 0, 0 },
    { "mldsa_keygen", 0, 0 }, { "mldsa_sign", 0, 0 }, { "mldsa_verify", 0, 0 },
};

static void record(const char *kind, int ok, const char *ps, const char *tc)
{
    size_t i;

    for (i = 0; i < sizeof(tallies) / sizeof(tallies[0]); i++) {
        if (strcmp(tallies[i].kind, kind) == 0) {
            if (ok) {
                tallies[i].pass++;
            } else {
                tallies[i].fail++;
                failures++;
                printf("FAIL %s %s tcId=%s\n", kind, ps, tc);
            }
        }
    }
}

static unsigned int alg_of(const char *ps)
{
    if (strcmp(ps, "ML-KEM-512") == 0)
        return YPQC_ALG_ML_KEM_512;
    if (strcmp(ps, "ML-KEM-768") == 0)
        return YPQC_ALG_ML_KEM_768;
    if (strcmp(ps, "ML-KEM-1024") == 0)
        return YPQC_ALG_ML_KEM_1024;
    if (strcmp(ps, "ML-DSA-44") == 0)
        return YPQC_ALG_ML_DSA_44;
    if (strcmp(ps, "ML-DSA-65") == 0)
        return YPQC_ALG_ML_DSA_65;
    if (strcmp(ps, "ML-DSA-87") == 0)
        return YPQC_ALG_ML_DSA_87;
    return 0;
}


/* ================================================================ ML-DSA */

/* 预哈希的消息代表：M′ = 0x01‖len(ctx)‖ctx‖OID‖PH(M)（FIPS 204 Algorithm 3 / RFC 9881）。
 * OID 是哈希算法的 DER 编码（OBJECT IDENTIFIER），单哈希约定（ML-DSA 的 pre-hash 变体）。 */
struct prehash_alg {
    const char *name;
    const uint8_t *oid;
    size_t oid_len;
};

static const uint8_t oid_sha2_224[] = { 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x04 };
static const uint8_t oid_sha2_256[] = { 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01 };
static const uint8_t oid_sha2_384[] = { 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x02 };
static const uint8_t oid_sha2_512[] = { 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x03 };
static const uint8_t oid_sha2_512_224[] = { 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x05 };
static const uint8_t oid_sha2_512_256[] = { 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x06 };
static const uint8_t oid_sha3_224[] = { 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x07 };
static const uint8_t oid_sha3_256[] = { 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x08 };
static const uint8_t oid_sha3_384[] = { 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x09 };
static const uint8_t oid_sha3_512[] = { 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x0a };
static const uint8_t oid_shake128[] = { 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x0b };
static const uint8_t oid_shake256[] = { 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x0c };

static const struct prehash_alg prehash_algs[] = {
    { "SHA2-224", oid_sha2_224, sizeof(oid_sha2_224) },
    { "SHA2-256", oid_sha2_256, sizeof(oid_sha2_256) },
    { "SHA2-384", oid_sha2_384, sizeof(oid_sha2_384) },
    { "SHA2-512", oid_sha2_512, sizeof(oid_sha2_512) },
    { "SHA2-512/224", oid_sha2_512_224, sizeof(oid_sha2_512_224) },
    { "SHA2-512/256", oid_sha2_512_256, sizeof(oid_sha2_512_256) },
    { "SHA3-224", oid_sha3_224, sizeof(oid_sha3_224) },
    { "SHA3-256", oid_sha3_256, sizeof(oid_sha3_256) },
    { "SHA3-384", oid_sha3_384, sizeof(oid_sha3_384) },
    { "SHA3-512", oid_sha3_512, sizeof(oid_sha3_512) },
    { "SHAKE-128", oid_shake128, sizeof(oid_shake128) },
    { "SHAKE-256", oid_shake256, sizeof(oid_shake256) },
};

/*
 * 预哈希 PH(M)。SHA-2 系用测试里自带的 SHA-256 / SHA-512 压缩函数拼（初始值和截断不同，
 * SHA-512/224、SHA-512/256 是 SHA-512 的变体初始值），SHA3 用 sponge_function，SHAKE 输出 32 字节
 * （ACVP 的约定）。只做测试，不在乎速度。
 */
static const uint32_t sha256_k[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};

static const uint64_t sha512_k[80] = {
    0x428a2f98d728ae22ULL, 0x7137449123ef65cdULL, 0xb5c0fbcfec4d3b2fULL, 0xe9b5dba58189dbbcULL,
    0x3956c25bf348b538ULL, 0x59f111f1b605d019ULL, 0x923f82a4af194f9bULL, 0xab1c5ed5da6d8118ULL,
    0xd807aa98a3030242ULL, 0x12835b0145706fbeULL, 0x243185be4ee4b28cULL, 0x550c7dc3d5ffb4e2ULL,
    0x72be5d74f27b896fULL, 0x80deb1fe3b1696b1ULL, 0x9bdc06a725c71235ULL, 0xc19bf174cf692694ULL,
    0xe49b69c19ef14ad2ULL, 0xefbe4786384f25e3ULL, 0x0fc19dc68b8cd5b5ULL, 0x240ca1cc77ac9c65ULL,
    0x2de92c6f592b0275ULL, 0x4a7484aa6ea6e483ULL, 0x5cb0a9dcbd41fbd4ULL, 0x76f988da831153b5ULL,
    0x983e5152ee66dfabULL, 0xa831c66d2db43210ULL, 0xb00327c898fb213fULL, 0xbf597fc7beef0ee4ULL,
    0xc6e00bf33da88fc2ULL, 0xd5a79147930aa725ULL, 0x06ca6351e003826fULL, 0x142929670a0e6e70ULL,
    0x27b70a8546d22ffcULL, 0x2e1b21385c26c926ULL, 0x4d2c6dfc5ac42aedULL, 0x53380d139d95b3dfULL,
    0x650a73548baf63deULL, 0x766a0abb3c77b2a8ULL, 0x81c2c92e47edaee6ULL, 0x92722c851482353bULL,
    0xa2bfe8a14cf10364ULL, 0xa81a664bbc423001ULL, 0xc24b8b70d0f89791ULL, 0xc76c51a30654be30ULL,
    0xd192e819d6ef5218ULL, 0xd69906245565a910ULL, 0xf40e35855771202aULL, 0x106aa07032bbd1b8ULL,
    0x19a4c116b8d2d0c8ULL, 0x1e376c085141ab53ULL, 0x2748774cdf8eeb99ULL, 0x34b0bcb5e19b48a8ULL,
    0x391c0cb3c5c95a63ULL, 0x4ed8aa4ae3418acbULL, 0x5b9cca4f7763e373ULL, 0x682e6ff3d6b2b8a3ULL,
    0x748f82ee5defb2fcULL, 0x78a5636f43172f60ULL, 0x84c87814a1f0ab72ULL, 0x8cc702081a6439ecULL,
    0x90befffa23631e28ULL, 0xa4506cebde82bde9ULL, 0xbef9a3f7b2c67915ULL, 0xc67178f2e372532bULL,
    0xca273eceea26619cULL, 0xd186b8c721c0c207ULL, 0xeada7dd6cde0eb1eULL, 0xf57d4f7fee6ed178ULL,
    0x06f067aa72176fbaULL, 0x0a637dc5a2c898a6ULL, 0x113f9804bef90daeULL, 0x1b710b35131c471bULL,
    0x28db77f523047d84ULL, 0x32caab7b40c72493ULL, 0x3c9ebe0a15c9bebcULL, 0x431d67c49c100d4cULL,
    0x4cc5d4becb3e42b6ULL, 0x597f299cfc657e2aULL, 0x5fcb6fab3ad6faecULL, 0x6c44198c4a475817ULL,
};

static uint32_t ror32(uint32_t x, unsigned int n) { return (x >> n) | (x << (32 - n)); }
static uint64_t ror64(uint64_t x, unsigned int n) { return (x >> n) | (x << (64 - n)); }

static void sha256_compress(uint32_t h[8], const uint8_t block[64])
{
    uint32_t w[64], a, b, c, d, e, f, g, hh, s0, s1, ch, maj, t1, t2;
    unsigned int i;

    for (i = 0; i < 16; i++)
        w[i] = ((uint32_t)block[4 * i] << 24) | ((uint32_t)block[4 * i + 1] << 16)
               | ((uint32_t)block[4 * i + 2] << 8) | block[4 * i + 3];
    for (i = 16; i < 64; i++) {
        s0 = ror32(w[i - 15], 7) ^ ror32(w[i - 15], 18) ^ (w[i - 15] >> 3);
        s1 = ror32(w[i - 2], 17) ^ ror32(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7];
    for (i = 0; i < 64; i++) {
        s1 = ror32(e, 6) ^ ror32(e, 11) ^ ror32(e, 25);
        ch = (e & f) ^ (~e & g);
        t1 = hh + s1 + ch + sha256_k[i] + w[i];
        s0 = ror32(a, 2) ^ ror32(a, 13) ^ ror32(a, 22);
        maj = (a & b) ^ (a & c) ^ (b & c);
        t2 = s0 + maj;
        hh = g, g = f, f = e, e = d + t1, d = c, c = b, b = a, a = t1 + t2;
    }
    h[0] += a, h[1] += b, h[2] += c, h[3] += d, h[4] += e, h[5] += f, h[6] += g, h[7] += hh;
}

static void sha512_compress(uint64_t h[8], const uint8_t block[128])
{
    uint64_t w[80], a, b, c, d, e, f, g, hh, s0, s1, ch, maj, t1, t2;
    unsigned int i;

    for (i = 0; i < 16; i++) {
        w[i] = 0;
        for (unsigned int j = 0; j < 8; j++)
            w[i] = (w[i] << 8) | block[8 * i + j];
    }
    for (i = 16; i < 80; i++) {
        s0 = ror64(w[i - 15], 1) ^ ror64(w[i - 15], 8) ^ (w[i - 15] >> 7);
        s1 = ror64(w[i - 2], 19) ^ ror64(w[i - 2], 61) ^ (w[i - 2] >> 6);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7];
    for (i = 0; i < 80; i++) {
        s1 = ror64(e, 14) ^ ror64(e, 18) ^ ror64(e, 41);
        ch = (e & f) ^ (~e & g);
        t1 = hh + s1 + ch + sha512_k[i] + w[i];
        s0 = ror64(a, 28) ^ ror64(a, 34) ^ ror64(a, 39);
        maj = (a & b) ^ (a & c) ^ (b & c);
        t2 = s0 + maj;
        hh = g, g = f, f = e, e = d + t1, d = c, c = b, b = a, a = t1 + t2;
    }
    h[0] += a, h[1] += b, h[2] += c, h[3] += d, h[4] += e, h[5] += f, h[6] += g, h[7] += hh;
}

/* SHA-2 通用包装：64 字节块（SHA-256 系）或 128 字节块（SHA-512 系），MD 填充，只支持 < 2^61 字节 */
static void sha2_digest(int wide, const uint32_t *iv32, const uint64_t *iv64, uint8_t *out, size_t out_len,
                        const uint8_t *msg, size_t msg_len)
{
    uint32_t h32[8] = { 0 };
    uint64_t h64[8] = { 0 };
    uint8_t block[128];
    size_t blk = wide ? 128 : 64, lenbytes = wide ? 16 : 8;
    size_t off = 0, n, i;

    for (i = 0; i < 8; i++) {
        if (iv32 != NULL)
            h32[i] = iv32[i];
        if (iv64 != NULL)
            h64[i] = iv64[i];
    }
    while (msg_len - off >= blk) {
        if (wide)
            sha512_compress(h64, msg + off);
        else
            sha256_compress(h32, msg + off);
        off += blk;
    }
    n = msg_len - off;
    memset(block, 0, sizeof(block));
    memcpy(block, msg + off, n);
    block[n] = 0x80;
    if (n + 1 + lenbytes > blk) {
        if (wide)
            sha512_compress(h64, block);
        else
            sha256_compress(h32, block);
        memset(block, 0, sizeof(block));
    }
    for (i = 0; i < lenbytes && i < 8; i++)    /* 比特长度，大端；SHA-512 的长度域高 64 位保持 0 */
        block[blk - 1 - i] = (uint8_t)((uint64_t)msg_len * 8 >> (8 * i));
    if (wide)
        sha512_compress(h64, block);
    else
        sha256_compress(h32, block);

    for (i = 0; i < out_len; i++)
        out[i] = wide ? (uint8_t)(h64[i / 8] >> (8 * (7 - i % 8))) : (uint8_t)(h32[i / 4] >> (8 * (3 - i % 4)));
}

static const uint32_t sha224_iv[8] = { 0xc1059ed8, 0x367cd507, 0x3070dd17, 0xf70e5939,
                                       0xffc00b31, 0x68581511, 0x64f98fa7, 0xbefa4fa4 };
static const uint32_t sha256_iv[8] = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                                       0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 };
static const uint64_t sha384_iv[8] = { 0xcbbb9d5dc1059ed8ULL, 0x629a292a367cd507ULL, 0x9159015a3070dd17ULL,
                                       0x152fecd8f70e5939ULL, 0x67332667ffc00b31ULL, 0x8eb44a8768581511ULL,
                                       0xdb0c2e0d64f98fa7ULL, 0x47b5481dbefa4fa4ULL };
static const uint64_t sha512_iv[8] = { 0x6a09e667f3bcc908ULL, 0xbb67ae8584caa73bULL, 0x3c6ef372fe94f82bULL,
                                       0xa54ff53a5f1d36f1ULL, 0x510e527fade682d1ULL, 0x9b05688c2b3e6c1fULL,
                                       0x1f83d9abfb41bd6bULL, 0x5be0cd19137e2179ULL };
static const uint64_t sha512_224_iv[8] = { 0x8c3d37c819544da2ULL, 0x73e1996689dcd4d6ULL, 0x1dfab7ae32ff9c82ULL,
                                           0x679dd514582f9fcfULL, 0x0f6d2b697bd44da8ULL, 0x77e36f7304c48942ULL,
                                           0x3f9d85a86a1d36c8ULL, 0x1112e6ad91d692a1ULL };
static const uint64_t sha512_256_iv[8] = { 0x22312194fc2bf72cULL, 0x9f555fa3c84c64c2ULL, 0x2393b86b6f53b151ULL,
                                           0x963877195940eabdULL, 0x96283ee2a88effe3ULL, 0xbe5e1e2553863992ULL,
                                           0x2b0199fc2c85b8aaULL, 0x0eb72ddc81c52ca2ULL };

/* 预哈希：out_len 必须和 hash_output_len() 一致 */
static int prehash_digest(const char *name, uint8_t *out, size_t out_len, const uint8_t *msg, size_t msg_len)
{
    if (strcmp(name, "SHA2-224") == 0) {
        sha2_digest(0, sha224_iv, NULL, out, out_len, msg, msg_len);
    } else if (strcmp(name, "SHA2-256") == 0) {
        sha2_digest(0, sha256_iv, NULL, out, out_len, msg, msg_len);
    } else if (strcmp(name, "SHA2-384") == 0) {
        sha2_digest(1, NULL, sha384_iv, out, out_len, msg, msg_len);
    } else if (strcmp(name, "SHA2-512") == 0) {
        sha2_digest(1, NULL, sha512_iv, out, out_len, msg, msg_len);
    } else if (strcmp(name, "SHA2-512/224") == 0) {
        sha2_digest(1, NULL, sha512_224_iv, out, out_len, msg, msg_len);
    } else if (strcmp(name, "SHA2-512/256") == 0) {
        sha2_digest(1, NULL, sha512_256_iv, out, out_len, msg, msg_len);
    } else if (strcmp(name, "SHAKE-128") == 0) {
        struct sponge_state s;

        sponge_init(&s, SPONGE_RATE_SHAKE128, 0x1f);
        sponge_absorb(&s, msg, msg_len);
        sponge_squeeze(&s, out, out_len);
        sponge_wipe(&s);
    } else if (strcmp(name, "SHAKE-256") == 0) {
        struct sponge_state s;

        sponge_init(&s, SPONGE_RATE_SHAKE256, 0x1f);
        sponge_absorb(&s, msg, msg_len);
        sponge_squeeze(&s, out, out_len);
        sponge_wipe(&s);
    } else if (strncmp(name, "SHA3", 4) == 0) {
        static const struct {
            const char *name;
            unsigned int rate;
        } sha3[] = {
            { "SHA3-224", SPONGE_RATE_SHA3_224 }, { "SHA3-256", SPONGE_RATE_SHA3_256 },
            { "SHA3-384", SPONGE_RATE_SHA3_384 }, { "SHA3-512", SPONGE_RATE_SHA3_512 },
        };
        struct sponge_state s;
        size_t i;

        for (i = 0; i < 4; i++)
            if (strcmp(sha3[i].name, name) == 0)
                break;
        if (i == 4)
            return 0;
        sponge_init(&s, sha3[i].rate, 0x06);
        sponge_absorb(&s, msg, msg_len);
        sponge_squeeze(&s, out, out_len);
        sponge_wipe(&s);
    } else {
        return 0;               /* 未知算法 */
    }
    return 1;
}

/* 预哈希输出长度（字节） */
static size_t hash_output_len(const char *name)
{
    static const struct {
        const char *name;
        size_t len;
    } lens[] = {
        { "SHA2-224", 28 }, { "SHA2-256", 32 }, { "SHA2-384", 48 }, { "SHA2-512", 64 },
        { "SHA2-512/224", 28 }, { "SHA2-512/256", 32 }, { "SHA3-224", 28 }, { "SHA3-256", 32 },
        { "SHA3-384", 48 }, { "SHA3-512", 64 }, { "SHAKE-128", 32 }, { "SHAKE-256", 64 },
    };
    size_t i;

    for (i = 0; i < sizeof(lens) / sizeof(lens[0]); i++)
        if (strcmp(lens[i].name, name) == 0)
            return lens[i].len;
    return 0;
}

/*
 * M′ = 0x00‖len(ctx)‖ctx‖消息（纯签名）或 0x01‖len(ctx)‖ctx‖OID‖PH(消息)（预哈希）。
 * OID 是哈希算法的完整 DER 编码（OBJECT IDENTIFIER 标签 + 长度 + 内容），和 ACVP 的约定一致。
 * 返回长度；失败返回 0（上下文超过 255 字节、未知哈希算法、缓冲不够）。
 */
static size_t mldsa_message_prime(uint8_t *out, size_t cap, int prehash, const char *hash_alg,
                                  const uint8_t *ctx, size_t ctx_len, const uint8_t *msg, size_t msg_len)
{
    const struct prehash_alg *ph = NULL;
    uint8_t digest[64];
    size_t digest_len = 0, oid_len = 0, need, i;

    if (ctx_len > YPQC_ML_DSA_CONTEXT_MAX)
        return 0;
    if (prehash) {
        if (hash_alg == NULL)
            return 0;
        for (i = 0; i < sizeof(prehash_algs) / sizeof(prehash_algs[0]); i++)
            if (strcmp(prehash_algs[i].name, hash_alg) == 0)
                ph = &prehash_algs[i];
        digest_len = hash_output_len(hash_alg);
        if (ph == NULL || digest_len == 0 || !prehash_digest(hash_alg, digest, digest_len, msg, msg_len))
            return 0;
        oid_len = ph->oid_len;
    }
    need = 2 + ctx_len + oid_len + digest_len + (prehash ? 0 : msg_len);
    if (need > cap)
        return 0;
    out[0] = prehash ? 0x01 : 0x00;
    out[1] = (uint8_t)ctx_len;
    memcpy(out + 2, ctx, ctx_len);
    if (prehash) {
        memcpy(out + 2 + ctx_len, ph->oid, oid_len);
        memcpy(out + 2 + ctx_len + oid_len, digest, digest_len);
    } else {
        memcpy(out + 2 + ctx_len, msg, msg_len);
    }
    return need;
}


/* 用模拟器执行一条请求，结果和期望值比较 */
static int simulate(unsigned int op, unsigned int alg, const uint8_t *in, size_t in_len,
                    const uint8_t *want, size_t want_len)
{
    static uint8_t out[YPQC_BUFFER_MAX];
    size_t out_len;
    uint32_t err = device_simulate(YPQC_OPCODE(op, alg), in, in_len, out, sizeof(out), &out_len, NULL);

    return err == YPQC_ERR_NONE && out_len == want_len && memcmp(out, want, want_len) == 0;
}

/* 预哈希算法不是 none 时返回 1（hashAlg 字段除 - 之外都表示预哈希） */
static int token_is(const char *token, const char *want)
{
    return strcmp(token, want) == 0;
}

/* 把 - 当成空串 */
static const char *dash_empty(const char *token)
{
    return strcmp(token, "-") == 0 ? "" : token;
}

/* tr = SHAKE256(pk, 64)；签名向量里 tr 就在 sk[64..128)，不用从 sk 反推 pk */
static void mldsa_tr(uint8_t tr[64], const uint8_t *pk, size_t pk_len)
{
    shake256(tr, 64, pk, pk_len);
}

/* μ = SHAKE256(tr‖M′, 64) */
static void mldsa_mu_from_tr(uint8_t mu[64], const uint8_t tr[64], const uint8_t *m_prime, size_t len)
{
    struct sponge_state s;

    sponge_init(&s, SPONGE_RATE_SHAKE256, 0x1f);
    sponge_absorb(&s, tr, 64);
    sponge_absorb(&s, m_prime, len);
    sponge_squeeze(&s, mu, 64);
    sponge_wipe(&s);
}

/* ML-DSA 的 keygen / sign / verify 向量；n 是字段数，f[] 是切好的字段 */
static void run_mldsa_line(char *f[], int n)
{
    static uint8_t seed[64], pk[YPQC_ML_DSA_MAX_PUB_BYTES], sk[YPQC_ML_DSA_MAX_PRIV_BYTES];
    static uint8_t msg[YPQC_BUFFER_MAX], in[YPQC_BUFFER_MAX], want[YPQC_BUFFER_MAX], out[YPQC_BUFFER_MAX];
    static uint8_t prime[YPQC_BUFFER_MAX];
    unsigned int alg = alg_of(f[1]);
    const struct dsa_params *p = dsa_params_for(alg);
    uint8_t ctx[YPQC_ML_DSA_CONTEXT_MAX], mu[64], rnd[YPQC_ML_DSA_RANDOM_BYTES], tr[64];
    size_t lseed, lpk, lsk, lmsg, lctx, lsig, lprime, out_len;
    int prehash, external_mu, expect, got;
    uint32_t err;

    if (p == NULL) {
        printf("FAIL unknown parameter set %s\n", f[1]);
        failures++;
        return;
    }

    if (token_is(f[0], "mldsa_keygen") && n == 6) {     /* seed pk sk */
        lseed = from_hex(seed, sizeof(seed), f[3]);
        lpk = from_hex(pk, sizeof(pk), f[4]);
        lsk = from_hex(sk, sizeof(sk), f[5]);
        memcpy(want, pk, lpk);
        memcpy(want + lpk, sk, lsk);
        record("mldsa_keygen", lseed == 32 && simulate(YPQC_OP_KEYGEN, alg, seed, lseed, want, lpk + lsk),
               f[1], f[2]);

    } else if (token_is(f[0], "mldsa_sign") && n == 14) {
        /* 预哈希 确定性 interface externalMu preHash hashAlg context sk 消息/μ rnd 签名 */
        const char *hash_alg = dash_empty(f[8]);

        prehash = atoi(f[3]);
        external_mu = atoi(f[6]);
        lctx = from_hex(ctx, sizeof(ctx), f[9]);
        lsk = from_hex(sk, sizeof(sk), f[10]);
        lmsg = from_hex(msg, sizeof(msg), f[11]);
        lsig = from_hex(want, sizeof(want), f[13]);
        if (lsk != p->sk_bytes || lsig != p->sig_bytes) {
            printf("FAIL mldsa_sign %s tcId=%s: sk / 签名长度不对\n", f[1], f[2]);
            failures++;
            return;
        }
        if (atoi(f[4])) {
            memset(rnd, 0, sizeof(rnd));                    /* 确定性：rnd = 0^32 */
        } else if (from_hex(rnd, sizeof(rnd), f[12]) != YPQC_ML_DSA_RANDOM_BYTES) {
            printf("FAIL mldsa_sign %s tcId=%s: rnd 不是 32 字节\n", f[1], f[2]);
            failures++;
            return;
        }

        if (external_mu) {
            /* internal 接口 + externalMu：μ 由调用方直接给 */
            if (lmsg != 64) {
                printf("FAIL mldsa_sign %s tcId=%s: μ 不是 64 字节\n", f[1], f[2]);
                failures++;
                return;
            }
            memcpy(mu, msg, 64);
        } else {
            memcpy(tr, sk + 64, 64);                        /* sk 里就带着 tr */
            if (token_is(f[5], "internal")) {
                /* internal 接口 + externalMu=false：消息直接当 M′，没有域分离前缀 */
                mldsa_mu_from_tr(mu, tr, msg, lmsg);
            } else {
                lprime = mldsa_message_prime(prime, sizeof(prime), prehash, hash_alg, ctx, lctx, msg, lmsg);
                if (lprime == 0) {
                    printf("FAIL mldsa_sign %s tcId=%s: M′ 构造失败（%s）\n", f[1], f[2], hash_alg);
                    failures++;
                    return;
                }
                mldsa_mu_from_tr(mu, tr, prime, lprime);
            }
        }
        memcpy(in, sk, lsk);
        memcpy(in + lsk, mu, 64);
        memcpy(in + lsk + 64, rnd, 32);
        record("mldsa_sign", simulate(YPQC_OP_SIGN, alg, in, lsk + 96, want, lsig), f[1], f[2]);

    } else if (token_is(f[0], "mldsa_verify") && n == 12) {
        /* interface externalMu preHash hashAlg context pk 消息/μ 签名 期望结果 */
        const char *hash_alg = dash_empty(f[6]);

        external_mu = atoi(f[4]);
        expect = atoi(f[11]);
        lctx = from_hex(ctx, sizeof(ctx), f[7]);
        lpk = from_hex(pk, sizeof(pk), f[8]);
        lmsg = from_hex(msg, sizeof(msg), f[9]);
        lsig = from_hex(want, sizeof(want), f[10]);
        if (lpk != p->pk_bytes || lsig != p->sig_bytes) {
            printf("FAIL mldsa_verify %s tcId=%s: pk / 签名长度不对\n", f[1], f[2]);
            failures++;
            return;
        }
        if (external_mu) {
            memcpy(mu, msg, 64);
        } else {
            mldsa_tr(tr, pk, lpk);
            if (token_is(f[3], "internal")) {
                mldsa_mu_from_tr(mu, tr, msg, lmsg);
            } else {
                /* f[5] 是 "preHash" / "pure"，不是 0/1 */
                lprime = mldsa_message_prime(prime, sizeof(prime), token_is(f[5], "preHash"), hash_alg, ctx, lctx,
                                             msg, lmsg);
                if (lprime == 0) {
                    printf("FAIL mldsa_verify %s tcId=%s: M′ 构造失败（%s）\n", f[1], f[2], hash_alg);
                    failures++;
                    return;
                }
                mldsa_mu_from_tr(mu, tr, prime, lprime);
            }
        }
        memcpy(in, pk, lpk);
        memcpy(in + lpk, mu, 64);
        memcpy(in + lpk + 64, want, lsig);
        err = device_simulate(YPQC_OPCODE(YPQC_OP_VERIFY, alg), in, lpk + 64 + lsig, out, sizeof(out), &out_len,
                              NULL);
        got = err == YPQC_ERR_NONE && out_len == 1 && out[0] == 1;
        if (err != YPQC_ERR_NONE) {
            printf("FAIL mldsa_verify %s tcId=%s: 引擎返回错误 0x%02x\n", f[1], f[2], err);
            failures++;
            return;
        }
        record("mldsa_verify", got == expect, f[1], f[2]);

    } else {
        printf("FAIL bad line: %s %s（%d 个字段）\n", f[0], f[1], n);
        failures++;
    }
}

static void run_line(char *line)
{
    static uint8_t a[8192], b[8192], c[8192], d[8192], in[16384], want[16384];
    char *f[16];
    int n = 0;
    size_t la, lb, lc, ld;
    unsigned int alg;
    const struct kem_params *p;

    for (char *tok = strtok(line, " \n"); tok != NULL && n < 16; tok = strtok(NULL, " \n"))
        f[n++] = tok;
    if (n >= 3 && strncmp(f[0], "mldsa_", 6) == 0) {
        run_mldsa_line(f, n);
        return;
    }
    if (n < 4)
        return;
    alg = alg_of(f[1]);
    p = kem_params_for(alg);
    if (p == NULL) {
        printf("FAIL unknown parameter set %s\n", f[1]);
        failures++;
        return;
    }

    if (strcmp(f[0], "keygen") == 0 && n == 7) {       /* d z ek dk */
        la = from_hex(a, sizeof(a), f[3]);
        lb = from_hex(b, sizeof(b), f[4]);
        lc = from_hex(c, sizeof(c), f[5]);
        ld = from_hex(d, sizeof(d), f[6]);
        memcpy(in, a, la);
        memcpy(in + la, b, lb);
        memcpy(want, c, lc);
        memcpy(want + lc, d, ld);
        record("keygen", simulate(YPQC_OP_KEYGEN, alg, in, la + lb, want, lc + ld), f[1], f[2]);
    } else if (strcmp(f[0], "encaps") == 0 && n == 7) { /* ek m c k */
        la = from_hex(a, sizeof(a), f[3]);
        lb = from_hex(b, sizeof(b), f[4]);
        lc = from_hex(c, sizeof(c), f[5]);
        ld = from_hex(d, sizeof(d), f[6]);
        memcpy(in, a, la);
        memcpy(in + la, b, lb);
        memcpy(want, c, lc);
        memcpy(want + lc, d, ld);
        record("encaps", simulate(YPQC_OP_ENCAPS, alg, in, la + lb, want, lc + ld), f[1], f[2]);
    } else if (strcmp(f[0], "decaps") == 0 && n == 6) { /* dk c k */
        la = from_hex(a, sizeof(a), f[3]);
        lb = from_hex(b, sizeof(b), f[4]);
        lc = from_hex(c, sizeof(c), f[5]);
        memcpy(in, a, la);
        memcpy(in + la, b, lb);
        record("decaps", simulate(YPQC_OP_DECAPS, alg, in, la + lb, c, lc), f[1], f[2]);
    } else if (strcmp(f[0], "ekcheck") == 0 && n == 5) {
        la = from_hex(a, sizeof(a), f[3]);
        record("ekcheck", (la == p->ek_bytes && kem_check_encaps_key(p, a)) == atoi(f[4]), f[1], f[2]);
    } else if (strcmp(f[0], "dkcheck") == 0 && n == 5) {
        la = from_hex(a, sizeof(a), f[3]);
        record("dkcheck", (la == p->dk_bytes && kem_check_decaps_key(p, a)) == atoi(f[4]), f[1], f[2]);
    } else {
        printf("FAIL bad line: %s %s\n", f[0], f[1]);
        failures++;
    }
}

int main(int argc, char **argv)
{
    FILE *fp;
    char *line = NULL;
    size_t cap = 0, i;

    if (argc != 2) {
        fprintf(stderr, "usage: %s vectors.txt\n", argv[0]);
        return 2;
    }
    sponge_self_test();
    error_path_check();
    sm3_standard();
    sm4_standard();
    sm2_standard();
    loopback_and_capability();
    if ((fp = fopen(argv[1], "r")) == NULL) {
        perror(argv[1]);
        return 2;
    }
    while (getline(&line, &cap, fp) > 0)
        run_line(line);
    fclose(fp);
    free(line);

    printf("simulator 国密标准示例 / 边界：%d/%d\n", national_pass, national_total);
    printf("simulator ACVP ML-KEM（512/768/1024）：");
    for (i = 0; i < 5; i++)
        printf("%s %d/%d  ", tallies[i].kind, tallies[i].pass, tallies[i].pass + tallies[i].fail);
    printf("\nsimulator ACVP ML-DSA（44/65/87）：");
    for (i = 5; i < sizeof(tallies) / sizeof(tallies[0]); i++)
        printf("%s %d/%d  ", tallies[i].kind, tallies[i].pass, tallies[i].pass + tallies[i].fail);
    printf("\n%s\n", failures == 0 ? "PASS" : "FAIL");
    return failures == 0 ? 0 : 1;
}
