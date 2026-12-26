/*
 * 国密参考模型和铜锁的随机交叉比对 + 给 RTL 仿真用的请求 / 响应向量
 *
 * 用法：cross_check [-n 每项条数，默认 10000] [-s 种子] [-o 向量目录] [-v 每种 OPCODE 写的条数，默认 256]
 *   SM3      随机长度消息（0–2 KB，每 64 条有一条 4–16 KB）    对比 EVP SM3
 *   SM4      ECB / CBC / CTR / GCM 随机密钥、IV、长度（GCM 随机 AAD；1/8 的 IV 不是 12 字节，J0 由 sm4_gcm_j0 算）
 *            模拟器加密 = 铜锁加密；模拟器解密密文 = 原明文且 tag 相同。CTR 有 1/16 的计数块接近 2^128 回绕
 *   SM2      keygen / scalar_mul 对比 EC_POINT_mul；sign（随机 k）对比按 GB/T 32918.2 用 BIGNUM 重算的 r、s，
 *            且签名经铜锁 EVP_PKEY_verify 通过；铜锁 EVP_PKEY_sign 的签名经模拟器 verify 通过，改一位不通过
 *   P-256    1/10 条数的 [k]G 对比铜锁（验证曲线参数化）
 *   ML-DSA   44 / 65 / 87 各若干条：keygen 用同一 ξ 对比默认 provider 的密钥对；sign 用同一 (sk, μ, rnd)
 *            对比默认 provider 的确定性签名（逐位一致）；verify 对比默认 provider 的验签结果，另验篡改必须不通过
 * -o 时每类写一个文件（sm2_requests.txt / sm3_requests.txt / sm4_requests.txt / mldsa_requests.txt），每行
 *   <OPCODE 4 位十六进制> <错误码 2 位十六进制> <输入十六进制或 -> <输出十六进制或 ->
 * 就是 RTL 测试台要喂给引擎的请求和逐位期望的响应；只写和铜锁比对一致的条目，种子固定时文件内容固定。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <openssl/bn.h>
#include <openssl/core_names.h>
#include <openssl/ec.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/obj_mac.h>
#include <openssl/param_build.h>
#include "cipher_modes.h"
#include "device_request.h"
#include "device_simulator.h"
#include "elliptic_curve.h"

static int failures;
static uint64_t rng_state = 0x5950514353453034ull;     /* 默认种子 */
static long vector_quota = 256;

/* splitmix64：固定种子可复现（测试数据不需要密码学随机数） */
static uint64_t rng_next(void)
{
    uint64_t z = (rng_state += 0x9e3779b97f4a7c15ull);

    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ull;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebull;
    return z ^ (z >> 31);
}

static void rng_bytes(uint8_t *out, size_t len)
{
    uint64_t v = 0;
    size_t i;

    for (i = 0; i < len; i++) {
        if (i % 8 == 0)
            v = rng_next();
        out[i] = (uint8_t)(v >> (8 * (i % 8)));
    }
}

static size_t rng_below(size_t n)
{
    return n == 0 ? 0 : (size_t)(rng_next() % n);
}

static void fail(const char *what, long i)
{
    if (failures < 20)
        printf("FAIL %s #%ld\n", what, i);
    failures++;
}

/* ---------------------------------------------------------------- 向量文件 */

struct vector_file {
    FILE *fp;
    struct {
        uint32_t opcode;
        long written;
    } slot[40];                     /* 配额按 OPCODE 分：每种操作各写 vector_quota 条 */
};

static void hex_field(FILE *fp, const uint8_t *p, size_t n)
{
    size_t i;

    if (n == 0) {
        fputc('-', fp);
        return;
    }
    for (i = 0; i < n; i++)
        fprintf(fp, "%02x", p[i]);
}

static void vector_write(struct vector_file *vf, uint32_t opcode, uint32_t err, const uint8_t *in, size_t in_len,
                         const uint8_t *out, size_t out_len)
{
    size_t i;

    if (vf->fp == NULL)
        return;
    for (i = 0; i < 40 && vf->slot[i].opcode != 0 && vf->slot[i].opcode != opcode; i++)
        ;
    if (i == 40 || (err == YPQC_ERR_NONE && vf->slot[i].written >= vector_quota))
        return;                     /* 错误响应不受配额限制 */
    vf->slot[i].opcode = opcode;
    vf->slot[i].written++;
    fprintf(vf->fp, "%04x %02x ", opcode, err);
    hex_field(vf->fp, in, in_len);
    fputc(' ', vf->fp);
    hex_field(vf->fp, out, out_len);
    fputc('\n', vf->fp);
}

static void vector_open(struct vector_file *vf, const char *dir, const char *name, const char *title)
{
    char path[4096];

    memset(vf, 0, sizeof(*vf));
    if (dir == NULL)
        return;
    snprintf(path, sizeof(path), "%s/%s", dir, name);
    if ((vf->fp = fopen(path, "w")) == NULL) {
        perror(path);
        exit(2);
    }
    fprintf(vf->fp, "# %s：由 code/pqc/tests/cross_check.c 生成，和铜锁逐条比对一致\n"
                    "# 每行：OPCODE 错误码 输入 输出（十六进制，空串写 -），格式见 code/pqc/include/device_request.h\n", title);
}

static void vector_close(struct vector_file *vf)
{
    if (vf->fp != NULL)
        fclose(vf->fp);
}

/* 执行一条请求；返回错误码 */
static uint32_t simulate(uint32_t opcode, const uint8_t *in, size_t in_len, uint8_t *out, size_t out_cap, size_t *out_len)
{
    return device_simulate(opcode, in, in_len, out, out_cap, out_len, NULL);
}

/* ---------------------------------------------------------------- SM3 */

static void sm3_cross(long count, struct vector_file *vf)
{
    static uint8_t msg[16384];
    uint8_t got[32], want[32];
    EVP_MD *md = EVP_MD_fetch(NULL, "SM3", NULL);
    size_t len, out_len;
    unsigned int want_len;
    long i;

    for (i = 0; i < count; i++) {
        len = i % 64 == 63 ? 4096 + rng_below(12289) : rng_below(2049);
        rng_bytes(msg, len);
        if (simulate(YPQC_OPCODE(YPQC_OP_DIGEST, YPQC_ALG_SM3), msg, len, got, sizeof(got), &out_len) != YPQC_ERR_NONE
            || !EVP_Digest(msg, len, want, &want_len, md, NULL) || out_len != 32 || memcmp(got, want, 32) != 0) {
            fail("SM3", i);
            continue;
        }
        vector_write(vf, YPQC_OPCODE(YPQC_OP_DIGEST, YPQC_ALG_SM3), 0, msg, len, got, 32);
    }
    EVP_MD_free(md);
    printf("SM3      %ld 条对比铜锁\n", count);
}

/* ---------------------------------------------------------------- SM4 */

/* 铜锁一次性加 / 解密；GCM 时 iv_len 任意、输出 tag。返回 0 成功 */
static int tongsuo_sm4(const char *name, int enc, const uint8_t *key, const uint8_t *iv, size_t iv_len,
                       const uint8_t *aad, size_t aad_len, const uint8_t *in, size_t len, uint8_t *out, uint8_t *tag)
{
    EVP_CIPHER *cipher = EVP_CIPHER_fetch(NULL, name, NULL);
    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    int gcm = strcmp(name, "SM4-GCM") == 0, n, total = 0, ok = 0;

    if (cipher == NULL || ctx == NULL || !EVP_CipherInit_ex2(ctx, cipher, NULL, NULL, enc, NULL))
        goto done;
    if (gcm && !EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, (int)iv_len, NULL))
        goto done;
    if (!EVP_CipherInit_ex2(ctx, NULL, key, iv, enc, NULL) || !EVP_CIPHER_CTX_set_padding(ctx, 0))
        goto done;
    if (aad_len > 0 && !EVP_CipherUpdate(ctx, NULL, &n, aad, (int)aad_len))
        goto done;
    if (len > 0) {
        if (!EVP_CipherUpdate(ctx, out, &n, in, (int)len))
            goto done;
        total = n;
    }
    if (gcm && !enc && !EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_TAG, 16, tag))
        goto done;
    if (!EVP_CipherFinal_ex(ctx, out + total, &n))
        goto done;
    total += n;
    if (gcm && enc && !EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_GET_TAG, 16, tag))
        goto done;
    ok = (size_t)total == len;
done:
    EVP_CIPHER_CTX_free(ctx);
    EVP_CIPHER_free(cipher);
    return ok ? 0 : -1;
}

static void sm4_cross(long count, struct vector_file *vf)
{
    static const struct {
        unsigned int alg;
        const char *name;
    } modes[] = {
        { YPQC_ALG_SM4_ECB, "SM4-ECB" }, { YPQC_ALG_SM4_CBC, "SM4-CBC" },
        { YPQC_ALG_SM4_CTR, "SM4-CTR" }, { YPQC_ALG_SM4_GCM, "SM4-GCM" },
    };
    static uint8_t req[YPQC_BUFFER_MAX], plain[8192], want[8192 + 16], got[8192 + 16], back[8192 + 16];
    uint8_t key[16], iv[64], j0[16], tag[16];
    size_t m, len, aad_len, aad_padded, iv_len, hdr, out_len, back_len, j;
    struct sm4_key ks;
    unsigned int alg;
    long i;

    for (m = 0; m < sizeof(modes) / sizeof(modes[0]); m++) {
        alg = modes[m].alg;
        for (i = 0; i < count; i++) {
            len = rng_below(4097);
            if (alg == YPQC_ALG_SM4_ECB || alg == YPQC_ALG_SM4_CBC)
                len &= ~(size_t)15;
            aad_len = alg == YPQC_ALG_SM4_GCM ? (i % 4 == 0 ? 0 : rng_below(301)) : 0;
            aad_padded = (aad_len + 15) & ~(size_t)15;
            iv_len = alg == YPQC_ALG_SM4_GCM && i % 8 == 7 ? 1 + rng_below(64) : 16;
            if (alg == YPQC_ALG_SM4_GCM && iv_len == 16)
                iv_len = 12;
            rng_bytes(key, 16);
            rng_bytes(iv, sizeof(iv));
            if (alg == YPQC_ALG_SM4_CTR && i % 16 == 15)      /* 计数块接近 2^128，检查整块进位回绕 */
                for (j = 0; j < 15; j++)
                    iv[j] = 0xff;
            rng_bytes(plain, len);

            /* 请求：头 + AAD（补零字节随便填，引擎应该屏蔽）+ 数据 */
            memset(req, 0, YPQC_SM4_HEADER_BYTES);
            memcpy(req, key, 16);
            if (alg == YPQC_ALG_SM4_GCM) {
                sm4_set_key(&ks, key);
                sm4_gcm_j0(&ks, iv, iv_len, j0);
                memcpy(req + 16, j0, 16);
            } else if (alg != YPQC_ALG_SM4_ECB) {
                memcpy(req + 16, iv, 16);
            }
            req[32] = (uint8_t)aad_len;
            req[33] = (uint8_t)(aad_len >> 8);
            hdr = YPQC_SM4_HEADER_BYTES;
            rng_bytes(req + hdr, aad_padded);
            memcpy(req + hdr + aad_padded, plain, len);

            if (tongsuo_sm4(modes[m].name, 1, key, iv, iv_len, req + hdr, aad_len, plain, len, want, tag) != 0) {
                fail(modes[m].name, i);
                continue;
            }
            if (alg == YPQC_ALG_SM4_GCM)
                memcpy(want + len, tag, 16);
            if (simulate(YPQC_OPCODE(YPQC_OP_ENCRYPT, alg), req, hdr + aad_padded + len, got, sizeof(got), &out_len)
                    != YPQC_ERR_NONE
                || out_len != len + (alg == YPQC_ALG_SM4_GCM ? 16 : 0) || memcmp(got, want, out_len) != 0) {
                fail(modes[m].name, i);
                continue;
            }
            vector_write(vf, YPQC_OPCODE(YPQC_OP_ENCRYPT, alg), 0, req, hdr + aad_padded + len, got, out_len);

            /* 解密：密文换进请求，结果是原明文，GCM 的 tag 和加密时相同 */
            memcpy(req + hdr + aad_padded, want, len);
            if (simulate(YPQC_OPCODE(YPQC_OP_DECRYPT, alg), req, hdr + aad_padded + len, back, sizeof(back), &back_len)
                    != YPQC_ERR_NONE
                || back_len != out_len || memcmp(back, plain, len) != 0
                || (alg == YPQC_ALG_SM4_GCM && memcmp(back + len, tag, 16) != 0)) {
                fail(modes[m].name, i);
                continue;
            }
            vector_write(vf, YPQC_OPCODE(YPQC_OP_DECRYPT, alg), 0, req, hdr + aad_padded + len, back, back_len);
            /* 再用铜锁解密一次（GCM 会核对 tag） */
            if (tongsuo_sm4(modes[m].name, 0, key, iv, iv_len, req + hdr, aad_len, want, len, back, tag) != 0
                || memcmp(back, plain, len) != 0)
                fail(modes[m].name, i);
        }
        printf("%-8s %ld 条加密 + 解密对比铜锁\n", modes[m].name, count);
    }

    /* 错误响应：ECB 数据 15 字节、GCM 的 aad_len 超出输入 → LENGTH */
    memset(req, 0, YPQC_SM4_HEADER_BYTES + 32);
    out_len = 0;
    vector_write(vf, YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_ECB),
                 simulate(YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_ECB), req, YPQC_SM4_HEADER_BYTES + 15, got,
                          sizeof(got), &out_len), req, YPQC_SM4_HEADER_BYTES + 15, got, out_len);
    req[32] = 17;
    vector_write(vf, YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_GCM),
                 simulate(YPQC_OPCODE(YPQC_OP_ENCRYPT, YPQC_ALG_SM4_GCM), req, YPQC_SM4_HEADER_BYTES + 16, got,
                          sizeof(got), &out_len), req, YPQC_SM4_HEADER_BYTES + 16, got, out_len);
}

/* ---------------------------------------------------------------- SM2 */

static void bn_to32(uint8_t out[32], const BIGNUM *bn)
{
    BN_bn2binpad(bn, out, 32);
}

/* 铜锁算 [k]P（P 为 NULL 时 [k]G），输出 x‖y；返回 0 成功 */
static int tongsuo_mul(const EC_GROUP *group, BN_CTX *bn, const uint8_t k[32], const uint8_t *point, uint8_t out[64])
{
    EC_POINT *p = EC_POINT_new(group), *r = EC_POINT_new(group);
    BIGNUM *kk = BN_bin2bn(k, 32, NULL), *x = BN_new(), *y = BN_new();
    int ok = 0;

    if (p == NULL || r == NULL || kk == NULL || x == NULL || y == NULL)
        goto done;
    if (point == NULL) {
        ok = EC_POINT_mul(group, r, kk, NULL, NULL, bn);
    } else {
        BN_bin2bn(point, 32, x);
        BN_bin2bn(point + 32, 32, y);
        ok = EC_POINT_set_affine_coordinates(group, p, x, y, bn) && EC_POINT_mul(group, r, NULL, p, kk, bn);
    }
    ok = ok && EC_POINT_get_affine_coordinates(group, r, x, y, bn);
    if (ok) {
        bn_to32(out, x);
        bn_to32(out + 32, y);
    }
done:
    EC_POINT_free(p);
    EC_POINT_free(r);
    BN_clear_free(kk);
    BN_free(x);
    BN_free(y);
    return ok ? 0 : -1;
}

/* 用 d（可为 NULL）和公钥 x‖y 建铜锁的 SM2 EVP_PKEY */
static EVP_PKEY *tongsuo_key(const uint8_t *d, const uint8_t pub[64])
{
    OSSL_PARAM_BLD *bld = OSSL_PARAM_BLD_new();
    OSSL_PARAM *params = NULL;
    EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new_from_name(NULL, "SM2", NULL);
    EVP_PKEY *pkey = NULL;
    BIGNUM *priv = d != NULL ? BN_bin2bn(d, 32, NULL) : NULL;
    uint8_t oct[65];

    oct[0] = 0x04;
    memcpy(oct + 1, pub, 64);
    if (bld == NULL || ctx == NULL
        || !OSSL_PARAM_BLD_push_utf8_string(bld, OSSL_PKEY_PARAM_GROUP_NAME, "SM2", 0)
        || !OSSL_PARAM_BLD_push_octet_string(bld, OSSL_PKEY_PARAM_PUB_KEY, oct, sizeof(oct))
        || (priv != NULL && !OSSL_PARAM_BLD_push_BN(bld, OSSL_PKEY_PARAM_PRIV_KEY, priv))
        || (params = OSSL_PARAM_BLD_to_param(bld)) == NULL
        || EVP_PKEY_fromdata_init(ctx) <= 0
        || EVP_PKEY_fromdata(ctx, &pkey, priv != NULL ? EVP_PKEY_KEYPAIR : EVP_PKEY_PUBLIC_KEY, params) <= 0)
        pkey = NULL;
    OSSL_PARAM_free(params);
    OSSL_PARAM_BLD_free(bld);
    EVP_PKEY_CTX_free(ctx);
    BN_clear_free(priv);
    return pkey;
}

/* r‖s ↔ DER（铜锁 SM2 签名的编码） */
static int sig_to_der(const uint8_t rs[64], uint8_t *der, size_t *der_len)
{
    ECDSA_SIG *sig = ECDSA_SIG_new();
    BIGNUM *r = BN_bin2bn(rs, 32, NULL), *s = BN_bin2bn(rs + 32, 32, NULL);
    unsigned char *p = der;
    int n;

    if (sig == NULL || r == NULL || s == NULL || !ECDSA_SIG_set0(sig, r, s)) {
        BN_free(r);
        BN_free(s);
        ECDSA_SIG_free(sig);
        return -1;
    }
    n = i2d_ECDSA_SIG(sig, &p);
    ECDSA_SIG_free(sig);
    if (n <= 0)
        return -1;
    *der_len = (size_t)n;
    return 0;
}

static int der_to_sig(const uint8_t *der, size_t der_len, uint8_t rs[64])
{
    const unsigned char *p = der;
    ECDSA_SIG *sig = d2i_ECDSA_SIG(NULL, &p, (long)der_len);

    if (sig == NULL)
        return -1;
    bn_to32(rs, ECDSA_SIG_get0_r(sig));
    bn_to32(rs + 32, ECDSA_SIG_get0_s(sig));
    ECDSA_SIG_free(sig);
    return 0;
}

/* 随机标量 ∈ [1, n−1] */
static void random_scalar(uint8_t out[32], const BIGNUM *n, BN_CTX *bn)
{
    BIGNUM *t = BN_new();

    do {
        rng_bytes(out, 32);
        BN_bin2bn(out, 32, t);
        BN_mod(t, t, n, bn);
    } while (BN_is_zero(t));
    bn_to32(out, t);
    BN_free(t);
}

static void sm2_cross(long count, struct vector_file *vf)
{
    EC_GROUP *group = EC_GROUP_new_by_curve_name(NID_sm2), *p256 = EC_GROUP_new_by_curve_name(NID_X9_62_prime256v1);
    BN_CTX *bn = BN_CTX_new();
    const BIGNUM *n = EC_GROUP_get0_order(group);
    BIGNUM *bd = BN_new(), *bk = BN_new(), *be = BN_new(), *bx = BN_new(), *br = BN_new(), *bs = BN_new(),
           *bt = BN_new(), *bdinv = BN_new();
    uint8_t d[32], k[32], e[32], dinv[32], pub[64], want[64], got[64], peer[64], in[256], der[80], rs[64];
    size_t out_len, der_len;
    uint32_t err;
    long i;

    for (i = 0; i < count; i++) {
        random_scalar(d, n, bn);
        random_scalar(k, n, bn);
        rng_bytes(e, 32);                           /* e 是 SM3 输出，可以 ≥ n */

        /* keygen：[d]G */
        if (tongsuo_mul(group, bn, d, NULL, want) != 0
            || simulate(YPQC_OPCODE(YPQC_OP_KEYGEN, YPQC_ALG_SM2), d, 32, pub, sizeof(pub), &out_len) != YPQC_ERR_NONE
            || memcmp(pub, want, 64) != 0) {
            fail("SM2 keygen", i);
            continue;
        }
        vector_write(vf, YPQC_OPCODE(YPQC_OP_KEYGEN, YPQC_ALG_SM2), 0, d, 32, pub, 64);

        /* scalar_mul：[k]P，P 是另一把随机公钥 */
        random_scalar(in, n, bn);
        tongsuo_mul(group, bn, in, NULL, peer);
        memcpy(in, k, 32);
        memcpy(in + 32, peer, 64);
        if (tongsuo_mul(group, bn, k, peer, want) != 0
            || simulate(YPQC_OPCODE(YPQC_OP_SCALAR_MUL, YPQC_ALG_SM2), in, 96, got, sizeof(got), &out_len) != YPQC_ERR_NONE
            || memcmp(got, want, 64) != 0) {
            fail("SM2 scalar_mul", i);
            continue;
        }
        vector_write(vf, YPQC_OPCODE(YPQC_OP_SCALAR_MUL, YPQC_ALG_SM2), 0, in, 96, got, 64);

        /* sign：BIGNUM 按 GB/T 32918.2 重算 r = (e + x₁) mod n、s = (1+d)⁻¹(k − r·d) mod n */
        BN_bin2bn(d, 32, bd);
        BN_bin2bn(k, 32, bk);
        BN_bin2bn(e, 32, be);
        BN_copy(bt, bd);
        BN_add_word(bt, 1);
        if (BN_cmp(bt, n) == 0)                     /* d = n − 1 不能签名（概率 2⁻²⁵⁶） */
            continue;
        BN_mod_inverse(bdinv, bt, n, bn);
        bn_to32(dinv, bdinv);
        tongsuo_mul(group, bn, k, NULL, want);
        BN_bin2bn(want, 32, bx);
        BN_mod_add(br, be, bx, n, bn);
        BN_mod_mul(bt, br, bd, n, bn);
        BN_mod_sub(bt, bk, bt, n, bn);
        BN_mod_mul(bs, bdinv, bt, n, bn);
        bn_to32(want, br);
        bn_to32(want + 32, bs);
        memcpy(in, d, 32);
        memcpy(in + 32, dinv, 32);
        memcpy(in + 64, e, 32);
        memcpy(in + 96, k, 32);
        err = simulate(YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_SM2), in, 128, got, sizeof(got), &out_len);
        if (err != YPQC_ERR_NONE || memcmp(got, want, 64) != 0) {
            fail("SM2 sign", i);
            continue;
        }
        if (sm2_sign_setup(d, rs) != YPQC_ERR_NONE || memcmp(rs, dinv, 32) != 0)
            fail("SM2 sign setup", i);
        vector_write(vf, YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_SM2), 0, in, 128, got, 64);

        /* 模拟器的签名经铜锁验签；每 8 条做一次（EVP_PKEY 建立较慢） */
        if (i % 8 == 0) {
            EVP_PKEY *key = tongsuo_key(d, pub);
            EVP_PKEY_CTX *ctx = key != NULL ? EVP_PKEY_CTX_new_from_pkey(NULL, key, NULL) : NULL;
            size_t siglen = sizeof(der);

            if (ctx == NULL || sig_to_der(got, der, &der_len) != 0 || EVP_PKEY_verify_init(ctx) <= 0
                || EVP_PKEY_verify(ctx, der, der_len, e, 32) != 1)
                fail("SM2 sign -> Tongsuo verify", i);
            /* 铜锁签名 → 模拟器验签通过、改一位 e 不通过 */
            else if (EVP_PKEY_sign_init(ctx) <= 0 || EVP_PKEY_sign(ctx, der, &siglen, e, 32) <= 0
                     || der_to_sig(der, siglen, rs) != 0)
                fail("Tongsuo sign", i);
            else {
                memcpy(in, pub, 64);
                memcpy(in + 64, e, 32);
                memcpy(in + 96, rs, 64);
                if (simulate(YPQC_OPCODE(YPQC_OP_VERIFY, YPQC_ALG_SM2), in, 160, got, sizeof(got), &out_len)
                        != YPQC_ERR_NONE || out_len != 1 || got[0] != 1)
                    fail("Tongsuo sign -> SM2 verify", i);
                else
                    vector_write(vf, YPQC_OPCODE(YPQC_OP_VERIFY, YPQC_ALG_SM2), 0, in, 160, got, 1);
                in[64 + rng_below(32)] ^= (uint8_t)(1u << rng_below(8));
                if (simulate(YPQC_OPCODE(YPQC_OP_VERIFY, YPQC_ALG_SM2), in, 160, got, sizeof(got), &out_len)
                        != YPQC_ERR_NONE || got[0] != 0)
                    fail("SM2 verify tampered", i);
                else
                    vector_write(vf, YPQC_OPCODE(YPQC_OP_VERIFY, YPQC_ALG_SM2), 0, in, 160, got, 1);
            }
            EVP_PKEY_CTX_free(ctx);
            EVP_PKEY_free(key);
        }

        /* P-256：[k]G 验证曲线参数化（1/10 条数） */
        if (i % 10 == 0) {
            random_scalar(k, EC_GROUP_get0_order(p256), bn);
            if (tongsuo_mul(p256, bn, k, NULL, want) != 0 || ecc_point_mul(ECC_CURVE_P256, k, NULL, got) != 0
                || memcmp(got, want, 64) != 0 || !ecc_point_check(ECC_CURVE_P256, got))
                fail("P-256 [k]G", i);
        }
    }
    printf("SM2      %ld 条 keygen / scalar_mul / sign 对比铜锁，%ld 条和铜锁互相验签，P-256 %ld 条\n",
           count, (count + 7) / 8, (count + 9) / 10);

    /* 错误响应也写进向量：RTL 要逐位复现错误码和空输出 */
    memset(in, 0, sizeof(in));
    err = simulate(YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_SM2), in, 128, got, sizeof(got), &out_len);
    vector_write(vf, YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_SM2), err, in, 128, got, out_len);      /* d = 0 → INPUT */
    err = simulate(YPQC_OPCODE(YPQC_OP_VERIFY, YPQC_ALG_SM2), in, 160, got, sizeof(got), &out_len);
    vector_write(vf, YPQC_OPCODE(YPQC_OP_VERIFY, YPQC_ALG_SM2), err, in, 160, got, out_len);    /* P 不在曲线上 */
    /* r = 0 → RETRY：e = n − x₁；再把 dinv 改一位 → INPUT */
    random_scalar(d, n, bn);
    random_scalar(k, n, bn);
    BN_bin2bn(d, 32, bd);
    BN_copy(bt, bd);
    BN_add_word(bt, 1);
    if (BN_cmp(bt, n) != 0 && BN_mod_inverse(bdinv, bt, n, bn) != NULL && tongsuo_mul(group, bn, k, NULL, want) == 0) {
        BN_bin2bn(want, 32, bx);
        BN_mod_sub(be, n, bx, n, bn);
        memcpy(in, d, 32);
        bn_to32(in + 32, bdinv);
        bn_to32(in + 64, be);
        memcpy(in + 96, k, 32);
        err = simulate(YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_SM2), in, 128, got, sizeof(got), &out_len);
        if (err != YPQC_ERR_RETRY)
            fail("SM2 sign r = 0 -> RETRY", 0);
        vector_write(vf, YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_SM2), err, in, 128, got, out_len);
        in[63] ^= 1;
        err = simulate(YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_SM2), in, 128, got, sizeof(got), &out_len);
        if (err != YPQC_ERR_INPUT)
            fail("SM2 sign wrong dinv -> INPUT", 0);
        vector_write(vf, YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_SM2), err, in, 128, got, out_len);
    }

    BN_free(bd);
    BN_free(bk);
    BN_free(be);
    BN_free(bx);
    BN_free(br);
    BN_free(bs);
    BN_free(bt);
    BN_clear_free(bdinv);
    BN_CTX_free(bn);
    EC_GROUP_free(group);
    EC_GROUP_free(p256);
}

/* ---------------------------------------------------------------- ML-DSA */

/* 默认 provider（铜锁）的 ML-DSA 运算。它只注册了 sign_message 和 digest_sign 两条路，
 * 没有 SIGN_INIT / VERIFY_INIT，所以一律走 EVP_DigestSign / EVP_DigestVerify（md = NULL）。
 * 全部用内部接口：μ 直通（mu = 1）+ test-entropy，和解给引擎的请求一一对应。 */

static EVP_PKEY *tongsuo_dsa_keygen(const char *name, const uint8_t seed[32], uint8_t *pk, size_t pk_len,
                                    uint8_t *sk, size_t sk_len)
{
    EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new_from_name(NULL, name, "provider=default");
    EVP_PKEY *key = NULL;
    size_t got;
    int ok;

    ok = ctx != NULL && EVP_PKEY_keygen_init(ctx) > 0
         && EVP_PKEY_CTX_set_params(ctx, (OSSL_PARAM[]){
                OSSL_PARAM_construct_octet_string(OSSL_PKEY_PARAM_ML_DSA_SEED, (void *)seed, 32),
                OSSL_PARAM_construct_end() }) > 0
         && EVP_PKEY_generate(ctx, &key) > 0
         && EVP_PKEY_get_octet_string_param(key, OSSL_PKEY_PARAM_PUB_KEY, pk, pk_len, &got) && got == pk_len
         && EVP_PKEY_get_octet_string_param(key, OSSL_PKEY_PARAM_PRIV_KEY, sk, sk_len, &got) && got == sk_len;
    EVP_PKEY_CTX_free(ctx);
    if (!ok) {
        EVP_PKEY_free(key);
        return NULL;
    }
    return key;
}

static int tongsuo_dsa_sign(EVP_PKEY *key, const uint8_t mu[64], const uint8_t rnd[32], uint8_t *sig,
                            size_t sig_len)
{
    EVP_MD_CTX *mctx = EVP_MD_CTX_new();
    EVP_PKEY_CTX *pctx = NULL;
    int mu_flag = 1;
    size_t len = sig_len;
    int ok;

    ok = mctx != NULL
         && EVP_DigestSignInit_ex(mctx, &pctx, NULL, NULL, "provider=default", key,
                                  (OSSL_PARAM[]){
                                      OSSL_PARAM_construct_int(OSSL_SIGNATURE_PARAM_MU, &mu_flag),
                                      OSSL_PARAM_construct_octet_string(OSSL_SIGNATURE_PARAM_TEST_ENTROPY,
                                                                        (void *)rnd, 32),
                                      OSSL_PARAM_construct_end() }) > 0
         && EVP_DigestSign(mctx, sig, &len, mu, 64) > 0 && len == sig_len;
    EVP_MD_CTX_free(mctx);
    return ok;
}

static int tongsuo_dsa_verify(EVP_PKEY *key, const uint8_t mu[64], const uint8_t *sig, size_t sig_len)
{
    EVP_MD_CTX *mctx = EVP_MD_CTX_new();
    EVP_PKEY_CTX *pctx = NULL;
    int mu_flag = 1, ok;

    ok = mctx != NULL
         && EVP_DigestVerifyInit_ex(mctx, &pctx, NULL, NULL, "provider=default", key,
                                    (OSSL_PARAM[]){ OSSL_PARAM_construct_int(OSSL_SIGNATURE_PARAM_MU,
                                                                              &mu_flag),
                                                    OSSL_PARAM_construct_end() }) > 0
         && EVP_DigestVerify(mctx, sig, sig_len, mu, 64) > 0;
    EVP_MD_CTX_free(mctx);
    ERR_clear_error();                          /* 预期不通过的用例会留下错误 */
    return ok;
}

static void mldsa_cross(long count, struct vector_file *vf)
{
    static const struct {
        unsigned int alg;
        const char *name;
        size_t pk, sk, sig;
    } sets[] = {
        { YPQC_ALG_ML_DSA_44, "ML-DSA-44", YPQC_ML_DSA_44_PUB_BYTES, YPQC_ML_DSA_44_PRIV_BYTES,
          YPQC_ML_DSA_44_SIG_BYTES },
        { YPQC_ALG_ML_DSA_65, "ML-DSA-65", YPQC_ML_DSA_65_PUB_BYTES, YPQC_ML_DSA_65_PRIV_BYTES,
          YPQC_ML_DSA_65_SIG_BYTES },
        { YPQC_ALG_ML_DSA_87, "ML-DSA-87", YPQC_ML_DSA_87_PUB_BYTES, YPQC_ML_DSA_87_PRIV_BYTES,
          YPQC_ML_DSA_87_SIG_BYTES },
    };
    static uint8_t in[YPQC_BUFFER_MAX], out[YPQC_BUFFER_MAX], pk[YPQC_ML_DSA_MAX_PUB_BYTES],
        sk[YPQC_ML_DSA_MAX_PRIV_BYTES], sig[YPQC_ML_DSA_MAX_SIG_BYTES], tsig[YPQC_ML_DSA_MAX_SIG_BYTES];
    uint8_t seed[32], mu[64], rnd[32];
    size_t out_len, m;
    long i;
    int keygen_ok[3] = { 0, 0, 0 }, sign_ok[3] = { 0, 0, 0 }, verify_ok[3] = { 0, 0, 0 }, tamper_ok[3] = { 0, 0, 0 };

    /* 每条用例都做一次完整 keygen + sign + verify 太慢，条数按参数集平分 */
    for (m = 0; m < sizeof(sets) / sizeof(sets[0]); m++) {
        const char *name = sets[m].name;
        uint32_t op_keygen = YPQC_OPCODE(YPQC_OP_KEYGEN, sets[m].alg);
        uint32_t op_sign = YPQC_OPCODE(YPQC_OP_SIGN, sets[m].alg);
        uint32_t op_verify = YPQC_OPCODE(YPQC_OP_VERIFY, sets[m].alg);

        for (i = 0; i < count; i++) {
            EVP_PKEY *key;
            uint32_t err;

            rng_bytes(seed, 32);
            rng_bytes(mu, 64);
            rng_bytes(rnd, 32);
            if (i % 4 == 0)
                memset(rnd, 0, 32);                  /* 1/4 是确定性签名（rnd = 0³²） */

            /* keygen：模拟器 pk‖sk 必须和铜锁逐位一致 */
            key = tongsuo_dsa_keygen(name, seed, pk, sets[m].pk, sk, sets[m].sk);
            err = simulate(op_keygen, seed, 32, out, sizeof(out), &out_len);
            if (key == NULL || err != YPQC_ERR_NONE || out_len != sets[m].pk + sets[m].sk
                || memcmp(out, pk, sets[m].pk) != 0 || memcmp(out + sets[m].pk, sk, sets[m].sk) != 0) {
                fail("ML-DSA keygen", m * count + i);
                EVP_PKEY_free(key);
                continue;
            }
            keygen_ok[m]++;
            vector_write(vf, op_keygen, 0, seed, 32, out, out_len);

            /* sign：sk‖μ‖rnd → σ，和铜锁的确定性签名逐位一致 */
            memcpy(in, sk, sets[m].sk);
            memcpy(in + sets[m].sk, mu, 64);
            memcpy(in + sets[m].sk + 64, rnd, 32);
            err = simulate(op_sign, in, sets[m].sk + 96, out, sizeof(out), &out_len);
            if (err != YPQC_ERR_NONE || out_len != sets[m].sig
                || !tongsuo_dsa_sign(key, mu, rnd, tsig, sets[m].sig) || memcmp(out, tsig, sets[m].sig) != 0) {
                fail("ML-DSA sign", m * count + i);
                EVP_PKEY_free(key);
                continue;
            }
            sign_ok[m]++;
            memcpy(sig, out, out_len);
            vector_write(vf, op_sign, 0, in, sets[m].sk + 96, sig, sets[m].sig);

            /* verify：pk‖μ‖σ → 1；铜锁也认为通过 */
            memcpy(in, pk, sets[m].pk);
            memcpy(in + sets[m].pk, mu, 64);
            memcpy(in + sets[m].pk + 64, sig, sets[m].sig);
            err = simulate(op_verify, in, sets[m].pk + 64 + sets[m].sig, out, sizeof(out), &out_len);
            if (err != YPQC_ERR_NONE || out_len != 1 || out[0] != 1 || !tongsuo_dsa_verify(key, mu, sig, sets[m].sig)) {
                fail("ML-DSA verify", m * count + i);
                EVP_PKEY_free(key);
                continue;
            }
            verify_ok[m]++;
            vector_write(vf, op_verify, 0, in, sets[m].pk + 64 + sets[m].sig, out, 1);

            /* 篡改：σ 中间改一位，模拟器必须判不通过，铜锁也必须拒绝 */
            in[sets[m].pk + 64 + sets[m].sig / 2] ^= (uint8_t)(1u << rng_below(8));
            err = simulate(op_verify, in, sets[m].pk + 64 + sets[m].sig, out, sizeof(out), &out_len);
            if (err != YPQC_ERR_NONE || out_len != 1 || out[0] != 0) {
                fail("ML-DSA verify tampered", m * count + i);
            } else {
                tamper_ok[m]++;
                vector_write(vf, op_verify, 0, in, sets[m].pk + 64 + sets[m].sig, out, 1);
            }
            if (tongsuo_dsa_verify(key, mu, in + sets[m].pk + 64, sets[m].sig))
                fail("ML-DSA tampered -> Tongsuo also rejects", m * count + i);

            /* 长度不对：统一返回 LENGTH，输出为空 */
            err = simulate(op_sign, in, sets[m].sk, out, sizeof(out), &out_len);
            if (err != YPQC_ERR_LENGTH)
                fail("ML-DSA sign short input -> LENGTH", m * count + i);
            else
                vector_write(vf, op_sign, err, in, sets[m].sk, out, out_len);

            EVP_PKEY_free(key);
        }
    }
    printf("ML-DSA   keygen %d/%d/%d  sign %d/%d/%d  verify %d/%d/%d  篡改拒绝 %d/%d/%d 条对比铜锁\n",
           keygen_ok[0], keygen_ok[1], keygen_ok[2], sign_ok[0], sign_ok[1], sign_ok[2],
           verify_ok[0], verify_ok[1], verify_ok[2], tamper_ok[0], tamper_ok[1], tamper_ok[2]);
}

int main(int argc, char **argv)
{
    struct vector_file v2, v3, v4, v5;
    const char *dir = NULL;
    long count = 10000;
    int opt;

    while ((opt = getopt(argc, argv, "n:s:o:v:")) != -1) {
        switch (opt) {
        case 'n':
            count = strtol(optarg, NULL, 0);
            break;
        case 's':
            rng_state = strtoull(optarg, NULL, 0);
            break;
        case 'o':
            dir = optarg;
            break;
        case 'v':
            vector_quota = strtol(optarg, NULL, 0);
            break;
        default:
            fprintf(stderr, "usage: %s [-n count] [-s seed] [-o vector_dir] [-v vectors_per_file]\n", argv[0]);
            return 2;
        }
    }
    vector_open(&v3, dir, "sm3_requests.txt", "SM3 摘要（算法 0x41）");
    vector_open(&v4, dir, "sm4_requests.txt", "SM4 ECB / CBC / CTR / GCM（算法 0x31–0x34）");
    vector_open(&v2, dir, "sm2_requests.txt", "SM2 keygen / scalar_mul / sign / verify（算法 0x21）");
    vector_open(&v5, dir, "mldsa_requests.txt", "ML-DSA-44/65/87 keygen / sign / verify（算法 0x11–0x13）");
    sm3_cross(count, &v3);
    sm4_cross(count, &v4);
    sm2_cross(count, &v2);
    mldsa_cross(count / 10 + 1, &v5);
    vector_close(&v2);
    vector_close(&v5);
    vector_close(&v3);
    vector_close(&v4);
    printf("%s\n", failures == 0 ? "PASS" : "FAIL");
    return failures == 0 ? 0 : 1;
}
