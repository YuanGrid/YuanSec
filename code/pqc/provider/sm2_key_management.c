/*
 * SM2 keymgmt（GB/T 32918.1）：密钥生成、导入导出、参数
 *
 * 参数名和行为对齐默认 provider（Tongsuo providers/implementations/keymgmt/ec_kmgmt.c 的 sm2 分支），
 * 这样密钥可以在两个 provider 之间 export → import，PEM / DER 编码和证书链继续走默认 provider：
 *   group        "SM2"（导入时给不给都行，给了必须是 SM2 / 它的 OID）
 *   pub          公钥点。导出按默认 provider 的约定给 65 字节 0x04‖x‖y（SECG 未压缩）；
 *                导入两种都接受：65 字节带前缀、64 字节 x‖y（引擎格式）
 *   priv         私钥 d。导出按默认 provider 的约定给 BN（它导入时只认 BN，实现在
 *                crypto/ec/ec_backend.c 的 ossl_ec_key_fromdata）；导入 BN 和 32 字节八位串都接受
 *   dinv         (1+d)⁻¹ mod n，导入私钥时算好存起来（引擎只核对 (1+d)·dinv ≡ 1，不做模逆）
 *   bits 256、security-bits 128、max-size 72（DER 签名上限，等于 ECDSA_size）、default-digest SM3
 *
 * 导入私钥时用引擎的标量乘算 [d]G，和给的公钥比对（不给公钥时直接用它补出公钥）。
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
#include <openssl/bn.h>
#include <openssl/rand.h>
#include "device_request.h"
#include "elliptic_curve.h"
#include "provider_internal.h"

#define SM2_BITS        256
#define SM2_SEC_BITS    128
#define SM2_MAX_SIZE    72              /* 2 + 2×(2 + 33)，和 ECDSA_size(SM2) 一致 */

/* 推荐曲线基点 G（GB/T 32918.5），x‖y 各 32 字节大端 */
const uint8_t sm2_base_point[YPQC_SM2_POINT_BYTES] = {
    0x32, 0xc4, 0xae, 0x2c, 0x1f, 0x19, 0x81, 0x19, 0x5f, 0x99, 0x04, 0x46, 0x6a, 0x39, 0xc9, 0x94,
    0x8f, 0xe3, 0x0b, 0xbf, 0xf2, 0x66, 0x0b, 0xe1, 0x71, 0x5a, 0x45, 0x89, 0x33, 0x4c, 0x74, 0xc7,
    0xbc, 0x37, 0x36, 0xa2, 0xf4, 0xf6, 0x77, 0x9c, 0x59, 0xbd, 0xce, 0xe3, 0x6b, 0x69, 0x21, 0x53,
    0xd0, 0xa9, 0x87, 0x7c, 0xc6, 0x2a, 0x47, 0x40, 0x02, 0xdf, 0x32, 0xe5, 0x21, 0x39, 0xf0, 0xa0
};


struct sm2_key *sm2_key_new(struct provider_ctx *ctx, const char *propq)
{
    struct sm2_key *key = OPENSSL_zalloc(sizeof(*key));

    if (key == NULL)
        return NULL;
    key->provctx = ctx;
    if (propq != NULL && (key->propq = OPENSSL_strdup(propq)) == NULL) {
        OPENSSL_free(key);
        return NULL;
    }
    return key;
}

void sm2_key_free(void *vkey)
{
    struct sm2_key *key = vkey;

    if (key == NULL)
        return;
    OPENSSL_cleanse(key->d, sizeof(key->d));
    OPENSSL_cleanse(key->dinv, sizeof(key->dinv));
    OPENSSL_free(key->propq);
    OPENSSL_clear_free(key, sizeof(*key));
}

static void *sm2_new(void *provctx)
{
    return sm2_key_new(provctx, NULL);
}

/* ---------- 导入 ---------- */

/* 公钥点：65 字节带 0x04、或 64 字节 x‖y；坐标越界 / 不在曲线上拒绝 */
static int sm2_parse_point(struct sm2_key *key, const uint8_t *buf, size_t len)
{
    if (len == YPQC_SM2_POINT_BYTES + 1 && buf[0] == 0x04) {
        buf++;
        len--;
    }
    if (len != YPQC_SM2_POINT_BYTES) {
        ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_KEY_LENGTH);
        return 0;
    }
    if (!sm2_point_valid(buf)) {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_KEY, "SM2 public point is not on the curve");
        return 0;
    }
    memcpy(key->pub, buf, YPQC_SM2_POINT_BYTES);
    key->have_pub = 1;
    return 1;
}

/*
 * 私钥 d：算 dinv，并用 [d]G 核对公钥（没有公钥时用它补出来）。
 * bn 非空时取 BN，否则取 raw（32 字节大端）。
 */
static int sm2_set_private(struct sm2_key *key, const BIGNUM *bn, const uint8_t *raw)
{
    uint8_t d[YPQC_SM2_SCALAR_BYTES], pub[YPQC_SM2_POINT_BYTES];

    if (bn != NULL) {
        if (BN_is_negative(bn) || BN_is_zero(bn) || BN_num_bytes(bn) > YPQC_SM2_SCALAR_BYTES) {
            ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_KEY);
            return 0;
        }
        if (BN_bn2binpad(bn, d, sizeof(d)) < 0)
            return 0;
    } else {
        memcpy(d, raw, sizeof(d));
    }
    /* d ∈ [1, n−2]；dinv = (1+d)⁻¹ mod n 由模拟器的主机侧函数算 */
    if (sm2_sign_setup(d, key->dinv) != YPQC_ERR_NONE) {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_KEY, "SM2 private key is not in [1, n-2]");
        OPENSSL_cleanse(d, sizeof(d));
        return 0;
    }
    memcpy(key->d, d, sizeof(d));
    OPENSSL_cleanse(d, sizeof(d));
    key->have_prv = 1;

    if (!engine_sm2_scalar_mul(key->provctx, key->d, sm2_base_point, pub)) {
        ERR_raise(ERR_LIB_PROV, PROV_R_INVALID_KEY);
        return 0;
    }
    if (key->have_pub) {
        if (CRYPTO_memcmp(pub, key->pub, sizeof(pub)) != 0) {
            ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_KEY,
                           "SM2 public key does not match private key");
            return 0;
        }
        return 1;
    }
    memcpy(key->pub, pub, sizeof(pub));
    key->have_pub = 1;
    return 1;
}

/* ---------- import / export ---------- */

static int sm2_fromdata(struct sm2_key *key, const OSSL_PARAM params[], int include_private)
{
    const OSSL_PARAM *p;
    const void *raw = NULL;
    size_t len = 0;
    BIGNUM *bn = NULL;
    int ret = 0;

    if (key->have_pub || key->have_prv)
        return 0;                       /* 有密钥材料的对象不可修改 */
    if ((p = OSSL_PARAM_locate_const(params, OSSL_PKEY_PARAM_GROUP_NAME)) != NULL) {
        const char *group = NULL;

        if (!OSSL_PARAM_get_utf8_string_ptr(p, &group)
            || (OPENSSL_strcasecmp(group, "SM2") != 0
                && strcmp(group, "1.2.156.10197.1.301") != 0)) {
            ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_KEY, "unsupported group");
            return 0;
        }
    }
    if ((p = OSSL_PARAM_locate_const(params, OSSL_PKEY_PARAM_PUB_KEY)) != NULL) {
        if (p->data_type != OSSL_PARAM_OCTET_STRING
            || OSSL_PARAM_get_octet_string_ptr(p, &raw, &len) != 1
            || !sm2_parse_point(key, raw, len))
            return 0;
    }
    if (include_private
        && (p = OSSL_PARAM_locate_const(params, OSSL_PKEY_PARAM_PRIV_KEY)) != NULL) {
        if (p->data_type == OSSL_PARAM_UNSIGNED_INTEGER) {
            if (!OSSL_PARAM_get_BN(p, &bn) || !sm2_set_private(key, bn, NULL))
                goto end;
        } else if (p->data_type == OSSL_PARAM_OCTET_STRING) {
            if (OSSL_PARAM_get_octet_string_ptr(p, &raw, &len) != 1
                || len != YPQC_SM2_SCALAR_BYTES || !sm2_set_private(key, NULL, raw))
                goto end;
        } else {
            goto end;
        }
    }
    if (!key->have_pub && !key->have_prv) {
        ERR_raise(ERR_LIB_PROV, PROV_R_MISSING_KEY);
        goto end;
    }
    ret = 1;
end:
    BN_clear_free(bn);
    return ret;
}

static int sm2_import(void *vkey, int selection, const OSSL_PARAM params[])
{
    struct sm2_key *key = vkey;

    if (key == NULL || (selection & OSSL_KEYMGMT_SELECT_KEYPAIR) == 0)
        return 0;
    return sm2_fromdata(key, params, (selection & OSSL_KEYMGMT_SELECT_PRIVATE_KEY) != 0);
}

static int sm2_export(void *vkey, int selection, OSSL_CALLBACK *param_cb, void *cbarg)
{
    struct sm2_key *key = vkey;
    OSSL_PARAM_BLD *bld;
    OSSL_PARAM *params = NULL;
    BIGNUM *bn = NULL;
    uint8_t pub65[YPQC_SM2_POINT_BYTES + 1];
    int ret = 0;

    if (key == NULL || (selection & OSSL_KEYMGMT_SELECT_KEYPAIR) == 0)
        return 0;
    if (!key->have_pub) {
        ERR_raise(ERR_LIB_PROV, PROV_R_MISSING_KEY);
        return 0;
    }
    if ((bld = OSSL_PARAM_BLD_new()) == NULL)
        return 0;
    if ((selection & OSSL_KEYMGMT_SELECT_DOMAIN_PARAMETERS) != 0
        && !OSSL_PARAM_BLD_push_utf8_string(bld, OSSL_PKEY_PARAM_GROUP_NAME, "SM2", 0))
        goto end;
    pub65[0] = 0x04;
    memcpy(pub65 + 1, key->pub, YPQC_SM2_POINT_BYTES);
    if (!OSSL_PARAM_BLD_push_octet_string(bld, OSSL_PKEY_PARAM_PUB_KEY, pub65, sizeof(pub65)))
        goto end;
    if ((selection & OSSL_KEYMGMT_SELECT_PRIVATE_KEY) != 0) {
        if (!key->have_prv)
            goto end;
        /* priv 用 BN：默认 provider 的 SM2 导入只认 BN（ossl_ec_key_fromdata 的 OSSL_PKEY_PARAM_PRIV_KEY） */
        if ((bn = BN_bin2bn(key->d, YPQC_SM2_SCALAR_BYTES, NULL)) == NULL
            || !OSSL_PARAM_BLD_push_BN(bld, OSSL_PKEY_PARAM_PRIV_KEY, bn))
            goto end;
    }
    if ((params = OSSL_PARAM_BLD_to_param(bld)) == NULL)
        goto end;
    ret = param_cb(params, cbarg);
end:
    BN_clear_free(bn);
    OSSL_PARAM_free(params);
    OSSL_PARAM_BLD_free(bld);
    return ret;
}

static const OSSL_PARAM *sm2_imexport_types(int selection)
{
    static const OSSL_PARAM types[] = {
        OSSL_PARAM_utf8_string(OSSL_PKEY_PARAM_GROUP_NAME, NULL, 0),
        OSSL_PARAM_BN(OSSL_PKEY_PARAM_PRIV_KEY, NULL, 0),
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_PUB_KEY, NULL, 0),
        OSSL_PARAM_END
    };

    return (selection & OSSL_KEYMGMT_SELECT_KEYPAIR) != 0 ? types : NULL;
}

/* ---------- has / match / validate / dup ---------- */

static int sm2_has(const void *vkey, int selection)
{
    const struct sm2_key *key = vkey;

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

static int sm2_match(const void *vkey1, const void *vkey2, int selection)
{
    const struct sm2_key *k1 = vkey1, *k2 = vkey2;

    if ((selection & OSSL_KEYMGMT_SELECT_KEYPAIR) == 0)
        return 1;
    if (k1->have_pub && k2->have_pub)
        return CRYPTO_memcmp(k1->pub, k2->pub, YPQC_SM2_POINT_BYTES) == 0;
    return !(k1->have_pub ^ k2->have_pub);
}

static int sm2_validate(const void *vkey, int selection, int checktype)
{
    const struct sm2_key *key = vkey;

    (void)checktype;
    if (!sm2_has(key, selection))
        return 0;
    if ((selection & OSSL_KEYMGMT_SELECT_KEYPAIR) == OSSL_KEYMGMT_SELECT_KEYPAIR) {
        uint8_t dinv[YPQC_SM2_SCALAR_BYTES], pub[YPQC_SM2_POINT_BYTES];

        /* 配对检查：dinv 重算 + [d]G 与 pub 比对（导入时已做过，EVP_PKEY_check 会再来一次） */
        return sm2_sign_setup(key->d, dinv) == YPQC_ERR_NONE
               && engine_sm2_scalar_mul(key->provctx, key->d, sm2_base_point, pub)
               && CRYPTO_memcmp(pub, key->pub, sizeof(pub)) == 0;
    }
    return 1;
}

static void *sm2_dup(const void *vkey, int selection)
{
    const struct sm2_key *key = vkey;
    struct sm2_key *ret;

    if (key == NULL || (ret = sm2_key_new(key->provctx, key->propq)) == NULL)
        return NULL;
    if (key->have_pub && (selection & OSSL_KEYMGMT_SELECT_PUBLIC_KEY) != 0) {
        memcpy(ret->pub, key->pub, YPQC_SM2_POINT_BYTES);
        ret->have_pub = 1;
    }
    if (key->have_prv && (selection & OSSL_KEYMGMT_SELECT_PRIVATE_KEY) != 0) {
        memcpy(ret->d, key->d, YPQC_SM2_SCALAR_BYTES);
        memcpy(ret->dinv, key->dinv, YPQC_SM2_SCALAR_BYTES);
        ret->have_prv = 1;
        /* 私钥复制时公钥也带上：签名上下文只要求私钥，验签要求公钥 */
        if (!ret->have_pub) {
            memcpy(ret->pub, key->pub, YPQC_SM2_POINT_BYTES);
            ret->have_pub = key->have_pub;
        }
    }
    return ret;
}

/* ---------- get / set params ---------- */

static const OSSL_PARAM *sm2_gettable_params(void *provctx)
{
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_utf8_string(OSSL_PKEY_PARAM_GROUP_NAME, NULL, 0),
        OSSL_PARAM_int(OSSL_PKEY_PARAM_BITS, NULL),
        OSSL_PARAM_int(OSSL_PKEY_PARAM_SECURITY_BITS, NULL),
        OSSL_PARAM_int(OSSL_PKEY_PARAM_MAX_SIZE, NULL),
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_PRIV_KEY, NULL, 0),
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_PUB_KEY, NULL, 0),
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_ENCODED_PUBLIC_KEY, NULL, 0),
        OSSL_PARAM_utf8_string(OSSL_PKEY_PARAM_DEFAULT_DIGEST, NULL, 0),
        OSSL_PARAM_END
    };

    (void)provctx;
    return params;
}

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

static int sm2_get_params(void *vkey, OSSL_PARAM params[])
{
    struct sm2_key *key = vkey;
    OSSL_PARAM *p;

    if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_GROUP_NAME)) != NULL
        && !OSSL_PARAM_set_utf8_string(p, "SM2"))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_BITS)) != NULL
        && !OSSL_PARAM_set_int(p, SM2_BITS))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_SECURITY_BITS)) != NULL
        && !OSSL_PARAM_set_int(p, SM2_SEC_BITS))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_MAX_SIZE)) != NULL
        && !OSSL_PARAM_set_int(p, SM2_MAX_SIZE))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_DEFAULT_DIGEST)) != NULL
        && !OSSL_PARAM_set_utf8_string(p, "SM3"))
        return 0;
    if (key->have_pub) {
        uint8_t pub65[YPQC_SM2_POINT_BYTES + 1];

        pub65[0] = 0x04;
        memcpy(pub65 + 1, key->pub, YPQC_SM2_POINT_BYTES);
        if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_PUB_KEY)) != NULL
            && !set_octets(p, pub65, sizeof(pub65)))
            return 0;
        /*
         * encoded-pub-key 是“已知长度”的查询（EVP_PKEY_get1_encoded_public_key）：调用方先传
         * data = NULL 拿 return_size，再来一次拷数据。它的 data_size 是 0 的构造方式，所以
         * 不能走 set_octets 的容量检查。
         */
        if ((p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_ENCODED_PUBLIC_KEY)) != NULL) {
            p->return_size = sizeof(pub65);
            if (p->data != NULL) {
                if (p->data_size < sizeof(pub65))
                    return 0;
                memcpy(p->data, pub65, sizeof(pub65));
            }
        }
    }
    if (key->have_prv && (p = OSSL_PARAM_locate(params, OSSL_PKEY_PARAM_PRIV_KEY)) != NULL) {
        /* 两种查询方式都要支持：EVP_PKEY_get_bn_param 要 UNSIGNED_INTEGER（BN），
         * 默认 provider 的 import 也是这么要的；EVP_PKEY_get_octet_string_param 要八位串 */
        if (p->data_type == OSSL_PARAM_UNSIGNED_INTEGER) {
            BIGNUM *bn = BN_bin2bn(key->d, YPQC_SM2_SCALAR_BYTES, NULL);
            int ok;

            if (bn == NULL)
                return 0;
            if (p->data == NULL) {
                p->return_size = YPQC_SM2_SCALAR_BYTES;
                BN_clear_free(bn);
                return 1;
            }
            ok = OSSL_PARAM_set_BN(p, bn);
            BN_clear_free(bn);
            return ok;
        }
        return set_octets(p, key->d, YPQC_SM2_SCALAR_BYTES);
    }
    return 1;
}

static const OSSL_PARAM *sm2_settable_params(void *provctx)
{
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_ENCODED_PUBLIC_KEY, NULL, 0),
        OSSL_PARAM_END
    };

    (void)provctx;
    return params;
}

/* TLS 收到对端 key share 时经 EVP_PKEY_set1_encoded_public_key() 走到这里（curveSM2 用） */
static int sm2_set_params(void *vkey, const OSSL_PARAM params[])
{
    struct sm2_key *key = vkey;
    const OSSL_PARAM *p;
    const void *pub = NULL;
    size_t publen = 0;

    if (params == NULL || params->key == NULL)
        return 1;
    if ((p = OSSL_PARAM_locate_const(params, OSSL_PKEY_PARAM_ENCODED_PUBLIC_KEY)) == NULL)
        return 1;
    if (OSSL_PARAM_get_octet_string_ptr(p, &pub, &publen) != 1)
        return 0;
    if (key->have_pub) {
        ERR_raise(ERR_LIB_PROV, PROV_R_OPERATION_NOT_SUPPORTED_FOR_THIS_KEYTYPE);
        return 0;
    }
    return sm2_parse_point(key, pub, publen);
}

/* ---------- 密钥生成 ---------- */

struct gen_ctx {
    struct provider_ctx *provctx;
    int selection;
    char *propq;
    uint8_t d[YPQC_SM2_SCALAR_BYTES];
    int have_d;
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
    if ((p = OSSL_PARAM_locate_const(params, OSSL_PKEY_PARAM_PRIV_KEY)) != NULL) {
        const void *raw = NULL;
        size_t len = 0;

        /* 固定 d（测试 / 复现用）；正常密钥生成不给这个参数 */
        if (OSSL_PARAM_get_octet_string_ptr(p, &raw, &len) != 1
            || len != YPQC_SM2_SCALAR_BYTES)
            return 0;
        memcpy(gctx->d, raw, sizeof(gctx->d));
        gctx->have_d = 1;
    }
    return 1;
}

static void gen_cleanup(void *vgctx)
{
    struct gen_ctx *gctx = vgctx;

    if (gctx == NULL)
        return;
    OPENSSL_cleanse(gctx->d, sizeof(gctx->d));
    OPENSSL_free(gctx->propq);
    OPENSSL_clear_free(gctx, sizeof(*gctx));
}

static void *gen_init(void *provctx, int selection, const OSSL_PARAM params[])
{
    struct gen_ctx *gctx;

    if ((selection & OSSL_KEYMGMT_SELECT_KEYPAIR) == 0
        || (gctx = OPENSSL_zalloc(sizeof(*gctx))) == NULL)
        return NULL;
    gctx->provctx = provctx;
    gctx->selection = selection;
    if (gen_set_params(gctx, params))
        return gctx;
    gen_cleanup(gctx);
    return NULL;
}

static const OSSL_PARAM *gen_settable_params(void *vgctx, void *provctx)
{
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_PRIV_KEY, NULL, 0),
        OSSL_PARAM_END
    };

    (void)vgctx;
    (void)provctx;
    return params;
}

static void *gen_generate(void *vgctx, OSSL_CALLBACK *cb, void *cbarg)
{
    struct gen_ctx *gctx = vgctx;
    struct sm2_key *key;
    int ok;

    (void)cb;
    (void)cbarg;
    if (gctx == NULL)
        return NULL;
    if ((key = sm2_key_new(gctx->provctx, gctx->propq)) == NULL)
        return NULL;
    if ((gctx->selection & OSSL_KEYMGMT_SELECT_KEYPAIR) == 0)
        return key;

    /* d 从主机 DRBG 取（或调用方经 gen 参数指定）；[d]G 交后端算 */
    if (!gctx->have_d
        && RAND_priv_bytes_ex(gctx->provctx->libctx, gctx->d, sizeof(gctx->d), SM2_SEC_BITS) <= 0) {
        sm2_key_free(key);
        return NULL;
    }
    ok = sm2_set_private(key, NULL, gctx->d);
    OPENSSL_cleanse(gctx->d, sizeof(gctx->d));
    gctx->have_d = 0;
    if (!ok) {
        sm2_key_free(key);
        return NULL;
    }
    return key;
}

/* ---------- 分发表 ---------- */

const OSSL_DISPATCH sm2_keymgmt_functions[] = {
    { OSSL_FUNC_KEYMGMT_NEW, (void (*)(void))sm2_new },
    { OSSL_FUNC_KEYMGMT_FREE, (void (*)(void))sm2_key_free },
    { OSSL_FUNC_KEYMGMT_GET_PARAMS, (void (*)(void))sm2_get_params },
    { OSSL_FUNC_KEYMGMT_GETTABLE_PARAMS, (void (*)(void))sm2_gettable_params },
    { OSSL_FUNC_KEYMGMT_SET_PARAMS, (void (*)(void))sm2_set_params },
    { OSSL_FUNC_KEYMGMT_SETTABLE_PARAMS, (void (*)(void))sm2_settable_params },
    { OSSL_FUNC_KEYMGMT_HAS, (void (*)(void))sm2_has },
    { OSSL_FUNC_KEYMGMT_MATCH, (void (*)(void))sm2_match },
    { OSSL_FUNC_KEYMGMT_VALIDATE, (void (*)(void))sm2_validate },
    { OSSL_FUNC_KEYMGMT_GEN_INIT, (void (*)(void))gen_init },
    { OSSL_FUNC_KEYMGMT_GEN_SET_PARAMS, (void (*)(void))gen_set_params },
    { OSSL_FUNC_KEYMGMT_GEN_SETTABLE_PARAMS, (void (*)(void))gen_settable_params },
    { OSSL_FUNC_KEYMGMT_GEN, (void (*)(void))gen_generate },
    { OSSL_FUNC_KEYMGMT_GEN_CLEANUP, (void (*)(void))gen_cleanup },
    { OSSL_FUNC_KEYMGMT_DUP, (void (*)(void))sm2_dup },
    { OSSL_FUNC_KEYMGMT_IMPORT, (void (*)(void))sm2_import },
    { OSSL_FUNC_KEYMGMT_IMPORT_TYPES, (void (*)(void))sm2_imexport_types },
    { OSSL_FUNC_KEYMGMT_EXPORT, (void (*)(void))sm2_export },
    { OSSL_FUNC_KEYMGMT_EXPORT_TYPES, (void (*)(void))sm2_imexport_types },
    OSSL_DISPATCH_END
};
