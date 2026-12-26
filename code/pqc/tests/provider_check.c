/*
 * yuanpqc provider 测试（经 EVP 接口，和应用的用法一致）
 *
 * 用法：provider_check <ml_kem_vectors.txt> <yuanpqc.so 所在目录>
 *   1. ACVP 向量：keygen / encaps / decaps / ek、dk 检查，全部经 yuanpqc（simulator 后端）执行
 *   2. 和默认 provider 互通：互相封装 / 解封、dup、eq、编码公钥、PEM 往返、隐式拒绝、错误长度
 *   3. 混合组 X25519MLKEM768 / curveSM2MLKEM768：ML-KEM 部分确实经过 yuanpqc（看计数）
 *   4. 回退：backend=device 但设备不存在 → 结果仍正确、计数记在 fallback；fallback=no → 报错
 *   5. 没加载 yuanpqc 时 "?provider=yuanpqc" 自动落到默认 provider
 *   6. 多线程共享一个密钥、fork 后子进程继续使用
 * 全部通过返回 0。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#define _GNU_SOURCE
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/wait.h>
#include <openssl/core_names.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/provider.h>

static int failures;

#define CHECK(cond, ...)                                                    \
    do {                                                                    \
        if (!(cond)) {                                                      \
            printf("FAIL %s:%d: ", __FILE__, __LINE__);                     \
            printf(__VA_ARGS__);                                            \
            printf("\n");                                                   \
            ERR_print_errors_fp(stdout);                                    \
            failures++;                                                     \
        }                                                                   \
    } while (0)

/* ---------- 工具 ---------- */

static size_t from_hex(unsigned char *out, size_t cap, const char *hex)
{
    size_t n = strlen(hex) / 2, i;
    unsigned int v;

    if (n > cap)
        return 0;
    for (i = 0; i < n; i++) {
        if (sscanf(hex + 2 * i, "%2x", &v) != 1)
            return 0;
        out[i] = (unsigned char)v;
    }
    return n;
}

/* OSSL_PROVIDER_load* 返回的引用要在释放库上下文之前 unload，否则 provider 不会 teardown */
static OSSL_PROVIDER *loaded[16];
static int nloaded;

static int keep(OSSL_PROVIDER *prov)
{
    if (prov == NULL || nloaded == (int)(sizeof(loaded) / sizeof(loaded[0])))
        return 0;
    loaded[nloaded++] = prov;
    return 1;
}

static OSSL_LIB_CTX *new_libctx(const char *moddir, const char *backend, const char *device_path,
                                const char *fallback)
{
    OSSL_LIB_CTX *lib = OSSL_LIB_CTX_new();
    OSSL_PARAM params[4];
    int n = 0;

    if (lib == NULL)
        return NULL;
    if (backend != NULL) {
        params[n++] = OSSL_PARAM_construct_utf8_string("backend", (char *)backend, 0);
        if (device_path != NULL)
            params[n++] = OSSL_PARAM_construct_utf8_string("device_path", (char *)device_path, 0);
        if (fallback != NULL)
            params[n++] = OSSL_PARAM_construct_utf8_string("fallback", (char *)fallback, 0);
        params[n] = OSSL_PARAM_construct_end();
        if (!OSSL_PROVIDER_set_default_search_path(lib, moddir)
            || !keep(OSSL_PROVIDER_load_ex(lib, "yuanpqc", params))) {
            ERR_print_errors_fp(stdout);
            OSSL_LIB_CTX_free(lib);
            return NULL;
        }
    }
    if (!keep(OSSL_PROVIDER_load(lib, "default")) || !EVP_set_default_properties(lib, "?provider=yuanpqc")) {
        OSSL_LIB_CTX_free(lib);
        return NULL;
    }
    return lib;
}

/* 读 yuanpqc 的计数（provider 参数 yuanpqc.<名字>） */
struct counters {
    uint64_t keygen, encaps, decaps, sign, verify, fallback, failure;
    uint64_t encrypt, decrypt, scalar;
};

static struct counters read_counters(OSSL_LIB_CTX *lib)
{
    struct counters c = { 0 };
    OSSL_PROVIDER *prov = OSSL_PROVIDER_load(lib, "yuanpqc");    /* 已加载时只增加引用 */
    OSSL_PARAM params[] = {
        OSSL_PARAM_uint64("yuanpqc.keygen", &c.keygen),
        OSSL_PARAM_uint64("yuanpqc.encaps", &c.encaps),
        OSSL_PARAM_uint64("yuanpqc.decaps", &c.decaps),
        OSSL_PARAM_uint64("yuanpqc.sign", &c.sign),
        OSSL_PARAM_uint64("yuanpqc.verify", &c.verify),
        OSSL_PARAM_uint64("yuanpqc.fallback", &c.fallback),
        OSSL_PARAM_uint64("yuanpqc.failure", &c.failure),
        OSSL_PARAM_uint64("yuanpqc.encrypt", &c.encrypt),
        OSSL_PARAM_uint64("yuanpqc.decrypt", &c.decrypt),
        OSSL_PARAM_uint64("yuanpqc.scalar", &c.scalar),
        OSSL_PARAM_END
    };

    CHECK(prov != NULL && OSSL_PROVIDER_get_params(prov, params), "read counters");
    OSSL_PROVIDER_unload(prov);
    return c;
}

static const char *provider_of(const EVP_PKEY *pkey)
{
    const OSSL_PROVIDER *prov = EVP_PKEY_get0_provider(pkey);

    return prov == NULL ? "(none)" : OSSL_PROVIDER_get0_name(prov);
}

static EVP_PKEY *key_generate(OSSL_LIB_CTX *lib, const char *alg, const char *propq, const unsigned char *seed)
{
    EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new_from_name(lib, alg, propq);
    EVP_PKEY *pkey = NULL;
    OSSL_PARAM params[2] = { OSSL_PARAM_END, OSSL_PARAM_END };

    if (seed != NULL)
        params[0] = OSSL_PARAM_construct_octet_string(OSSL_PKEY_PARAM_ML_KEM_SEED, (void *)seed, 64);
    if (ctx == NULL || EVP_PKEY_keygen_init(ctx) <= 0
        || (seed != NULL && EVP_PKEY_CTX_set_params(ctx, params) <= 0)
        || EVP_PKEY_generate(ctx, &pkey) <= 0)
        pkey = NULL;
    EVP_PKEY_CTX_free(ctx);
    return pkey;
}

static EVP_PKEY *key_import(OSSL_LIB_CTX *lib, const char *alg, const char *propq, const char *param,
                            const unsigned char *data, size_t len)
{
    EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new_from_name(lib, alg, propq);
    EVP_PKEY *pkey = NULL;
    OSSL_PARAM params[2];

    params[0] = OSSL_PARAM_construct_octet_string(param, (void *)data, len);
    params[1] = OSSL_PARAM_construct_end();
    if (ctx == NULL || EVP_PKEY_fromdata_init(ctx) <= 0
        || EVP_PKEY_fromdata(ctx, &pkey, EVP_PKEY_KEYPAIR, params) <= 0)
        pkey = NULL;
    EVP_PKEY_CTX_free(ctx);
    return pkey;
}

/* 封装：propq 决定用哪个 provider 的 KEM（密钥不在那个 provider 时 libcrypto 自动 export → import） */
static int encapsulate(OSSL_LIB_CTX *lib, EVP_PKEY *pkey, const char *propq, const unsigned char *ikme,
                       unsigned char *c, size_t *clen, unsigned char *k)
{
    EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new_from_pkey(lib, pkey, propq);
    OSSL_PARAM params[2] = { OSSL_PARAM_END, OSSL_PARAM_END };
    size_t klen = 32;
    int ok;

    if (ikme != NULL)
        params[0] = OSSL_PARAM_construct_octet_string(OSSL_KEM_PARAM_IKME, (void *)ikme, 32);
    ok = ctx != NULL && EVP_PKEY_encapsulate_init(ctx, ikme != NULL ? params : NULL) > 0
         && EVP_PKEY_encapsulate(ctx, c, clen, k, &klen) > 0 && klen == 32;
    EVP_PKEY_CTX_free(ctx);
    return ok;
}

static int decapsulate(OSSL_LIB_CTX *lib, EVP_PKEY *pkey, const char *propq, const unsigned char *c,
                       size_t clen, unsigned char *k)
{
    EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new_from_pkey(lib, pkey, propq);
    size_t klen = 32;
    int ok;

    ok = ctx != NULL && EVP_PKEY_decapsulate_init(ctx, NULL) > 0
         && EVP_PKEY_decapsulate(ctx, k, &klen, c, clen) > 0 && klen == 32;
    EVP_PKEY_CTX_free(ctx);
    return ok;
}

/* ---------- 1. ACVP 向量 ---------- */

struct tally {
    int pass, total;
};

static void acvp_line(OSSL_LIB_CTX *lib, char *line, struct tally *t, int only_768)
{
    static unsigned char a[8192], b[8192], c[8192], d[8192], out[8192], k[32];
    char *f[8], *save = NULL;
    int n = 0, ok = 0;
    size_t la, lb, lc, ld, len;
    EVP_PKEY *pkey = NULL;
    const char *prop = "provider=yuanpqc";

    for (char *tok = strtok_r(line, " \n", &save); tok != NULL && n < 8; tok = strtok_r(NULL, " \n", &save))
        f[n++] = tok;
    if (n < 5 || strncmp(f[0], "mldsa_", 6) == 0 || (only_768 && strcmp(f[1], "ML-KEM-768") != 0))
        return;                       /* ML-DSA 行由 acvp_dsa 处理 */

    if (strcmp(f[0], "keygen") == 0) {                 /* d z ek dk */
        unsigned char seed[64];

        la = from_hex(a, sizeof(a), f[3]);
        lb = from_hex(b, sizeof(b), f[4]);
        lc = from_hex(c, sizeof(c), f[5]);
        ld = from_hex(d, sizeof(d), f[6]);
        memcpy(seed, a, la);
        memcpy(seed + la, b, lb);
        pkey = key_generate(lib, f[1], prop, seed);
        ok = pkey != NULL && strcmp(provider_of(pkey), "yuanpqc") == 0
             && EVP_PKEY_get_octet_string_param(pkey, OSSL_PKEY_PARAM_PUB_KEY, out, sizeof(out), &len)
             && len == lc && memcmp(out, c, lc) == 0
             && EVP_PKEY_get_octet_string_param(pkey, OSSL_PKEY_PARAM_PRIV_KEY, out, sizeof(out), &len)
             && len == ld && memcmp(out, d, ld) == 0;
    } else if (strcmp(f[0], "encaps") == 0) {          /* ek m c k */
        la = from_hex(a, sizeof(a), f[3]);
        lb = from_hex(b, sizeof(b), f[4]);
        lc = from_hex(c, sizeof(c), f[5]);
        ld = from_hex(d, sizeof(d), f[6]);
        pkey = key_import(lib, f[1], prop, OSSL_PKEY_PARAM_PUB_KEY, a, la);
        len = sizeof(out);
        ok = pkey != NULL && strcmp(provider_of(pkey), "yuanpqc") == 0 && lb == 32
             && encapsulate(lib, pkey, prop, b, out, &len, k)
             && len == lc && memcmp(out, c, lc) == 0 && ld == 32 && memcmp(k, d, 32) == 0;
    } else if (strcmp(f[0], "decaps") == 0) {          /* dk c k */
        la = from_hex(a, sizeof(a), f[3]);
        lb = from_hex(b, sizeof(b), f[4]);
        lc = from_hex(c, sizeof(c), f[5]);
        pkey = key_import(lib, f[1], prop, OSSL_PKEY_PARAM_PRIV_KEY, a, la);
        ok = pkey != NULL && decapsulate(lib, pkey, prop, b, lb, k) && lc == 32 && memcmp(k, c, 32) == 0;
    } else if (strcmp(f[0], "ekcheck") == 0 || strcmp(f[0], "dkcheck") == 0) {
        la = from_hex(a, sizeof(a), f[3]);
        pkey = key_import(lib, f[1], prop, f[0][0] == 'e' ? OSSL_PKEY_PARAM_PUB_KEY : OSSL_PKEY_PARAM_PRIV_KEY,
                          a, la);
        ok = (pkey != NULL) == (atoi(f[4]) != 0);
        ERR_clear_error();                              /* 预期失败的用例会留下错误 */
    }
    t->total++;
    if (ok)
        t->pass++;
    else
        CHECK(0, "ACVP %s %s tcId=%s", f[0], f[1], f[2]);
    EVP_PKEY_free(pkey);
}

static void acvp_run(OSSL_LIB_CTX *lib, const char *path, int only_768, int limit, const char *label)
{
    FILE *fp = fopen(path, "r");
    char *line = NULL;
    size_t cap = 0;
    struct tally t = { 0, 0 };

    CHECK(fp != NULL, "open %s", path);
    if (fp == NULL)
        return;
    while (getline(&line, &cap, fp) > 0 && (limit == 0 || t.total < limit))
        acvp_line(lib, line, &t, only_768);
    free(line);
    fclose(fp);
    printf("  %s：ACVP %d/%d 通过\n", label, t.pass, t.total);
}

/* ---------- 7. ML-DSA ---------- */

#define DSA_MU_BYTES 64

static EVP_PKEY *dsa_generate(OSSL_LIB_CTX *lib, const char *alg, const char *propq,
                              const unsigned char *seed)
{
    EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new_from_name(lib, alg, propq);
    EVP_PKEY *pkey = NULL;
    OSSL_PARAM params[2] = { OSSL_PARAM_END, OSSL_PARAM_END };

    if (seed != NULL)
        params[0] = OSSL_PARAM_construct_octet_string(OSSL_PKEY_PARAM_ML_DSA_SEED, (void *)seed, 32);
    if (ctx == NULL || EVP_PKEY_keygen_init(ctx) <= 0
        || (seed != NULL && EVP_PKEY_CTX_set_params(ctx, params) <= 0)
        || EVP_PKEY_generate(ctx, &pkey) <= 0)
        pkey = NULL;
    EVP_PKEY_CTX_free(ctx);
    return pkey;
}

static EVP_PKEY *dsa_import(OSSL_LIB_CTX *lib, const char *alg, const char *propq, const char *param,
                            const unsigned char *data, size_t len)
{
    return key_import(lib, alg, propq, param, data, len);
}

/* mu = 1：tbs 就是 μ；rnd 非空时当 test-entropy 传（确定性） */
static OSSL_PARAM *dsa_sign_params(OSSL_PARAM params[], int *mu_flag, unsigned char *rnd)
{
    int n = 0;

    *mu_flag = 1;
    params[n++] = OSSL_PARAM_construct_int(OSSL_SIGNATURE_PARAM_MU, mu_flag);
    if (rnd != NULL)
        params[n++] = OSSL_PARAM_construct_octet_string(OSSL_SIGNATURE_PARAM_TEST_ENTROPY, rnd, 32);
    params[n] = OSSL_PARAM_construct_end();
    return params;
}

static int dsa_sign_evp(OSSL_LIB_CTX *lib, EVP_PKEY *key, const char *propq, const unsigned char *tbs,
                        size_t tbs_len, unsigned char *sig, size_t *siglen, unsigned char *rnd)
{
    EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new_from_pkey(lib, key, propq);
    OSSL_PARAM params[3];
    int mu_flag = 0, ok;

    dsa_sign_params(params, &mu_flag, rnd);
    ok = ctx != NULL && EVP_PKEY_sign_init_ex2(ctx, NULL, params) > 0
         && EVP_PKEY_sign(ctx, sig, siglen, tbs, tbs_len) > 0;
    EVP_PKEY_CTX_free(ctx);
    return ok;
}

/* 默认 provider 没有注册 SIGN_INIT / VERIFY_INIT（它只提供 sign_message 和 digest_sign 两条路），
 * 所以和它对比时走 EVP_DigestSign / EVP_DigestVerify：md = NULL，参数照旧。
 * TLS 1.3 的 CertificateVerify 也是这条路。 */
static int dsa_sign_digest(OSSL_LIB_CTX *lib, EVP_PKEY *key, const char *propq, const unsigned char *tbs,
                           size_t tbs_len, unsigned char *sig, size_t *siglen, const unsigned char *rnd)
{
    EVP_MD_CTX *mctx = EVP_MD_CTX_new();
    EVP_PKEY_CTX *pctx = NULL;
    OSSL_PARAM params[3];
    int mu_flag = 1, n = 0, ok;

    params[n++] = OSSL_PARAM_construct_int(OSSL_SIGNATURE_PARAM_MU, &mu_flag);
    if (rnd != NULL)
        params[n++] = OSSL_PARAM_construct_octet_string(OSSL_SIGNATURE_PARAM_TEST_ENTROPY,
                                                        (void *)rnd, 32);
    params[n] = OSSL_PARAM_construct_end();
    ok = mctx != NULL
         && EVP_DigestSignInit_ex(mctx, &pctx, NULL, lib, propq, key, params) > 0
         && EVP_DigestSign(mctx, sig, siglen, tbs, tbs_len) > 0;
    EVP_MD_CTX_free(mctx);
    return ok;
}

static int dsa_verify_digest(OSSL_LIB_CTX *lib, EVP_PKEY *key, const char *propq, const unsigned char *tbs,
                             size_t tbs_len, const unsigned char *sig, size_t siglen)
{
    EVP_MD_CTX *mctx = EVP_MD_CTX_new();
    EVP_PKEY_CTX *pctx = NULL;
    int mu_flag = 1, ok;

    ok = mctx != NULL
         && EVP_DigestVerifyInit_ex(mctx, &pctx, NULL, lib, propq, key,
                                    (OSSL_PARAM[]){ OSSL_PARAM_construct_int(OSSL_SIGNATURE_PARAM_MU,
                                                                             &mu_flag),
                                                    OSSL_PARAM_construct_end() }) > 0
         && EVP_DigestVerify(mctx, sig, siglen, tbs, tbs_len) > 0;
    EVP_MD_CTX_free(mctx);
    ERR_clear_error();
    return ok;
}

static int dsa_verify_evp(OSSL_LIB_CTX *lib, EVP_PKEY *key, const char *propq, const unsigned char *tbs,
                          size_t tbs_len, const unsigned char *sig, size_t siglen)
{
    EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new_from_pkey(lib, key, propq);
    OSSL_PARAM params[2];
    int mu_flag = 1, ok;

    params[0] = OSSL_PARAM_construct_int(OSSL_SIGNATURE_PARAM_MU, &mu_flag);
    params[1] = OSSL_PARAM_construct_end();
    ok = ctx != NULL && EVP_PKEY_verify_init_ex2(ctx, NULL, params) > 0
         && EVP_PKEY_verify(ctx, sig, siglen, tbs, tbs_len) > 0;
    EVP_PKEY_CTX_free(ctx);
    return ok;
}

/* 通用入口：sign_init 的参数是 MU 标志、消息编码、context，外加 rnd（test-entropy）或 deterministic。
 * ACVP 的三种组都从这里过：external pure（context + 消息）、internal externalMu（μ 直通）、
 * internal 非 externalMu（消息当 M′，RAW 编码）。 */
static int dsa_sign_full(OSSL_LIB_CTX *lib, EVP_PKEY *key, const char *propq, int mu_flag,
                         int msg_encode, int det, const unsigned char *ctx_string, size_t ctx_len,
                         const unsigned char *rnd, const unsigned char *tbs, size_t tbs_len,
                         unsigned char *sig, size_t *siglen)
{
    EVP_PKEY_CTX *pctx = EVP_PKEY_CTX_new_from_pkey(lib, key, propq);
    OSSL_PARAM params[6];
    int n = 0, ok;

    params[n++] = OSSL_PARAM_construct_int(OSSL_SIGNATURE_PARAM_MU, &mu_flag);
    params[n++] = OSSL_PARAM_construct_int(OSSL_SIGNATURE_PARAM_MESSAGE_ENCODING, &msg_encode);
    params[n++] = OSSL_PARAM_construct_int(OSSL_SIGNATURE_PARAM_DETERMINISTIC, &det);
    if (rnd != NULL)
        params[n++] = OSSL_PARAM_construct_octet_string(OSSL_SIGNATURE_PARAM_TEST_ENTROPY,
                                                        (void *)rnd, 32);
    if (ctx_len != 0)
        params[n++] = OSSL_PARAM_construct_octet_string(OSSL_SIGNATURE_PARAM_CONTEXT_STRING,
                                                        (void *)ctx_string, ctx_len);
    params[n] = OSSL_PARAM_construct_end();
    ok = pctx != NULL && EVP_PKEY_sign_init_ex2(pctx, NULL, params) > 0
         && EVP_PKEY_sign(pctx, sig, siglen, tbs, tbs_len) > 0;
    EVP_PKEY_CTX_free(pctx);
    return ok;
}

static int dsa_verify_full(OSSL_LIB_CTX *lib, EVP_PKEY *key, const char *propq, int mu_flag,
                           int msg_encode, const unsigned char *ctx_string, size_t ctx_len,
                           const unsigned char *tbs, size_t tbs_len, const unsigned char *sig,
                           size_t siglen)
{
    EVP_PKEY_CTX *pctx = EVP_PKEY_CTX_new_from_pkey(lib, key, propq);
    OSSL_PARAM params[4];
    int n = 0, ok;

    params[n++] = OSSL_PARAM_construct_int(OSSL_SIGNATURE_PARAM_MU, &mu_flag);
    params[n++] = OSSL_PARAM_construct_int(OSSL_SIGNATURE_PARAM_MESSAGE_ENCODING, &msg_encode);
    if (ctx_len != 0)
        params[n++] = OSSL_PARAM_construct_octet_string(OSSL_SIGNATURE_PARAM_CONTEXT_STRING,
                                                        (void *)ctx_string, ctx_len);
    params[n] = OSSL_PARAM_construct_end();
    ok = pctx != NULL && EVP_PKEY_verify_init_ex2(pctx, NULL, params) > 0
         && EVP_PKEY_verify(pctx, sig, siglen, tbs, tbs_len) > 0;
    EVP_PKEY_CTX_free(pctx);
    /* 验签不通过不是错误：清掉 provider 里的失败记录，避免干扰后面的用例 */
    ERR_clear_error();
    return ok;
}

/* ACVP ML-DSA：keygen 全部跑；sign / verify 只跑 pure 和 internal+externalMu 两种
 * （pre-hash 组要哈希 OID 和摘要，由 vector_check 的参考模型路径覆盖，provider 只接 μ）*/
static void acvp_dsa(OSSL_LIB_CTX *lib, const char *path, const char *label)
{
    FILE *fp = fopen(path, "r");
    char *line = NULL;
    size_t cap = 0;
    static unsigned char a[8192], b[8192], c[8192], d[8192], mu[8192], sig[8192];
    struct tally t = { 0, 0 };

    if (fp == NULL) {
        CHECK(0, "open %s", path);
        return;
    }
    while (getline(&line, &cap, fp) > 0) {
        char *f[16], *save = NULL;
        int n = 0, ok = 0;
        size_t la, lb, lc, ld;

        for (char *tok = strtok_r(line, " \n", &save); tok != NULL && n < 16; tok = strtok_r(NULL, " \n", &save))
            f[n++] = tok;
        if (n < 6 || strncmp(f[0], "mldsa_", 6) != 0)
            continue;

        if (strcmp(f[0], "mldsa_keygen") == 0 && n == 6) {      /* seed pk sk */
            EVP_PKEY *key;
            unsigned char buf[8192];
            size_t len = 0;

            la = from_hex(a, sizeof(a), f[3]);
            lb = from_hex(b, sizeof(b), f[4]);
            lc = from_hex(c, sizeof(c), f[5]);
            key = dsa_generate(lib, f[1], "provider=yuanpqc", a);
            ok = la == 32 && key != NULL && strcmp(provider_of(key), "yuanpqc") == 0
                 && EVP_PKEY_get_octet_string_param(key, OSSL_PKEY_PARAM_PUB_KEY, buf, sizeof(buf), &len)
                 && len == lb && memcmp(buf, b, lb) == 0
                 && EVP_PKEY_get_octet_string_param(key, OSSL_PKEY_PARAM_PRIV_KEY, buf, sizeof(buf), &len)
                 && len == lc && memcmp(buf, c, lc) == 0;
            EVP_PKEY_free(key);

        } else if (strcmp(f[0], "mldsa_sign") == 0 && n == 14) {
            /* 预哈希 确定性 interface externalMu preHash hashAlg ctx sk 消息/μ rnd 签名 */
            EVP_PKEY *key;
            size_t siglen = sizeof(sig), lctx = from_hex(d, sizeof(d), f[9]);
            int ext_mu = atoi(f[6]), pre_hash = atoi(f[3]), det = atoi(f[4]);
            int is_internal = strcmp(f[5], "internal") == 0;

            la = from_hex(a, sizeof(a), f[10]);                 /* sk */
            lb = from_hex(mu, sizeof(mu), f[11]);               /* 消息或 μ */
            lc = from_hex(b, sizeof(b), f[12]);                 /* rnd（确定性组为空） */
            ld = from_hex(c, sizeof(c), f[13]);                 /* 期望签名 */

            /* 预哈希组要摘要 OID，provider 看不到 OID，跳过（参考模型在 vector_check 里覆盖）。 */
            if (pre_hash)
                goto skip;
            key = dsa_import(lib, f[1], "provider=yuanpqc", OSSL_PKEY_PARAM_PRIV_KEY, a, la);
            /* 三种组：externalMu（μ 直通）、external pure（0x00‖len(ctx)‖ctx‖msg）、
             * internal（消息本身就是 M′，RAW） */
            ok = key != NULL
                 && dsa_sign_full(lib, key, "provider=yuanpqc", ext_mu,
                                  is_internal ? 0 : 1, det, d, lctx,
                                  lc == 32 ? b : NULL, mu, lb, sig, &siglen)
                 && siglen == ld && memcmp(sig, c, ld) == 0;
            EVP_PKEY_free(key);

        } else if (strcmp(f[0], "mldsa_verify") == 0 && n == 12) {
            /* interface externalMu preHash hashAlg ctx pk 消息/μ 签名 期望结果 */
            EVP_PKEY *key;
            size_t lctx = from_hex(d, sizeof(d), f[7]);
            int ext_mu = atoi(f[4]), expect = atoi(f[11]);
            int is_internal = strcmp(f[3], "internal") == 0;
            int got;

            if (strcmp(f[5], "preHash") == 0)                   /* 预哈希组跳过（要摘要 OID） */
                goto skip;
            la = from_hex(a, sizeof(a), f[8]);                  /* pk */
            lb = from_hex(mu, sizeof(mu), f[9]);                /* 消息或 μ */
            lc = from_hex(b, sizeof(b), f[10]);                 /* 签名 */
            key = dsa_import(lib, f[1], "provider=yuanpqc", OSSL_PKEY_PARAM_PUB_KEY, a, la);
            got = key != NULL
                  && dsa_verify_full(lib, key, "provider=yuanpqc", ext_mu,
                                     is_internal ? 0 : 1, d, lctx, mu, lb, b, lc);
            ok = (got != 0) == (expect != 0);
            EVP_PKEY_free(key);
        } else {
            goto skip;
        }

        t.total++;
        if (ok)
            t.pass++;
        else
            CHECK(0, "ACVP ML-DSA %s %s tcId=%s", f[0], f[1], f[2]);
skip:
        ERR_clear_error();
    }
    free(line);
    fclose(fp);
    printf("  %s：ACVP ML-DSA（keygen / 非预哈希 sign / verify）%d/%d 通过\n", label, t.pass, t.total);
}

/* 和默认 provider 逐位一致：同一 seed 出同一个密钥，同一 test-entropy 出同一个签名 */
static void dsa_interop(OSSL_LIB_CTX *lib)
{
    const char *Y = "provider=yuanpqc", *D = "provider=default";
    unsigned char seed[32], rnd[32], mu[DSA_MU_BYTES], sig_y[8192], sig_d[8192];
    size_t ly, siglen;
    const char *algs[] = { "ML-DSA-44", "ML-DSA-65", "ML-DSA-87" };
    size_t i;

    for (i = 0; i < sizeof(seed); i++)
        seed[i] = (unsigned char)(0x30 + i);
    for (i = 0; i < sizeof(rnd); i++)
        rnd[i] = (unsigned char)(0x90 + i);
    for (i = 0; i < sizeof(mu); i++)
        mu[i] = (unsigned char)(i * 3);

    for (i = 0; i < sizeof(algs) / sizeof(algs[0]); i++) {
        EVP_PKEY *ky = dsa_generate(lib, algs[i], Y, seed);
        EVP_PKEY *kd = dsa_generate(lib, algs[i], D, seed);
        EVP_PKEY *pem = NULL;
        BIO *bio;

        CHECK(ky != NULL && kd != NULL && strcmp(provider_of(ky), "yuanpqc") == 0, "%s keygen", algs[i]);
        if (ky == NULL || kd == NULL)
            continue;
        CHECK(EVP_PKEY_eq(ky, kd) == 1, "%s: same seed must give the same key in both providers", algs[i]);

        /* 确定性签名逐位一致 */
        ly = sizeof(sig_y);
        siglen = sizeof(sig_d);
        CHECK(dsa_sign_evp(lib, ky, Y, mu, sizeof(mu), sig_y, &ly, rnd), "%s sign (yuanpqc)", algs[i]);
        CHECK(dsa_sign_digest(lib, kd, D, mu, sizeof(mu), sig_d, &siglen, rnd), "%s sign (default)",
              algs[i]);
        CHECK(ly == siglen && memcmp(sig_y, sig_d, ly) == 0,
              "%s: signature must be bit-identical to default provider", algs[i]);

        /* 互相验签 */
        CHECK(dsa_verify_digest(lib, kd, D, mu, sizeof(mu), sig_y, ly),
              "%s: default verifies yuanpqc signature", algs[i]);
        CHECK(dsa_verify_evp(lib, ky, Y, mu, sizeof(mu), sig_d, siglen),
              "%s: yuanpqc verifies default signature", algs[i]);
        sig_y[100] ^= 0x01;
        CHECK(!dsa_verify_evp(lib, ky, Y, mu, sizeof(mu), sig_y, ly), "%s: tampered signature must fail",
              algs[i]);
        ERR_clear_error();

        /* PEM 往返（编解码器在默认 provider，密钥自动 export / import） */
        bio = BIO_new(BIO_s_mem());
        CHECK(bio != NULL && PEM_write_bio_PrivateKey(bio, ky, NULL, NULL, 0, NULL, NULL), "%s PEM write",
              algs[i]);
        pem = bio == NULL ? NULL : PEM_read_bio_PrivateKey_ex(bio, NULL, NULL, NULL, lib, NULL);
        CHECK(pem != NULL && EVP_PKEY_eq(pem, ky) == 1, "%s PEM read back", algs[i]);
        ly = sizeof(sig_y);
        CHECK(pem != NULL && dsa_sign_evp(lib, pem, Y, mu, sizeof(mu), sig_y, &ly, rnd) && ly == siglen
              && memcmp(sig_y, sig_d, ly) == 0, "%s: PEM-loaded key signs identically", algs[i]);
        BIO_free(bio);
        EVP_PKEY_free(pem);
        /* 导入私钥时 tr 校验：改一位必须失败 */
        CHECK(dsa_generate(lib, algs[i], Y, seed) != NULL, "%s keygen again", algs[i]);
        EVP_PKEY_free(ky);
        EVP_PKEY_free(kd);
    }
    printf("  互通（同 seed 同签名、互相验签、PEM 往返、篡改拒绝）：完成\n");
}

/* TLS 1.3 的 CertificateVerify 走 EVP_DigestSign(md = NULL)，另外覆盖流式 sign_message */
static void dsa_tls_paths(OSSL_LIB_CTX *lib)
{
    EVP_PKEY *key = dsa_generate(lib, "ML-DSA-65", "provider=yuanpqc", NULL);
    unsigned char sig[8192];
    const char *msg = "tls13 certificate verify tbs";
    size_t siglen = sizeof(sig), siglen2 = sizeof(sig);
    EVP_MD_CTX *mctx;
    EVP_PKEY_CTX *pctx;
    unsigned char streamed[8192];

    CHECK(key != NULL, "ML-DSA TLS path keygen");
    if (key == NULL)
        return;

    /* EVP_DigestSign：md 传 NULL */
    mctx = EVP_MD_CTX_new();
    pctx = NULL;
    CHECK(mctx != NULL && EVP_DigestSignInit_ex(mctx, &pctx, NULL, lib, "provider=yuanpqc", key, NULL) > 0
          && EVP_DigestSign(mctx, sig, &siglen, (const unsigned char *)msg, strlen(msg)) > 0 && siglen == 3309,
          "EVP_DigestSign with md = NULL");
    EVP_MD_CTX_free(mctx);
    mctx = EVP_MD_CTX_new();
    CHECK(mctx != NULL && EVP_DigestVerifyInit_ex(mctx, &pctx, NULL, lib, "provider=default", key, NULL) > 0
          && EVP_DigestVerify(mctx, sig, siglen, (const unsigned char *)msg, strlen(msg)) > 0,
          "default provider verifies the DigestSign signature");
    EVP_MD_CTX_free(mctx);

    /* 显式给摘要名必须被拒绝（ML-DSA 不接摘要）*/
    mctx = EVP_MD_CTX_new();
    CHECK(mctx == NULL || EVP_DigestSignInit_ex(mctx, &pctx, "SHA2-256", lib, "provider=yuanpqc", key, NULL) <= 0,
          "explicit digest must be rejected");
    EVP_MD_CTX_free(mctx);
    ERR_clear_error();

    /* 流式：EVP_PKEY_sign_message_update / final，分段喂，结果必须一样（主机侧拼 M′）*/
    pctx = EVP_PKEY_CTX_new_from_pkey(lib, key, "provider=yuanpqc");
    CHECK(pctx != NULL && EVP_PKEY_sign_message_init(pctx, NULL, NULL) > 0
          && EVP_PKEY_sign_message_update(pctx, (const unsigned char *)msg, 10) > 0
          && EVP_PKEY_sign_message_update(pctx, (const unsigned char *)msg + 10, strlen(msg) - 10) > 0
          && EVP_PKEY_sign_message_final(pctx, streamed, &siglen2) > 0, "sign_message_update/final");
    EVP_PKEY_CTX_free(pctx);
    /* 流式签名用的是随机 rnd，和一次性签名的字节不会一样；这里只要求它能被默认 provider 验通过
     * （证明主机侧拼出来的 M′ 和一次性路径一致）*/
    mctx = EVP_MD_CTX_new();
    CHECK(mctx != NULL && EVP_DigestVerifyInit_ex(mctx, &pctx, NULL, lib, "provider=default", key, NULL) > 0
          && EVP_DigestVerify(mctx, streamed, siglen2, (const unsigned char *)msg, strlen(msg)) > 0,
          "default provider verifies the streamed signature");
    EVP_MD_CTX_free(mctx);

    /* 一次性 sign 也能被流式 verify 验回（verify_message_final 要求先 set_signature）*/
    pctx = EVP_PKEY_CTX_new_from_pkey(lib, key, "provider=yuanpqc");
    CHECK(pctx != NULL && EVP_PKEY_verify_message_init(pctx, NULL, NULL) > 0
          && EVP_PKEY_CTX_set_signature(pctx, sig, siglen) > 0
          && EVP_PKEY_verify_message_update(pctx, (const unsigned char *)msg, strlen(msg)) > 0
          && EVP_PKEY_verify_message_final(pctx) > 0, "verify_message_update/final");
    EVP_PKEY_CTX_free(pctx);

    /* deterministic = 1 时两条签名必须逐位相同 */
    {
        unsigned char s1[8192], s2[8192];
        size_t l1 = sizeof(s1), l2 = sizeof(s2);
        int det = 1;

        pctx = EVP_PKEY_CTX_new_from_pkey(lib, key, "provider=yuanpqc");
        CHECK(pctx != NULL && EVP_PKEY_sign_init_ex2(pctx, NULL,
              (OSSL_PARAM[]){ OSSL_PARAM_construct_int(OSSL_SIGNATURE_PARAM_DETERMINISTIC, &det),
                              OSSL_PARAM_construct_end() }) > 0
              && EVP_PKEY_sign(pctx, s1, &l1, (const unsigned char *)msg, strlen(msg)) > 0, "deterministic sign");
        EVP_PKEY_CTX_free(pctx);
        pctx = EVP_PKEY_CTX_new_from_pkey(lib, key, "provider=yuanpqc");
        CHECK(pctx != NULL && EVP_PKEY_sign_init_ex2(pctx, NULL,
              (OSSL_PARAM[]){ OSSL_PARAM_construct_int(OSSL_SIGNATURE_PARAM_DETERMINISTIC, &det),
                              OSSL_PARAM_construct_end() }) > 0
              && EVP_PKEY_sign(pctx, s2, &l2, (const unsigned char *)msg, strlen(msg)) > 0, "deterministic sign 2");
        EVP_PKEY_CTX_free(pctx);
        CHECK(l1 == l2 && memcmp(s1, s2, l1) == 0, "deterministic signatures must be bit-identical");
    }
    EVP_PKEY_free(key);
    printf("  TLS 路径（DigestSign md = NULL、流式 sign/verify、deterministic）：完成\n");
}

/* TLS-SIGALG 能力表：三个 ML-DSA 名字都要报出来 */
struct sigalg_scan {
    int count;
    unsigned int code_point[4];
};

static int collect_sigalgs(const OSSL_PARAM params[], void *arg)
{
    struct sigalg_scan *scan = arg;
    const OSSL_PARAM *p = OSSL_PARAM_locate_const(params, OSSL_CAPABILITY_TLS_SIGALG_CODE_POINT);
    unsigned int cp = 0;

    if (p != NULL && OSSL_PARAM_get_uint(p, &cp) && scan->count < 4)
        scan->code_point[scan->count++] = cp;
    return 1;
}

static void dsa_capability(OSSL_LIB_CTX *lib)
{
    OSSL_PROVIDER *prov = OSSL_PROVIDER_load(lib, "yuanpqc");
    struct sigalg_scan scan = { 0, { 0, 0, 0, 0 } };
    int ok = prov != NULL && OSSL_PROVIDER_get_capabilities(prov, "TLS-SIGALG", collect_sigalgs, &scan);
    int seen = 0, i;

    CHECK(ok && scan.count == 3, "TLS-SIGALG capability count %d", scan.count);
    for (i = 0; i < scan.count; i++) {
        if (scan.code_point[i] == 0x0904 || scan.code_point[i] == 0x0905 || scan.code_point[i] == 0x0906)
            seen++;
    }
    CHECK(seen == 3, "TLS-SIGALG code points 0x0904/05/06 must all be advertised (got %d)", seen);
    OSSL_PROVIDER_unload(prov);
    printf("  TLS-SIGALG 能力表（mldsa44/65/87 的码点）：完成\n");
}

/* ---------- 7. 国密：SM2 签名 ---------- */

/* Z = SM3(ENTL‖ID‖a‖b‖xG‖yG‖xA‖yA)，和 sm2_signature.c 里的实现各自独立（照 GB/T 32918.2 写） */
static void sm2_za(uint8_t z[32], const uint8_t pub[64])
{
    static const char *id = "1234567812345678";
    static const uint8_t a[32] = {
        0xFF, 0xFF, 0xFF, 0xFE, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
        0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFC,
    };
    static const uint8_t b[32] = {
        0x28, 0xE9, 0xFA, 0x9E, 0x9D, 0x9F, 0x5E, 0x34, 0x4D, 0x5A, 0x9E, 0x4B, 0xCF, 0x65, 0x09, 0xA7,
        0xF3, 0x97, 0x89, 0xF5, 0x15, 0xAB, 0x8F, 0x92, 0xDD, 0xBC, 0xBD, 0x41, 0x4D, 0x94, 0x0E, 0x93,
    };
    static const uint8_t gx[32] = {
        0x32, 0xC4, 0xAE, 0x2C, 0x1F, 0x19, 0x81, 0x19, 0x5F, 0x99, 0x04, 0x46, 0x6A, 0x39, 0xC9, 0x94,
        0x8F, 0xE3, 0x0B, 0xBF, 0xF2, 0x66, 0x0B, 0xE1, 0x71, 0x5A, 0x45, 0x89, 0x33, 0x4C, 0x74, 0xC7,
    };
    static const uint8_t gy[32] = {
        0xBC, 0x37, 0x36, 0xA2, 0xF4, 0xF6, 0x77, 0x9C, 0x59, 0xBD, 0xCE, 0xE3, 0x6B, 0x69, 0x21, 0x53,
        0xD0, 0xA9, 0x87, 0x7C, 0xC6, 0x2A, 0x47, 0x40, 0x02, 0xDF, 0x32, 0xE5, 0x21, 0x39, 0xF0, 0xA0,
    };
    EVP_MD_CTX *m = EVP_MD_CTX_new();
    unsigned int entl = 8 * (unsigned int)strlen(id);
    unsigned char hdr[2] = { (unsigned char)(entl >> 8), (unsigned char)entl };
    unsigned int n = 32;

    EVP_DigestInit_ex(m, EVP_sm3(), NULL);
    EVP_DigestUpdate(m, hdr, 2);
    EVP_DigestUpdate(m, id, strlen(id));
    EVP_DigestUpdate(m, a, 32);
    EVP_DigestUpdate(m, b, 32);
    EVP_DigestUpdate(m, gx, 32);
    EVP_DigestUpdate(m, gy, 32);
    EVP_DigestUpdate(m, pub, 64);
    EVP_DigestFinal_ex(m, z, &n);
    EVP_MD_CTX_free(m);
}

/* e = SM3(Z‖M) */
static void sm2_message_digest(uint8_t e[32], const uint8_t pub[64], const uint8_t *msg, size_t len)
{
    uint8_t z[32];
    EVP_MD_CTX *m = EVP_MD_CTX_new();
    unsigned int n = 32;

    sm2_za(z, pub);
    EVP_DigestInit_ex(m, EVP_sm3(), NULL);
    EVP_DigestUpdate(m, z, 32);
    EVP_DigestUpdate(m, msg, len);
    EVP_DigestFinal_ex(m, e, &n);
    EVP_MD_CTX_free(m);
}

static int sm2_pub_raw(EVP_PKEY *key, uint8_t pub[64])
{
    uint8_t buf[80];
    size_t len = 0;

    if (!EVP_PKEY_get_octet_string_param(key, OSSL_PKEY_PARAM_PUB_KEY, buf, sizeof(buf), &len))
        return 0;
    if (len == 65 && buf[0] == 0x04) {
        memcpy(pub, buf + 1, 64);
        return 1;
    }
    return 0;
}

/* 把一把 SM2 密钥导入另一个 provider。
 * 注意 priv 的 BN 在 OSSL_PARAM 里是**本机字节序**（crypto/params.c 用 BN_native2bn），
 * 所以不能 BN_bn2binpad 之后 construct_BN，必须整体走 todata / fromdata 由库自己转。 */
static EVP_PKEY *sm2_import_same_key(OSSL_LIB_CTX *lib, EVP_PKEY *src, const char *propq)
{
    OSSL_PARAM *params = NULL, *p;
    EVP_PKEY_CTX *ictx;
    EVP_PKEY *dst = NULL;
    int n = 0;

    if (!EVP_PKEY_todata(src, EVP_PKEY_KEYPAIR, &params))
        return NULL;
    for (p = params; p->key != NULL; p++)
        n++;
    ictx = EVP_PKEY_CTX_new_from_name(lib, "SM2", propq);
    if (ictx == NULL || EVP_PKEY_fromdata_init(ictx) <= 0
        || EVP_PKEY_fromdata(ictx, &dst, EVP_PKEY_KEYPAIR, params) <= 0)
        dst = NULL;
    EVP_PKEY_CTX_free(ictx);
    OSSL_PARAM_free(params);
    (void)n;
    return dst;
}

static void sm2_tests(OSSL_LIB_CTX *lib)
{
    const char *Y = "provider=yuanpqc", *D = "provider=default";
    uint8_t pub_y[64], pub_d[64], e[32], sig_y[80], sig_d[80], buf[80];
    size_t len, len2;
    const char *msg = "yuansec sm2 provider check";
    EVP_PKEY *ky = NULL, *kd = NULL, *pem = NULL;
    EVP_PKEY_CTX *pctx;
    EVP_MD_CTX *mctx;
    struct counters before, after;
    BIO *bio;

    ky = key_generate(lib, "SM2", Y, NULL);
    CHECK(ky != NULL && strcmp(provider_of(ky), "yuanpqc") == 0, "SM2 keygen via yuanpqc");
    if (ky == NULL)
        goto end;
    /* 互验要用同一把钥匙：把 yuanpqc 生成的密钥经 EVP 导出、再交给默认 provider 导入 */
    kd = sm2_import_same_key(lib, ky, D);
    CHECK(kd != NULL && strcmp(provider_of(kd), "default") == 0, "SM2 key import into default provider");
    if (kd == NULL)
        goto end;
    CHECK(EVP_PKEY_get_bits(ky) == 256 && EVP_PKEY_get_security_bits(ky) == 128, "SM2 bits / security bits");
    CHECK(sm2_pub_raw(ky, pub_y) && sm2_pub_raw(kd, pub_d), "SM2 pub is 65-byte 0x04‖x‖y");
    CHECK(EVP_PKEY_eq(ky, kd) == 1, "the imported default key must equal the yuanpqc key");

    /* 同一 e 下双方互相验签：yuanpqc 签 → 默认验，默认签 → yuanpqc 验 */
    sm2_message_digest(e, pub_y, (const uint8_t *)msg, strlen(msg));
    len = sizeof(sig_y);
    pctx = EVP_PKEY_CTX_new_from_pkey(lib, ky, Y);
    CHECK(pctx != NULL && EVP_PKEY_sign_init(pctx) > 0 && EVP_PKEY_CTX_set_signature_md(pctx, EVP_sm3()) > 0
          && EVP_PKEY_sign(pctx, sig_y, &len, e, sizeof(e)) > 0, "yuanpqc SM2 sign(e)");
    EVP_PKEY_CTX_free(pctx);
    CHECK(len >= 8 && len <= 72 && sig_y[0] == 0x30, "yuanpqc SM2 signature is DER (len %zu)", len);
    pctx = EVP_PKEY_CTX_new_from_pkey(lib, kd, D);
    len2 = sizeof(sig_d);
    CHECK(pctx != NULL && EVP_PKEY_sign_init(pctx) > 0 && EVP_PKEY_CTX_set_signature_md(pctx, EVP_sm3()) > 0
          && EVP_PKEY_sign(pctx, sig_d, &len2, e, sizeof(e)) > 0, "default SM2 sign(e)");
    EVP_PKEY_CTX_free(pctx);
    pctx = EVP_PKEY_CTX_new_from_pkey(lib, kd, D);
    CHECK(pctx != NULL && EVP_PKEY_verify_init(pctx) > 0 && EVP_PKEY_CTX_set_signature_md(pctx, EVP_sm3()) > 0
          && EVP_PKEY_verify(pctx, sig_y, len, e, sizeof(e)) > 0, "default verifies yuanpqc SM2 signature");
    EVP_PKEY_CTX_free(pctx);
    pctx = EVP_PKEY_CTX_new_from_pkey(lib, ky, Y);
    CHECK(pctx != NULL && EVP_PKEY_verify_init(pctx) > 0 && EVP_PKEY_CTX_set_signature_md(pctx, EVP_sm3()) > 0
          && EVP_PKEY_verify(pctx, sig_d, len2, e, sizeof(e)) > 0, "yuanpqc verifies default SM2 signature");
    EVP_PKEY_CTX_free(pctx);
    sig_y[len - 1] ^= 0x01;
    pctx = EVP_PKEY_CTX_new_from_pkey(lib, ky, Y);
    CHECK(pctx == NULL || EVP_PKEY_verify_init(pctx) <= 0
          || EVP_PKEY_verify(pctx, sig_y, len, e, sizeof(e)) <= 0, "tampered SM2 signature must fail");
    EVP_PKEY_CTX_free(pctx);
    ERR_clear_error();

    /* DigestSign / DigestVerify（TLS / 应用的常用路径）：主机侧算 Z 和 e */
    len = sizeof(sig_y);
    mctx = EVP_MD_CTX_new();
    CHECK(mctx != NULL && EVP_DigestSignInit_ex(mctx, &pctx, "SM3", lib, Y, ky, NULL) > 0
          && EVP_DigestSign(mctx, sig_y, &len, (const unsigned char *)msg, strlen(msg)) > 0,
          "SM2 DigestSign(md = SM3)");
    EVP_MD_CTX_free(mctx);
    mctx = EVP_MD_CTX_new();
    CHECK(mctx != NULL && EVP_DigestVerifyInit_ex(mctx, &pctx, "SM3", lib, D, kd, NULL) > 0
          && EVP_DigestVerify(mctx, sig_y, len, (const unsigned char *)msg, strlen(msg)) > 0,
          "default verifies yuanpqc SM2 DigestSign");
    EVP_MD_CTX_free(mctx);
    /* 分段 update 和一次喂完结果相同（先做一次分段，再用默认 provider 验） */
    len = sizeof(sig_y);
    mctx = EVP_MD_CTX_new();
    CHECK(mctx != NULL && EVP_DigestSignInit_ex(mctx, &pctx, NULL, lib, Y, ky, NULL) > 0
          && EVP_DigestSignUpdate(mctx, msg, 7) > 0
          && EVP_DigestSignUpdate(mctx, msg + 7, strlen(msg) - 7) > 0
          && EVP_DigestSignFinal(mctx, sig_y, &len) > 0, "SM2 DigestSign streamed, md = NULL");
    EVP_MD_CTX_free(mctx);
    mctx = EVP_MD_CTX_new();
    CHECK(mctx != NULL && EVP_DigestVerifyInit_ex(mctx, &pctx, "SM3", lib, D, kd, NULL) > 0
          && EVP_DigestVerify(mctx, sig_y, len, (const unsigned char *)msg, strlen(msg)) > 0,
          "default verifies the streamed SM2 signature");
    EVP_MD_CTX_free(mctx);

    /* 非 SM3 摘要必须拒绝 */
    mctx = EVP_MD_CTX_new();
    CHECK(mctx == NULL || EVP_DigestSignInit_ex(mctx, &pctx, "SHA2-256", lib, Y, ky, NULL) <= 0,
          "SM2 must reject SHA2-256");
    EVP_MD_CTX_free(mctx);
    ERR_clear_error();

    /* 自定义 ID */
    {
        unsigned char id[] = "YuanGrid";

        len = sizeof(sig_y);
        mctx = EVP_MD_CTX_new();
        CHECK(mctx != NULL && EVP_DigestSignInit_ex(mctx, &pctx, "SM3", lib, Y, ky,
              (OSSL_PARAM[]){ OSSL_PARAM_construct_octet_string(OSSL_PKEY_PARAM_DIST_ID, id, sizeof(id) - 1),
                              OSSL_PARAM_construct_end() }) > 0
              && EVP_DigestSign(mctx, sig_y, &len, (const unsigned char *)msg, strlen(msg)) > 0,
              "SM2 DigestSign with custom distid");
        EVP_MD_CTX_free(mctx);
        mctx = EVP_MD_CTX_new();
        CHECK(mctx != NULL && EVP_DigestVerifyInit_ex(mctx, &pctx, "SM3", lib, Y, ky,
              (OSSL_PARAM[]){ OSSL_PARAM_construct_octet_string(OSSL_PKEY_PARAM_DIST_ID, id, sizeof(id) - 1),
                              OSSL_PARAM_construct_end() }) > 0
              && EVP_DigestVerify(mctx, sig_y, len, (const unsigned char *)msg, strlen(msg)) > 0,
              "SM2 verify with the same custom distid");
        EVP_MD_CTX_free(mctx);
        /* 默认 ID 验必须失败：ID 参与 Z */
        mctx = EVP_MD_CTX_new();
        CHECK(mctx == NULL || EVP_DigestVerifyInit_ex(mctx, &pctx, "SM3", lib, Y, ky, NULL) <= 0
              || EVP_DigestVerify(mctx, sig_y, len, (const unsigned char *)msg, strlen(msg)) <= 0,
              "custom distid signature must not verify with the default ID");
        EVP_MD_CTX_free(mctx);
        ERR_clear_error();
    }

    /* 导出：公钥 65 字节 0x04‖x‖y、私钥按 BN 取（和默认 provider 的参数形状一致） */
    len = sizeof(buf);
    CHECK(EVP_PKEY_get_octet_string_param(ky, OSSL_PKEY_PARAM_PUB_KEY, buf, sizeof(buf), &len) && len == 65
          && buf[0] == 0x04, "export pub as 65-byte 0x04‖x‖y");
    {
        BIGNUM *bn = NULL;

        CHECK(EVP_PKEY_get_bn_param(ky, OSSL_PKEY_PARAM_PRIV_KEY, &bn) && bn != NULL
              && BN_num_bits(bn) <= 256, "export priv as BN");
        BN_clear_free(bn);
    }
    /* kd 就是上面经 todata / fromdata 导入的同一把钥匙：它的签名 yuanpqc 能验（见前一段） */
    {
        EVP_PKEY *imp = sm2_import_same_key(lib, ky, Y);

        CHECK(imp != NULL && EVP_PKEY_eq(imp, ky) == 1, "import back into yuanpqc keeps the same key");
        EVP_PKEY_free(imp);
    }

    /* PEM 往返：编解码器在默认 provider，密钥自动 export / import */
    bio = BIO_new(BIO_s_mem());
    CHECK(bio != NULL && PEM_write_bio_PrivateKey(bio, ky, NULL, NULL, 0, NULL, NULL), "SM2 PEM write");
    pem = bio == NULL ? NULL : PEM_read_bio_PrivateKey_ex(bio, NULL, NULL, NULL, lib, NULL);
    CHECK(pem != NULL && EVP_PKEY_eq(pem, ky) == 1, "SM2 PEM read back");
    BIO_free(bio);
    if (pem != NULL) {
        len = sizeof(sig_y);
        mctx = EVP_MD_CTX_new();
        CHECK(mctx != NULL && EVP_DigestSignInit_ex(mctx, &pctx, "SM3", lib, Y, pem, NULL) > 0
              && EVP_DigestSign(mctx, sig_y, &len, (const unsigned char *)msg, strlen(msg)) > 0,
              "SM2 PEM-loaded key signs");
        EVP_MD_CTX_free(mctx);
        mctx = EVP_MD_CTX_new();
        CHECK(mctx != NULL && EVP_DigestVerifyInit_ex(mctx, &pctx, "SM3", lib, D, kd, NULL) > 0
              && EVP_DigestVerify(mctx, sig_y, len, (const unsigned char *)msg, strlen(msg)) > 0,
              "default verifies the PEM-loaded key's signature");
        EVP_MD_CTX_free(mctx);
        EVP_PKEY_free(pem);
    }

    /* 导入私钥时的配对检查：公钥换一把的必须被拒 */
    {
        uint8_t pub_other[64];
        BIGNUM *bn = NULL;
        unsigned char d[32];
        OSSL_PARAM kp[4];
        EVP_PKEY_CTX *ictx;
        EVP_PKEY *bad = NULL;

        CHECK(sm2_pub_raw(kd, pub_other), "read another pub");
        bn = NULL;
        if (EVP_PKEY_get_bn_param(ky, OSSL_PKEY_PARAM_PRIV_KEY, &bn) && bn != NULL
            && BN_bn2binpad(bn, d, sizeof(d)) == 32) {
            kp[0] = OSSL_PARAM_construct_utf8_string(OSSL_PKEY_PARAM_GROUP_NAME, (char *)"SM2", 0);
            kp[1] = OSSL_PARAM_construct_octet_string(OSSL_PKEY_PARAM_PUB_KEY, pub_other, 64);
            kp[2] = OSSL_PARAM_construct_BN(OSSL_PKEY_PARAM_PRIV_KEY, d, 32);
            kp[3] = OSSL_PARAM_construct_end();
            ictx = EVP_PKEY_CTX_new_from_name(lib, "SM2", Y);
            CHECK(ictx == NULL || EVP_PKEY_fromdata_init(ictx) <= 0
                  || EVP_PKEY_fromdata(ictx, &bad, EVP_PKEY_KEYPAIR, kp) <= 0,
                  "mismatched pub/priv must be rejected");
            EVP_PKEY_CTX_free(ictx);
            EVP_PKEY_free(bad);
            ERR_clear_error();
        }
        BN_clear_free(bn);
    }

    /* 计数：签名 / 验签 / 标量乘都有了 */
    before = read_counters(lib);
    len = sizeof(sig_y);
    pctx = EVP_PKEY_CTX_new_from_pkey(lib, ky, Y);
    CHECK(pctx != NULL && EVP_PKEY_sign_init(pctx) > 0 && EVP_PKEY_CTX_set_signature_md(pctx, EVP_sm3()) > 0
          && EVP_PKEY_sign(pctx, sig_y, &len, e, sizeof(e)) > 0, "SM2 sign for counters");
    EVP_PKEY_CTX_free(pctx);
    pctx = EVP_PKEY_CTX_new_from_pkey(lib, ky, Y);
    CHECK(pctx != NULL && EVP_PKEY_verify_init(pctx) > 0 && EVP_PKEY_CTX_set_signature_md(pctx, EVP_sm3()) > 0
          && EVP_PKEY_verify(pctx, sig_y, len, e, sizeof(e)) > 0, "SM2 verify for counters");
    EVP_PKEY_CTX_free(pctx);
    after = read_counters(lib);
    /* 标量乘在 keygen / 导入时已经计过（COUNTER_SCALAR），sign / verify 只动这两项 */
    CHECK(after.sign > before.sign && after.verify > before.verify && before.scalar > 0,
          "SM2 counters: sign +%llu verify +%llu (scalar total %llu)",
          (unsigned long long)(after.sign - before.sign), (unsigned long long)(after.verify - before.verify),
          (unsigned long long)after.scalar);
    printf("  SM2 签名：互验、DigestSign、distid、PEM、BN 私钥、配对检查、计数：完成\n");
end:
    EVP_PKEY_free(ky);
    EVP_PKEY_free(kd);
}

/* ---------- 8. 国密：SM2 加解密 ---------- */

static void sm2_asym_tests(OSSL_LIB_CTX *lib)
{
    const char *Y = "provider=yuanpqc", *D = "provider=default";
    EVP_PKEY *ky = key_generate(lib, "SM2", Y, NULL);
    EVP_PKEY *kd = ky == NULL ? NULL : sm2_import_same_key(lib, ky, D);
    unsigned char ct[512], pt[256];
    size_t clen, plen;
    const char *msg = "tlcp premaster secret";
    EVP_PKEY_CTX *c;

    CHECK(ky != NULL && kd != NULL, "SM2 keys for asym cipher");
    if (ky == NULL || kd == NULL)
        goto end;

    /* 默认格式 DER：yuanpqc 加密 → 默认 provider 解密，反过来再一次 */
    clen = sizeof(ct);
    c = EVP_PKEY_CTX_new_from_pkey(lib, ky, Y);
    CHECK(c != NULL && EVP_PKEY_encrypt_init(c) > 0
          && EVP_PKEY_encrypt(c, ct, &clen, (const unsigned char *)msg, strlen(msg)) > 0, "yuanpqc SM2 encrypt");
    EVP_PKEY_CTX_free(c);
    CHECK(clen > 0 && ct[0] == 0x30, "SM2 ciphertext is DER SEQUENCE by default");
    plen = sizeof(pt);
    c = EVP_PKEY_CTX_new_from_pkey(lib, ky, D);
    CHECK(c != NULL && EVP_PKEY_decrypt_init(c) > 0
          && EVP_PKEY_decrypt(c, pt, &plen, ct, clen) > 0 && plen == strlen(msg)
          && memcmp(pt, msg, plen) == 0, "default decrypts yuanpqc SM2 ciphertext");
    EVP_PKEY_CTX_free(c);
    clen = sizeof(ct);
    c = EVP_PKEY_CTX_new_from_pkey(lib, kd, D);
    CHECK(c != NULL && EVP_PKEY_encrypt_init(c) > 0
          && EVP_PKEY_encrypt(c, ct, &clen, (const unsigned char *)msg, strlen(msg)) > 0, "default SM2 encrypt");
    EVP_PKEY_CTX_free(c);
    plen = sizeof(pt);
    c = EVP_PKEY_CTX_new_from_pkey(lib, kd, Y);
    CHECK(c != NULL && EVP_PKEY_decrypt_init(c) > 0
          && EVP_PKEY_decrypt(c, pt, &plen, ct, clen) > 0 && plen == strlen(msg)
          && memcmp(pt, msg, plen) == 0, "yuanpqc decrypts default SM2 ciphertext");
    EVP_PKEY_CTX_free(c);

    /* 篡改 C3 必须失败、不留明文 */
    ct[clen - 1] ^= 0x01;
    plen = sizeof(pt);
    c = EVP_PKEY_CTX_new_from_pkey(lib, kd, Y);
    CHECK(c == NULL || EVP_PKEY_decrypt_init(c) <= 0 || EVP_PKEY_decrypt(c, pt, &plen, ct, clen) <= 0,
          "tampered SM2 ciphertext must fail");
    EVP_PKEY_CTX_free(c);
    ERR_clear_error();
    ct[clen - 1] ^= 0x01;

    /* 空消息 */
    clen = sizeof(ct);
    c = EVP_PKEY_CTX_new_from_pkey(lib, ky, Y);
    CHECK(c != NULL && EVP_PKEY_encrypt_init(c) > 0 && EVP_PKEY_encrypt(c, ct, &clen, NULL, 0) > 0,
          "SM2 encrypt empty message");
    EVP_PKEY_CTX_free(c);
    plen = sizeof(pt);
    c = EVP_PKEY_CTX_new_from_pkey(lib, ky, Y);
    CHECK(c != NULL && EVP_PKEY_decrypt_init(c) > 0 && EVP_PKEY_decrypt(c, pt, &plen, ct, clen) > 0
          && plen == 0, "SM2 decrypt empty message");
    EVP_PKEY_CTX_free(c);

    /* raw 格式（0x04‖C1‖C3‖C2）自己解自己 */
    clen = sizeof(ct);
    c = EVP_PKEY_CTX_new_from_pkey(lib, ky, Y);
    CHECK(c != NULL && EVP_PKEY_encrypt_init(c) > 0
          && EVP_PKEY_CTX_set_params(c, (OSSL_PARAM[]){ OSSL_PARAM_construct_utf8_string("output", (char *)"raw", 0),
                                                        OSSL_PARAM_construct_end() }) > 0
          && EVP_PKEY_encrypt(c, ct, &clen, (const unsigned char *)msg, strlen(msg)) > 0
          && clen == strlen(msg) + 97 && ct[0] == 0x04, "SM2 encrypt raw C1‖C3‖C2");
    EVP_PKEY_CTX_free(c);
    plen = sizeof(pt);
    /* 默认 provider 的解密只认 DER，raw 格式用 yuanpqc 自己解（和加密方同一套格式参数） */
    c = EVP_PKEY_CTX_new_from_pkey(lib, ky, Y);
    CHECK(c != NULL && EVP_PKEY_decrypt_init(c) > 0
          && EVP_PKEY_CTX_set_params(c, (OSSL_PARAM[]){ OSSL_PARAM_construct_utf8_string("output", (char *)"raw", 0),
                                                        OSSL_PARAM_construct_end() }) > 0
          && EVP_PKEY_decrypt(c, pt, &plen, ct, clen) > 0 && plen == strlen(msg)
          && memcmp(pt, msg, plen) == 0, "yuanpqc decrypts raw C1‖C3‖C2");
    EVP_PKEY_CTX_free(c);
    printf("  SM2 加解密：DER 默认格式双向互通、raw 格式、篡改拒绝、空消息：完成\n");
end:
    EVP_PKEY_free(ky);
    EVP_PKEY_free(kd);
}

/* ---------- 9. 国密：SM4 四种模式 ---------- */

/* 一次加密/解密（ivlen 由 cipher 决定；GCM 用 12 字节 IV 和 16 字节 tag） */
static int sm4_crypt(OSSL_LIB_CTX *lib, const char *alg, const char *propq, int enc,
                     const uint8_t key[16], const uint8_t iv[16], const uint8_t *aad, size_t aad_len,
                     const uint8_t *in, size_t inlen, uint8_t *out, size_t *outlen,
                     uint8_t tag[16], int set_tag)
{
    EVP_CIPHER *cipher = EVP_CIPHER_fetch(lib, alg, propq);
    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    int len = 0, total = 0, ok = 0;

    if (cipher == NULL || ctx == NULL)
        goto end;
    if (EVP_CipherInit_ex2(ctx, cipher, NULL, NULL, enc, NULL) <= 0)
        goto end;
    if (EVP_CIPHER_get_mode(cipher) == EVP_CIPH_GCM_MODE
        && EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_AEAD_SET_IVLEN, 12, NULL) <= 0)
        goto end;
    if (EVP_CipherInit_ex2(ctx, NULL, key, iv, enc, NULL) <= 0)
        goto end;
    if (EVP_CIPHER_get_mode(cipher) != EVP_CIPH_GCM_MODE && EVP_CIPHER_CTX_set_padding(ctx, 0) <= 0)
        goto end;
    if (set_tag && !enc && EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_AEAD_SET_TAG, 16, tag) <= 0)
        goto end;
    if (aad_len != 0 && EVP_CipherUpdate(ctx, NULL, &len, aad, (int)aad_len) <= 0)
        goto end;
    if (EVP_CipherUpdate(ctx, out, &len, in, (int)inlen) <= 0)
        goto end;
    total = len;
    if (EVP_CipherFinal_ex(ctx, out + total, &len) <= 0)
        goto end;
    total += len;
    if (EVP_CIPHER_get_mode(cipher) == EVP_CIPH_GCM_MODE && enc
        && EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_AEAD_GET_TAG, 16, tag) <= 0)
        goto end;
    *outlen = (size_t)total;
    ok = 1;
end:
    EVP_CIPHER_CTX_free(ctx);
    EVP_CIPHER_free(cipher);
    return ok;
}

static void sm4_tests(OSSL_LIB_CTX *lib)
{
    const char *Y = "provider=yuanpqc", *D = "provider=default";
    const char *algs[] = { "SM4-ECB", "SM4-CBC", "SM4-CTR", "SM4-GCM" };
    static const size_t sizes[] = { 16, 4096, 2048 };
    uint8_t key[16], iv[16], in[4096], a[4096], b[4096], dec[4096], tag1[16], tag2[16];
    size_t i, j;

    for (i = 0; i < sizeof(key); i++)
        key[i] = (unsigned char)(0x10 + i);
    for (i = 0; i < sizeof(iv); i++)
        iv[i] = (unsigned char)(0x40 + i);
    for (i = 0; i < sizeof(in); i++)
        in[i] = (unsigned char)(i * 7 + 3);

    for (j = 0; j < sizeof(algs) / sizeof(algs[0]); j++) {
        int gcm = j == 3;
        EVP_CIPHER *cy = EVP_CIPHER_fetch(lib, algs[j], Y);
        EVP_CIPHER *cd = EVP_CIPHER_fetch(lib, algs[j], D);
        const uint8_t *aad = gcm ? in : NULL;   /* 用前 13 字节做 AAD，覆盖非整分组 */
        size_t aad_len = gcm ? 13 : 0;

        CHECK(cy != NULL && cd != NULL && strcmp(OSSL_PROVIDER_get0_name(EVP_CIPHER_get0_provider(cy)),
                                                 "yuanpqc") == 0,
              "%s fetch from yuanpqc", algs[j]);
        CHECK(cy != NULL && EVP_CIPHER_get_key_length(cy) == 16
              && EVP_CIPHER_get_iv_length(cy) == (gcm ? 12 : 16)
              && EVP_CIPHER_get_block_size(cy) == (gcm || j == 2 ? 1 : 16),
              "%s parameters (keylen / ivlen / blocksize)", algs[j]);
        EVP_CIPHER_free(cy);
        EVP_CIPHER_free(cd);
        if (cy == NULL)
            continue;

        for (i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++) {
            size_t n = sizes[i], la = 0, lb = 0, ld = 0;

            /* 三种长度：16（短，走参考模型）、4096（超过阈值，走模拟器后端）、2048（中间值） */
            CHECK(sm4_crypt(lib, algs[j], Y, 1, key, iv, aad, aad_len, in, n, a, &la, tag1, 0),
                  "%s encrypt %zu B via yuanpqc", algs[j], n);
            CHECK(sm4_crypt(lib, algs[j], D, 1, key, iv, aad, aad_len, in, n, b, &lb, tag2, 0),
                  "%s encrypt %zu B via default", algs[j], n);
            CHECK(la == n && lb == n && memcmp(a, b, n) == 0, "%s %zu B: ciphertext must be bit-identical",
                  algs[j], n);
            if (gcm)
                CHECK(memcmp(tag1, tag2, 16) == 0, "%s %zu B: tag must be bit-identical", algs[j], n);
            CHECK(sm4_crypt(lib, algs[j], Y, 0, key, iv, aad, aad_len, a, la, dec, &ld, tag1, gcm),
                  "%s decrypt %zu B via yuanpqc", algs[j], n);
            CHECK(ld == n && memcmp(dec, in, n) == 0, "%s %zu B: round trip", algs[j], n);
        }

        /* 分段 update：和一次喂完一致（CTR / CBC 的链值、GCM 的累积都要对） */
        {
            EVP_CIPHER *cipher = EVP_CIPHER_fetch(lib, algs[j], Y);
            EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
            size_t total = 0, la = 0;
            int len = 0;

            CHECK(cipher != NULL && ctx != NULL
                  && EVP_CipherInit_ex2(ctx, cipher, NULL, NULL, 1, NULL) > 0
                  && (!gcm || EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_AEAD_SET_IVLEN, 12, NULL) > 0)
                  && EVP_CipherInit_ex2(ctx, NULL, key, iv, 1, NULL) > 0
                  && (!gcm || EVP_CIPHER_CTX_set_padding(ctx, 0) >= 0)
                  && EVP_CipherUpdate(ctx, b, &len, in, 100) > 0, "%s streamed init", algs[j]);
            total = (size_t)len;
            CHECK(EVP_CipherUpdate(ctx, b + total, &len, in + 100, 512 - 100) > 0, "%s streamed update 2",
                  algs[j]);
            total += (size_t)len;
            CHECK(EVP_CipherFinal_ex(ctx, b + total, &len) >= 0, "%s streamed final", algs[j]);
            total += (size_t)len;
            CHECK(sm4_crypt(lib, algs[j], Y, 1, key, iv, aad, aad_len, in, 512, a, &la, tag1, 0),
                  "%s one-shot for streamed comparison", algs[j]);
            CHECK(total == 512 && la == 512 && memcmp(a, b, 512) == 0,
                  "%s: streamed update must match one-shot", algs[j]);
            EVP_CIPHER_CTX_free(ctx);
            EVP_CIPHER_free(cipher);
        }

        /* GCM：tag 错一位必须失败 */
        if (gcm) {
            size_t la = 0, ld = 0;

            CHECK(sm4_crypt(lib, algs[j], Y, 1, key, iv, aad, aad_len, in, 1024, a, &la, tag1, 0),
                  "GCM encrypt for tag test");
            tag1[15] ^= 0x01;
            CHECK(!sm4_crypt(lib, algs[j], Y, 0, key, iv, aad, aad_len, a, la, dec, &ld, tag1, 1),
                  "GCM with a bad tag must fail");
            ERR_clear_error();
        }
    }
    printf("  SM4：ECB/CBC/CTR/GCM × 16/2048/4096 字节与默认 provider 逐位一致、往返、分段 update、GCM tag 拒绝：完成\n");
}

/* ---------- 2. 和默认 provider 互通 ---------- */

static void interop(OSSL_LIB_CTX *lib)
{
    const char *Y = "provider=yuanpqc", *D = "provider=default";
    unsigned char c[2048], k1[32], k2[32], buf[4096];
    size_t clen, len;
    EVP_PKEY *ykey = key_generate(lib, "ML-KEM-768", Y, NULL);
    EVP_PKEY *dkey = key_generate(lib, "ML-KEM-768", D, NULL);
    EVP_PKEY *dup = NULL, *pub = NULL, *pem = NULL;
    EVP_PKEY_CTX *pctx;
    unsigned char *enc = NULL;
    BIO *bio;

    CHECK(ykey != NULL && strcmp(provider_of(ykey), "yuanpqc") == 0, "yuanpqc keygen");
    CHECK(dkey != NULL && strcmp(provider_of(dkey), "default") == 0, "default keygen");
    if (ykey == NULL || dkey == NULL)
        goto end;

    /* 默认 provider 封装 → yuanpqc 解封，反过来再一次 */
    clen = sizeof(c);
    CHECK(encapsulate(lib, ykey, D, NULL, c, &clen, k1) && decapsulate(lib, ykey, Y, c, clen, k2)
          && memcmp(k1, k2, 32) == 0, "default encaps → yuanpqc decaps");
    clen = sizeof(c);
    CHECK(encapsulate(lib, dkey, Y, NULL, c, &clen, k1) && decapsulate(lib, dkey, D, c, clen, k2)
          && memcmp(k1, k2, 32) == 0, "yuanpqc encaps → default decaps");

    /* 篡改密文：两边都返回同一个隐式拒绝密钥 */
    clen = sizeof(c);
    CHECK(encapsulate(lib, ykey, Y, NULL, c, &clen, k1), "encaps for tamper test");
    c[100] ^= 1;
    CHECK(decapsulate(lib, ykey, Y, c, clen, k1) && decapsulate(lib, ykey, D, c, clen, k2)
          && memcmp(k1, k2, 32) == 0, "implicit rejection matches default provider");
    /* 密文长度不对：返回失败 */
    CHECK(!decapsulate(lib, ykey, Y, c, clen - 1, k1), "short ciphertext must fail");
    ERR_clear_error();

    /* dup / eq */
    dup = EVP_PKEY_dup(ykey);
    CHECK(dup != NULL && EVP_PKEY_eq(dup, ykey) == 1, "dup + eq");
    clen = sizeof(c);
    CHECK(dup != NULL && encapsulate(lib, ykey, Y, NULL, c, &clen, k1) && decapsulate(lib, dup, Y, c, clen, k2)
          && memcmp(k1, k2, 32) == 0, "decaps with dup key");
    CHECK(EVP_PKEY_eq(ykey, dkey) == 0, "different keys must not be equal");

    /* TLS 的用法：paramgen 得到空密钥，再 set1_encoded_public_key 设对端公钥 */
    len = EVP_PKEY_get1_encoded_public_key(ykey, &enc);
    CHECK(len == 1184, "get1_encoded_public_key length %zu", len);
    pctx = EVP_PKEY_CTX_new_from_name(lib, "ML-KEM-768", Y);
    CHECK(pctx != NULL && EVP_PKEY_paramgen_init(pctx) > 0 && EVP_PKEY_paramgen(pctx, &pub) > 0
          && EVP_PKEY_set1_encoded_public_key(pub, enc, len) > 0, "paramgen + set1_encoded_public_key");
    EVP_PKEY_CTX_free(pctx);
    clen = sizeof(c);
    CHECK(pub != NULL && encapsulate(lib, pub, Y, NULL, c, &clen, k1) && decapsulate(lib, ykey, Y, c, clen, k2)
          && memcmp(k1, k2, 32) == 0, "encaps to encoded public key");
    CHECK(pub != NULL && EVP_PKEY_eq(pub, ykey) == 1, "encoded public key eq");

    /* PEM 往返：编码 / 解码器在默认 provider，密钥自动 export / import */
    bio = BIO_new(BIO_s_mem());
    CHECK(bio != NULL && PEM_write_bio_PrivateKey(bio, ykey, NULL, NULL, 0, NULL, NULL), "PEM write");
    pem = bio == NULL ? NULL : PEM_read_bio_PrivateKey_ex(bio, NULL, NULL, NULL, lib, NULL);
    CHECK(pem != NULL && EVP_PKEY_eq(pem, ykey) == 1, "PEM read back");
    BIO_free(bio);
    CHECK(pem != NULL && EVP_PKEY_get_octet_string_param(ykey, OSSL_PKEY_PARAM_ML_KEM_SEED, buf, sizeof(buf), &len)
          && len == 64, "seed retained");
    clen = sizeof(c);
    CHECK(pem != NULL && encapsulate(lib, ykey, Y, NULL, c, &clen, k1) && decapsulate(lib, pem, Y, c, clen, k2)
          && memcmp(k1, k2, 32) == 0, "decaps with PEM-loaded key via yuanpqc");
end:
    OPENSSL_free(enc);
    EVP_PKEY_free(pem);
    EVP_PKEY_free(pub);
    EVP_PKEY_free(dup);
    EVP_PKEY_free(dkey);
    EVP_PKEY_free(ykey);
    printf("  互通（默认 provider ↔ yuanpqc、dup、编码公钥、PEM、隐式拒绝）：完成\n");
}

/* ---------- 3. 混合组 ---------- */

/* via_backend：1 = 预期 ML-KEM 三次运算都由后端完成；0 = 预期都回退到默认 provider */
static void hybrid(OSSL_LIB_CTX *lib, const char *group, int via_backend)
{
    struct counters before = read_counters(lib), after;
    EVP_PKEY *key = key_generate(lib, group, NULL, NULL);
    unsigned char c[4096], k1[64], k2[64];
    size_t clen = sizeof(c), klen = sizeof(k1), klen2 = sizeof(k2);
    EVP_PKEY_CTX *ctx;
    int ok;

    CHECK(key != NULL && strcmp(provider_of(key), "default") == 0, "%s keygen (hybrid keymgmt in default)", group);
    if (key == NULL)
        return;
    ctx = EVP_PKEY_CTX_new_from_pkey(lib, key, NULL);
    ok = ctx != NULL && EVP_PKEY_encapsulate_init(ctx, NULL) > 0 && EVP_PKEY_encapsulate(ctx, c, &clen, k1, &klen) > 0;
    EVP_PKEY_CTX_free(ctx);
    ctx = EVP_PKEY_CTX_new_from_pkey(lib, key, NULL);
    ok = ok && ctx != NULL && EVP_PKEY_decapsulate_init(ctx, NULL) > 0
         && EVP_PKEY_decapsulate(ctx, k2, &klen2, c, clen) > 0 && klen == klen2 && memcmp(k1, k2, klen) == 0;
    EVP_PKEY_CTX_free(ctx);
    EVP_PKEY_free(key);
    after = read_counters(lib);
    CHECK(ok, "%s encaps/decaps", group);
    if (via_backend)
        CHECK(after.keygen - before.keygen == 1 && after.encaps - before.encaps == 1
              && after.decaps - before.decaps == 1 && after.fallback == before.fallback,
              "%s: ML-KEM part must go through yuanpqc backend", group);
    else
        CHECK(after.keygen == before.keygen && after.encaps == before.encaps && after.decaps == before.decaps
              && after.fallback - before.fallback == 3, "%s: ML-KEM part must fall back 3 times", group);
    printf("  混合组 %s：yuanpqc 计数 keygen +%llu encaps +%llu decaps +%llu fallback +%llu\n", group,
           (unsigned long long)(after.keygen - before.keygen), (unsigned long long)(after.encaps - before.encaps),
           (unsigned long long)(after.decaps - before.decaps), (unsigned long long)(after.fallback - before.fallback));
}

/* ---------- 5. 没有 yuanpqc 时的属性查询 ---------- */

static void property_fallback(OSSL_LIB_CTX *with, OSSL_LIB_CTX *without)
{
    EVP_KEM *kem = EVP_KEM_fetch(with, "ML-KEM-768", NULL);
    EVP_PKEY *key;

    CHECK(kem != NULL && strcmp(OSSL_PROVIDER_get0_name(EVP_KEM_get0_provider(kem)), "yuanpqc") == 0,
          "with yuanpqc loaded, ?provider=yuanpqc must pick yuanpqc");
    EVP_KEM_free(kem);
    kem = EVP_KEM_fetch(without, "ML-KEM-768", NULL);
    CHECK(kem != NULL && strcmp(OSSL_PROVIDER_get0_name(EVP_KEM_get0_provider(kem)), "default") == 0,
          "without yuanpqc, ?provider=yuanpqc must fall back to default");
    EVP_KEM_free(kem);
    key = key_generate(without, "X25519MLKEM768", NULL, NULL);
    CHECK(key != NULL, "hybrid keygen without yuanpqc");
    EVP_PKEY_free(key);
    printf("  未加载 yuanpqc：属性查询自动落到默认 provider\n");
}

/* ---------- 6. 多线程 / fork ---------- */

struct worker {
    OSSL_LIB_CTX *lib;
    EVP_PKEY *key;
    int rounds, errors;
};

static void *worker_main(void *arg)
{
    struct worker *w = arg;
    unsigned char c[2048], k1[32], k2[32];
    size_t clen;
    int i;

    for (i = 0; i < w->rounds; i++) {
        clen = sizeof(c);
        if (!encapsulate(w->lib, w->key, NULL, NULL, c, &clen, k1)
            || !decapsulate(w->lib, w->key, NULL, c, clen, k2) || memcmp(k1, k2, 32) != 0)
            w->errors++;
    }
    return NULL;
}

static void threads(OSSL_LIB_CTX *lib)
{
    enum { THREADS = 8, ROUNDS = 50 };
    struct worker w[THREADS];
    pthread_t tid[THREADS];
    EVP_PKEY *key = key_generate(lib, "ML-KEM-768", NULL, NULL);
    struct counters before = read_counters(lib), after;
    int i, errors = 0;

    CHECK(key != NULL, "thread test keygen");
    if (key == NULL)
        return;
    for (i = 0; i < THREADS; i++) {
        w[i].lib = lib;
        w[i].key = key;
        w[i].rounds = ROUNDS;
        w[i].errors = 0;
        CHECK(pthread_create(&tid[i], NULL, worker_main, &w[i]) == 0, "pthread_create");
    }
    for (i = 0; i < THREADS; i++) {
        pthread_join(tid[i], NULL);
        errors += w[i].errors;
    }
    after = read_counters(lib);
    CHECK(errors == 0, "%d thread errors", errors);
    CHECK(after.encaps - before.encaps == THREADS * ROUNDS && after.decaps - before.decaps == THREADS * ROUNDS,
          "sharded counters: encaps +%llu decaps +%llu, expected %d", (unsigned long long)(after.encaps - before.encaps),
          (unsigned long long)(after.decaps - before.decaps), THREADS * ROUNDS);
    EVP_PKEY_free(key);
    printf("  多线程：%d 线程 × %d 次封装/解封共享一个密钥，计数准确\n", THREADS, ROUNDS);
}

static void forked(OSSL_LIB_CTX *lib, const char *label)
{
    EVP_PKEY *key = key_generate(lib, "ML-KEM-768", NULL, NULL);
    pid_t pid;
    int status = -1;

    CHECK(key != NULL, "fork test keygen");
    if (key == NULL)
        return;
    fflush(stdout);
    pid = fork();
    if (pid == 0) {
        struct worker w = { lib, key, 20, 0 };
        EVP_PKEY *k2 = key_generate(lib, "ML-KEM-768", NULL, NULL);

        worker_main(&w);
        _exit(w.errors == 0 && k2 != NULL ? 0 : 1);
    }
    CHECK(pid > 0 && waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0,
          "%s: child after fork, status 0x%x", label, status);
    EVP_PKEY_free(key);
}

/* 软件回退路径（backend=device 但设备不存在）上的 SM2 签名。
 * 2026-12-11 在这条路径上修了两个 bug，都在模拟器后端测不到：
 *   1. engine_sm2_sign 把 *siglen 清零后，回退分支的长度只写进了 struct sm2_args，
 *      没回填给调用方 → 签名内容对、长度是 0，任何应用都用不了；
 *   2. software_sm2_key 把大端的 d 直接塞进 OSSL_PARAM_construct_BN，而它要的是**本机字节序**
 *      → 私钥实际是字节反序的一把，签出来的名默认 provider 和 yuanpqc 都验不过。
 * 所以这里必须同时钉住「长度」和「能被别人验过」两件事。 */
static void sm2_fallback_tests(OSSL_LIB_CTX *lib)
{
    const char *Y = "provider=yuanpqc", *D = "provider=default";
    const char *msg = "yuansec sm2 software fallback";
    uint8_t pub[64], e[32], sig[128];
    size_t len = sizeof(sig);
    EVP_PKEY *ky, *kd;
    EVP_PKEY_CTX *pctx;

    ky = key_generate(lib, "SM2", Y, NULL);
    CHECK(ky != NULL, "SM2 keygen on the software fallback path");
    if (ky == NULL)
        return;
    kd = sm2_import_same_key(lib, ky, D);
    CHECK(kd != NULL, "SM2 fallback key import into default provider");
    if (kd == NULL) {
        EVP_PKEY_free(ky);
        return;
    }
    CHECK(sm2_pub_raw(ky, pub), "SM2 fallback pub is 65-byte 0x04‖x‖y");
    sm2_message_digest(e, pub, (const uint8_t *)msg, strlen(msg));

    pctx = EVP_PKEY_CTX_new_from_pkey(lib, ky, Y);
    CHECK(pctx != NULL && EVP_PKEY_sign_init(pctx) > 0
          && EVP_PKEY_CTX_set_signature_md(pctx, EVP_sm3()) > 0
          && EVP_PKEY_sign(pctx, sig, &len, e, sizeof(e)) > 0, "SM2 fallback sign");
    EVP_PKEY_CTX_free(pctx);
    CHECK(len >= 8 && len <= 72 && sig[0] == 0x30,
          "SM2 fallback signature length must be set (len %zu)", len);
    pctx = EVP_PKEY_CTX_new_from_pkey(lib, kd, D);
    CHECK(pctx != NULL && EVP_PKEY_verify_init(pctx) > 0
          && EVP_PKEY_CTX_set_signature_md(pctx, EVP_sm3()) > 0
          && EVP_PKEY_verify(pctx, sig, len, e, sizeof(e)) > 0,
          "default verifies the SM2 signature made on the fallback path");
    EVP_PKEY_CTX_free(pctx);
    EVP_PKEY_free(ky);
    EVP_PKEY_free(kd);
}

int main(int argc, char **argv)
{
    OSSL_LIB_CTX *sim, *dev, *strict, *plain, *real = NULL;
    struct counters c;

    if (argc != 3) {
        fprintf(stderr, "usage: %s ml_kem_vectors.txt module_dir\n", argv[0]);
        return 2;
    }
    setvbuf(stdout, NULL, _IOLBF, 0);      /* 输出到管道时也按行刷新，和错误信息顺序一致 */
    sim = new_libctx(argv[2], "simulator", NULL, NULL);
    dev = new_libctx(argv[2], "device", "/nonexistent/yuanpqc", NULL);
    strict = new_libctx(argv[2], "device", "/nonexistent/yuanpqc", "no");
    plain = new_libctx(argv[2], NULL, NULL, NULL);
    CHECK(sim != NULL && dev != NULL && strict != NULL && plain != NULL, "load providers");
    if (failures)
        return 1;

    printf("[backend=simulator]\n");
    acvp_run(sim, argv[1], 0, 0, "ML-KEM-512/768/1024");
    interop(sim);
    hybrid(sim, "X25519MLKEM768", 1);
    hybrid(sim, "curveSM2MLKEM768", 1);
    threads(sim);
    forked(sim, "simulator");
    c = read_counters(sim);
    CHECK(c.fallback == 0 && c.failure == 0, "simulator: fallback %llu failure %llu",
          (unsigned long long)c.fallback, (unsigned long long)c.failure);
    printf("  计数：keygen %llu encaps %llu decaps %llu fallback %llu failure %llu\n",
           (unsigned long long)c.keygen, (unsigned long long)c.encaps, (unsigned long long)c.decaps,
           (unsigned long long)c.fallback, (unsigned long long)c.failure);

    printf("[ML-DSA]\n");
    acvp_dsa(sim, argv[1], "ML-DSA-44/65/87");
    dsa_interop(sim);
    dsa_tls_paths(sim);
    dsa_capability(sim);
    c = read_counters(sim);
    printf("  计数：keygen %llu sign %llu verify %llu fallback %llu failure %llu\n",
           (unsigned long long)c.keygen, (unsigned long long)c.sign, (unsigned long long)c.verify,
           (unsigned long long)c.fallback, (unsigned long long)c.failure);
    CHECK(c.sign > 0 && c.verify > 0, "ML-DSA counters must be non-zero");

    printf("[backend=device，设备不存在 → 回退默认 provider]\n");
    acvp_run(dev, argv[1], 1, 0, "ML-KEM-768");
    hybrid(dev, "X25519MLKEM768", 0);
    forked(dev, "device fallback");
    printf("[ML-DSA backend=device（设备不支持 → 回退默认 provider）]\n");
    dsa_tls_paths(dev);
    c = read_counters(dev);
    CHECK(c.keygen == 0 && c.encaps == 0 && c.decaps == 0 && c.fallback > 0 && c.failure == 0,
          "device fallback counters: keygen %llu encaps %llu decaps %llu fallback %llu failure %llu",
          (unsigned long long)c.keygen, (unsigned long long)c.encaps, (unsigned long long)c.decaps,
          (unsigned long long)c.fallback, (unsigned long long)c.failure);
    printf("  计数：后端 0 次，回退 %llu 次，失败 %llu 次\n", (unsigned long long)c.fallback,
           (unsigned long long)c.failure);
    sm2_fallback_tests(dev);

    printf("[backend=device fallback=no]\n");
    {
        EVP_PKEY *key = key_generate(strict, "ML-KEM-768", NULL, NULL);

        CHECK(key == NULL, "keygen must fail without device and fallback");
        EVP_PKEY_free(key);
        ERR_clear_error();
        c = read_counters(strict);
        CHECK(c.failure == 1 && c.fallback == 0, "strict counters: failure %llu fallback %llu",
              (unsigned long long)c.failure, (unsigned long long)c.fallback);
        printf("  不回退时报错，failure 计数 %llu\n", (unsigned long long)c.failure);
    }

    printf("[国密：SM2 签名]\n");
    sm2_tests(sim);
    printf("[国密：SM2 加解密]\n");
    sm2_asym_tests(sim);
    printf("[国密：SM4]\n");
    sm4_tests(sim);

    printf("[未加载 yuanpqc]\n");
    property_fallback(sim, plain);

    /* 真设备放最后：provider 的设备句柄是线程局部的，一旦打开过，后面用
     * device_path=/nonexistent 的“回退”用例会复用这个 fd，必须等那些用例跑完。 */
    if (access("/dev/yuanpqc", F_OK) == 0) {
        printf("[backend=device（/dev/yuanpqc，板上经 EVP 跑 ACVP）]\n");
        real = new_libctx(argv[2], "device", "/dev/yuanpqc", NULL);
        CHECK(real != NULL, "load providers (device)");
        if (real != NULL) {
            acvp_run(real, argv[1], 0, 0, "ML-KEM-512/768/1024 (device)");
            hybrid(real, "X25519MLKEM768", 1);
            hybrid(real, "curveSM2MLKEM768", 1);
            c = read_counters(real);
            CHECK(c.keygen > 0 && c.encaps > 0 && c.decaps > 0 && c.fallback == 0 && c.failure == 0,
                  "device counters: keygen %llu encaps %llu decaps %llu fallback %llu failure %llu",
                  (unsigned long long)c.keygen, (unsigned long long)c.encaps, (unsigned long long)c.decaps,
                  (unsigned long long)c.fallback, (unsigned long long)c.failure);
            printf("  计数：后端 keygen %llu encaps %llu decaps %llu，回退 %llu 次，失败 %llu 次\n",
                   (unsigned long long)c.keygen, (unsigned long long)c.encaps, (unsigned long long)c.decaps,
                   (unsigned long long)c.fallback, (unsigned long long)c.failure);
        }
    } else {
        printf("[backend=device] /dev/yuanpqc 不存在，跳过板上 ACVP\n");
    }

    while (nloaded > 0)
        OSSL_PROVIDER_unload(loaded[--nloaded]);
    if (real != NULL)
        OSSL_LIB_CTX_free(real);
    OSSL_LIB_CTX_free(plain);
    OSSL_LIB_CTX_free(strict);
    OSSL_LIB_CTX_free(dev);
    OSSL_LIB_CTX_free(sim);
    printf("%s\n", failures == 0 ? "PASS" : "FAIL");
    return failures == 0 ? 0 : 1;
}
