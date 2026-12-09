/*
 * ML-KEM 封装 / 解封（OSSL_OP_KEM）
 *
 * 行为照搬默认 provider（Tongsuo providers/implementations/kem/ml_kem_kem.c）：
 *   - 封装的随机数 m 从主机 DRBG 取；设了 ikme 参数就用它（只用一次，便于 KAT）；
 *   - 解封时密文长度不对：输出随机值并返回失败；密文内容不对：返回隐式拒绝密钥（由后端常数时间完成）。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#include <string.h>
#include <openssl/core_dispatch.h>
#include <openssl/core_names.h>
#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/params.h>
#include <openssl/proverr.h>
#include <openssl/rand.h>
#include "device_request.h"
#include "provider_internal.h"

#define RANDOM_BYTES    YPQC_ML_KEM_RANDOM_BYTES
#define SECRET_BYTES    YPQC_ML_KEM_SECRET_BYTES

struct kem_ctx {
    struct provider_ctx *provctx;
    struct kem_key *key;
    int op;
    int have_entropy;
    uint8_t entropy[RANDOM_BYTES];
};

static void *kem_newctx(void *provctx)
{
    struct kem_ctx *ctx = OPENSSL_zalloc(sizeof(*ctx));

    if (ctx != NULL)
        ctx->provctx = provctx;
    return ctx;
}

static void kem_freectx(void *vctx)
{
    OPENSSL_clear_free(vctx, sizeof(struct kem_ctx));
}

static void *kem_dupctx(void *vctx)
{
    struct kem_ctx *src = vctx, *dst = OPENSSL_malloc(sizeof(*dst));

    if (dst != NULL) {
        *dst = *src;
        /* ikme 只能用一次，复制出来的上下文不继承 */
        dst->have_entropy = 0;
        OPENSSL_cleanse(dst->entropy, sizeof(dst->entropy));
    }
    return dst;
}

static void drop_entropy(struct kem_ctx *ctx)
{
    OPENSSL_cleanse(ctx->entropy, sizeof(ctx->entropy));
    ctx->have_entropy = 0;
}

static int kem_set_ctx_params(void *vctx, const OSSL_PARAM params[])
{
    struct kem_ctx *ctx = vctx;
    const OSSL_PARAM *p;

    if (ctx == NULL)
        return 0;
    if (ctx->op == EVP_PKEY_OP_DECAPSULATE && ctx->have_entropy)
        drop_entropy(ctx);              /* 解封是确定性的 */
    if (params == NULL || params->key == NULL)
        return 1;
    if (ctx->op == EVP_PKEY_OP_ENCAPSULATE
        && (p = OSSL_PARAM_locate_const(params, OSSL_KEM_PARAM_IKME)) != NULL) {
        void *buf = ctx->entropy;
        size_t len = 0;

        if (OSSL_PARAM_get_octet_string(p, &buf, RANDOM_BYTES, &len) && len == RANDOM_BYTES) {
            ctx->have_entropy = 1;
            return 1;
        }
        ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_SEED_LENGTH);
        drop_entropy(ctx);
        return 0;
    }
    return 1;
}

static const OSSL_PARAM *kem_settable_ctx_params(void *vctx, void *provctx)
{
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_octet_string(OSSL_KEM_PARAM_IKME, NULL, 0),
        OSSL_PARAM_END
    };

    (void)vctx;
    (void)provctx;
    return params;
}

static int kem_init(struct kem_ctx *ctx, int op, struct kem_key *key, const OSSL_PARAM params[])
{
    ctx->key = key;
    ctx->op = op;
    drop_entropy(ctx);
    return kem_set_ctx_params(ctx, params);
}

static int kem_encapsulate_init(void *vctx, void *vkey, const OSSL_PARAM params[])
{
    struct kem_key *key = vkey;

    if (key == NULL || !key->have_pub) {
        ERR_raise(ERR_LIB_PROV, PROV_R_MISSING_KEY);
        return 0;
    }
    return kem_init(vctx, EVP_PKEY_OP_ENCAPSULATE, key, params);
}

static int kem_decapsulate_init(void *vctx, void *vkey, const OSSL_PARAM params[])
{
    struct kem_key *key = vkey;

    if (key == NULL || !key->have_prv) {
        ERR_raise(ERR_LIB_PROV, PROV_R_MISSING_KEY);
        return 0;
    }
    return kem_init(vctx, EVP_PKEY_OP_DECAPSULATE, key, params);
}

static int kem_encapsulate(void *vctx, unsigned char *ctext, size_t *clen, unsigned char *shsec, size_t *slen)
{
    struct kem_ctx *ctx = vctx;
    struct kem_key *key = ctx->key;
    const struct kem_params *p;
    uint8_t m[RANDOM_BYTES];
    int ret = 0;

    if (key == NULL || !key->have_pub) {
        ERR_raise(ERR_LIB_PROV, PROV_R_MISSING_KEY);
        goto end;
    }
    p = key->params;
    if (ctext == NULL) {                /* 只查询长度 */
        if (clen == NULL && slen == NULL)
            return 0;
        if (clen != NULL)
            *clen = p->ct_bytes;
        if (slen != NULL)
            *slen = SECRET_BYTES;
        return 1;
    }
    if (shsec == NULL) {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_NULL_OUTPUT_BUFFER, "NULL shared-secret buffer");
        goto end;
    }
    if (clen == NULL || slen == NULL) {
        ERR_raise(ERR_LIB_PROV, PROV_R_NULL_LENGTH_POINTER);
        goto end;
    }
    if (*clen < p->ct_bytes || *slen < SECRET_BYTES) {
        ERR_raise(ERR_LIB_PROV, PROV_R_OUTPUT_BUFFER_TOO_SMALL);
        goto end;
    }
    *clen = p->ct_bytes;
    *slen = SECRET_BYTES;

    if (ctx->have_entropy)
        memcpy(m, ctx->entropy, RANDOM_BYTES);
    else if (RAND_bytes_ex(ctx->provctx->libctx, m, RANDOM_BYTES, p->security_bits) <= 0)
        goto end;
    ret = engine_encaps(ctx->provctx, p, key->ek, m, ctext, shsec);
    OPENSSL_cleanse(m, sizeof(m));
end:
    /* ikme 只用一次：同一个上下文再次封装时改用随机数 */
    drop_entropy(ctx);
    return ret;
}

static int kem_decapsulate(void *vctx, unsigned char *shsec, size_t *slen, const unsigned char *ctext,
                           size_t clen)
{
    struct kem_ctx *ctx = vctx;
    struct kem_key *key = ctx->key;
    const struct kem_params *p;

    if (key == NULL || !key->have_prv) {
        ERR_raise(ERR_LIB_PROV, PROV_R_MISSING_KEY);
        return 0;
    }
    p = key->params;
    if (shsec == NULL) {
        if (slen == NULL)
            return 0;
        *slen = SECRET_BYTES;
        return 1;
    }
    if (slen != NULL) {
        if (*slen < SECRET_BYTES) {
            ERR_raise(ERR_LIB_PROV, PROV_R_OUTPUT_BUFFER_TOO_SMALL);
            return 0;
        }
        *slen = SECRET_BYTES;
    }
    if (ctext == NULL || clen != p->ct_bytes) {
        /* 与默认 provider 一致：长度不对时输出随机值并返回失败 */
        (void)RAND_bytes_ex(ctx->provctx->libctx, shsec, SECRET_BYTES, p->security_bits);
        return 0;
    }
    return engine_decaps(ctx->provctx, p, key->dk, ctext, shsec);
}

const OSSL_DISPATCH ml_kem_kem_functions[] = {
    { OSSL_FUNC_KEM_NEWCTX, (void (*)(void))kem_newctx },
    { OSSL_FUNC_KEM_FREECTX, (void (*)(void))kem_freectx },
    { OSSL_FUNC_KEM_DUPCTX, (void (*)(void))kem_dupctx },
    { OSSL_FUNC_KEM_ENCAPSULATE_INIT, (void (*)(void))kem_encapsulate_init },
    { OSSL_FUNC_KEM_ENCAPSULATE, (void (*)(void))kem_encapsulate },
    { OSSL_FUNC_KEM_DECAPSULATE_INIT, (void (*)(void))kem_decapsulate_init },
    { OSSL_FUNC_KEM_DECAPSULATE, (void (*)(void))kem_decapsulate },
    { OSSL_FUNC_KEM_SET_CTX_PARAMS, (void (*)(void))kem_set_ctx_params },
    { OSSL_FUNC_KEM_SETTABLE_CTX_PARAMS, (void (*)(void))kem_settable_ctx_params },
    OSSL_DISPATCH_END
};
