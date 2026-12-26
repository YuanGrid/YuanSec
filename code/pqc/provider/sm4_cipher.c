/*
 * SM4 cipher（OSSL_OP_CIPHER）：ECB / CBC / CTR / GCM
 *
 * 长度超过 sm4.min_offload_bytes（配置项，默认 1024）才交引擎，短消息留在主机侧
 * （研究文档 §5.2：每次运算的固定开销在短消息上不划算）。引擎请求格式见 include/device_request.h：
 * 64 字节参数头（key‖iv‖aad_len‖保留）‖ AAD（GCM，补零到 16 字节整数倍）‖ 数据；
 * GCM 的 iv 字段是 J0，输出带 16 字节 tag。短消息直接调 simulator/ 里的参考模型
 * （sm4_ecb_crypt 等），运算和引擎逐位一致，只是不经过请求打包。
 *
 * TLS 记录层（ssl/record/methods/tls13_meth.c、tls1_meth.c）的用法都要支持：
 *   EVP_CipherInit_ex（cipher / key / iv / enc）、EVP_CIPHER_CTX_ctrl(SET_IVLEN / SET_TAG / GET_TAG)、
 *   EVP_CipherUpdate(AAD)、EVP_CipherUpdate(数据)、EVP_CipherFinal_ex、EVP_CIPHER_CTX_set_padding(0)。
 * TLS 1.2 的 AEAD 路径还会给 EVP_CTRL_AEAD_SET_MAC_KEY（mackey），SM4-GCM 忽略它。
 *
 * ECB / CBC 不做填充（TLS 和应用自己补），update 处理 16 的整数倍，余数留到 final；
 * CTR 同理（整块处理，半个分组留到 final）。GCM 要有完整 AAD 才能交引擎，所以 AAD 和
 * 数据都攒到 final 一次算（一条 TLS 记录 ≤ 16KB，代价可接受）。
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
#include "device_request.h"
#include "block_cipher.h"
#include "cipher_modes.h"
#include "provider_internal.h"

#define BLOCK_BYTES     YPQC_SM4_BLOCK_BYTES
#define KEY_BYTES       YPQC_SM4_KEY_BYTES
#define TAG_BYTES       YPQC_SM4_TAG_BYTES
#define MAX_IV_BYTES    16

struct sm4_cipher_ctx {
    struct provider_ctx *provctx;
    unsigned int alg;               /* YPQC_ALG_SM4_* */
    int mode;                       /* EVP_CIPH_*_MODE */
    int enc;
    int key_set, iv_set;
    size_t ivlen;
    uint8_t key[KEY_BYTES];
    uint8_t iv[MAX_IV_BYTES];
    uint8_t pending[BLOCK_BYTES];   /* 不足一个分组的数据 */
    size_t pending_len;
    /* GCM：AAD 和数据的缓冲，final 时一次算 */
    uint8_t *aad;
    size_t aad_len, aad_cap;
    uint8_t *data;
    size_t data_len, data_cap;
    uint8_t tag[TAG_BYTES];         /* 加密：算出来的 tag（GET_TAG 取）；解密：调用方给的 tag */
    int have_tag;
};

/* ---------- 上下文 ---------- */

static void *sm4_cipher_newctx(void *provctx, unsigned int alg)
{
    struct sm4_cipher_ctx *ctx = OPENSSL_zalloc(sizeof(*ctx));

    if (ctx == NULL)
        return NULL;
    ctx->provctx = provctx;
    ctx->alg = alg;
    switch (alg) {
    case YPQC_ALG_SM4_ECB: ctx->mode = EVP_CIPH_ECB_MODE; break;
    case YPQC_ALG_SM4_CBC: ctx->mode = EVP_CIPH_CBC_MODE; break;
    case YPQC_ALG_SM4_CTR: ctx->mode = EVP_CIPH_CTR_MODE; break;
    default:               ctx->mode = EVP_CIPH_GCM_MODE; break;
    }
    ctx->ivlen = ctx->mode == EVP_CIPH_GCM_MODE ? 12 : MAX_IV_BYTES;
    return ctx;
}

static void sm4_cipher_freectx(void *vctx)
{
    struct sm4_cipher_ctx *ctx = vctx;

    if (ctx == NULL)
        return;
    OPENSSL_cleanse(ctx->key, sizeof(ctx->key));
    OPENSSL_cleanse(ctx->pending, sizeof(ctx->pending));
    OPENSSL_clear_free(ctx->aad, ctx->aad_cap);
    OPENSSL_clear_free(ctx->data, ctx->data_cap);
    OPENSSL_clear_free(ctx, sizeof(*ctx));
}

static void *sm4_cipher_dupctx(void *vctx)
{
    struct sm4_cipher_ctx *src = vctx, *dst;

    if (src == NULL || (dst = OPENSSL_zalloc(sizeof(*dst))) == NULL)
        return NULL;
    *dst = *src;
    dst->aad = NULL;
    dst->aad_cap = 0;
    dst->data = NULL;
    dst->data_cap = 0;
    if (src->aad != NULL && (dst->aad = OPENSSL_memdup(src->aad, src->aad_cap)) == NULL)
        goto err;
    if (src->data != NULL && (dst->data = OPENSSL_memdup(src->data, src->data_cap)) == NULL)
        goto err;
    return dst;
err:
    OPENSSL_clear_free(dst->aad, dst->aad_cap);
    OPENSSL_free(dst);
    return NULL;
}

/* ---------- 参数 ---------- */

static int sm4_set_ctx_params(void *vctx, const OSSL_PARAM params[]);

static int sm4_cipher_init(void *vctx, const unsigned char *key, size_t keylen,
                           const unsigned char *iv, size_t ivlen, const OSSL_PARAM params[], int enc)
{
    struct sm4_cipher_ctx *ctx = vctx;

    if (ctx == NULL)
        return 0;
    /*
     * 每次 init 都是一次新运算，累积状态必须清掉。TLS 记录层就是这么用的：同一个 ctx
     * 每加密一条记录只重传 iv（EVP_CipherInit_ex(ctx, NULL, NULL, NULL, nonce, sending)），
     * 不清的话第二条记录会把第一条的 AAD 和明文接着累加——输出长度翻倍，既写越调用方的
     * 缓冲区（堆破坏），又让 tls13_cipher() 的 lenu + lenf != rec->length 检查失败，
     * 表现为握手期 internal error。缓冲区本身留着复用。
     */
    ctx->aad_len = 0;
    ctx->data_len = 0;
    ctx->pending_len = 0;
    ctx->have_tag = 0;
    if (enc >= 0)
        ctx->enc = enc;
    if (key != NULL) {
        if (keylen != KEY_BYTES) {
            ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_KEY_LENGTH);
            return 0;
        }
        memcpy(ctx->key, key, KEY_BYTES);
        ctx->key_set = 1;
    }
    if (iv != NULL) {
        if (ivlen != 0 && ivlen != ctx->ivlen && ctx->mode != EVP_CIPH_GCM_MODE) {
            ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_IV_LENGTH);
            return 0;
        }
        if (ivlen > MAX_IV_BYTES) {
            ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_IV_LENGTH);
            return 0;
        }
        if (ivlen != 0)
            memcpy(ctx->iv, iv, ivlen);
        ctx->iv_set = 1;
    }
    return sm4_set_ctx_params(ctx, params);
}

static int sm4_encrypt_init(void *vctx, const unsigned char *key, size_t keylen,
                            const unsigned char *iv, size_t ivlen, const OSSL_PARAM params[])
{
    return sm4_cipher_init(vctx, key, keylen, iv, ivlen, params, 1);
}

static int sm4_decrypt_init(void *vctx, const unsigned char *key, size_t keylen,
                            const unsigned char *iv, size_t ivlen, const OSSL_PARAM params[])
{
    return sm4_cipher_init(vctx, key, keylen, iv, ivlen, params, 0);
}

static int sm4_set_ctx_params(void *vctx, const OSSL_PARAM params[])
{
    struct sm4_cipher_ctx *ctx = vctx;
    const OSSL_PARAM *p;

    if (ctx == NULL)
        return 0;
    if (params == NULL)
        return 1;
    if ((p = OSSL_PARAM_locate_const(params, OSSL_CIPHER_PARAM_IVLEN)) != NULL) {
        size_t len = 0;

        if (!OSSL_PARAM_get_size_t(p, &len) || len == 0 || len > MAX_IV_BYTES) {
            ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_IV_LENGTH);
            return 0;
        }
        /* GCM 的 IV 可以不是 12 字节（J0 由主机算），其它模式只接受 16 */
        if (ctx->mode != EVP_CIPH_GCM_MODE && len != MAX_IV_BYTES) {
            ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_IV_LENGTH);
            return 0;
        }
        ctx->ivlen = len;
    }
    if ((p = OSSL_PARAM_locate_const(params, OSSL_CIPHER_PARAM_AEAD_TAG)) != NULL) {
        if (p->data_type != OSSL_PARAM_OCTET_STRING || p->data_size == 0 || p->data_size > TAG_BYTES) {
            ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_TAG);
            return 0;
        }
        if (p->data != NULL) {
            /* 解密：调用方先给 tag，final 时比对；加密时该参数不会带数据 */
            memcpy(ctx->tag, p->data, p->data_size);
            ctx->have_tag = 1;
        }
        return 1;
    }
    /* TLS 1.2 的 AEAD 路径会给 mackey，SM4-GCM 不用（GCM 自带认证），忽略 */
    return 1;
}

static const OSSL_PARAM *sm4_settable_ctx_params(void *vctx, void *provctx)
{
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_size_t(OSSL_CIPHER_PARAM_IVLEN, NULL),
        OSSL_PARAM_octet_string(OSSL_CIPHER_PARAM_AEAD_TAG, NULL, 0),
        OSSL_PARAM_octet_string(OSSL_CIPHER_PARAM_AEAD_MAC_KEY, NULL, 0),
        OSSL_PARAM_octet_string(OSSL_CIPHER_PARAM_AEAD_TLS1_AAD, NULL, 0),
        OSSL_PARAM_uint(OSSL_CIPHER_PARAM_TLS_VERSION, NULL),
        OSSL_PARAM_size_t(OSSL_CIPHER_PARAM_TLS_MAC_SIZE, NULL),
        OSSL_PARAM_END
    };

    (void)vctx;
    (void)provctx;
    return params;
}

static const OSSL_PARAM *sm4_gettable_ctx_params(void *vctx, void *provctx)
{
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_size_t(OSSL_CIPHER_PARAM_IVLEN, NULL),
        OSSL_PARAM_size_t(OSSL_CIPHER_PARAM_KEYLEN, NULL),
        OSSL_PARAM_octet_string(OSSL_CIPHER_PARAM_AEAD_TAG, NULL, 0),
        OSSL_PARAM_END
    };

    (void)vctx;
    (void)provctx;
    return params;
}

static int sm4_get_ctx_params(void *vctx, OSSL_PARAM params[])
{
    struct sm4_cipher_ctx *ctx = vctx;
    OSSL_PARAM *p;

    if (ctx == NULL)
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_CIPHER_PARAM_IVLEN)) != NULL
        && !OSSL_PARAM_set_size_t(p, ctx->ivlen))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_CIPHER_PARAM_KEYLEN)) != NULL
        && !OSSL_PARAM_set_size_t(p, KEY_BYTES))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_CIPHER_PARAM_AEAD_TAG)) != NULL) {
        if (!ctx->have_tag) {
            p->return_size = 0;
            return 1;
        }
        p->return_size = TAG_BYTES;
        if (p->data == NULL)
            return 1;
        if (p->data_type != OSSL_PARAM_OCTET_STRING || p->data_size < TAG_BYTES)
            return 0;
        memcpy(p->data, ctx->tag, TAG_BYTES);
        return 1;
    }
    return 1;
}

/* ---------- 全局参数（EVP_CIPHER_get_mode 等） ---------- */

static const OSSL_PARAM *sm4_gettable_params(void *provctx)
{
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_uint(OSSL_CIPHER_PARAM_MODE, NULL),
        OSSL_PARAM_size_t(OSSL_CIPHER_PARAM_BLOCK_SIZE, NULL),
        OSSL_PARAM_size_t(OSSL_CIPHER_PARAM_KEYLEN, NULL),
        OSSL_PARAM_size_t(OSSL_CIPHER_PARAM_IVLEN, NULL),
        OSSL_PARAM_uint(OSSL_CIPHER_PARAM_AEAD, NULL),
        OSSL_PARAM_size_t(OSSL_CIPHER_PARAM_AEAD_TAG, NULL),
        OSSL_PARAM_END
    };

    (void)provctx;
    return params;
}

static int sm4_get_params(OSSL_PARAM params[], int mode)
{
    OSSL_PARAM *p;

    if ((p = OSSL_PARAM_locate(params, OSSL_CIPHER_PARAM_MODE)) != NULL
        && !OSSL_PARAM_set_uint(p, (unsigned int)mode))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_CIPHER_PARAM_BLOCK_SIZE)) != NULL
        && !OSSL_PARAM_set_size_t(p, mode == EVP_CIPH_CTR_MODE || mode == EVP_CIPH_GCM_MODE
                                      ? 1 : BLOCK_BYTES))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_CIPHER_PARAM_KEYLEN)) != NULL
        && !OSSL_PARAM_set_size_t(p, KEY_BYTES))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_CIPHER_PARAM_IVLEN)) != NULL
        && !OSSL_PARAM_set_size_t(p, mode == EVP_CIPH_GCM_MODE ? 12 : MAX_IV_BYTES))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_CIPHER_PARAM_AEAD)) != NULL
        && !OSSL_PARAM_set_uint(p, mode == EVP_CIPH_GCM_MODE ? 1 : 0))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_CIPHER_PARAM_AEAD_TAG)) != NULL
        && !OSSL_PARAM_set_size_t(p, mode == EVP_CIPH_GCM_MODE ? TAG_BYTES : 0))
        return 0;
    return 1;
}

/* ---------- 运算 ---------- */

/* GCM 的 iv 字段一律是 J0：12 字节 IV 直接拼 inc32 的初值，其它长度按 SP 800-38D 走 GHASH */
static void sm4_build_j0(struct sm4_cipher_ctx *ctx, const uint8_t iv[MAX_IV_BYTES],
                         uint8_t j0[BLOCK_BYTES])
{
    struct sm4_key ks;

    if (ctx->ivlen == 12) {
        memcpy(j0, iv, 12);
        j0[12] = 0;
        j0[13] = 0;
        j0[14] = 0;
        j0[15] = 1;
        return;
    }
    sm4_set_key(&ks, ctx->key);
    sm4_gcm_j0(&ks, iv, ctx->ivlen, j0);
    OPENSSL_cleanse(&ks, sizeof(ks));
}

/* 一次性运算：超过 sm4.min_offload_bytes 交引擎 / 设备后端，否则直接用参考模型 */
static int sm4_run(struct sm4_cipher_ctx *ctx, const uint8_t iv[MAX_IV_BYTES], const uint8_t *aad,
                   size_t aad_len, const uint8_t *in, size_t in_len, uint8_t *out,
                   uint8_t tag[TAG_BYTES])
{
    struct sm4_key ks;
    uint8_t j0[BLOCK_BYTES];
    const uint8_t *gcm_iv = iv;
    int ok = 1;

    if (ctx->mode == EVP_CIPH_GCM_MODE) {
        sm4_build_j0(ctx, iv, j0);
        gcm_iv = j0;
    }
    if (in_len > ctx->provctx->sm4_min_offload) {
        ok = engine_sm4_crypt(ctx->provctx, ctx->alg, !ctx->enc, ctx->key, gcm_iv, aad, aad_len, in,
                              in_len, out, tag);
    } else {
        sm4_set_key(&ks, ctx->key);
        switch (ctx->alg) {
        case YPQC_ALG_SM4_ECB:
            sm4_ecb_crypt(&ks, !ctx->enc, in, out, in_len);
            break;
        case YPQC_ALG_SM4_CBC:
            sm4_cbc_crypt(&ks, !ctx->enc, iv, in, out, in_len);
            break;
        case YPQC_ALG_SM4_CTR:
            sm4_ctr_crypt(&ks, iv, in, out, in_len);
            break;
        default:
            sm4_gcm_crypt(&ks, !ctx->enc, gcm_iv, aad, aad_len, in, out, in_len, tag);
            break;
        }
        OPENSSL_cleanse(&ks, sizeof(ks));
    }
    /* CBC 的链接值：加密取最后一个输出分组，解密取最后一个输入分组（引擎不返回） */
    if (ok && ctx->mode == EVP_CIPH_CBC_MODE && in_len != 0)
        memcpy(ctx->iv, (ctx->enc ? out : in) + in_len - BLOCK_BYTES, BLOCK_BYTES);
    return ok;
}

/* 推进 IV / 计数块（CTR 整 128 位大端加 blocks，CBC 是最后一个分组） */
static void advance_counter(uint8_t ctr[16], size_t blocks)
{
    size_t i;

    while (blocks-- > 0) {
        for (i = 16; i > 0; i--) {
            if (++ctr[i - 1] != 0)
                break;
        }
    }
}

/*
 * GCM 的收尾：加密把算出来的 tag 存起来等 GET_TAG；解密和调用方给的 tag 做常数时间比较，
 * 不匹配返回 0（调用方看到 outl = 0，明文也不会交出去）。非 GCM 直接返回 1。
 */
static int sm4_gcm_finish(struct sm4_cipher_ctx *ctx, const uint8_t *out, size_t out_len,
                          const uint8_t calc[TAG_BYTES])
{
    if (ctx->mode != EVP_CIPH_GCM_MODE)
        return 1;
    if (ctx->enc) {
        memcpy(ctx->tag, calc, TAG_BYTES);
        ctx->have_tag = 1;
        return 1;
    }
    if (!ctx->have_tag) {
        ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_TAG);
        return 0;
    }
    if (CRYPTO_memcmp(calc, ctx->tag, TAG_BYTES) != 0) {
        OPENSSL_cleanse((void *)out, out_len);
        ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_TAG);
        return 0;
    }
    return 1;
}



static int grow_buf(uint8_t **buf, size_t *cap, size_t need)
{
    uint8_t *p;
    size_t c = *cap == 0 ? 256 : *cap;

    if (*cap >= need)
        return 1;
    while (c < need)
        c *= 2;
    if ((p = OPENSSL_malloc(c)) == NULL)
        return 0;
    if (*buf != NULL) {
        memcpy(p, *buf, *cap);
        OPENSSL_clear_free(*buf, *cap);
    }
    *buf = p;
    *cap = c;
    return 1;
}

/*
 * GCM：AAD 和数据的 update 都只攒缓冲，final 一次算（引擎要完整 AAD）。
 * 一条 TLS 记录 ≤ 16KB，攒起来没有额外开销；分段 update 的应用也照此工作。
 */
static int sm4_gcm_accumulate(struct sm4_cipher_ctx *ctx, const uint8_t *in, size_t in_len, int aad)
{
    uint8_t **buf = aad ? &ctx->aad : &ctx->data;
    size_t *len = aad ? &ctx->aad_len : &ctx->data_len;
    size_t *cap = aad ? &ctx->aad_cap : &ctx->data_cap;

    if (in_len == 0)
        return 1;
    if (!grow_buf(buf, cap, *len + in_len))
        return 0;
    memcpy(*buf + *len, in, in_len);
    *len += in_len;
    return 1;
}

static int sm4_update(void *vctx, unsigned char *out, size_t *outl, size_t outsize,
                      const unsigned char *in, size_t inl)
{
    struct sm4_cipher_ctx *ctx = vctx;
    size_t blocks, done = 0;

    if (ctx == NULL)
        return 0;
    if (outl != NULL)
        *outl = 0;

    if (ctx->mode == EVP_CIPH_GCM_MODE)
        return sm4_gcm_accumulate(ctx, in, inl, out == NULL);
    if (inl == 0)
        return 1;
    if (outsize < inl) {
        ERR_raise(ERR_LIB_PROV, PROV_R_OUTPUT_BUFFER_TOO_SMALL);
        return 0;
    }
    /* 补齐上一个半个分组 */
    if (ctx->pending_len != 0) {
        size_t need = BLOCK_BYTES - ctx->pending_len;

        if (inl < need) {
            memcpy(ctx->pending + ctx->pending_len, in, inl);
            ctx->pending_len += inl;
            return 1;
        }
        memcpy(ctx->pending + ctx->pending_len, in, need);
        in += need;
        inl -= need;
        if (!sm4_run(ctx, ctx->iv, NULL, 0, ctx->pending, BLOCK_BYTES, out, ctx->tag))
            return 0;
        ctx->pending_len = 0;
        done = BLOCK_BYTES;
        out += done;
        if (ctx->mode == EVP_CIPH_CTR_MODE)
            advance_counter(ctx->iv, 1);
    }
    blocks = inl / BLOCK_BYTES;
    if (blocks != 0) {
        size_t n = blocks * BLOCK_BYTES;

        if (!sm4_run(ctx, ctx->iv, NULL, 0, in, n, out, ctx->tag))
            return 0;
        if (ctx->mode == EVP_CIPH_CTR_MODE)
            advance_counter(ctx->iv, blocks);
        done += n;
        out += n;
        in += n;
        inl -= n;
    }
    if (inl != 0) {
        memcpy(ctx->pending, in, inl);
        ctx->pending_len = inl;
    }
    if (outl != NULL)
        *outl = done;
    return 1;
}

static int sm4_final(void *vctx, unsigned char *out, size_t *outl, size_t outsize)
{
    struct sm4_cipher_ctx *ctx = vctx;
    size_t done = 0;

    if (ctx == NULL)
        return 0;
    if (outl != NULL)
        *outl = 0;

    if (ctx->mode == EVP_CIPH_GCM_MODE) {
        uint8_t calc[TAG_BYTES], dummy = 0;

        /* EVP 对 blocksize = 1 的密码调 final 时 outsize 固定传 0（evp_enc.c 的 cfinal 调用），
           所以这里不能按 outsize 判断，缓冲区是按 update 长度由调用方准备的 */
        (void)outsize;
        /* 空明文也要出 tag，所以 out 为空时给个哑指针 */
        if (!sm4_run(ctx, ctx->iv, ctx->aad, ctx->aad_len, ctx->data, ctx->data_len,
                     ctx->data_len != 0 ? out : &dummy, calc))
            return 0;
        if (!sm4_gcm_finish(ctx, out, ctx->data_len, calc))
            return 0;
        done = ctx->data_len;
        if (outl != NULL)
            *outl = done;
        return 1;
    }
    if (ctx->pending_len != 0) {
        if (ctx->mode != EVP_CIPH_CTR_MODE) {
            ERR_raise(ERR_LIB_PROV, PROV_R_WRONG_FINAL_BLOCK_LENGTH);
            return 0;
        }
        if (outsize < ctx->pending_len) {
            ERR_raise(ERR_LIB_PROV, PROV_R_OUTPUT_BUFFER_TOO_SMALL);
            return 0;
        }
        if (!sm4_run(ctx, ctx->iv, NULL, 0, ctx->pending, ctx->pending_len, out, ctx->tag))
            return 0;
        done = ctx->pending_len;
        ctx->pending_len = 0;
    }
    if (outl != NULL)
        *outl = done;
    return 1;
}

/*
 * EVP_Cipher()（一次性）走这里。update / final 没被调用过，所以只用 init 设好的
 * IV 和 set_ctx_params 收下的 AAD（GCM 的 TLS 场景不会用这条）。
 */
static int sm4_cipher(void *vctx, unsigned char *out, size_t *outl, size_t outsize,
                      const unsigned char *in, size_t inl)
{
    struct sm4_cipher_ctx *ctx = vctx;
    uint8_t calc[TAG_BYTES];
    uint8_t dummy = 0;

    if (ctx == NULL)
        return 0;
    if (outl != NULL)
        *outl = 0;
    if (inl != 0 && outsize < inl) {
        ERR_raise(ERR_LIB_PROV, PROV_R_OUTPUT_BUFFER_TOO_SMALL);
        return 0;
    }
    if ((ctx->mode == EVP_CIPH_ECB_MODE || ctx->mode == EVP_CIPH_CBC_MODE) && inl % BLOCK_BYTES != 0) {
        ERR_raise(ERR_LIB_PROV, PROV_R_WRONG_FINAL_BLOCK_LENGTH);
        return 0;
    }
    if (!sm4_run(ctx, ctx->iv, ctx->aad, ctx->aad_len, in, inl, inl != 0 ? out : &dummy, calc))
        return 0;
    if (!sm4_gcm_finish(ctx, out, inl, calc))
        return 0;
    if (ctx->mode == EVP_CIPH_CTR_MODE)
        advance_counter(ctx->iv, (inl + BLOCK_BYTES - 1) / BLOCK_BYTES);
    if (outl != NULL)
        *outl = inl;
    return 1;
}

/* ---------- 分发表 ---------- */

/* OSSL_FUNC_CIPHER_GET_PARAMS 没有 ctx，模式只能是编译期常量 */
static int sm4_ecb_get_params(OSSL_PARAM params[])
{
    return sm4_get_params(params, EVP_CIPH_ECB_MODE);
}

static int sm4_cbc_get_params(OSSL_PARAM params[])
{
    return sm4_get_params(params, EVP_CIPH_CBC_MODE);
}

static int sm4_ctr_get_params(OSSL_PARAM params[])
{
    return sm4_get_params(params, EVP_CIPH_CTR_MODE);
}

static int sm4_gcm_get_params(OSSL_PARAM params[])
{
    return sm4_get_params(params, EVP_CIPH_GCM_MODE);
}

#define SM4_CIPHER_VARIANT(name, alg)                                                     \
    static void *sm4_##name##_newctx(void *provctx)                                       \
    {                                                                                     \
        return sm4_cipher_newctx(provctx, alg);                                           \
    }                                                                                     \
    const OSSL_DISPATCH sm4_##name##_cipher_functions[] = {                               \
        { OSSL_FUNC_CIPHER_NEWCTX, (void (*)(void))sm4_##name##_newctx },                  \
        { OSSL_FUNC_CIPHER_FREECTX, (void (*)(void))sm4_cipher_freectx },                  \
        { OSSL_FUNC_CIPHER_DUPCTX, (void (*)(void))sm4_cipher_dupctx },                    \
        { OSSL_FUNC_CIPHER_ENCRYPT_INIT, (void (*)(void))sm4_encrypt_init },               \
        { OSSL_FUNC_CIPHER_DECRYPT_INIT, (void (*)(void))sm4_decrypt_init },               \
        { OSSL_FUNC_CIPHER_UPDATE, (void (*)(void))sm4_update },                          \
        { OSSL_FUNC_CIPHER_FINAL, (void (*)(void))sm4_final },                            \
        { OSSL_FUNC_CIPHER_CIPHER, (void (*)(void))sm4_cipher },                          \
        { OSSL_FUNC_CIPHER_GET_PARAMS, (void (*)(void))sm4_##name##_get_params },          \
        { OSSL_FUNC_CIPHER_GETTABLE_PARAMS, (void (*)(void))sm4_gettable_params },         \
        { OSSL_FUNC_CIPHER_GET_CTX_PARAMS, (void (*)(void))sm4_get_ctx_params },           \
        { OSSL_FUNC_CIPHER_GETTABLE_CTX_PARAMS, (void (*)(void))sm4_gettable_ctx_params }, \
        { OSSL_FUNC_CIPHER_SET_CTX_PARAMS, (void (*)(void))sm4_set_ctx_params },           \
        { OSSL_FUNC_CIPHER_SETTABLE_CTX_PARAMS, (void (*)(void))sm4_settable_ctx_params }, \
        OSSL_DISPATCH_END                                                                 \
    }

SM4_CIPHER_VARIANT(ecb, YPQC_ALG_SM4_ECB);
SM4_CIPHER_VARIANT(cbc, YPQC_ALG_SM4_CBC);
SM4_CIPHER_VARIANT(ctr, YPQC_ALG_SM4_CTR);
SM4_CIPHER_VARIANT(gcm, YPQC_ALG_SM4_GCM);
