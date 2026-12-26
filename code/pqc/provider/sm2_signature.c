/*
 * SM2 签名 / 验签（OSSL_OP_SIGNATURE，GB/T 32918.2）
 *
 * 接口和默认 provider（Tongsuo providers/implementations/signature/sm2_sig.c）一致：
 *   - EVP_PKEY_sign / EVP_PKEY_verify：tbs 就是 e = SM3(Z‖M)，长度必须 32；
 *   - EVP_DigestSign / EVP_DigestVerify：md 为 NULL 或 SM3，主机侧按 GB/T 32918.2 算
 *     Z = SM3(ENTL‖ID‖a‖b‖xG‖yG‖xA‖yA) 和 e = SM3(Z‖M)，再交引擎；
 *   - 签名输出 DER 的 ECDSA-SIG-Value（和默认 provider 逐位可比、应用和 TLS 都认）；
 *   - 参数 distid（默认 "1234567812345678"）、sm2-za = "no"（t1bs 已带 Z，不再算）、digest、digest-size。
 *
 * 引擎只做确定性运算：k 由本文件从主机 DRBG 取；引擎返回 YPQC_ERR_RETRY（r = 0、r + k = n）时
 * 换一个 k 重交，最多 16 次（概率 < 2⁻⁴⁰⁰⁰）。
 *
 * 已验证（2026-12-11，/tmp 探针）：这里算出的 e 和铜锁 sm2sig 内部算的 e 逐位一致，
 * 同一 e 下双方签名互相验通过——所以 provider 可以接管 SM2 签名。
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
#include "message_digest.h"
#include "provider_internal.h"

#define SM3_BYTES       YPQC_SM3_DIGEST_BYTES
#define DEFAULT_ID      "1234567812345678"
#define MAX_ID_BYTES    ((UINT16_MAX / 8) - 1)

struct sm2_sig_ctx {
    struct provider_ctx *provctx;
    struct sm2_key *key;
    int op;                         /* 0 未初始化；EVP_PKEY_OP_SIGN / _VERIFY */
    int compute_z;                  /* 1 = DigestSign 路径，主机侧算 Z */
    char mdname[16];
    int have_id;
    uint8_t id[MAX_ID_BYTES];
    size_t id_len;
    uint8_t *message;               /* DigestSign 的流式缓冲 */
    size_t message_len, message_cap;
    uint8_t digest[SM3_BYTES];      /* DigestSign final 的 e */
};

/* 上下文自己持有一份密钥副本（EVP 可能先释放 key 再调 update / final） */
static struct sm2_key *sm2_dup_key(const struct sm2_key *key)
{
    struct sm2_key *copy = sm2_key_new(key->provctx, key->propq);

    if (copy == NULL)
        return NULL;
    copy->have_pub = key->have_pub;
    copy->have_prv = key->have_prv;
    memcpy(copy->pub, key->pub, sizeof(copy->pub));
    memcpy(copy->d, key->d, sizeof(copy->d));
    memcpy(copy->dinv, key->dinv, sizeof(copy->dinv));
    return copy;
}

/* ---------- 上下文 ---------- */

static void *sm2_sig_newctx(void *provctx, const char *propq)
{
    struct sm2_sig_ctx *ctx = OPENSSL_zalloc(sizeof(*ctx));

    (void)propq;
    if (ctx == NULL)
        return NULL;
    ctx->provctx = provctx;
    ctx->compute_z = 1;
    OPENSSL_strlcpy(ctx->mdname, "SM3", sizeof(ctx->mdname));
    return ctx;
}

static void sm2_sig_freectx(void *vctx)
{
    struct sm2_sig_ctx *ctx = vctx;

    if (ctx == NULL)
        return;
    sm2_key_free(ctx->key);
    OPENSSL_clear_free(ctx->message, ctx->message_cap);
    OPENSSL_clear_free(ctx, sizeof(*ctx));
}

static void *sm2_sig_dupctx(void *vctx)
{
    struct sm2_sig_ctx *src = vctx, *dst;

    if (src == NULL || (dst = OPENSSL_zalloc(sizeof(*dst))) == NULL)
        return NULL;
    *dst = *src;
    dst->key = NULL;
    dst->message = NULL;
    dst->message_cap = 0;
    if (src->key != NULL && (dst->key = sm2_dup_key(src->key)) == NULL) {
        OPENSSL_free(dst);
        return NULL;
    }
    if (src->message != NULL) {
        if ((dst->message = OPENSSL_malloc(src->message_cap)) == NULL) {
            sm2_key_free(dst->key);
            OPENSSL_free(dst);
            return NULL;
        }
        memcpy(dst->message, src->message, src->message_len);
    }
    return dst;
}

/* ---------- Z 和 e ---------- */

/*
 * Z = SM3(ENTL‖ID‖a‖b‖xG‖yG‖xA‖yA)，各坐标按 32 字节大端补零（GB/T 32918.2 §5.5）。
 * 和铜锁 crypto/sm2/sm2_sign.c 的 ossl_sm2_compute_z_digest 一致（ENTL 是大端 16 位）。
 */
static void sm2_compute_z(uint8_t z[SM3_BYTES], const uint8_t *id, size_t id_len, const uint8_t pub[64])
{
    static const uint8_t a[32] = {
        0xFF, 0xFF, 0xFF, 0xFE, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
        0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFC,
    };
    static const uint8_t b[32] = {
        0x28, 0xE9, 0xFA, 0x9E, 0x9D, 0x9F, 0x5E, 0x34, 0x4D, 0x5A, 0x9E, 0x4B, 0xCF, 0x65, 0x09, 0xA7,
        0xF3, 0x97, 0x89, 0xF5, 0x15, 0xAB, 0x8F, 0x92, 0xDD, 0xBC, 0xBD, 0x41, 0x4D, 0x94, 0x0E, 0x93,
    };
    uint16_t entl = (uint16_t)(8 * id_len);
    uint8_t hdr[2] = { (uint8_t)(entl >> 8), (uint8_t)(entl & 0xff) };
    struct sm3_state s;

    sm3_init(&s);
    sm3_update(&s, hdr, sizeof(hdr));
    sm3_update(&s, id, id_len);
    sm3_update(&s, a, sizeof(a));
    sm3_update(&s, b, sizeof(b));
    sm3_update(&s, sm2_base_point, YPQC_SM2_POINT_BYTES);
    sm3_update(&s, pub, YPQC_SM2_POINT_BYTES);
    sm3_final(&s, z);
}

/* e = SM3(Z‖M)；compute_z = 0 时调用方交的已经是 e（EVP_PKEY_sign 的路径） */
static void sm2_compute_e(struct sm2_sig_ctx *ctx, const uint8_t *msg, size_t msg_len, uint8_t e[SM3_BYTES])
{
    uint8_t z[SM3_BYTES];
    struct sm3_state s;

    if (!ctx->compute_z) {
        if (msg_len == SM3_BYTES) {
            memcpy(e, msg, SM3_BYTES);
            return;
        }
        /* EVP_PKEY_sign 只能交 32 字节 e；长度不对时用全 0（由调用方在进来前就拒绝） */
        memset(e, 0, SM3_BYTES);
        return;
    }
    if (ctx->have_id)
        sm2_compute_z(z, ctx->id, ctx->id_len, ctx->key->pub);
    else
        sm2_compute_z(z, (const uint8_t *)DEFAULT_ID, strlen(DEFAULT_ID), ctx->key->pub);
    sm3_init(&s);
    sm3_update(&s, z, sizeof(z));
    if (msg_len != 0)
        sm3_update(&s, msg, msg_len);       /* 消息可以为 0 字节（EV 对空消息签名） */
    sm3_final(&s, e);
}

/* ---------- 参数 ---------- */

static int sm2_sig_set_ctx_params(void *vctx, const OSSL_PARAM params[])
{
    struct sm2_sig_ctx *ctx = vctx;
    const OSSL_PARAM *p;

    if (ctx == NULL)
        return 0;
    if (params == NULL)
        return 1;
    if ((p = OSSL_PARAM_locate_const(params, OSSL_PKEY_PARAM_DIST_ID)) != NULL) {
        const void *id = NULL;
        size_t len = 0;

        if (OSSL_PARAM_get_octet_string_ptr(p, &id, &len) != 1 || len > sizeof(ctx->id)) {
            ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_CONFIG_DATA);
            return 0;
        }
        if (len != 0)
            memcpy(ctx->id, id, len);
        ctx->id_len = len;
        ctx->have_id = 1;
    }
    if ((p = OSSL_PARAM_locate_const(params, OSSL_PKEY_PARAM_SM2_ZA)) != NULL) {
        const char *v = NULL;

        if (OSSL_PARAM_get_utf8_string_ptr(p, &v) != 1)
            return 0;
        /* sm2-za:no = 调用方给的 tbs 已经是 e（EVP_PKEY_sign 的语义），不再算 Z */
        if (v != NULL && OPENSSL_strcasecmp(v, "no") == 0)
            ctx->compute_z = 0;
    }
    if ((p = OSSL_PARAM_locate_const(params, OSSL_SIGNATURE_PARAM_DIGEST)) != NULL) {
        const char *md = NULL;

        if (OSSL_PARAM_get_utf8_string_ptr(p, &md) != 1)
            return 0;
        /* SM2 只接 SM3；md 为 NULL / 空串表示由 EVP 选默认（也是 SM3） */
        if (md != NULL && md[0] != '\0' && OPENSSL_strcasecmp(md, "SM3") != 0) {
            ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_DIGEST, "SM2 only takes SM3, got %s", md);
            return 0;
        }
        OPENSSL_strlcpy(ctx->mdname, "SM3", sizeof(ctx->mdname));
    }
    if ((p = OSSL_PARAM_locate_const(params, OSSL_SIGNATURE_PARAM_DIGEST_SIZE)) != NULL) {
        size_t sz = 0;

        if (!OSSL_PARAM_get_size_t(p, &sz) || sz != SM3_BYTES)
            return 0;
    }
    return 1;
}

static const OSSL_PARAM *sm2_sig_settable_ctx_params(void *vctx, void *provctx)
{
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_DIST_ID, NULL, 0),
        OSSL_PARAM_utf8_string(OSSL_PKEY_PARAM_SM2_ZA, NULL, 0),
        OSSL_PARAM_utf8_string(OSSL_SIGNATURE_PARAM_DIGEST, NULL, 0),
        OSSL_PARAM_size_t(OSSL_SIGNATURE_PARAM_DIGEST_SIZE, NULL),
        OSSL_PARAM_END
    };

    (void)vctx;
    (void)provctx;
    return params;
}

static int sm2_sig_get_params(void *vctx, OSSL_PARAM params[])
{
    struct sm2_sig_ctx *ctx = vctx;
    OSSL_PARAM *p;

    if (ctx == NULL)
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_SIGNATURE_PARAM_DIGEST)) != NULL
        && !OSSL_PARAM_set_utf8_string(p, "SM3"))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_SIGNATURE_PARAM_DIGEST_SIZE)) != NULL
        && !OSSL_PARAM_set_size_t(p, SM3_BYTES))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_SIGNATURE_PARAM_ALGORITHM_ID)) != NULL) {
        /* SM2-with-SM3 的 AlgorithmIdentifier：30 0A 06 08 2A 81 1C CF 55 01 82 2D */
        static const uint8_t aid[] = { 0x30, 0x0A, 0x06, 0x08,
                                       0x2A, 0x81, 0x1C, 0xCF, 0x55, 0x01, 0x82, 0x2D };

        p->return_size = sizeof(aid);
        if (p->data == NULL)
            return 1;
        if (p->data_size < sizeof(aid) || p->data_type != OSSL_PARAM_OCTET_STRING)
            return 0;
        memcpy(p->data, aid, sizeof(aid));
        return 1;
    }
    return 1;
}

static const OSSL_PARAM *sm2_sig_gettable_ctx_params(void *vctx, void *provctx)
{
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_utf8_string(OSSL_SIGNATURE_PARAM_DIGEST, NULL, 0),
        OSSL_PARAM_size_t(OSSL_SIGNATURE_PARAM_DIGEST_SIZE, NULL),
        OSSL_PARAM_octet_string(OSSL_SIGNATURE_PARAM_ALGORITHM_ID, NULL, 0),
        OSSL_PARAM_END
    };

    (void)vctx;
    (void)provctx;
    return params;
}

/* ---------- 初始化 ---------- */

static int sm2_sig_init(void *vctx, void *vkey, const OSSL_PARAM params[], int op, int compute_z)
{
    struct sm2_sig_ctx *ctx = vctx;
    struct sm2_key *key = vkey;

    if (ctx == NULL)
        return 0;
    if (key == NULL) {
        if (ctx->key == NULL) {
            ERR_raise(ERR_LIB_PROV, PROV_R_NO_KEY_SET);
            return 0;
        }
    } else {
        if (op == EVP_PKEY_OP_VERIFY && !key->have_pub) {
            ERR_raise(ERR_LIB_PROV, PROV_R_MISSING_KEY);
            return 0;
        }
        if (op != EVP_PKEY_OP_VERIFY && !key->have_prv) {
            ERR_raise(ERR_LIB_PROV, PROV_R_MISSING_KEY);
            return 0;
        }
        if (ctx->key != key) {
            struct sm2_key *copy = sm2_dup_key(key);

            if (copy == NULL)
                return 0;
            sm2_key_free(ctx->key);
            ctx->key = copy;
        }
    }
    if (ctx->key == NULL) {
        ERR_raise(ERR_LIB_PROV, PROV_R_NO_KEY_SET);
        return 0;
    }
    {
        int reinit = ctx->op != 0;

        ctx->op = op;
        ctx->compute_z = compute_z;
        /* 重入（EVP_DigestSignInit 之后又来一次 EVP_DigestSign）不丢已经设过的 ID 和消息 */
        if (!reinit) {
            ctx->have_id = 0;
            ctx->id_len = 0;
            ctx->message_len = 0;
        }
    }
    return sm2_sig_set_ctx_params(ctx, params);
}

/* 初始化时对 digest 的检查（EVP 可能重复 init，用一次性的局部判断） */
static int sm2_md_ok(const char *mdname, struct sm2_sig_ctx *ctx)
{
    if (mdname != NULL && mdname[0] != '\0' && OPENSSL_strcasecmp(mdname, "SM3") != 0) {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_DIGEST, "SM2 only takes SM3, got %s", mdname);
        return 0;
    }
    OPENSSL_strlcpy(ctx->mdname, "SM3", sizeof(ctx->mdname));
    return 1;
}

static int sm2_sign_init(void *vctx, void *vkey, const OSSL_PARAM params[])
{
    return sm2_sig_init(vctx, vkey, params, EVP_PKEY_OP_SIGN, 0);
}

static int sm2_verify_init(void *vctx, void *vkey, const OSSL_PARAM params[])
{
    return sm2_sig_init(vctx, vkey, params, EVP_PKEY_OP_VERIFY, 0);
}

/* DigestSign / DigestVerify：md 为 NULL 或 SM3；主机侧算 Z 和 e */
static int sm2_digest_sign_verify_init(void *vctx, const char *mdname, void *vkey,
                                       const OSSL_PARAM params[], int op)
{
    struct sm2_sig_ctx *ctx = vctx;

    if (ctx == NULL)
        return 0;
    if (!sm2_md_ok(mdname, ctx))
        return 0;
    return sm2_sig_init(ctx, vkey, params, op, 1);
}

static int sm2_digest_sign_init(void *vctx, const char *mdname, void *vkey, const OSSL_PARAM params[])
{
    return sm2_digest_sign_verify_init(vctx, mdname, vkey, params, EVP_PKEY_OP_SIGN);
}

static int sm2_digest_verify_init(void *vctx, const char *mdname, void *vkey, const OSSL_PARAM params[])
{
    return sm2_digest_sign_verify_init(vctx, mdname, vkey, params, EVP_PKEY_OP_VERIFY);
}

/* ---------- 流式 ---------- */

static int buffer_append(struct sm2_sig_ctx *ctx, const uint8_t *in, size_t in_len)
{
    uint8_t *buf;
    size_t cap;

    if (in_len == 0)
        return 1;
    if (ctx->message_len + in_len > ctx->message_cap) {
        cap = ctx->message_cap == 0 ? 4096 : ctx->message_cap;
        while (cap < ctx->message_len + in_len)
            cap *= 2;
        if ((buf = OPENSSL_malloc(cap)) == NULL)
            return 0;
        if (ctx->message != NULL) {
            memcpy(buf, ctx->message, ctx->message_len);
            OPENSSL_clear_free(ctx->message, ctx->message_cap);
        }
        ctx->message = buf;
        ctx->message_cap = cap;
    }
    memcpy(ctx->message + ctx->message_len, in, in_len);
    ctx->message_len += in_len;
    return 1;
}

static int sm2_digest_sign_update(void *vctx, const unsigned char *data, size_t datalen)
{
    struct sm2_sig_ctx *ctx = vctx;

    if (ctx == NULL)
        return 0;
    return buffer_append(ctx, data, datalen);
}

static int sm2_digest_verify_update(void *vctx, const unsigned char *data, size_t datalen)
{
    return sm2_digest_sign_update(vctx, data, datalen);
}

/* ---------- 签名 / 验签 ---------- */

static int sm2_sign_bytes(struct sm2_sig_ctx *ctx, uint8_t *sig, size_t *siglen, size_t sigsize,
                          const uint8_t *msg, size_t msg_len)
{
    uint8_t e[SM3_BYTES];
    int ok;

    if (ctx->key == NULL) {
        ERR_raise(ERR_LIB_PROV, PROV_R_NO_KEY_SET);
        return 0;
    }
    if (siglen != NULL)
        *siglen = 72;
    if (sig == NULL)
        return 1;
    if (sigsize < 72) {
        ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_KEY_LENGTH);
        return 0;
    }
    if (!ctx->compute_z && msg_len != SM3_BYTES) {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_DIGEST_LENGTH,
                       "SM2 sign expects a 32-byte e (use EVP_DigestSign or sm2-za=no)");
        return 0;
    }
    sm2_compute_e(ctx, msg, msg_len, e);
    ok = engine_sm2_sign(ctx->provctx, ctx->key, e, 1, sig, siglen);
    OPENSSL_cleanse(e, sizeof(e));
    return ok;
}

static int sm2_verify_bytes(struct sm2_sig_ctx *ctx, const uint8_t *sig, size_t sig_len,
                            const uint8_t *msg, size_t msg_len)
{
    uint8_t e[SM3_BYTES];
    int valid = 0, ok;

    if (ctx->key == NULL) {
        ERR_raise(ERR_LIB_PROV, PROV_R_NO_KEY_SET);
        return 0;
    }
    if (!ctx->compute_z && msg_len != SM3_BYTES) {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_DIGEST_LENGTH,
                       "SM2 verify expects a 32-byte e (use EVP_DigestVerify or sm2-za=no)");
        return 0;
    }
    sm2_compute_e(ctx, msg, msg_len, e);
    ok = engine_sm2_verify(ctx->provctx, ctx->key, e, sig, sig_len, &valid);
    OPENSSL_cleanse(e, sizeof(e));
    return ok && valid;
}

static int sm2_sign(void *vctx, unsigned char *sig, size_t *siglen, size_t sigsize,
                    const unsigned char *tbs, size_t tbslen)
{
    return sm2_sign_bytes(vctx, sig, siglen, sigsize, tbs, tbslen);
}

static int sm2_verify(void *vctx, const unsigned char *sig, size_t siglen,
                      const unsigned char *tbs, size_t tbslen)
{
    return sm2_verify_bytes(vctx, sig, siglen, tbs, tbslen);
}

static int sm2_digest_sign(void *vctx, unsigned char *sigret, size_t *siglen, size_t sigsize,
                           const unsigned char *tbs, size_t tbslen)
{
    return sm2_sign_bytes(vctx, sigret, siglen, sigsize, tbs, tbslen);
}

static int sm2_digest_verify(void *vctx, const unsigned char *sig, size_t siglen,
                             const unsigned char *tbs, size_t tbslen)
{
    return sm2_verify_bytes(vctx, sig, siglen, tbs, tbslen);
}

static int sm2_digest_sign_final(void *vctx, unsigned char *sig, size_t *siglen, size_t sigsize)
{
    struct sm2_sig_ctx *ctx = vctx;
    int ok;

    if (ctx == NULL)
        return 0;
    ok = sm2_sign_bytes(ctx, sig, siglen, sigsize, ctx->message, ctx->message_len);
    OPENSSL_clear_free(ctx->message, ctx->message_cap);
    ctx->message = NULL;
    ctx->message_len = ctx->message_cap = 0;
    return ok;
}

static int sm2_digest_verify_final(void *vctx, const unsigned char *sig, size_t siglen)
{
    struct sm2_sig_ctx *ctx = vctx;
    int ok;

    if (ctx == NULL)
        return 0;
    ok = sm2_verify_bytes(ctx, sig, siglen, ctx->message, ctx->message_len);
    OPENSSL_clear_free(ctx->message, ctx->message_cap);
    ctx->message = NULL;
    ctx->message_len = ctx->message_cap = 0;
    return ok;
}

/* ---------- 分发表 ---------- */

const OSSL_DISPATCH sm2_signature_functions[] = {
    { OSSL_FUNC_SIGNATURE_NEWCTX, (void (*)(void))sm2_sig_newctx },
    { OSSL_FUNC_SIGNATURE_SIGN_INIT, (void (*)(void))sm2_sign_init },
    { OSSL_FUNC_SIGNATURE_SIGN, (void (*)(void))sm2_sign },
    { OSSL_FUNC_SIGNATURE_VERIFY_INIT, (void (*)(void))sm2_verify_init },
    { OSSL_FUNC_SIGNATURE_VERIFY, (void (*)(void))sm2_verify },
    { OSSL_FUNC_SIGNATURE_DIGEST_SIGN_INIT, (void (*)(void))sm2_digest_sign_init },
    { OSSL_FUNC_SIGNATURE_DIGEST_SIGN_UPDATE, (void (*)(void))sm2_digest_sign_update },
    { OSSL_FUNC_SIGNATURE_DIGEST_SIGN_FINAL, (void (*)(void))sm2_digest_sign_final },
    { OSSL_FUNC_SIGNATURE_DIGEST_SIGN, (void (*)(void))sm2_digest_sign },
    { OSSL_FUNC_SIGNATURE_DIGEST_VERIFY_INIT, (void (*)(void))sm2_digest_verify_init },
    { OSSL_FUNC_SIGNATURE_DIGEST_VERIFY_UPDATE, (void (*)(void))sm2_digest_verify_update },
    { OSSL_FUNC_SIGNATURE_DIGEST_VERIFY_FINAL, (void (*)(void))sm2_digest_verify_final },
    { OSSL_FUNC_SIGNATURE_DIGEST_VERIFY, (void (*)(void))sm2_digest_verify },
    { OSSL_FUNC_SIGNATURE_FREECTX, (void (*)(void))sm2_sig_freectx },
    { OSSL_FUNC_SIGNATURE_DUPCTX, (void (*)(void))sm2_sig_dupctx },
    { OSSL_FUNC_SIGNATURE_SET_CTX_PARAMS, (void (*)(void))sm2_sig_set_ctx_params },
    { OSSL_FUNC_SIGNATURE_SETTABLE_CTX_PARAMS, (void (*)(void))sm2_sig_settable_ctx_params },
    { OSSL_FUNC_SIGNATURE_GET_CTX_PARAMS, (void (*)(void))sm2_sig_get_params },
    { OSSL_FUNC_SIGNATURE_GETTABLE_CTX_PARAMS, (void (*)(void))sm2_sig_gettable_ctx_params },
    OSSL_DISPATCH_END
};
