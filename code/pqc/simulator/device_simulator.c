/*
 * 软件设备模拟器：FPGA 加速引擎的 C 参考模型（PQC + 国密 + 回环）
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#include <string.h>
#include "block_cipher.h"
#include "cipher_modes.h"
#include "device_request.h"
#include "device_simulator.h"
#include "elliptic_curve.h"
#include "lattice_encapsulation.h"
#include "lattice_signature.h"
#include "message_digest.h"

static uint32_t run_kem(const struct kem_params *p, unsigned int op, const uint8_t *in, size_t in_len,
                        uint8_t *out, size_t out_cap, size_t *out_len)
{
    switch (op) {
    case YPQC_OP_KEYGEN:            /* d‖z → ek‖dk */
        if (in_len != YPQC_ML_KEM_SEED_BYTES || out_cap < p->ek_bytes + p->dk_bytes)
            return YPQC_ERR_LENGTH;
        if (!kem_keygen_internal(p, out, out + p->ek_bytes, in, in + 32))
            return YPQC_ERR_INTERNAL;
        *out_len = p->ek_bytes + p->dk_bytes;
        return YPQC_ERR_NONE;
    case YPQC_OP_ENCAPS:            /* ek‖m → c‖K */
        if (in_len != p->ek_bytes + YPQC_ML_KEM_RANDOM_BYTES
            || out_cap < p->ct_bytes + YPQC_ML_KEM_SECRET_BYTES)
            return YPQC_ERR_LENGTH;
        if (!kem_encaps_internal(p, out + p->ct_bytes, out, in, in + p->ek_bytes))
            return YPQC_ERR_INTERNAL;
        *out_len = p->ct_bytes + YPQC_ML_KEM_SECRET_BYTES;
        return YPQC_ERR_NONE;
    case YPQC_OP_DECAPS:            /* dk‖c → K */
        if (in_len != p->dk_bytes + p->ct_bytes || out_cap < YPQC_ML_KEM_SECRET_BYTES)
            return YPQC_ERR_LENGTH;
        if (!kem_decaps_internal(p, out, in, in + p->dk_bytes))
            return YPQC_ERR_INTERNAL;
        *out_len = YPQC_ML_KEM_SECRET_BYTES;
        return YPQC_ERR_NONE;
    default:
        return YPQC_ERR_OPCODE;
    }
}

/* ML-DSA：长度固定，先查操作再查长度，最后才运算 */
static uint32_t run_mldsa(const struct dsa_params *p, unsigned int op, const uint8_t *in, size_t in_len,
                          uint8_t *out, size_t out_cap, size_t *out_len)
{
    int ok;

    switch (op) {
    case YPQC_OP_KEYGEN:            /* ξ → pk‖sk */
        if (in_len != YPQC_ML_DSA_SEED_BYTES || out_cap < p->pk_bytes + p->sk_bytes)
            return YPQC_ERR_LENGTH;
        if (!dsa_keygen_internal(p, out, out + p->pk_bytes, in))
            return YPQC_ERR_INTERNAL;
        *out_len = p->pk_bytes + p->sk_bytes;
        return YPQC_ERR_NONE;
    case YPQC_OP_SIGN:              /* sk‖μ‖rnd → σ */
        if (in_len != p->sk_bytes + YPQC_ML_DSA_MU_BYTES + YPQC_ML_DSA_RANDOM_BYTES || out_cap < p->sig_bytes)
            return YPQC_ERR_LENGTH;
        ok = dsa_sign_internal(p, out, in, in + p->sk_bytes, in + p->sk_bytes + YPQC_ML_DSA_MU_BYTES);
        if (ok < 0)
            return YPQC_ERR_INPUT;  /* 私钥编码非法（系数越界），主机侧导入时就该发现 */
        if (ok == 0)
            return YPQC_ERR_INTERNAL;   /* 拒绝循环超过 DSA_MAX_ATTEMPTS，概率 < 2^-1000 */
        *out_len = p->sig_bytes;
        return YPQC_ERR_NONE;
    case YPQC_OP_VERIFY:            /* pk‖μ‖σ → 1 字节 */
        if (in_len != p->pk_bytes + YPQC_ML_DSA_MU_BYTES + p->sig_bytes || out_cap < 1)
            return YPQC_ERR_LENGTH;
        ok = dsa_verify_internal(p, in, in + p->pk_bytes, in + p->pk_bytes + YPQC_ML_DSA_MU_BYTES);
        out[0] = (uint8_t)ok;
        *out_len = 1;
        return YPQC_ERR_NONE;
    default:
        return YPQC_ERR_OPCODE;
    }
}

/* SM2：长度固定，先查操作再查长度，最后才运算 */
static uint32_t run_sm2(unsigned int op, const uint8_t *in, size_t in_len,
                        uint8_t *out, size_t out_cap, size_t *out_len)
{
    const size_t s = YPQC_SM2_SCALAR_BYTES, pt = YPQC_SM2_POINT_BYTES;
    uint32_t err;
    uint8_t valid;

    switch (op) {
    case YPQC_OP_KEYGEN:            /* d → P */
        if (in_len != s || out_cap < pt)
            return YPQC_ERR_LENGTH;
        err = sm2_keygen(in, out);
        *out_len = pt;
        return err;
    case YPQC_OP_SIGN:              /* d‖dinv‖e‖k → r‖s */
        if (in_len != 4 * s || out_cap < 2 * s)
            return YPQC_ERR_LENGTH;
        err = sm2_sign(in, in + s, in + 2 * s, in + 3 * s, out);
        *out_len = 2 * s;
        return err;
    case YPQC_OP_VERIFY:            /* P‖e‖r‖s → 1 字节 */
        if (in_len != pt + 3 * s || out_cap < 1)
            return YPQC_ERR_LENGTH;
        err = sm2_verify(in, in + pt, in + pt + s, &valid);
        out[0] = valid;
        *out_len = 1;
        return err;
    case YPQC_OP_SCALAR_MUL:        /* k‖P → [k]P */
        if (in_len != s + pt || out_cap < pt)
            return YPQC_ERR_LENGTH;
        err = sm2_scalar_mul(in, in + s, out);
        *out_len = pt;
        return err;
    default:
        return YPQC_ERR_OPCODE;
    }
}

static uint32_t load_le32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

/* SM4：64 字节头 ‖ AAD（GCM / CCM，补零到 16 的倍数）‖ 数据 */
static uint32_t run_sm4(unsigned int alg, unsigned int op, const uint8_t *in, size_t in_len,
                        uint8_t *out, size_t out_cap, size_t *out_len)
{
    const uint8_t *key = in, *iv = in + YPQC_SM4_KEY_BYTES, *aad, *data;
    int is_aead = alg == YPQC_ALG_SM4_GCM || alg == YPQC_ALG_SM4_CCM;
    uint64_t aad_len, aad_padded;
    size_t data_len, need, tag_len = 0;
    struct sm4_key ks, ks2;
    int decrypt;

    if (op != YPQC_OP_ENCRYPT && op != YPQC_OP_DECRYPT)
        return YPQC_ERR_OPCODE;
    decrypt = op == YPQC_OP_DECRYPT;
    if (in_len < YPQC_SM4_HEADER_BYTES)
        return YPQC_ERR_LENGTH;
    aad_len = load_le32(in + YPQC_SM4_AAD_LEN_OFFSET);
    aad_padded = (aad_len + 15) & ~(uint64_t)15;
    if ((!is_aead && aad_len != 0) || aad_padded > in_len - YPQC_SM4_HEADER_BYTES)
        return YPQC_ERR_LENGTH;
    aad = in + YPQC_SM4_HEADER_BYTES;
    data = aad + aad_padded;
    data_len = in_len - YPQC_SM4_HEADER_BYTES - (size_t)aad_padded;

    if (alg == YPQC_ALG_SM4_CCM) {
        size_t iv_len = in[YPQC_SM4_IV_LEN_OFFSET], L;

        tag_len = in[YPQC_SM4_TAG_LEN_OFFSET];
        if (tag_len < YPQC_SM4_CCM_TAG_MIN || tag_len > YPQC_SM4_TAG_BYTES || (tag_len & 1))
            return YPQC_ERR_LENGTH;
        if (iv_len < YPQC_SM4_CCM_IV_MIN || iv_len > YPQC_SM4_CCM_IV_MAX)
            return YPQC_ERR_LENGTH;
        L = 15 - iv_len;
        if (L < sizeof(size_t) && data_len >= ((size_t)1 << (8 * L)))
            return YPQC_ERR_LENGTH;     /* 消息长度超出 CCM 的长度域 */
    } else if (alg == YPQC_ALG_SM4_XTS) {
        if (data_len < YPQC_SM4_XTS_BLOCK_BYTES
            || data_len > (size_t)YPQC_SM4_XTS_MAX_BLOCKS * YPQC_SM4_XTS_BLOCK_BYTES)
            return YPQC_ERR_LENGTH;
        if (in[YPQC_SM4_XTS_STD_OFFSET] != YPQC_SM4_XTS_GB
            && in[YPQC_SM4_XTS_STD_OFFSET] != YPQC_SM4_XTS_IEEE)
            return YPQC_ERR_INPUT;
        need = data_len;
    } else if (alg == YPQC_ALG_SM4_ECB || alg == YPQC_ALG_SM4_CBC) {
        if (data_len % YPQC_SM4_BLOCK_BYTES != 0)
            return YPQC_ERR_LENGTH;
        need = data_len;
    } else {
        need = data_len + (alg == YPQC_ALG_SM4_GCM ? YPQC_SM4_TAG_BYTES : 0);
    }
    if (alg == YPQC_ALG_SM4_CCM)
        need = data_len + tag_len;
    if (out_cap < need)
        return YPQC_ERR_LENGTH;

    sm4_set_key(&ks, key);
    switch (alg) {
    case YPQC_ALG_SM4_ECB:
        sm4_ecb_crypt(&ks, decrypt, data, out, data_len);
        break;
    case YPQC_ALG_SM4_CBC:
        sm4_cbc_crypt(&ks, decrypt, iv, data, out, data_len);
        break;
    case YPQC_ALG_SM4_CTR:
        sm4_ctr_crypt(&ks, iv, data, out, data_len);
        break;
    case YPQC_ALG_SM4_CCM:
        sm4_ccm_crypt(&ks, decrypt, iv, in[YPQC_SM4_IV_LEN_OFFSET], aad, (size_t)aad_len, tag_len,
                      data, out, data_len, out + data_len);
        break;
    case YPQC_ALG_SM4_XTS:
        sm4_set_key(&ks2, in + YPQC_SM4_XTS_KEY2_OFFSET);
        sm4_xts_crypt(&ks, &ks2, in[YPQC_SM4_XTS_STD_OFFSET] == YPQC_SM4_XTS_IEEE, decrypt, iv, data, out,
                      data_len);
        secure_wipe(&ks2, sizeof(ks2));
        break;
    default:                        /* GCM：iv 字段是 J0；AAD 的补零字节不参与 GHASH */
        sm4_gcm_crypt(&ks, decrypt, iv, aad, (size_t)aad_len, data, out, data_len, out + data_len);
        break;
    }
    secure_wipe(&ks, sizeof(ks));
    *out_len = need;
    return YPQC_ERR_NONE;
}

static uint32_t run_sm3(unsigned int op, const uint8_t *in, size_t in_len,
                        uint8_t *out, size_t out_cap, size_t *out_len)
{
    if (op != YPQC_OP_DIGEST)
        return YPQC_ERR_OPCODE;
    if (out_cap < YPQC_SM3_DIGEST_BYTES)
        return YPQC_ERR_LENGTH;
    sm3_digest(out, in, in_len);
    *out_len = YPQC_SM3_DIGEST_BYTES;
    return YPQC_ERR_NONE;
}

static uint32_t run_loopback(unsigned int op, const uint8_t *in, size_t in_len,
                             uint8_t *out, size_t out_cap, size_t *out_len)
{
    if (op != YPQC_OP_ECHO)
        return YPQC_ERR_OPCODE;
    if (out_cap < in_len)
        return YPQC_ERR_LENGTH;
    if (in_len > 0)
        memmove(out, in, in_len);
    *out_len = in_len;
    return YPQC_ERR_NONE;
}

uint32_t device_simulate(uint32_t opcode, const uint8_t *in, size_t in_len,
                         uint8_t *out, size_t out_cap, size_t *out_len, uint32_t *cycles)
{
    unsigned int alg = YPQC_OPCODE_ALG(opcode), op = YPQC_OPCODE_OP(opcode);
    const struct kem_params *p = kem_params_for(alg);
    uint32_t err;

    *out_len = 0;
    if (cycles != NULL)
        *cycles = 0;
    if (out_cap > 0 && out == NULL)
        return YPQC_ERR_LENGTH;         /* 没有输出缓冲，也就没有要清零的 */
    if (out_cap > YPQC_BUFFER_MAX)
        out_cap = YPQC_BUFFER_MAX;

    if (in_len > YPQC_BUFFER_MAX || (in_len > 0 && in == NULL))
        err = YPQC_ERR_LENGTH;
    else if (p != NULL)
        err = run_kem(p, op, in, in_len, out, out_cap, out_len);
    else if (alg >= YPQC_ALG_ML_DSA_44 && alg <= YPQC_ALG_ML_DSA_87)
        err = run_mldsa(dsa_params_for(alg), op, in, in_len, out, out_cap, out_len);
    else if (alg == YPQC_ALG_SM2)
        err = run_sm2(op, in, in_len, out, out_cap, out_len);
    else if (alg >= YPQC_ALG_SM4_ECB && alg <= YPQC_ALG_SM4_XTS)
        err = run_sm4(alg, op, in, in_len, out, out_cap, out_len);
    else if (alg == YPQC_ALG_SM3)
        err = run_sm3(op, in, in_len, out, out_cap, out_len);
    else if (alg == YPQC_ALG_LOOPBACK)
        err = run_loopback(op, in, in_len, out, out_cap, out_len);
    else
        err = YPQC_ERR_ALGORITHM;       /* HMAC-SM3 待做 */
    if (err != YPQC_ERR_NONE) {
        /* 所有错误路径都不能留下部分结果 */
        if (out_cap > 0)
            secure_wipe(out, out_cap);
        *out_len = 0;
    }
    return err;
}

void device_capability(uint32_t cap[YPQC_CAPABILITY_WORDS])
{
    static const uint8_t algs[] = {
        YPQC_ALG_ML_KEM_512, YPQC_ALG_ML_KEM_768, YPQC_ALG_ML_KEM_1024,
        YPQC_ALG_ML_DSA_44, YPQC_ALG_ML_DSA_65, YPQC_ALG_ML_DSA_87, YPQC_ALG_SM2,
        YPQC_ALG_SM4_ECB, YPQC_ALG_SM4_CBC, YPQC_ALG_SM4_CTR, YPQC_ALG_SM4_GCM,
        YPQC_ALG_SM4_CCM, YPQC_ALG_SM4_XTS, YPQC_ALG_SM3, YPQC_ALG_LOOPBACK,
    };
    size_t i;

    memset(cap, 0, YPQC_CAPABILITY_WORDS * sizeof(cap[0]));
    for (i = 0; i < sizeof(algs); i++)
        cap[algs[i] / 32] |= 1u << (algs[i] % 32);
}
