/*
 * 软件设备模拟器：FPGA PQC 引擎的 C 参考模型
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#include <string.h>
#include "device_request.h"
#include "device_simulator.h"
#include "lattice_encapsulation.h"

static uint32_t run_kem(const struct kem_params *p, unsigned int op, const uint8_t *in, size_t in_len,
                        uint8_t *out, size_t out_cap, size_t *out_len)
{
    switch (op) {
    case YPQC_OP_KEYGEN:            /* d‖z → ek‖dk */
        if (in_len != YPQC_ML_KEM_SEED_BYTES || out_cap < p->ek_bytes + p->dk_bytes)
            return YPQC_ERR_LENGTH;
        kem_keygen_internal(p, out, out + p->ek_bytes, in, in + 32);
        *out_len = p->ek_bytes + p->dk_bytes;
        return YPQC_ERR_NONE;
    case YPQC_OP_ENCAPS:            /* ek‖m → c‖K */
        if (in_len != p->ek_bytes + YPQC_ML_KEM_RANDOM_BYTES
            || out_cap < p->ct_bytes + YPQC_ML_KEM_SECRET_BYTES)
            return YPQC_ERR_LENGTH;
        kem_encaps_internal(p, out + p->ct_bytes, out, in, in + p->ek_bytes);
        *out_len = p->ct_bytes + YPQC_ML_KEM_SECRET_BYTES;
        return YPQC_ERR_NONE;
    case YPQC_OP_DECAPS:            /* dk‖c → K */
        if (in_len != p->dk_bytes + p->ct_bytes || out_cap < YPQC_ML_KEM_SECRET_BYTES)
            return YPQC_ERR_LENGTH;
        kem_decaps_internal(p, out, in, in + p->dk_bytes);
        *out_len = YPQC_ML_KEM_SECRET_BYTES;
        return YPQC_ERR_NONE;
    default:
        return YPQC_ERR_OPCODE;
    }
}

uint32_t device_simulate(uint32_t opcode, const uint8_t *in, size_t in_len,
                         uint8_t *out, size_t out_cap, size_t *out_len, uint32_t *cycles)
{
    const struct kem_params *p = kem_params_for(YPQC_OPCODE_ALG(opcode));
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
    else if (p == NULL)
        err = YPQC_ERR_ALGORITHM;       /* 目前只有 ML-KEM；ML-DSA 待做 */
    else
        err = run_kem(p, YPQC_OPCODE_OP(opcode), in, in_len, out, out_cap, out_len);
    if (err != YPQC_ERR_NONE) {
        /* 所有错误路径都不能留下部分结果 */
        if (out_cap > 0)
            secure_wipe(out, out_cap);
        *out_len = 0;
    }
    return err;
}

uint64_t device_capability(void)
{
    return (1ULL << YPQC_ALG_ML_KEM_512) | (1ULL << YPQC_ALG_ML_KEM_768) | (1ULL << YPQC_ALG_ML_KEM_1024);
}
