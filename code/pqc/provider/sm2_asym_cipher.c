/*
 * SM2 非对称加密 / 解密（OSSL_OP_ASYM_CIPHER，GB/T 32918.4，TLCP 握手用）
 *
 * 默认 provider（Tongsuo providers/implementations/asymciphers/sm2_enc.c +
 * crypto/sm2/sm2_crypt.c）的密文是 DER 的 SEQUENCE{C1x INTEGER, C1y INTEGER, C3 OCTET STRING,
 * C2 OCTET STRING}。要和它互通，输出默认就是这个格式，可以用 output 参数换：
 *   output = "der"（默认，和默认 provider 一致）、"raw"（0x04‖x1‖y1‖C3‖C2，GB/T 32918.4 顺序）、
 *            "raw-c1c2c3"（0x04‖x1‖y1‖C2‖C3，旧实现顺序）
 * 解密两种输入都认（按首字节 0x30 / 0x04 判断），不看 output 参数。
 *
 * C1 = [k]G、[k]P_B、[d]C1 都由引擎做（标量乘，0x06）；主机侧只做 KDF（X9.63 + SM3）、异或、
 * SM3(x2‖M‖y2) 和 DER 打包。k 由主机 DRBG 取；KDF 输出全 0 时换 k 重来（标准要求）。
 * 解密失败（C1 不在曲线上、C3 不匹配）一律返回 0，不留明文、不区分原因。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#include <string.h>
#include <openssl/core_dispatch.h>
#include <openssl/core_names.h>
#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/params.h>
#include <openssl/proverr.h>
#include <openssl/rand.h>
#include "device_request.h"
#include "message_digest.h"
#include "provider_internal.h"

#define SM3_BYTES       32
#define SM2_POINT       64
#define C1_BYTES        65              /* 0x04‖x‖y */
#define RAW_OVERHEAD    (C1_BYTES + SM3_BYTES)

enum output_format { OUT_DER, OUT_RAW_C1C3C2, OUT_RAW_C1C2C3 };

struct sm2_cipher_ctx {
    struct provider_ctx *provctx;
    struct sm2_key *key;
    int op;
    int format;
};

/* ---------- KDF（GB/T 32918.4 §5.4.3：X9.63 + SM3） ---------- */

/* 输出全 0 时返回 0（标准要求换 k 重来） */
static int sm2_kdf(uint8_t *out, size_t out_len, const uint8_t z[64])
{
    uint8_t counter[4] = { 0, 0, 0, 1 }, digest[SM3_BYTES];
    struct sm3_state s;
    size_t done = 0, i;
    int all_zero = 1;

    if (out_len == 0)
        return 1;                       /* 空消息：没有 KDF 输出，全 0 检查不适用 */
    while (done < out_len) {
        size_t n = out_len - done < SM3_BYTES ? out_len - done : SM3_BYTES;

        sm3_init(&s);
        sm3_update(&s, z, 64);
        sm3_update(&s, counter, sizeof(counter));
        sm3_final(&s, digest);
        memcpy(out + done, digest, n);
        done += n;
        for (i = 4; i > 0; i--) {
            if (++counter[i - 1] != 0)
                break;
            if (i == 1) {
                OPENSSL_cleanse(digest, sizeof(digest));
                return 0;               /* 计数器溢出 */
            }
        }
    }
    for (i = 0; i < out_len; i++)
        all_zero &= out[i] == 0;
    OPENSSL_cleanse(digest, sizeof(digest));
    return !all_zero;
}

/* ---------- DER ---------- */

/* INTEGER 的编码长度（32 字节大端值） */
static size_t int_der_len(const uint8_t v[32])
{
    size_t skip = 0;

    while (skip < 32 && v[skip] == 0)
        skip++;
    if (skip == 32)
        return 3;
    return 2 + (32 - skip) + ((v[skip] & 0x80) ? 1 : 0);
}

static uint8_t *put_int(uint8_t *p, const uint8_t v[32])
{
    size_t skip = 0;

    while (skip < 32 && v[skip] == 0)
        skip++;
    *p++ = 0x02;
    if (skip == 32) {
        *p++ = 1;
        *p++ = 0;
        return p;
    }
    if (v[skip] & 0x80) {
        *p++ = (uint8_t)(32 - skip + 1);
        *p++ = 0;
    } else {
        *p++ = (uint8_t)(32 - skip);
    }
    memcpy(p, v + skip, 32 - skip);
    return p + 32 - skip;
}

/* OCTET STRING 头的长度（值长度 len） */
static size_t octet_der_len(size_t len)
{
    return len < 128 ? 2 + len : len < 256 ? 3 + len : 4 + len;
}

/* 长度上限（C1 坐标最长 33 字节），out == NULL 时用它给调用方 */
static size_t der_upper(size_t msg_len)
{
    size_t body = 2 * (2 + 33) + octet_der_len(SM3_BYTES) + octet_der_len(msg_len);

    return body < 256 ? 2 + body : 4 + body;
}

/* DER SEQUENCE{C1x, C1y, C3, C2}；返回总长度，失败 0 */
static size_t der_encode(const uint8_t c1[64], const uint8_t c3[32], const uint8_t *c2, size_t c2_len,
                         uint8_t *buf, size_t cap)
{
    size_t body = int_der_len(c1) + int_der_len(c1 + 32) + octet_der_len(SM3_BYTES)
                  + octet_der_len(c2_len);
    size_t hdr = body < 256 ? 2 : 4, total = hdr + body;
    uint8_t *p = buf;

    if (body >= 65536 || cap < total)
        return 0;
    *p++ = 0x30;
    if (hdr == 2) {
        *p++ = (uint8_t)body;
    } else {
        *p++ = 0x82;
        *p++ = (uint8_t)(body >> 8);
        *p++ = (uint8_t)body;
    }
    p = put_int(p, c1);
    p = put_int(p, c1 + 32);
    *p++ = 0x04;
    if (SM3_BYTES < 128) {
        *p++ = SM3_BYTES;
    } else {
        *p++ = 0x81;
        *p++ = SM3_BYTES;
    }
    memcpy(p, c3, SM3_BYTES);
    p += SM3_BYTES;
    *p++ = 0x04;
    if (c2_len < 128) {
        *p++ = (uint8_t)c2_len;
    } else if (c2_len < 256) {
        *p++ = 0x81;
        *p++ = (uint8_t)c2_len;
    } else {
        *p++ = 0x82;
        *p++ = (uint8_t)(c2_len >> 8);
        *p++ = (uint8_t)c2_len;
    }
    memcpy(p, c2, c2_len);
    p += c2_len;
    return (size_t)(p - buf);
}

/* 解 DER，取出 C1x/C1y（含 DER 头，1~33 字节）、C3、C2 */
static int der_decode(const uint8_t *buf, size_t len, const uint8_t **c1x, size_t *c1x_len,
                      const uint8_t **c1y, size_t *c1y_len, const uint8_t **c3, const uint8_t **c2,
                      size_t *c2_len)
{
    size_t i = 2, n, k;

    if (len < 4 || buf[0] != 0x30)
        return 0;
    n = buf[1];
    if (n & 0x80) {
        k = n & 0x7f;
        if (k == 1) {
            n = buf[2];
            i = 3;
        } else if (k == 2) {
            n = ((size_t)buf[2] << 8) | buf[3];
            i = 4;
        } else {
            return 0;
        }
    }
    if (i + n != len)
        return 0;
    if (i + 2 > len || buf[i] != 0x02)
        return 0;
    *c1x = buf + i + 2;
    *c1x_len = buf[i + 1];
    if (*c1x_len == 0 || *c1x_len > 33)
        return 0;
    i += 2 + *c1x_len;
    if (i + 2 > len || buf[i] != 0x02)
        return 0;
    *c1y = buf + i + 2;
    *c1y_len = buf[i + 1];
    if (*c1y_len == 0 || *c1y_len > 33)
        return 0;
    i += 2 + *c1y_len;
    if (i + 2 > len || buf[i] != 0x04 || buf[i + 1] != SM3_BYTES)
        return 0;
    *c3 = buf + i + 2;
    i += 2 + SM3_BYTES;
    if (i + 2 > len || buf[i] != 0x04)
        return 0;
    if (buf[i + 1] & 0x80) {
        k = buf[i + 1] & 0x7f;
        if (k != 2 || i + 4 > len)
            return 0;
        *c2_len = ((size_t)buf[i + 2] << 8) | buf[i + 3];
        i += 4;
    } else {
        *c2_len = buf[i + 1];
        i += 2;
    }
    if (i + *c2_len != len)
        return 0;
    *c2 = buf + i;
    return 1;
}

/* DER INTEGER（1~33 字节，可能有前导 0）→ 32 字节大端坐标 */
static int coord_from_der(const uint8_t *der, size_t der_len, uint8_t out[32])
{
    if (der_len == 33 && der[0] == 0) {
        der++;
        der_len = 32;
    }
    if (der_len == 0 || der_len > 32)
        return 0;
    memset(out, 0, 32);
    memcpy(out + 32 - der_len, der, der_len);
    return 1;
}

/* ---------- 上下文 ---------- */

static struct sm2_key *sm2_cipher_key_copy(const struct sm2_key *key)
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

static void *sm2_cipher_newctx(void *provctx)
{
    struct sm2_cipher_ctx *ctx = OPENSSL_zalloc(sizeof(*ctx));

    if (ctx == NULL)
        return NULL;
    ctx->provctx = provctx;
    ctx->format = OUT_DER;
    return ctx;
}

static void sm2_cipher_freectx(void *vctx)
{
    struct sm2_cipher_ctx *ctx = vctx;

    if (ctx == NULL)
        return;
    sm2_key_free(ctx->key);
    OPENSSL_clear_free(ctx, sizeof(*ctx));
}

static void *sm2_cipher_dupctx(void *vctx)
{
    struct sm2_cipher_ctx *src = vctx, *dst;

    if (src == NULL || (dst = OPENSSL_zalloc(sizeof(*dst))) == NULL)
        return NULL;
    *dst = *src;
    dst->key = NULL;
    if (src->key != NULL && (dst->key = sm2_cipher_key_copy(src->key)) == NULL) {
        OPENSSL_free(dst);
        return NULL;
    }
    return dst;
}

static int sm2_cipher_set_ctx_params(void *vctx, const OSSL_PARAM params[])
{
    struct sm2_cipher_ctx *ctx = vctx;
    const OSSL_PARAM *p;

    if (ctx == NULL)
        return 0;
    if (params == NULL)
        return 1;
    if ((p = OSSL_PARAM_locate_const(params, OSSL_ASYM_CIPHER_PARAM_OAEP_DIGEST)) != NULL) {
        const char *md = NULL;

        /* SM2 的 KDF 固定用 SM3；默认 provider 的 digest 参数同名，值只接受 SM3 */
        if (OSSL_PARAM_get_utf8_string_ptr(p, &md) != 1)
            return 0;
        if (md != NULL && md[0] != '\0' && OPENSSL_strcasecmp(md, "SM3") != 0) {
            ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_DIGEST, "SM2 only takes SM3, got %s", md);
            return 0;
        }
    }
    if ((p = OSSL_PARAM_locate_const(params, "output")) != NULL) {
        const char *fmt = NULL;

        if (OSSL_PARAM_get_utf8_string_ptr(p, &fmt) != 1 || fmt == NULL)
            return 0;
        if (OPENSSL_strcasecmp(fmt, "der") == 0)
            ctx->format = OUT_DER;
        else if (OPENSSL_strcasecmp(fmt, "raw") == 0)
            ctx->format = OUT_RAW_C1C3C2;
        else if (OPENSSL_strcasecmp(fmt, "raw-c1c2c3") == 0)
            ctx->format = OUT_RAW_C1C2C3;
        else {
            ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_CONFIG_DATA, "SM2 output = %s", fmt);
            return 0;
        }
    }
    return 1;
}

static const OSSL_PARAM *sm2_cipher_settable_ctx_params(void *vctx, void *provctx)
{
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_utf8_string(OSSL_ASYM_CIPHER_PARAM_OAEP_DIGEST, NULL, 0),
        OSSL_PARAM_utf8_string("output", NULL, 0),
        OSSL_PARAM_END
    };

    (void)vctx;
    (void)provctx;
    return params;
}

static int sm2_cipher_get_ctx_params(void *vctx, OSSL_PARAM params[])
{
    struct sm2_cipher_ctx *ctx = vctx;
    OSSL_PARAM *p;

    if (ctx == NULL)
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_ASYM_CIPHER_PARAM_OAEP_DIGEST)) != NULL
        && !OSSL_PARAM_set_utf8_string(p, "SM3"))
        return 0;
    if ((p = OSSL_PARAM_locate(params, "output")) != NULL) {
        const char *fmt = ctx->format == OUT_DER ? "der"
                        : ctx->format == OUT_RAW_C1C3C2 ? "raw" : "raw-c1c2c3";

        if (!OSSL_PARAM_set_utf8_string(p, fmt))
            return 0;
    }
    return 1;
}

static const OSSL_PARAM *sm2_cipher_gettable_ctx_params(void *vctx, void *provctx)
{
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_utf8_string(OSSL_ASYM_CIPHER_PARAM_OAEP_DIGEST, NULL, 0),
        OSSL_PARAM_utf8_string("output", NULL, 0),
        OSSL_PARAM_END
    };

    (void)vctx;
    (void)provctx;
    return params;
}

static int sm2_cipher_init(void *vctx, void *vkey, const OSSL_PARAM params[], int op)
{
    struct sm2_cipher_ctx *ctx = vctx;
    struct sm2_key *key = vkey;

    if (ctx == NULL)
        return 0;
    if (key == NULL) {
        if (ctx->key == NULL) {
            ERR_raise(ERR_LIB_PROV, PROV_R_NO_KEY_SET);
            return 0;
        }
    } else {
        if (op == EVP_PKEY_OP_ENCRYPT && !key->have_pub) {
            ERR_raise(ERR_LIB_PROV, PROV_R_MISSING_KEY);
            return 0;
        }
        if (op == EVP_PKEY_OP_DECRYPT && !key->have_prv) {
            ERR_raise(ERR_LIB_PROV, PROV_R_MISSING_KEY);
            return 0;
        }
        if (ctx->key != key) {
            struct sm2_key *copy = sm2_cipher_key_copy(key);

            if (copy == NULL)
                return 0;
            sm2_key_free(ctx->key);
            ctx->key = copy;
        }
    }
    ctx->op = op;
    return sm2_cipher_set_ctx_params(ctx, params);
}

static int sm2_encrypt_init(void *vctx, void *vkey, const OSSL_PARAM params[])
{
    return sm2_cipher_init(vctx, vkey, params, EVP_PKEY_OP_ENCRYPT);
}

static int sm2_decrypt_init(void *vctx, void *vkey, const OSSL_PARAM params[])
{
    return sm2_cipher_init(vctx, vkey, params, EVP_PKEY_OP_DECRYPT);
}

/* ---------- 加密 ---------- */

/* 一次成功的加密；返回 1，*clen 是密文长度（写进 cipher[cap]） */
static int encrypt_once(struct sm2_cipher_ctx *ctx, const uint8_t *in, size_t inlen, uint8_t *cipher,
                        size_t cap, size_t *clen)
{
    uint8_t c1[SM2_POINT], kp[SM2_POINT], k[32], c3[SM3_BYTES];
    uint8_t *mask;
    struct sm3_state s;
    size_t i;
    int ok = 0;

    if ((mask = OPENSSL_malloc(inlen == 0 ? 1 : inlen)) == NULL)
        return 0;
    if (RAND_priv_bytes_ex(ctx->provctx->libctx, k, sizeof(k), 128) <= 0)
        goto end;
    if (!engine_sm2_scalar_mul(ctx->provctx, k, sm2_base_point, c1)
        || !engine_sm2_scalar_mul(ctx->provctx, k, ctx->key->pub, kp))
        goto end;
    if (!sm2_kdf(mask, inlen, kp))
        goto end;                       /* 全 0：调用方换 k 重来 */
    for (i = 0; i < inlen; i++)
        mask[i] ^= in[i];
    sm3_init(&s);
    sm3_update(&s, kp, 32);
    if (inlen != 0)
        sm3_update(&s, in, inlen);
    sm3_update(&s, kp + 32, 32);
    sm3_final(&s, c3);

    if (ctx->format == OUT_DER) {
        *clen = der_encode(c1, c3, mask, inlen, cipher, cap);
        ok = *clen != 0;
    } else {
        if (cap < inlen + RAW_OVERHEAD)
            goto end;
        cipher[0] = 0x04;
        memcpy(cipher + 1, c1, SM2_POINT);
        if (ctx->format == OUT_RAW_C1C3C2) {
            memcpy(cipher + C1_BYTES, c3, SM3_BYTES);
            memcpy(cipher + C1_BYTES + SM3_BYTES, mask, inlen);
        } else {
            memcpy(cipher + C1_BYTES, mask, inlen);
            memcpy(cipher + C1_BYTES + inlen, c3, SM3_BYTES);
        }
        *clen = inlen + RAW_OVERHEAD;
        ok = 1;
    }
end:
    OPENSSL_cleanse(k, sizeof(k));
    OPENSSL_cleanse(mask, inlen == 0 ? 1 : inlen);
    OPENSSL_free(mask);
    return ok;
}

static int sm2_encrypt(void *vctx, unsigned char *out, size_t *outlen, size_t outsize,
                       const unsigned char *in, size_t inlen)
{
    struct sm2_cipher_ctx *ctx = vctx;
    size_t cap, clen = 0;
    int tries, ok = 0;

    if (ctx == NULL || ctx->key == NULL) {
        ERR_raise(ERR_LIB_PROV, PROV_R_NO_KEY_SET);
        return 0;
    }
    if (outlen != NULL)
        *outlen = 0;
    /* 输出缓冲至少要放得下最大长度：EVP_PKEY_encrypt 在 out == NULL 时先取长度，
     * 应用按这个长度申请缓冲；实际写出的密文可能短一些（DER 的整数不补零） */
    cap = ctx->format == OUT_DER ? der_upper(inlen) : inlen + RAW_OVERHEAD;
    if (out == NULL) {
        if (outlen != NULL)
            *outlen = cap;
        return 1;
    }
    if (outsize < cap) {
        ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_KEY_LENGTH);
        return 0;
    }
    for (tries = 0; tries < 16 && !ok; tries++)
        ok = encrypt_once(ctx, in, inlen, out, cap, &clen);
    if (!ok) {
        ERR_raise(ERR_LIB_PROV, PROV_R_FAILED_DURING_DERIVATION);
        return 0;
    }
    *outlen = clen;
    return 1;
}

/* ---------- 解密 ---------- */

static int decrypt_once(struct sm2_cipher_ctx *ctx, const uint8_t *in, size_t inlen, uint8_t *out,
                        size_t outsize, size_t *outlen)
{
    uint8_t c1[SM2_POINT], shared[SM2_POINT], c3_calc[SM3_BYTES];
    const uint8_t *c3 = NULL, *c2 = NULL;
    uint8_t *msg;
    size_t c2_len = 0, i;
    struct sm3_state s;
    int ok = 0;

    if (inlen >= 2 && in[0] == 0x30) {
        const uint8_t *x, *y;
        size_t xl = 0, yl = 0;

        if (!der_decode(in, inlen, &x, &xl, &y, &yl, &c3, &c2, &c2_len)
            || !coord_from_der(x, xl, c1) || !coord_from_der(y, yl, c1 + 32))
            return 0;
    } else if (inlen >= RAW_OVERHEAD && in[0] == 0x04) {
        memcpy(c1, in + 1, SM2_POINT);
        if (ctx->format == OUT_RAW_C1C2C3) {
            c2 = in + C1_BYTES;
            c3 = in + inlen - SM3_BYTES;
        } else {
            c3 = in + C1_BYTES;
            c2 = in + C1_BYTES + SM3_BYTES;
        }
        c2_len = inlen - RAW_OVERHEAD;
    } else {
        return 0;
    }
    if (outsize < c2_len) {
        ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_KEY_LENGTH);
        return 0;
    }
    if ((msg = OPENSSL_malloc(c2_len == 0 ? 1 : c2_len)) == NULL)
        return 0;
    /* [d]C1 → 共享点；C1 不在曲线上时引擎返回 YPQC_ERR_INPUT，这里直接算失败 */
    if (!engine_sm2_scalar_mul(ctx->provctx, ctx->key->d, c1, shared))
        goto end;
    if (!sm2_kdf(msg, c2_len, shared))
        goto end;
    for (i = 0; i < c2_len; i++)
        msg[i] ^= c2[i];
    sm3_init(&s);
    sm3_update(&s, shared, 32);
    if (c2_len != 0)
        sm3_update(&s, msg, c2_len);
    sm3_update(&s, shared + 32, 32);
    sm3_final(&s, c3_calc);
    if (CRYPTO_memcmp(c3_calc, c3, SM3_BYTES) != 0)
        goto end;                       /* C3 不匹配：解密失败，不留明文 */
    memcpy(out, msg, c2_len);
    *outlen = c2_len;
    ok = 1;
end:
    OPENSSL_cleanse(msg, c2_len == 0 ? 1 : c2_len);
    OPENSSL_free(msg);
    return ok;
}

static int sm2_decrypt(void *vctx, unsigned char *out, size_t *outlen, size_t outsize,
                       const unsigned char *in, size_t inlen)
{
    struct sm2_cipher_ctx *ctx = vctx;
    size_t len = 0;

    if (ctx == NULL || ctx->key == NULL) {
        ERR_raise(ERR_LIB_PROV, PROV_R_NO_KEY_SET);
        return 0;
    }
    if (outlen != NULL)
        *outlen = 0;
    if (out == NULL) {                  /* 只问长度 */
        const uint8_t *x, *y, *c3, *c2;

        if (inlen >= 2 && in[0] == 0x30) {
            size_t xl = 0, yl = 0;

            if (!der_decode(in, inlen, &x, &xl, &y, &yl, &c3, &c2, &len))
                return 0;
        } else if (inlen >= RAW_OVERHEAD && in[0] == 0x04) {
            len = inlen - RAW_OVERHEAD;
        } else {
            return 0;
        }
        if (outlen != NULL)
            *outlen = len;
        return 1;
    }
    if (!decrypt_once(ctx, in, inlen, out, outsize, &len)) {
        ERR_raise(ERR_LIB_PROV, PROV_R_FAILED_DURING_DERIVATION);
        return 0;
    }
    if (outlen != NULL)
        *outlen = len;
    return 1;
}

/* ---------- 分发表 ---------- */

const OSSL_DISPATCH sm2_asym_cipher_functions[] = {
    { OSSL_FUNC_ASYM_CIPHER_NEWCTX, (void (*)(void))sm2_cipher_newctx },
    { OSSL_FUNC_ASYM_CIPHER_FREECTX, (void (*)(void))sm2_cipher_freectx },
    { OSSL_FUNC_ASYM_CIPHER_DUPCTX, (void (*)(void))sm2_cipher_dupctx },
    { OSSL_FUNC_ASYM_CIPHER_ENCRYPT_INIT, (void (*)(void))sm2_encrypt_init },
    { OSSL_FUNC_ASYM_CIPHER_ENCRYPT, (void (*)(void))sm2_encrypt },
    { OSSL_FUNC_ASYM_CIPHER_DECRYPT_INIT, (void (*)(void))sm2_decrypt_init },
    { OSSL_FUNC_ASYM_CIPHER_DECRYPT, (void (*)(void))sm2_decrypt },
    { OSSL_FUNC_ASYM_CIPHER_SET_CTX_PARAMS, (void (*)(void))sm2_cipher_set_ctx_params },
    { OSSL_FUNC_ASYM_CIPHER_SETTABLE_CTX_PARAMS, (void (*)(void))sm2_cipher_settable_ctx_params },
    { OSSL_FUNC_ASYM_CIPHER_GET_CTX_PARAMS, (void (*)(void))sm2_cipher_get_ctx_params },
    { OSSL_FUNC_ASYM_CIPHER_GETTABLE_CTX_PARAMS, (void (*)(void))sm2_cipher_gettable_ctx_params },
    OSSL_DISPATCH_END
};
