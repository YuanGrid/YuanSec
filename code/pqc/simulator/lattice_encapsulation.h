/*
 * ML-KEM（FIPS 203）：K-PKE 和 ML-KEM 的确定性内部函数，以及主机侧的输入检查
 *
 * 软件设备模拟器的参考模型，对应 FPGA 引擎要做的运算：
 *   ML-KEM.KeyGen_internal(d, z)、ML-KEM.Encaps_internal(ek, m)、ML-KEM.Decaps_internal(dk, c)
 * 随机数 d、z、m 由调用方（主机 DRBG）提供。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#ifndef LATTICE_ENCAPSULATION_H
#define LATTICE_ENCAPSULATION_H

#include <stddef.h>
#include <stdint.h>

#define KEM_MAX_K           4
#define KEM_MAX_EK_BYTES    1568    /* ML-KEM-1024 */
#define KEM_MAX_DK_BYTES    3168
#define KEM_MAX_CT_BYTES    1568

struct kem_params {
    unsigned int alg;       /* YPQC_ALG_ML_KEM_* */
    const char *name;
    unsigned int k, eta1, eta2, du, dv;
    unsigned int bits;      /* OpenSSL 的 bits 参数（与默认 provider 一致） */
    unsigned int security_bits;
    unsigned int category;  /* NIST 安全类别 */
    size_t ek_bytes, dk_bytes, ct_bytes;
};

/* 按算法号查参数集；不支持时返回 NULL */
const struct kem_params *kem_params_for(unsigned int alg);

/* Algorithm 16：ek = ek_bytes，dk = dk_bytes。返回 1 成功、0 内存分配失败 */
int kem_keygen_internal(const struct kem_params *p, uint8_t *ek, uint8_t *dk,
                        const uint8_t d[32], const uint8_t z[32]);
/* Algorithm 17：K = 32 字节，c = ct_bytes */
int kem_encaps_internal(const struct kem_params *p, uint8_t K[32], uint8_t *c,
                        const uint8_t *ek, const uint8_t m[32]);
/* Algorithm 18：c 必须是 ct_bytes；密文不对时返回隐式拒绝密钥 K̄（常数时间选择） */
int kem_decaps_internal(const struct kem_params *p, uint8_t K[32],
                        const uint8_t *dk, const uint8_t *c);

/* §7.2 封装密钥检查（模数检查）、§7.3 解封密钥检查（哈希检查）；通过返回 1。长度检查由调用方做 */
int kem_check_encaps_key(const struct kem_params *p, const uint8_t *ek);
/* k 个 12 位编码多项式（384k 字节）的模数检查：所有系数 < q 时返回 1。用于 dk 里的 s 向量 */
int kem_check_vector(const struct kem_params *p, const uint8_t *bytes);
int kem_check_decaps_key(const struct kem_params *p, const uint8_t *dk);

/* 不会被编译器优化掉的清零 */
void secure_wipe(void *buf, size_t len);

#endif
