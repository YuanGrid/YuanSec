/*
 * ML-KEM keymgmt：密钥生成、导入导出、编码公钥
 *
 * 参数名和行为照搬默认 provider（Tongsuo providers/implementations/keymgmt/ml_kem_kmgmt.c），
 * 这样密钥可以在两个 provider 之间 export → import，PEM/DER 解析和混合组继续用默认 provider 的实现。
 * 输入检查（FIPS 203 §7.2 ek 模数检查、§7.3 dk 哈希检查）在这里做，引擎不做（研究文档 §5.4）。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#include <string.h>
#include <openssl/core_dispatch.h>
#include <openssl/core_names.h>
#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/param_build.h>
#include <openssl/params.h>
#include <openssl/proverr.h>
#include <openssl/rand.h>
#include "device_request.h"
#include "provider_internal.h"

#define SEED_BYTES      YPQC_ML_KEM_SEED_BYTES
#define RANDOM_BYTES    YPQC_ML_KEM_RANDOM_BYTES
#define SECRET_BYTES    YPQC_ML_KEM_SECRET_BYTES

enum { PCT_NONE, PCT_RANDOM, PCT_FIXED };

static const int minimal_selection = OSSL_KEYMGMT_SELECT_DOMAIN_PARAMETERS | OSSL_KEYMGMT_SELECT_PRIVATE_KEY;

/* ---------- 密钥对象 ---------- */

static struct kem_key *key_new(struct provider_ctx *ctx, unsigned int alg, const char *propq)
{
    struct kem_key *key = OPENSSL_zalloc(sizeof(*key));

    if (key == NULL)
        return NULL;
    key->provctx = ctx;
    key->params = kem_params_for(alg);
    key->retain_seed = ctx->retain_seed;
    key->prefer_seed = ctx->prefer_seed;
    key->import_pct = ctx->import_pct;
    if (propq != NULL && (key->propq = OPENSSL_strdup(propq)) == NULL) {
        OPENSSL_free(key);
        return NULL;
    }
    return key;
}

static void key_reset(struct kem_key *key)
{
    OPENSSL_secure_clear_free(key->dk, key->params->dk_bytes);
    OPENSSL_secure_clear_free(key->seed, SEED_BYTES);
    key->dk = NULL;
    key->seed = NULL;
    key->have_pub = key->have_prv = key->have_seed = 0;
}

static void key_free(void *vkey)
{
    struct kem_key *key = vkey;

    if (key == NULL)
        return;
    key_reset(key);
    OPENSSL_free(key->propq);
    OPENSSL_free(key);
}

static int key_alloc_private(struct kem_key *key)
{
    if (key->dk == NULL)
        key->dk = OPENSSL_secure_zalloc(key->params->dk_bytes);
    return key->dk != NULL;
}

static int key_store_seed(struct kem_key *key, const uint8_t seed[SEED_BYTES])
{
    if (!key->retain_seed)
        return 1;
    if (key->seed == NULL && (key->seed = OPENSSL_secure_malloc(SEED_BYTES)) == NULL)
        return 0;
    memcpy(key->seed, seed, SEED_BYTES);
    key->have_seed = 1;
    return 1;
}

/* KeyGen_internal(d, z)：经后端（或回退）生成密钥对 */
static int key_from_seed(struct kem_key *key, const uint8_t seed[SEED_BYTES])
{
    if (!key_alloc_private(key)
        || !engine_keygen(key->provctx, key->params, seed, key->ek, key->dk)
        || !key_store_seed(key, seed)) {
        key_reset(key);
        return 0;
    }
    key->have_pub = key->have_prv = 1;
    return 1;
}

static int key_parse_public(struct kem_key *key, const uint8_t *ek)
{
    if (!kem_check_encaps_key(key->params, ek)) {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_KEY, "%s invalid public 't' vector", key->params->name);
        return 0;
    }
    memcpy(key->ek, ek, key->params->ek_bytes);
    key->have_pub = 1;
    return 1;
}

static int key_parse_private(struct kem_key *key, const uint8_t *dk)
{
    const struct kem_params *p = key->params;
    size_t pke = 384 * p->k;

    if (!kem_check_vector(p, dk)) {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_KEY, "%s invalid private 's' vector", p->name);
        return 0;
    }
    if (!kem_check_encaps_key(p, dk + pke)) {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_KEY, "%s invalid public 't' vector", p->name);
        return 0;
    }
    if (!kem_check_decaps_key(p, dk)) {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_KEY, "%s public key hash mismatch", p->name);
        return 0;
    }
    if (!key_alloc_private(key))
        return 0;
    memcpy(key->dk, dk, p->dk_bytes);
    memcpy(key->ek, dk + pke, p->ek_bytes);
    key->have_pub = key->have_prv = 1;
    return 1;
}

/* 配对测试：用公钥封装、私钥解封，共享密钥必须一致 */
static int pairwise_test(struct kem_key *key, int type)
{
    const struct kem_params *p = key->params;
    uint8_t m[RANDOM_BYTES], c[KEM_MAX_CT_BYTES], k1[SECRET_BYTES], k2[SECRET_BYTES];
    int ok;

    if (!key->have_pub || !key->have_prv || type == PCT_NONE)
        return 1;
    if (type == PCT_RANDOM) {
        if (RAND_bytes_ex(key->provctx->libctx, m, sizeof(m), p->security_bits) <= 0)
            return 0;
    } else {
        memset(m, 0125, sizeof(m));
    }
    ok = engine_encaps(key->provctx, p, key->ek, m, c, k1)
         && engine_decaps(key->provctx, p, key->dk, c, k2)
         && CRYPTO_memcmp(k1, k2, sizeof(k1)) == 0;
    OPENSSL_cleanse(m, sizeof(m));
    OPENSSL_cleanse(k1, sizeof(k1));
    OPENSSL_cleanse(k2, sizeof(k2));
    if (!ok)
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_KEY,
                       "public part of %s private key fails to match private", p->name);
    return ok;
}

/* ---------- import / export ---------- */

static int octet_param(const OSSL_PARAM params[], const char *name, const void **data, size_t *len)
{
    const OSSL_PARAM *p = OSSL_PARAM_locate_const(params, name);

    *data = NULL;
    *len = 0;
    return p == NULL || OSSL_PARAM_get_octet_string_ptr(p, data, len) == 1;
}

static int key_fromdata(struct kem_key *key, const OSSL_PARAM params[], int include_private)
{
    const struct kem_params *p = key->params;
    const void *pubenc = NULL, *prvenc = NULL, *seedenc = NULL;
    size_t publen = 0, prvlen = 0, seedlen = 0;

    /* 有密钥材料的对象不可修改 */
    if (key->have_pub)
        return 0;

    if (include_private) {
        if (!octet_param(params, OSSL_PKEY_PARAM_ML_KEM_SEED, &seedenc, &seedlen))
            return 0;
        if (seedlen != 0 && seedlen != SEED_BYTES) {
            ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_SEED_LENGTH);
            return 0;
        }
        if (!octet_param(params, OSSL_PKEY_PARAM_PRIV_KEY, &prvenc, &prvlen))
            return 0;
        if (prvlen != 0 && prvlen != p->dk_bytes) {
            ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_KEY_LENGTH);
            return 0;
        }
    }
    if (!octet_param(params, OSSL_PKEY_PARAM_PUB_KEY, &pubenc, &publen))
        return 0;
    if (publen != 0 && publen != p->ek_bytes) {
        ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_KEY_LENGTH);
        return 0;
    }
    if (seedlen == 0 && publen == 0 && prvlen == 0) {
        ERR_raise(ERR_LIB_PROV, PROV_R_MISSING_KEY);
        return 0;
    }

    /* 同时给了公钥和私钥：公钥必须等于 dk 里嵌的 ek */
    if (publen > 0 && prvlen > 0
        && memcmp(pubenc, (const uint8_t *)prvenc + 384 * p->k, publen) != 0) {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_KEY, "explicit %s public key does not match private",
                       p->name);
        return 0;
    }

    if (seedlen != 0 && (prvlen == 0 || key->prefer_seed)) {
        /* 用种子重新生成；给了私钥时 z 和整个 dk 都要和种子一致 */
        if (prvlen != 0 && memcmp((const uint8_t *)seedenc + RANDOM_BYTES,
                                  (const uint8_t *)prvenc + p->dk_bytes - RANDOM_BYTES, RANDOM_BYTES) != 0) {
            ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_KEY,
                           "private %s key implicit rejection secret does not match seed", p->name);
            return 0;
        }
        if (!key_from_seed(key, seedenc))
            return 0;
        if (prvlen != 0 && CRYPTO_memcmp(key->dk, prvenc, prvlen) != 0) {
            ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_KEY, "explicit %s private key does not match seed",
                           p->name);
            key_reset(key);
            return 0;
        }
        return 1;
    }
    if (prvlen != 0)
        return key_parse_private(key, prvenc);
    return key_parse_public(key, pubenc);
}

static int key_import(void *vkey, int selection, const OSSL_PARAM params[])
{
    struct kem_key *key = vkey;
    int include_private, res;

    if (key == NULL || (selection & OSSL_KEYMGMT_SELECT_KEYPAIR) == 0)
        return 0;
    include_private = (selection & OSSL_KEYMGMT_SELECT_PRIVATE_KEY) != 0;
    res = key_fromdata(key, params, include_private);
    if (res > 0 && include_private && !pairwise_test(key, key->import_pct)) {
        key_reset(key);
        res = 0;
    }
    return res;
}

static int key_export(void *vkey, int selection, OSSL_CALLBACK *param_cb, void *cbarg)
{
    struct kem_key *key = vkey;
    const struct kem_params *p;
    OSSL_PARAM_BLD *bld;
    OSSL_PARAM *params = NULL;
    int ret = 0;

    if (key == NULL || (selection & OSSL_KEYMGMT_SELECT_KEYPAIR) == 0)
        return 0;
    if (!key->have_pub) {
        ERR_raise(ERR_LIB_PROV, PROV_R_MISSING_KEY);
        return 0;
    }
    p = key->params;
    if ((bld = OSSL_PARAM_BLD_new()) == NULL)
        return 0;
    if ((selection & OSSL_KEYMGMT_SELECT_PRIVATE_KEY) != 0) {
        if (key->have_seed
            && !OSSL_PARAM_BLD_push_octet_string(bld, OSSL_PKEY_PARAM_ML_KEM_SEED, key->seed, SEED_BYTES))
            goto end;
        if (key->have_prv
            && !OSSL_PARAM_BLD_push_octet_string(bld, OSSL_PKEY_PARAM_PRIV_KEY, key->dk, p->dk_bytes))
            goto end;
    }
    if ((selection & OSSL_KEYMGMT_SELECT_PUBLIC_KEY) != 0
        && !OSSL_PARAM_BLD_push_octet_string(bld, OSSL_PKEY_PARAM_PUB_KEY, key->ek, p->ek_bytes))
        goto end;
    if ((params = OSSL_PARAM_BLD_to_param(bld)) == NULL)
        goto end;
    ret = param_cb(params, cbarg);
end:
    OSSL_PARAM_free(params);       /* 安全堆里的部分由 OSSL_PARAM_free 清零释放 */
    OSSL_PARAM_BLD_free(bld);
    return ret;
}

static const OSSL_PARAM *key_imexport_types(int selection)
{
    static const OSSL_PARAM types[] = {
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_ML_KEM_SEED, NULL, 0),
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_PRIV_KEY, NULL, 0),
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_PUB_KEY, NULL, 0),
        OSSL_PARAM_END
    };

    return (selection & OSSL_KEYMGMT_SELECT_KEYPAIR) != 0 ? types : NULL;
}

/* ---------- has / match / validate / dup ---------- */

static int key_has(const void *vkey, int selection)
{
    const struct kem_key *key = vkey;

    if (key == NULL)
        return 0;
    switch (selection & OSSL_KEYMGMT_SELECT_KEYPAIR) {
    case 0:
        return 1;
    case OSSL_KEYMGMT_SELECT_PUBLIC_KEY:
        return key->have_pub;
    default:
        return key->have_prv;
    }
}

static int key_match(const void *vkey1, const void *vkey2, int selection)
{
    const struct kem_key *k1 = vkey1, *k2 = vkey2;

    if ((selection & OSSL_KEYMGMT_SELECT_KEYPAIR) == 0)
        return 1;
    if (k1->params != k2->params)
        return 0;
    if (k1->have_pub && k2->have_pub)
        return memcmp(k1->ek, k2->ek, k1->params->ek_bytes) == 0;
    /* 只有一方有公钥：不匹配；都没有：视为相等（与默认 provider 一致） */
    return !(k1->have_pub ^ k2->have_pub);
}

static int key_validate(const void *vkey, int selection, int checktype)
{
    struct kem_key *key = (struct kem_key *)vkey;

    (void)checktype;
    if (!key_has(key, selection))
        return 0;
    if ((selection & OSSL_KEYMGMT_SELECT_KEYPAIR) == OSSL_KEYMGMT_SELECT_KEYPAIR)
        return pairwise_test(key, PCT_RANDOM);
    return 1;
}

static void *key_dup(const void *vkey, int selection)
{
    const struct kem_key *key = vkey;
    struct kem_key *ret;

    if (key == NULL || (ret = key_new(key->provctx, key->params->alg, key->propq)) == NULL)
        return NULL;
    ret->retain_seed = key->retain_seed;
    ret->prefer_seed = key->prefer_seed;
    ret->import_pct = key->import_pct;
    if (!key->have_pub)
        selection = 0;
    else if (!key->have_prv)
        selection &= ~OSSL_KEYMGMT_SELECT_PRIVATE_KEY;

    if ((selection & OSSL_KEYMGMT_SELECT_KEYPAIR) != 0) {
        memcpy(ret->ek, key->ek, key->params->ek_bytes);
        ret->have_pub = 1;
    }
    if ((selection & OSSL_KEYMGMT_SELECT_PRIVATE_KEY) != 0) {
        /* 私钥连同种子一起复制 */
        if (!key_alloc_private(ret)
            || (key->have_seed && (ret->seed = OPENSSL_secure_malloc(SEED_BYTES)) == NULL)) {
            key_free(ret);
            return NULL;
        }
        memcpy(ret->dk, key->dk, key->params->dk_bytes);
        ret->have_prv = 1;
        if (key->have_seed) {
            memcpy(ret->seed, key->seed, SEED_BYTES);
            ret->have_seed = 1;
        }
    }
    return ret;
}

/* ---------- get / set params ---------- */

static const OSSL_PARAM *key_gettable_params(void *provctx)
{
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_int(OSSL_PKEY_PARAM_BITS, NULL),
        OSSL_PARAM_int(OSSL_PKEY_PARAM_SECURITY_BITS, NULL),
        OSSL_PARAM_int(OSSL_PKEY_PARAM_MAX_SIZE, NULL),
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_ML_KEM_SEED, NULL, 0),
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_PRIV_KEY, NULL, 0),
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_PUB_KEY, NULL, 0),
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_ENCODED_PUBLIC_KEY, NULL, 0),
        OSSL_PARAM_END
    };

    (void)provctx;
    return params;
}

/* 八位串参数：data 为 NULL 时只回填长度（与默认 provider 一致） */
static int set_octets(OSSL_PARAM *p, const void *data, size_t len)
{
    if (p->data_type != OSSL_PARAM_OCTET_STRING)
        return 0;
    p->return_size = len;
    if (p->data == NULL)
        return 1;
    if (p->data_size < len)
        return 0;
    memcpy(p->data, data, len);
    return 1;
}

static int key_get_params(void *vkey, OSSL_PARAM params[])
{
    struct kem_key *key = vkey;
    const struct kem_params *kp = key->params;
    OSSL_PARAM *p;

    if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_BITS)) != NULL && !OSSL_PARAM_set_int(p, (int)kp->bits))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_SECURITY_BITS)) != NULL
        && !OSSL_PARAM_set_int(p, (int)kp->security_bits))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_MAX_SIZE)) != NULL
        && !OSSL_PARAM_set_int(p, (int)kp->ct_bytes))
        return 0;
    if (key->have_pub) {
        if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_PUB_KEY)) != NULL
            && !set_octets(p, key->ek, kp->ek_bytes))
            return 0;
        if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_ENCODED_PUBLIC_KEY)) != NULL
            && !set_octets(p, key->ek, kp->ek_bytes))
            return 0;
    }
    if (key->have_prv && (p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_PRIV_KEY)) != NULL
        && !set_octets(p, key->dk, kp->dk_bytes))
        return 0;
    if (key->have_seed && (p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_ML_KEM_SEED)) != NULL
        && !set_octets(p, key->seed, SEED_BYTES))
        return 0;
    return 1;
}

static const OSSL_PARAM *key_settable_params(void *provctx)
{
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_ENCODED_PUBLIC_KEY, NULL, 0),
        OSSL_PARAM_END
    };

    (void)provctx;
    return params;
}

/* TLS 收到对端 key share 时经 EVP_PKEY_set1_encoded_public_key() 走到这里 */
static int key_set_params(void *vkey, const OSSL_PARAM params[])
{
    struct kem_key *key = vkey;
    const OSSL_PARAM *p;
    const void *pubenc = NULL;
    size_t publen = 0;

    if (params == NULL || params->key == NULL)
        return 1;
    p = OSSL_PARAM_locate_const(params, OSSL_PKEY_PARAM_ENCODED_PUBLIC_KEY);
    if (p == NULL)
        return 1;
    if (OSSL_PARAM_get_octet_string_ptr(p, &pubenc, &publen) != 1 || publen != key->params->ek_bytes) {
        ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_KEY);
        return 0;
    }
    if (key->have_pub) {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_OPERATION_NOT_SUPPORTED_FOR_THIS_KEYTYPE,
                       "ML-KEM keys cannot be mutated");
        return 0;
    }
    return key_parse_public(key, pubenc);
}

/* ---------- 密钥生成 ---------- */

struct gen_ctx {
    struct provider_ctx *provctx;
    unsigned int alg;
    int selection;
    char *propq;
    uint8_t seed[SEED_BYTES];
    int have_seed;
};

static int gen_set_params(void *vgctx, const OSSL_PARAM params[])
{
    struct gen_ctx *gctx = vgctx;
    const OSSL_PARAM *p;

    if (gctx == NULL)
        return 0;
    if (params == NULL || params->key == NULL)
        return 1;
    if ((p = OSSL_PARAM_locate_const(params, OSSL_PKEY_PARAM_PROPERTIES)) != NULL) {
        if (p->data_type != OSSL_PARAM_UTF8_STRING)
            return 0;
        OPENSSL_free(gctx->propq);
        if ((gctx->propq = OPENSSL_strdup(p->data)) == NULL)
            return 0;
    }
    if ((p = OSSL_PARAM_locate_const(params, OSSL_PKEY_PARAM_ML_KEM_SEED)) != NULL) {
        void *buf = gctx->seed;
        size_t len = 0;

        if (OSSL_PARAM_get_octet_string(p, &buf, SEED_BYTES, &len) && len == SEED_BYTES) {
            gctx->have_seed = 1;
            return 1;
        }
        ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_SEED_LENGTH);
        OPENSSL_cleanse(gctx->seed, SEED_BYTES);
        gctx->have_seed = 0;
        return 0;
    }
    return 1;
}

static void gen_cleanup(void *vgctx)
{
    struct gen_ctx *gctx = vgctx;

    if (gctx == NULL)
        return;
    OPENSSL_free(gctx->propq);
    OPENSSL_clear_free(gctx, sizeof(*gctx));
}

static void *gen_init(void *provctx, int selection, const OSSL_PARAM params[], unsigned int alg)
{
    struct gen_ctx *gctx;

    /* 只能生成私钥（连带公钥） */
    if ((selection & minimal_selection) == 0 || (gctx = OPENSSL_zalloc(sizeof(*gctx))) == NULL)
        return NULL;
    gctx->provctx = provctx;
    gctx->alg = alg;
    gctx->selection = selection;
    if (gen_set_params(gctx, params))
        return gctx;
    gen_cleanup(gctx);
    return NULL;
}

static const OSSL_PARAM *gen_settable_params(void *vgctx, void *provctx)
{
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_ML_KEM_SEED, NULL, 0),
        OSSL_PARAM_END
    };

    (void)vgctx;
    (void)provctx;
    return params;
}

static void *gen_generate(void *vgctx, OSSL_CALLBACK *cb, void *cbarg)
{
    struct gen_ctx *gctx = vgctx;
    struct kem_key *key;
    int ok;

    (void)cb;
    (void)cbarg;
    if (gctx == NULL
        || (gctx->selection & OSSL_KEYMGMT_SELECT_KEYPAIR) == OSSL_KEYMGMT_SELECT_PUBLIC_KEY)
        return NULL;
    if ((key = key_new(gctx->provctx, gctx->alg, gctx->propq)) == NULL)
        return NULL;
    if ((gctx->selection & OSSL_KEYMGMT_SELECT_KEYPAIR) == 0)
        return key;

    /* d‖z：调用方给了种子就用它（只用一次），否则从主机 DRBG 取 */
    if (!gctx->have_seed
        && RAND_priv_bytes_ex(gctx->provctx->libctx, gctx->seed, SEED_BYTES, key->params->security_bits) <= 0) {
        key_free(key);
        return NULL;
    }
    ok = key_from_seed(key, gctx->seed);
    OPENSSL_cleanse(gctx->seed, SEED_BYTES);
    gctx->have_seed = 0;
    if (ok)
        return key;
    key_free(key);
    return NULL;
}

/* ---------- 分发表 ---------- */

#define KEYMGMT_VARIANT(bits)                                                                   \
    static void *ml_kem_##bits##_new(void *provctx)                                             \
    {                                                                                           \
        return key_new(provctx, YPQC_ALG_ML_KEM_##bits, NULL);                                  \
    }                                                                                           \
    static void *ml_kem_##bits##_gen_init(void *provctx, int selection, const OSSL_PARAM params[]) \
    {                                                                                           \
        return gen_init(provctx, selection, params, YPQC_ALG_ML_KEM_##bits);                   \
    }                                                                                           \
    const OSSL_DISPATCH ml_kem_##bits##_keymgmt_functions[] = {                                 \
        { OSSL_FUNC_KEYMGMT_NEW, (void (*)(void))ml_kem_##bits##_new },                         \
        { OSSL_FUNC_KEYMGMT_FREE, (void (*)(void))key_free },                                   \
        { OSSL_FUNC_KEYMGMT_GET_PARAMS, (void (*)(void))key_get_params },                       \
        { OSSL_FUNC_KEYMGMT_GETTABLE_PARAMS, (void (*)(void))key_gettable_params },             \
        { OSSL_FUNC_KEYMGMT_SET_PARAMS, (void (*)(void))key_set_params },                       \
        { OSSL_FUNC_KEYMGMT_SETTABLE_PARAMS, (void (*)(void))key_settable_params },             \
        { OSSL_FUNC_KEYMGMT_HAS, (void (*)(void))key_has },                                     \
        { OSSL_FUNC_KEYMGMT_MATCH, (void (*)(void))key_match },                                 \
        { OSSL_FUNC_KEYMGMT_VALIDATE, (void (*)(void))key_validate },                           \
        { OSSL_FUNC_KEYMGMT_GEN_INIT, (void (*)(void))ml_kem_##bits##_gen_init },               \
        { OSSL_FUNC_KEYMGMT_GEN_SET_PARAMS, (void (*)(void))gen_set_params },                   \
        { OSSL_FUNC_KEYMGMT_GEN_SETTABLE_PARAMS, (void (*)(void))gen_settable_params },         \
        { OSSL_FUNC_KEYMGMT_GEN, (void (*)(void))gen_generate },                                \
        { OSSL_FUNC_KEYMGMT_GEN_CLEANUP, (void (*)(void))gen_cleanup },                         \
        { OSSL_FUNC_KEYMGMT_DUP, (void (*)(void))key_dup },                                     \
        { OSSL_FUNC_KEYMGMT_IMPORT, (void (*)(void))key_import },                               \
        { OSSL_FUNC_KEYMGMT_IMPORT_TYPES, (void (*)(void))key_imexport_types },                 \
        { OSSL_FUNC_KEYMGMT_EXPORT, (void (*)(void))key_export },                               \
        { OSSL_FUNC_KEYMGMT_EXPORT_TYPES, (void (*)(void))key_imexport_types },                 \
        OSSL_DISPATCH_END                                                                       \
    }

KEYMGMT_VARIANT(512);
KEYMGMT_VARIANT(768);
KEYMGMT_VARIANT(1024);
