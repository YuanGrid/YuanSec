/*
 * ML-DSA keymgmt：密钥生成、导入导出、参数查询
 *
 * 参数名和行为照搬默认 provider（Tongsuo providers/implementations/keymgmt/ml_dsa_kmgmt.c），
 * 密钥可以在两个 provider 之间 export → import，PEM / DER 的编解码继续用默认 provider 的实现：
 *   seed（32 字节 ξ）、pub（pk）、priv（sk）三个八位串参数；mandatory-digest 返回空串，
 *   这样 EVP_DigestSign 那条老接口可以用 md = NULL 走通（TLS 1.3 的 CertificateVerify 就是这样调的）。
 * 输入检查在主机侧做：私钥导入时从 s1 / s2 重算 pk（顺带校验 tr），不做引擎侧的额外约定（研究文档 §5.4）。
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
#include "sponge_function.h"

#define DSA_SEED_BYTES  YPQC_ML_DSA_SEED_BYTES
#define DSA_TR_BYTES    YPQC_ML_DSA_TR_BYTES

static const int minimal_selection = OSSL_KEYMGMT_SELECT_DOMAIN_PARAMETERS | OSSL_KEYMGMT_SELECT_PRIVATE_KEY;

/* ---------- 密钥对象 ---------- */

struct dsa_key *dsa_key_new(struct provider_ctx *ctx, unsigned int alg, const char *propq)
{
    struct dsa_key *key = OPENSSL_zalloc(sizeof(*key));

    if (key == NULL)
        return NULL;
    key->provctx = ctx;
    key->params = dsa_params_for(alg);
    key->prefer_seed = ctx->prefer_seed;
    if (propq != NULL && (key->propq = OPENSSL_strdup(propq)) == NULL) {
        OPENSSL_free(key);
        return NULL;
    }
    return key;
}

static void dsa_key_reset(struct dsa_key *key)
{
    OPENSSL_secure_clear_free(key->sk, key->params->sk_bytes);
    key->sk = NULL;
    key->have_pub = key->have_prv = key->have_seed = 0;
    memset(key->tr, 0, sizeof(key->tr));
    memset(key->seed, 0, sizeof(key->seed));
}

void dsa_key_free(void *vkey)
{
    struct dsa_key *key = vkey;

    if (key == NULL)
        return;
    dsa_key_reset(key);
    OPENSSL_free(key->propq);
    OPENSSL_free(key);
}

static int dsa_key_alloc_private(struct dsa_key *key)
{
    if (key->sk == NULL)
        key->sk = OPENSSL_secure_zalloc(key->params->sk_bytes);
    return key->sk != NULL;
}

/* pk 变了就重算 tr（tr = SHAKE256(pk, 64)）；所有设置公钥的路径都从这里走 */
static void dsa_set_public(struct dsa_key *key, const uint8_t *pk)
{
    memcpy(key->pk, pk, key->params->pk_bytes);
    shake256(key->tr, DSA_TR_BYTES, pk, key->params->pk_bytes);
    key->have_pub = 1;
}

/* KeyGen_internal(ξ)：经后端（或回退）生成密钥对 */
static int dsa_key_from_seed(struct dsa_key *key, const uint8_t seed[DSA_SEED_BYTES])
{
    if (!dsa_key_alloc_private(key)
        || !engine_dsa_keygen(key->provctx, key->params, seed, key->pk, key->sk)) {
        dsa_key_reset(key);
        return 0;
    }
    shake256(key->tr, DSA_TR_BYTES, key->pk, key->params->pk_bytes);
    memcpy(key->seed, seed, DSA_SEED_BYTES);
    key->have_pub = key->have_prv = key->have_seed = 1;
    return 1;
}

/* 显式私钥：解出 s1 / s2 重算 pk，和 sk 里的 tr 比对（FIPS 204 §7.2 的一致性检查） */
static int dsa_parse_private(struct dsa_key *key, const uint8_t *sk)
{
    const struct dsa_params *p = key->params;
    uint8_t pk[YPQC_ML_DSA_MAX_PUB_BYTES], tr[DSA_TR_BYTES];

    if (!dsa_public_from_private(p, pk, sk)) {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_KEY, "%s invalid private key encoding", p->name);
        return 0;
    }
    shake256(tr, DSA_TR_BYTES, pk, p->pk_bytes);
    if (CRYPTO_memcmp(tr, sk + 64, DSA_TR_BYTES) != 0) {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_KEY, "%s private key does not match its public part",
                       p->name);
        return 0;
    }
    if (!dsa_key_alloc_private(key))
        return 0;
    memcpy(key->sk, sk, p->sk_bytes);
    key->have_prv = 1;
    dsa_set_public(key, pk);
    key->have_seed = 0;
    OPENSSL_cleanse(key->seed, sizeof(key->seed));
    return 1;
}

/* ---------- import / export ---------- */

static int octet_param(const OSSL_PARAM params[], const char *name, const void **data, size_t *len)
{
    const OSSL_PARAM *p = OSSL_PARAM_locate_const(params, name);

    *data = NULL;
    *len = 0;
    return p == NULL || OSSL_PARAM_get_octet_string_ptr(p, data, len) == 1;
}

static int dsa_key_fromdata(struct dsa_key *key, const OSSL_PARAM params[], int include_private)
{
    const struct dsa_params *p = key->params;
    const void *pubenc = NULL, *prvenc = NULL, *seedenc = NULL;
    size_t publen = 0, prvlen = 0, seedlen = 0;

    if (key->have_pub)
        return 0;                       /* 有密钥材料的对象不可修改 */

    if (include_private) {
        if (!octet_param(params, OSSL_PKEY_PARAM_ML_DSA_SEED, &seedenc, &seedlen))
            return 0;
        if (seedlen != 0 && seedlen != DSA_SEED_BYTES) {
            ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_SEED_LENGTH);
            return 0;
        }
        if (!octet_param(params, OSSL_PKEY_PARAM_PRIV_KEY, &prvenc, &prvlen))
            return 0;
        if (prvlen != 0 && prvlen != p->sk_bytes) {
            ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_KEY_LENGTH);
            return 0;
        }
    }
    if (!octet_param(params, OSSL_PKEY_PARAM_PUB_KEY, &pubenc, &publen))
        return 0;
    if (publen != 0 && publen != p->pk_bytes) {
        ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_KEY_LENGTH);
        return 0;
    }
    if (seedlen == 0 && publen == 0 && prvlen == 0) {
        ERR_raise(ERR_LIB_PROV, PROV_R_MISSING_KEY);
        return 0;
    }

    if (seedlen != 0 && (prvlen == 0 || key->prefer_seed)) {
        /* 用种子重新生成；给了私钥时整个 sk 都要和种子一致 */
        if (!dsa_key_from_seed(key, seedenc))
            return 0;
        if (prvlen != 0 && CRYPTO_memcmp(key->sk, prvenc, prvlen) != 0) {
            ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_KEY, "explicit %s private key does not match seed",
                           p->name);
            dsa_key_reset(key);
            return 0;
        }
    } else if (prvlen != 0) {
        if (!dsa_parse_private(key, prvenc))
            return 0;
    } else {
        dsa_set_public(key, pubenc);
    }

    /* 同时给了公钥和私钥：公钥必须等于算出来的那个 */
    if (publen != 0 && memcmp(key->pk, pubenc, publen) != 0) {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_KEY, "explicit %s public key does not match private",
                       p->name);
        dsa_key_reset(key);
        return 0;
    }
    return 1;
}

static int dsa_key_import(void *vkey, int selection, const OSSL_PARAM params[])
{
    struct dsa_key *key = vkey;

    if (key == NULL || (selection & OSSL_KEYMGMT_SELECT_KEYPAIR) == 0)
        return 0;
    return dsa_key_fromdata(key, params, (selection & OSSL_KEYMGMT_SELECT_PRIVATE_KEY) != 0);
}

static int dsa_key_export(void *vkey, int selection, OSSL_CALLBACK *param_cb, void *cbarg)
{
    struct dsa_key *key = vkey;
    const struct dsa_params *p;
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
            && !OSSL_PARAM_BLD_push_octet_string(bld, OSSL_PKEY_PARAM_ML_DSA_SEED, key->seed, DSA_SEED_BYTES))
            goto end;
        if (key->have_prv
            && !OSSL_PARAM_BLD_push_octet_string(bld, OSSL_PKEY_PARAM_PRIV_KEY, key->sk, p->sk_bytes))
            goto end;
    }
    if ((selection & OSSL_KEYMGMT_SELECT_PUBLIC_KEY) != 0
        && !OSSL_PARAM_BLD_push_octet_string(bld, OSSL_PKEY_PARAM_PUB_KEY, key->pk, p->pk_bytes))
        goto end;
    if ((params = OSSL_PARAM_BLD_to_param(bld)) == NULL)
        goto end;
    ret = param_cb(params, cbarg);
end:
    OSSL_PARAM_free(params);
    OSSL_PARAM_BLD_free(bld);
    return ret;
}

static const OSSL_PARAM *dsa_key_imexport_types(int selection)
{
    static const OSSL_PARAM types[] = {
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_ML_DSA_SEED, NULL, 0),
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_PRIV_KEY, NULL, 0),
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_PUB_KEY, NULL, 0),
        OSSL_PARAM_END
    };

    return (selection & OSSL_KEYMGMT_SELECT_KEYPAIR) != 0 ? types : NULL;
}

/* ---------- has / match / validate / dup ---------- */

static int dsa_key_has(const void *vkey, int selection)
{
    const struct dsa_key *key = vkey;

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

static int dsa_key_match(const void *vkey1, const void *vkey2, int selection)
{
    const struct dsa_key *k1 = vkey1, *k2 = vkey2;

    if ((selection & OSSL_KEYMGMT_SELECT_KEYPAIR) == 0)
        return 1;
    if (k1->params != k2->params)
        return 0;
    if (k1->have_pub && k2->have_pub)
        return memcmp(k1->pk, k2->pk, k1->params->pk_bytes) == 0;
    return !(k1->have_pub ^ k2->have_pub);
}

/* 配对检查：签一条固定消息再验回来（只在显式要求校验时做，签名运算比较贵） */
static int dsa_pairwise_test(struct dsa_key *key)
{
    static const uint8_t mu[YPQC_ML_DSA_MU_BYTES] = { 0 };
    const struct dsa_params *p = key->params;
    uint8_t sig[YPQC_ML_DSA_MAX_SIG_BYTES];
    int valid = 0, ok;

    ok = engine_dsa_sign(key->provctx, p, key->sk, mu, mu, sig)
         && engine_dsa_verify(key->provctx, p, key->pk, mu, sig, &valid) && valid;
    if (!ok)
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_KEY,
                       "public part of %s private key fails to match private", p->name);
    return ok;
}

static int dsa_key_validate(const void *vkey, int selection, int checktype)
{
    struct dsa_key *key = (struct dsa_key *)vkey;

    (void)checktype;
    if (!dsa_key_has(key, selection))
        return 0;
    if ((selection & OSSL_KEYMGMT_SELECT_KEYPAIR) == OSSL_KEYMGMT_SELECT_KEYPAIR)
        return dsa_pairwise_test(key);
    return 1;
}

static void *dsa_key_dup(const void *vkey, int selection)
{
    const struct dsa_key *key = vkey;
    struct dsa_key *ret;

    if (key == NULL || (ret = dsa_key_new(key->provctx, key->params->alg, key->propq)) == NULL)
        return NULL;
    ret->prefer_seed = key->prefer_seed;
    if (!key->have_pub)
        selection = 0;
    else if (!key->have_prv)
        selection &= ~OSSL_KEYMGMT_SELECT_PRIVATE_KEY;

    if ((selection & OSSL_KEYMGMT_SELECT_KEYPAIR) != 0) {
        memcpy(ret->pk, key->pk, key->params->pk_bytes);
        memcpy(ret->tr, key->tr, DSA_TR_BYTES);
        ret->have_pub = 1;
    }
    if ((selection & OSSL_KEYMGMT_SELECT_PRIVATE_KEY) != 0) {
        if (!dsa_key_alloc_private(ret)) {
            dsa_key_free(ret);
            return NULL;
        }
        memcpy(ret->sk, key->sk, key->params->sk_bytes);
        ret->have_prv = 1;
        if (key->have_seed) {
            memcpy(ret->seed, key->seed, DSA_SEED_BYTES);
            ret->have_seed = 1;
        }
    }
    return ret;
}

/* ---------- get params ---------- */

static const OSSL_PARAM *dsa_key_gettable_params(void *provctx)
{
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_int(OSSL_PKEY_PARAM_BITS, NULL),
        OSSL_PARAM_int(OSSL_PKEY_PARAM_SECURITY_BITS, NULL),
        OSSL_PARAM_int(OSSL_PKEY_PARAM_MAX_SIZE, NULL),
        OSSL_PARAM_utf8_string(OSSL_PKEY_PARAM_MANDATORY_DIGEST, NULL, 0),
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_ML_DSA_SEED, NULL, 0),
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_PRIV_KEY, NULL, 0),
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_PUB_KEY, NULL, 0),
        OSSL_PARAM_END
    };

    (void)provctx;
    return params;
}

/* 八位串参数：data 为 NULL 时只回填长度 */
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

static int dsa_key_get_params(void *vkey, OSSL_PARAM params[])
{
    struct dsa_key *key = vkey;
    const struct dsa_params *kp = key->params;
    OSSL_PARAM *p;

    if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_BITS)) != NULL
        && !OSSL_PARAM_set_int(p, (int)kp->bits))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_SECURITY_BITS)) != NULL
        && !OSSL_PARAM_set_int(p, (int)kp->security_bits))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_MAX_SIZE)) != NULL
        && !OSSL_PARAM_set_int(p, (int)kp->sig_bytes))
        return 0;
    /* 空串 = 没有强制摘要：EVP_DigestSign 那套接口可以 md = NULL 调用 */
    if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_MANDATORY_DIGEST)) != NULL
        && !OSSL_PARAM_set_utf8_string(p, ""))
        return 0;
    if (key->have_pub && (p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_PUB_KEY)) != NULL
        && !set_octets(p, key->pk, kp->pk_bytes))
        return 0;
    if (key->have_prv && (p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_PRIV_KEY)) != NULL
        && !set_octets(p, key->sk, kp->sk_bytes))
        return 0;
    if (key->have_seed && (p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_ML_DSA_SEED)) != NULL
        && !set_octets(p, key->seed, DSA_SEED_BYTES))
        return 0;
    return 1;
}

/* ---------- 密钥生成 ---------- */

struct dsa_gen_ctx {
    struct provider_ctx *provctx;
    unsigned int alg;
    int selection;
    char *propq;
    uint8_t seed[DSA_SEED_BYTES];
    int have_seed;
};

static int dsa_gen_set_params(void *vgctx, const OSSL_PARAM params[])
{
    struct dsa_gen_ctx *gctx = vgctx;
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
    if ((p = OSSL_PARAM_locate_const(params, OSSL_PKEY_PARAM_ML_DSA_SEED)) != NULL) {
        void *buf = gctx->seed;
        size_t len = 0;

        if (OSSL_PARAM_get_octet_string(p, &buf, DSA_SEED_BYTES, &len) && len == DSA_SEED_BYTES) {
            gctx->have_seed = 1;
            return 1;
        }
        ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_SEED_LENGTH);
        OPENSSL_cleanse(gctx->seed, sizeof(gctx->seed));
        gctx->have_seed = 0;
    }
    return 1;
}

static void dsa_gen_cleanup(void *vgctx)
{
    struct dsa_gen_ctx *gctx = vgctx;

    if (gctx == NULL)
        return;
    OPENSSL_cleanse(gctx->seed, sizeof(gctx->seed));
    OPENSSL_free(gctx->propq);
    OPENSSL_clear_free(gctx, sizeof(*gctx));
}

static void *dsa_gen_init(void *provctx, int selection, const OSSL_PARAM params[], unsigned int alg)
{
    struct dsa_gen_ctx *gctx;

    /* 只能生成私钥（连带公钥） */
    if ((selection & minimal_selection) == 0 || (gctx = OPENSSL_zalloc(sizeof(*gctx))) == NULL)
        return NULL;
    gctx->provctx = provctx;
    gctx->alg = alg;
    gctx->selection = selection;
    if (dsa_gen_set_params(gctx, params))
        return gctx;
    dsa_gen_cleanup(gctx);
    return NULL;
}

static const OSSL_PARAM *dsa_gen_settable_params(void *vgctx, void *provctx)
{
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_ML_DSA_SEED, NULL, 0),
        OSSL_PARAM_END
    };

    (void)vgctx;
    (void)provctx;
    return params;
}

static void *dsa_gen_generate(void *vgctx, OSSL_CALLBACK *cb, void *cbarg)
{
    struct dsa_gen_ctx *gctx = vgctx;
    struct dsa_key *key;
    int ok;

    (void)cb;
    (void)cbarg;
    if (gctx == NULL
        || (gctx->selection & OSSL_KEYMGMT_SELECT_KEYPAIR) == OSSL_KEYMGMT_SELECT_PUBLIC_KEY)
        return NULL;
    if ((key = dsa_key_new(gctx->provctx, gctx->alg, gctx->propq)) == NULL)
        return NULL;
    if ((gctx->selection & OSSL_KEYMGMT_SELECT_KEYPAIR) == 0)
        return key;

    /* ξ：调用方给了种子就用它（只用一次），否则从主机 DRBG 取 */
    if (!gctx->have_seed
        && RAND_priv_bytes_ex(gctx->provctx->libctx, gctx->seed, DSA_SEED_BYTES,
                              key->params->security_bits) <= 0) {
        dsa_key_free(key);
        return NULL;
    }
    ok = dsa_key_from_seed(key, gctx->seed);
    OPENSSL_cleanse(gctx->seed, sizeof(gctx->seed));
    gctx->have_seed = 0;
    if (ok)
        return key;
    dsa_key_free(key);
    return NULL;
}

/* ---------- 分发表 ---------- */

#define KEYMGMT_VARIANT(bits)                                                                    \
    static void *ml_dsa_##bits##_new(void *provctx)                                              \
    {                                                                                            \
        return dsa_key_new(provctx, YPQC_ALG_ML_DSA_##bits, NULL);                               \
    }                                                                                            \
    static void *ml_dsa_##bits##_gen_init(void *provctx, int selection, const OSSL_PARAM params[]) \
    {                                                                                            \
        return dsa_gen_init(provctx, selection, params, YPQC_ALG_ML_DSA_##bits);                  \
    }                                                                                            \
    const OSSL_DISPATCH ml_dsa_##bits##_keymgmt_functions[] = {                                   \
        { OSSL_FUNC_KEYMGMT_NEW, (void (*)(void))ml_dsa_##bits##_new },                           \
        { OSSL_FUNC_KEYMGMT_FREE, (void (*)(void))dsa_key_free },                                 \
        { OSSL_FUNC_KEYMGMT_GET_PARAMS, (void (*)(void))dsa_key_get_params },                     \
        { OSSL_FUNC_KEYMGMT_GETTABLE_PARAMS, (void (*)(void))dsa_key_gettable_params },           \
        { OSSL_FUNC_KEYMGMT_HAS, (void (*)(void))dsa_key_has },                                   \
        { OSSL_FUNC_KEYMGMT_MATCH, (void (*)(void))dsa_key_match },                               \
        { OSSL_FUNC_KEYMGMT_VALIDATE, (void (*)(void))dsa_key_validate },                         \
        { OSSL_FUNC_KEYMGMT_GEN_INIT, (void (*)(void))ml_dsa_##bits##_gen_init },                 \
        { OSSL_FUNC_KEYMGMT_GEN_SET_PARAMS, (void (*)(void))dsa_gen_set_params },                 \
        { OSSL_FUNC_KEYMGMT_GEN_SETTABLE_PARAMS, (void (*)(void))dsa_gen_settable_params },       \
        { OSSL_FUNC_KEYMGMT_GEN, (void (*)(void))dsa_gen_generate },                              \
        { OSSL_FUNC_KEYMGMT_GEN_CLEANUP, (void (*)(void))dsa_gen_cleanup },                       \
        { OSSL_FUNC_KEYMGMT_DUP, (void (*)(void))dsa_key_dup },                                   \
        { OSSL_FUNC_KEYMGMT_IMPORT, (void (*)(void))dsa_key_import },                             \
        { OSSL_FUNC_KEYMGMT_IMPORT_TYPES, (void (*)(void))dsa_key_imexport_types },               \
        { OSSL_FUNC_KEYMGMT_EXPORT, (void (*)(void))dsa_key_export },                             \
        { OSSL_FUNC_KEYMGMT_EXPORT_TYPES, (void (*)(void))dsa_key_imexport_types },               \
        OSSL_DISPATCH_END                                                                         \
    }

KEYMGMT_VARIANT(44);
KEYMGMT_VARIANT(65);
KEYMGMT_VARIANT(87);
