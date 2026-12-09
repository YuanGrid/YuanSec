/*
 * 软件设备模拟器的正确性检查：FIPS 202 已知答案 + NIST ACVP ML-KEM 测试向量
 *
 * 用法：vector_check <ml_kem_vectors.txt>（由 vector_convert.py 从 ACVP JSON 生成）
 * 经 device_simulate() 按硬件的请求格式执行 keygen / encaps / decaps，比较输出；
 * ek / dk 检查向量用主机侧的 kem_check_encaps_key / kem_check_decaps_key。
 * 全部通过返回 0。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "device_request.h"
#include "device_simulator.h"
#include "lattice_encapsulation.h"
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
    uint8_t want[128];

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
        { "unknown algorithm", YPQC_OPCODE(YPQC_OP_KEYGEN, 0x7f), 64, 8192, YPQC_ERR_ALGORITHM },
        { "ML-DSA not yet", YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_ML_DSA_65), 64, 8192, YPQC_ERR_ALGORITHM },
        { "unknown operation", YPQC_OPCODE(0x09, YPQC_ALG_ML_KEM_768), 64, 8192, YPQC_ERR_OPCODE },
        { "sign on ML-KEM", YPQC_OPCODE(YPQC_OP_SIGN, YPQC_ALG_ML_KEM_768), 64, 8192, YPQC_ERR_OPCODE },
        { "keygen seed 63 bytes", YPQC_OPCODE(YPQC_OP_KEYGEN, YPQC_ALG_ML_KEM_768), 63, 8192, YPQC_ERR_LENGTH },
        { "keygen output too small", YPQC_OPCODE(YPQC_OP_KEYGEN, YPQC_ALG_ML_KEM_768), 64, 3583, YPQC_ERR_LENGTH },
        { "encaps wrong input", YPQC_OPCODE(YPQC_OP_ENCAPS, YPQC_ALG_ML_KEM_768), 1184, 8192, YPQC_ERR_LENGTH },
        { "decaps wrong input", YPQC_OPCODE(YPQC_OP_DECAPS, YPQC_ALG_ML_KEM_768), 2400 + 1087, 8192, YPQC_ERR_LENGTH },
        { "input over 64KB", YPQC_OPCODE(YPQC_OP_KEYGEN, YPQC_ALG_ML_KEM_768), YPQC_BUFFER_MAX + 1, 8192, YPQC_ERR_LENGTH },
    };
    size_t i, j, out_len;
    uint32_t err;
    int dirty;

    for (i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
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

struct tally {
    const char *kind;
    int pass, fail;
};

static struct tally tallies[] = {
    { "keygen", 0, 0 }, { "encaps", 0, 0 }, { "decaps", 0, 0 }, { "ekcheck", 0, 0 }, { "dkcheck", 0, 0 },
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
    return 0;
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

static void run_line(char *line)
{
    static uint8_t a[8192], b[8192], c[8192], d[8192], in[16384], want[16384];
    char *f[8];
    int n = 0;
    size_t la, lb, lc, ld;
    unsigned int alg;
    const struct kem_params *p;

    for (char *tok = strtok(line, " \n"); tok != NULL && n < 8; tok = strtok(NULL, " \n"))
        f[n++] = tok;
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
        fprintf(stderr, "usage: %s ml_kem_vectors.txt\n", argv[0]);
        return 2;
    }
    sponge_self_test();
    error_path_check();
    if ((fp = fopen(argv[1], "r")) == NULL) {
        perror(argv[1]);
        return 2;
    }
    while (getline(&line, &cap, fp) > 0)
        run_line(line);
    fclose(fp);
    free(line);

    printf("simulator ACVP ML-KEM（512/768/1024）：");
    for (i = 0; i < sizeof(tallies) / sizeof(tallies[0]); i++)
        printf("%s %d/%d  ", tallies[i].kind, tallies[i].pass, tallies[i].pass + tallies[i].fail);
    printf("\n%s\n", failures == 0 ? "PASS" : "FAIL");
    return failures == 0 ? 0 : 1;
}
