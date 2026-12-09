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
    uint64_t keygen, encaps, decaps, fallback, failure;
};

static struct counters read_counters(OSSL_LIB_CTX *lib)
{
    struct counters c = { 0, 0, 0, 0, 0 };
    OSSL_PROVIDER *prov = OSSL_PROVIDER_load(lib, "yuanpqc");    /* 已加载时只增加引用 */
    OSSL_PARAM params[] = {
        OSSL_PARAM_uint64("yuanpqc.keygen", &c.keygen),
        OSSL_PARAM_uint64("yuanpqc.encaps", &c.encaps),
        OSSL_PARAM_uint64("yuanpqc.decaps", &c.decaps),
        OSSL_PARAM_uint64("yuanpqc.fallback", &c.fallback),
        OSSL_PARAM_uint64("yuanpqc.failure", &c.failure),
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
    if (n < 5 || (only_768 && strcmp(f[1], "ML-KEM-768") != 0))
        return;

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

int main(int argc, char **argv)
{
    OSSL_LIB_CTX *sim, *dev, *strict, *plain;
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

    printf("[backend=device，设备不存在 → 回退默认 provider]\n");
    acvp_run(dev, argv[1], 1, 0, "ML-KEM-768");
    hybrid(dev, "X25519MLKEM768", 0);
    forked(dev, "device fallback");
    c = read_counters(dev);
    CHECK(c.keygen == 0 && c.encaps == 0 && c.decaps == 0 && c.fallback > 0 && c.failure == 0,
          "device fallback counters: keygen %llu encaps %llu decaps %llu fallback %llu failure %llu",
          (unsigned long long)c.keygen, (unsigned long long)c.encaps, (unsigned long long)c.decaps,
          (unsigned long long)c.fallback, (unsigned long long)c.failure);
    printf("  计数：后端 0 次，回退 %llu 次，失败 %llu 次\n", (unsigned long long)c.fallback,
           (unsigned long long)c.failure);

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

    printf("[未加载 yuanpqc]\n");
    property_fallback(sim, plain);

    while (nloaded > 0)
        OSSL_PROVIDER_unload(loaded[--nloaded]);
    OSSL_LIB_CTX_free(plain);
    OSSL_LIB_CTX_free(strict);
    OSSL_LIB_CTX_free(dev);
    OSSL_LIB_CTX_free(sim);
    printf("%s\n", failures == 0 ? "PASS" : "FAIL");
    return failures == 0 ? 0 : 1;
}
