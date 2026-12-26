/*
 * ML-DSA 签名 / 验签（OSSL_OP_SIGNATURE）
 *
 * 接口和行为照搬默认 provider（Tongsuo providers/implementations/signature/ml_dsa_sig.c）：
 *   - 三条入口都能用：EVP_PKEY_sign / EVP_PKEY_verify（一次性 tbs）、
 *     EVP_DigestSign（TLS 1.3 的 CertificateVerify 走这条，md 传 NULL，消息原样就是 M′）、
 *     EVP_PKEY_sign_message_update/final（主机侧流式拼 M′，支持任意长度的消息）；
 *   - 参数：context-string、deterministic、mu、message-encoding、test-entropy、signature，
 *     含义和默认 provider 一致（deterministic=1 → rnd = 0³²；test-entropy 32 字节 → 直接当 rnd）；
 *   - 引擎只做确定性运算：μ 在主机侧算好（μ = SHAKE256(tr‖M′, 64)），消息本身不进引擎。
 * 三种 M′ 编码（FIPS 204 Algorithm 2 / 3）：
 *   pure     M′ = 0x00‖len(ctx)‖ctx‖msg              （message-encoding = 1，默认）
 *   preHash  M′ = 0x01‖len(ctx)‖ctx‖OID‖PH(msg)       （message-encoding = 0 且调用方给的是预哈希？
 *                                                      不支持：预哈希需要摘要 OID 参数，由调用方自己拼好再交 μ）
 *   raw      M′ = msg                                 （mu = 1，调用方直接交 μ）
 * 这里只实现 pure 和 μ 直通；pre-hash 变体的 OID 由调用方（TLS 栈）决定，provider 看不到，交 μ 直通。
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
#include "sponge_function.h"

#define MU_BYTES        YPQC_ML_DSA_MU_BYTES
#define RANDOM_BYTES    YPQC_ML_DSA_RANDOM_BYTES
#define DSA_TR_BYTES    YPQC_ML_DSA_TR_BYTES

/* message-encoding 的取值（和默认 provider 相同） */
#define MESSAGE_ENCODE_RAW      0
#define MESSAGE_ENCODE_PURE     1

struct dsa_sig_ctx {
    struct provider_ctx *provctx;
    struct dsa_key *key;
    int evp_type;
    int op;
    int deterministic;
    int mu;                         /* 1 = 调用方直接给 μ */
    int msg_encode;
    uint8_t context[YPQC_ML_DSA_CONTEXT_MAX];
    size_t context_len;
    int have_entropy;
    uint8_t entropy[RANDOM_BYTES];

    /* M′：流式 update 时攒起来，final 时算 μ；也用于一次性接口 */
    uint8_t *message;
    size_t message_len, message_cap;
    const uint8_t *verify_sig;      /* verify_message_final 用：待验证的签名 */
    size_t verify_sig_len;
};

/* ---------- 上下文 ---------- */

static void *dsa_sig_newctx(void *provctx, unsigned int alg)
{
    struct dsa_sig_ctx *ctx = OPENSSL_zalloc(sizeof(*ctx));

    if (ctx == NULL)
        return NULL;
    ctx->provctx = provctx;
    ctx->evp_type = (int)alg;
    ctx->msg_encode = MESSAGE_ENCODE_PURE;
    return ctx;
}

static void dsa_sig_freectx(void *vctx)
{
    struct dsa_sig_ctx *ctx = vctx;

    if (ctx == NULL)
        return;
    OPENSSL_cleanse(ctx->context, sizeof(ctx->context));
    OPENSSL_cleanse(ctx->entropy, sizeof(ctx->entropy));
    OPENSSL_clear_free(ctx->message, ctx->message_cap);
    OPENSSL_clear_free(ctx, sizeof(*ctx));
}

static void *dsa_sig_dupctx(void *vctx)
{
    struct dsa_sig_ctx *src = vctx, *dst;

    if (src == NULL || (dst = OPENSSL_malloc(sizeof(*dst))) == NULL)
        return NULL;
    *dst = *src;
    dst->message = NULL;
    dst->message_cap = 0;
    if (src->message != NULL) {
        if ((dst->message = OPENSSL_malloc(src->message_cap)) == NULL) {
            OPENSSL_free(dst);
            return NULL;
        }
        memcpy(dst->message, src->message, src->message_len);
    }
    /* 熵只能用一次，复制出来的上下文不继承 */
    dst->have_entropy = 0;
    OPENSSL_cleanse(dst->entropy, sizeof(dst->entropy));
    return dst;
}

static int dsa_sig_set_ctx_params(void *vctx, const OSSL_PARAM params[])
{
    struct dsa_sig_ctx *ctx = vctx;
    const OSSL_PARAM *p;

    if (ctx == NULL)
        return 0;
    if (params == NULL)
        return 1;

    if ((p = OSSL_PARAM_locate_const(params, OSSL_SIGNATURE_PARAM_CONTEXT_STRING)) != NULL) {
        void *buf = ctx->context;
        size_t len = 0;

        ctx->context_len = 0;
        if (!OSSL_PARAM_get_octet_string(p, &buf, sizeof(ctx->context), &len)
            || len > YPQC_ML_DSA_CONTEXT_MAX) {
            ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_CONFIG_DATA);
            return 0;
        }
        ctx->context_len = len;
    }
    if ((p = OSSL_PARAM_locate_const(params, OSSL_SIGNATURE_PARAM_TEST_ENTROPY)) != NULL) {
        void *buf = ctx->entropy;
        size_t len = 0;

        ctx->have_entropy = 0;
        if (!OSSL_PARAM_get_octet_string(p, &buf, sizeof(ctx->entropy), &len)) {
            ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_SEED_LENGTH);
            return 0;
        }
        if (len != RANDOM_BYTES) {
            ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_SEED_LENGTH);
            return 0;
        }
        ctx->have_entropy = 1;
    }
    if ((p = OSSL_PARAM_locate_const(params, OSSL_SIGNATURE_PARAM_DETERMINISTIC)) != NULL
        && !OSSL_PARAM_get_int(p, &ctx->deterministic))
        return 0;
    if ((p = OSSL_PARAM_locate_const(params, OSSL_SIGNATURE_PARAM_MU)) != NULL
        && !OSSL_PARAM_get_int(p, &ctx->mu))
        return 0;
    if ((p = OSSL_PARAM_locate_const(params, OSSL_SIGNATURE_PARAM_MESSAGE_ENCODING)) != NULL
        && !OSSL_PARAM_get_int(p, &ctx->msg_encode))
        return 0;
    if ((p = OSSL_PARAM_locate_const(params, OSSL_SIGNATURE_PARAM_SIGNATURE)) != NULL) {
        const void *sig = NULL;

        if (!OSSL_PARAM_get_octet_string_ptr(p, &sig, &ctx->verify_sig_len))
            return 0;
        ctx->verify_sig = sig;
    }
    return 1;
}

/* ---------- M′ 和 μ ---------- */

/* M′ = 0x00‖len(ctx)‖ctx‖msg（FIPS 204 Algorithm 2 第 10 步） */
static int build_prime(struct dsa_sig_ctx *ctx, const uint8_t *msg, size_t msg_len, uint8_t **out,
                       size_t *out_len)
{
    uint8_t *buf;

    if (msg_len > SIZE_MAX - 2 - ctx->context_len)
        return 0;
    *out_len = 2 + ctx->context_len + msg_len;
    if ((buf = OPENSSL_malloc(*out_len)) == NULL)
        return 0;
    buf[0] = 0x00;
    buf[1] = (uint8_t)ctx->context_len;
    memcpy(buf + 2, ctx->context, ctx->context_len);
    memcpy(buf + 2 + ctx->context_len, msg, msg_len);
    *out = buf;
    return 1;
}

/* μ = SHAKE256(tr‖M′, 64)；achieve_mu 给的是 M′ */
static void mu_from_prime(uint8_t mu[MU_BYTES], const uint8_t tr[DSA_TR_BYTES], const uint8_t *m_prime,
                          size_t len)
{
    struct sponge_state s;

    sponge_init(&s, SPONGE_RATE_SHAKE256, 0x1f);
    sponge_absorb(&s, tr, DSA_TR_BYTES);
    sponge_absorb(&s, m_prime, len);
    sponge_squeeze(&s, mu, MU_BYTES);
    sponge_wipe(&s);
}

/* 一次性接口的 M′ → μ；mu = 1 时 msg 本身就是 μ */
static int compute_mu(struct dsa_sig_ctx *ctx, const uint8_t *msg, size_t msg_len, uint8_t mu[MU_BYTES])
{
    uint8_t *prime = NULL;
    size_t prime_len = 0;
    int ok = 1;

    if (ctx->key == NULL || !ctx->key->have_pub) {
        ERR_raise(ERR_LIB_PROV, PROV_R_NO_KEY_SET);
        return 0;
    }
    if (ctx->mu) {
        if (msg_len != MU_BYTES) {
            ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_KEY_LENGTH);
            return 0;
        }
        memcpy(mu, msg, MU_BYTES);
        return 1;
    }
    if (ctx->msg_encode == MESSAGE_ENCODE_RAW) {
        mu_from_prime(mu, ctx->key->tr, msg, msg_len);
        return 1;
    }
    ok = build_prime(ctx, msg, msg_len, &prime, &prime_len);
    if (ok)
        mu_from_prime(mu, ctx->key->tr, prime, prime_len);
    OPENSSL_clear_free(prime, prime_len);
    return ok;
}

/* 签名用的 rnd：test-entropy > deterministic(0³²) > 主机 DRBG */
static int sign_rnd(struct dsa_sig_ctx *ctx, uint8_t rnd[RANDOM_BYTES])
{
    if (ctx->have_entropy) {
        memcpy(rnd, ctx->entropy, RANDOM_BYTES);
        /* test-entropy 只能用一次 */
        OPENSSL_cleanse(ctx->entropy, sizeof(ctx->entropy));
        ctx->have_entropy = 0;
        return 1;
    }
    if (ctx->deterministic) {
        memset(rnd, 0, RANDOM_BYTES);
        return 1;
    }
    return RAND_priv_bytes_ex(ctx->provctx->libctx, rnd, RANDOM_BYTES,
                              ctx->key->params->security_bits) > 0;
}

/* ---------- 初始化 ---------- */

static int dsa_sig_init(void *vctx, void *vkey, const OSSL_PARAM params[], int op)
{
    struct dsa_sig_ctx *ctx = vctx;

    if (ctx == NULL)
        return 0;
    if (vkey == NULL && ctx->key == NULL) {
        ERR_raise(ERR_LIB_PROV, PROV_R_NO_KEY_SET);
        return 0;
    }
    if (vkey != NULL) {
        struct dsa_key *key = vkey;

        if (op == EVP_PKEY_OP_VERIFY && !key->have_pub) {
            ERR_raise(ERR_LIB_PROV, PROV_R_MISSING_KEY);
            return 0;
        }
        if (op != EVP_PKEY_OP_VERIFY && !key->have_prv) {
            ERR_raise(ERR_LIB_PROV, PROV_R_MISSING_KEY);
            return 0;
        }
        if (ctx->key != NULL && ctx->key != key)
            dsa_key_free(ctx->key);         /* 上下文自己持有一份引用 */
        ctx->key = key;
    }
    ctx->op = op;
    ctx->mu = 0;
    ctx->message_len = 0;
    ctx->verify_sig = NULL;
    ctx->verify_sig_len = 0;
    return dsa_sig_set_ctx_params(ctx, params);
}

static int dsa_sign_init(void *vctx, void *vkey, const OSSL_PARAM params[])
{
    return dsa_sig_init(vctx, vkey, params, EVP_PKEY_OP_SIGN);
}

static int dsa_verify_init(void *vctx, void *vkey, const OSSL_PARAM params[])
{
    return dsa_sig_init(vctx, vkey, params, EVP_PKEY_OP_VERIFY);
}

static int dsa_sign_message_init(void *vctx, void *vkey, const OSSL_PARAM params[])
{
    return dsa_sig_init(vctx, vkey, params, EVP_PKEY_OP_SIGN);
}

static int dsa_verify_message_init(void *vctx, void *vkey, const OSSL_PARAM params[])
{
    return dsa_sig_init(vctx, vkey, params, EVP_PKEY_OP_VERIFY);
}

/* EVP_DigestSign / EVP_DigestVerify 的入口：ML-DSA 不接摘要，mdname 必须为空。
 * 默认 provider 把两个入口合成一个函数，是因为它不区分签名和验签的密钥要求；
 * 这里分开传 op，验签时才不会因为没有私钥而被拒（TLS 1.3 验 CertificateVerify 就是这条路）。 */
static int dsa_digest_sign_verify_init(void *vctx, const char *mdname, void *vkey,
                                       const OSSL_PARAM params[], int op)
{
    struct dsa_sig_ctx *ctx = vctx;

    if (ctx == NULL)
        return 0;
    if (mdname != NULL && mdname[0] != '\0') {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_DIGEST, "%s does not take a digest",
                       ctx->key != NULL ? ctx->key->params->name : "ML-DSA");
        return 0;
    }
    return dsa_sig_init(vctx, vkey, params, op);
}

static int dsa_digest_sign_init(void *vctx, const char *mdname, void *vkey, const OSSL_PARAM params[])
{
    return dsa_digest_sign_verify_init(vctx, mdname, vkey, params, EVP_PKEY_OP_SIGN);
}

static int dsa_digest_verify_init(void *vctx, const char *mdname, void *vkey, const OSSL_PARAM params[])
{
    return dsa_digest_sign_verify_init(vctx, mdname, vkey, params, EVP_PKEY_OP_VERIFY);
}

/* ---------- 流式 M′（EVP_PKEY_sign_message_update / final） ---------- */

static int buffer_append(struct dsa_sig_ctx *ctx, const uint8_t *in, size_t in_len)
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

static int dsa_sign_message_update(void *vctx, const unsigned char *in, size_t inlen)
{
    struct dsa_sig_ctx *ctx = vctx;

    if (ctx == NULL)
        return 0;
    return buffer_append(ctx, in, inlen);
}

static int dsa_verify_message_update(void *vctx, const unsigned char *in, size_t inlen)
{
    return dsa_sign_message_update(vctx, in, inlen);
}

/* ---------- 签名 / 验签 ---------- */

static int dsa_sign_bytes(struct dsa_sig_ctx *ctx, uint8_t *sig, size_t *siglen, size_t sigsize,
                          const uint8_t *msg, size_t msg_len)
{
    const struct dsa_params *p;
    uint8_t mu[MU_BYTES], rnd[RANDOM_BYTES];
    int ok;

    if (ctx->key == NULL || (p = ctx->key->params) == NULL) {
        ERR_raise(ERR_LIB_PROV, PROV_R_NO_KEY_SET);
        return 0;
    }
    if (siglen != NULL)
        *siglen = p->sig_bytes;                 /* 和默认 provider 一致：先回填长度 */
    if (sig == NULL)
        return 1;                               /* 只问长度 */
    if (sigsize < p->sig_bytes) {
        ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_KEY_LENGTH);
        return 0;
    }
    ok = compute_mu(ctx, msg, msg_len, mu) && sign_rnd(ctx, rnd)
         && engine_dsa_sign(ctx->provctx, p, ctx->key->sk, mu, rnd, sig);
    OPENSSL_cleanse(mu, sizeof(mu));
    OPENSSL_cleanse(rnd, sizeof(rnd));
    return ok;
}

static int dsa_verify_bytes(struct dsa_sig_ctx *ctx, const uint8_t *sig, size_t sig_len,
                            const uint8_t *msg, size_t msg_len)
{
    const struct dsa_params *p;
    uint8_t mu[MU_BYTES];
    int valid = 0, ok;

    if (ctx->key == NULL || (p = ctx->key->params) == NULL) {
        ERR_raise(ERR_LIB_PROV, PROV_R_NO_KEY_SET);
        return 0;
    }
    if (sig_len != p->sig_bytes) {
        ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_SIGNATURE_SIZE);
        return 0;
    }
    ok = compute_mu(ctx, msg, msg_len, mu)
         && engine_dsa_verify(ctx->provctx, p, ctx->key->pk, mu, sig, &valid);
    OPENSSL_cleanse(mu, sizeof(mu));
    /* 验签不通过不是错误，直接返回 0（和默认 provider 一致，调用方看返回值） */
    return ok && valid;
}

static int dsa_sign(void *vctx, unsigned char *sig, size_t *siglen, size_t sigsize,
                    const unsigned char *tbs, size_t tbslen)
{
    return dsa_sign_bytes(vctx, sig, siglen, sigsize, tbs, tbslen);
}

static int dsa_verify(void *vctx, const unsigned char *sig, size_t siglen,
                      const unsigned char *tbs, size_t tbslen)
{
    return dsa_verify_bytes(vctx, sig, siglen, tbs, tbslen);
}

static int dsa_digest_sign(void *vctx, unsigned char *sigret, size_t *siglen, size_t sigsize,
                           const unsigned char *tbs, size_t tbslen)
{
    return dsa_sign_bytes(vctx, sigret, siglen, sigsize, tbs, tbslen);
}

static int dsa_digest_verify(void *vctx, const unsigned char *sig, size_t siglen,
                             const unsigned char *tbs, size_t tbslen)
{
    return dsa_verify_bytes(vctx, sig, siglen, tbs, tbslen);
}

static int dsa_sign_message_final(void *vctx, unsigned char *sig, size_t *siglen, size_t sigsize)
{
    struct dsa_sig_ctx *ctx = vctx;
    int ok;

    if (ctx == NULL)
        return 0;
    ok = dsa_sign_bytes(ctx, sig, siglen, sigsize, ctx->message, ctx->message_len);
    OPENSSL_clear_free(ctx->message, ctx->message_cap);
    ctx->message = NULL;
    ctx->message_len = ctx->message_cap = 0;
    return ok;
}

static int dsa_verify_message_final(void *vctx)
{
    struct dsa_sig_ctx *ctx = vctx;
    int ok;

    if (ctx == NULL)
        return 0;
    if (ctx->verify_sig == NULL) {
        ERR_raise(ERR_LIB_PROV, PROV_R_NO_KEY_SET);
        return 0;
    }
    ok = dsa_verify_bytes(ctx, ctx->verify_sig, ctx->verify_sig_len, ctx->message, ctx->message_len);
    OPENSSL_clear_free(ctx->message, ctx->message_cap);
    ctx->message = NULL;
    ctx->message_len = ctx->message_cap = 0;
    return ok;
}

/* ---------- 参数表 ---------- */

static const OSSL_PARAM *dsa_sig_settable_ctx_params(void *vctx, void *provctx)
{
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_octet_string(OSSL_SIGNATURE_PARAM_CONTEXT_STRING, NULL, 0),
        OSSL_PARAM_octet_string(OSSL_SIGNATURE_PARAM_TEST_ENTROPY, NULL, 0),
        OSSL_PARAM_int(OSSL_SIGNATURE_PARAM_DETERMINISTIC, 0),
        OSSL_PARAM_int(OSSL_SIGNATURE_PARAM_MU, 0),
        OSSL_PARAM_int(OSSL_SIGNATURE_PARAM_MESSAGE_ENCODING, 0),
        OSSL_PARAM_octet_string(OSSL_SIGNATURE_PARAM_SIGNATURE, NULL, 0),
        OSSL_PARAM_END
    };

    (void)vctx;
    (void)provctx;
    return params;
}

static int dsa_sig_get_params(void *vctx, OSSL_PARAM params[])
{
    struct dsa_sig_ctx *ctx = vctx;
    OSSL_PARAM *p;

    if (ctx == NULL)
        return 0;
    /* 算法标识（DER 的 AlgorithmIdentifier）留给默认 provider 的编解码器；这里只回长度 */
    if ((p = OSSL_PARAM_locate(params, OSSL_SIGNATURE_PARAM_ALGORITHM_ID)) != NULL) {
        p->return_size = 0;
        if (p->data != NULL && p->data_size < 1)
            return 0;
    }
    return 1;
}

static const OSSL_PARAM *dsa_sig_gettable_ctx_params(void *vctx, void *provctx)
{
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_octet_string(OSSL_SIGNATURE_PARAM_ALGORITHM_ID, NULL, 0),
        OSSL_PARAM_END
    };

    (void)vctx;
    (void)provctx;
    return params;
}

/* ---------- 分发表 ---------- */

#define SIGNATURE_VARIANT(bits)                                                                   \
    static void *ml_dsa_##bits##_newctx(void *provctx, const char *propq)                          \
    {                                                                                             \
        (void)propq;                                                                              \
        return dsa_sig_newctx(provctx, EVP_PKEY_ML_DSA_##bits);                                    \
    }                                                                                             \
    const OSSL_DISPATCH ml_dsa_##bits##_signature_functions[] = {                                  \
        { OSSL_FUNC_SIGNATURE_NEWCTX, (void (*)(void))ml_dsa_##bits##_newctx },                    \
        { OSSL_FUNC_SIGNATURE_SIGN_INIT, (void (*)(void))dsa_sign_init },                          \
        { OSSL_FUNC_SIGNATURE_SIGN, (void (*)(void))dsa_sign },                                    \
        { OSSL_FUNC_SIGNATURE_VERIFY_INIT, (void (*)(void))dsa_verify_init },                      \
        { OSSL_FUNC_SIGNATURE_VERIFY, (void (*)(void))dsa_verify },                                \
        { OSSL_FUNC_SIGNATURE_DIGEST_SIGN_INIT, (void (*)(void))dsa_digest_sign_init },             \
        { OSSL_FUNC_SIGNATURE_DIGEST_SIGN_UPDATE, (void (*)(void))dsa_sign_message_update },        \
        { OSSL_FUNC_SIGNATURE_DIGEST_SIGN_FINAL, (void (*)(void))dsa_sign_message_final },          \
        { OSSL_FUNC_SIGNATURE_DIGEST_SIGN, (void (*)(void))dsa_digest_sign },                      \
        { OSSL_FUNC_SIGNATURE_DIGEST_VERIFY_INIT, (void (*)(void))dsa_digest_verify_init },           \
        { OSSL_FUNC_SIGNATURE_DIGEST_VERIFY_UPDATE, (void (*)(void))dsa_verify_message_update },    \
        { OSSL_FUNC_SIGNATURE_DIGEST_VERIFY_FINAL, (void (*)(void))dsa_verify_message_final },      \
        { OSSL_FUNC_SIGNATURE_DIGEST_VERIFY, (void (*)(void))dsa_digest_verify },                   \
        { OSSL_FUNC_SIGNATURE_SIGN_MESSAGE_INIT, (void (*)(void))dsa_sign_message_init },           \
        { OSSL_FUNC_SIGNATURE_SIGN_MESSAGE_UPDATE, (void (*)(void))dsa_sign_message_update },       \
        { OSSL_FUNC_SIGNATURE_SIGN_MESSAGE_FINAL, (void (*)(void))dsa_sign_message_final },         \
        { OSSL_FUNC_SIGNATURE_VERIFY_MESSAGE_INIT, (void (*)(void))dsa_verify_message_init },       \
        { OSSL_FUNC_SIGNATURE_VERIFY_MESSAGE_UPDATE, (void (*)(void))dsa_verify_message_update },    \
        { OSSL_FUNC_SIGNATURE_VERIFY_MESSAGE_FINAL, (void (*)(void))dsa_verify_message_final },      \
        { OSSL_FUNC_SIGNATURE_FREECTX, (void (*)(void))dsa_sig_freectx },                          \
        { OSSL_FUNC_SIGNATURE_DUPCTX, (void (*)(void))dsa_sig_dupctx },                            \
        { OSSL_FUNC_SIGNATURE_SET_CTX_PARAMS, (void (*)(void))dsa_sig_set_ctx_params },             \
        { OSSL_FUNC_SIGNATURE_SETTABLE_CTX_PARAMS, (void (*)(void))dsa_sig_settable_ctx_params },    \
        { OSSL_FUNC_SIGNATURE_GET_CTX_PARAMS, (void (*)(void))dsa_sig_get_params },                 \
        { OSSL_FUNC_SIGNATURE_GETTABLE_CTX_PARAMS, (void (*)(void))dsa_sig_gettable_ctx_params },    \
        OSSL_DISPATCH_END                                                                          \
    }

SIGNATURE_VARIANT(44);
SIGNATURE_VARIANT(65);
SIGNATURE_VARIANT(87);
