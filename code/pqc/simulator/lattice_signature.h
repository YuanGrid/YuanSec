/*
 * ML-DSA（FIPS 204）：KeyGen_internal、Sign_internal、Verify_internal，以及采样
 *
 * 软件设备模拟器的参考模型，对应 FPGA 引擎要做的运算：
 *   ML-DSA.KeyGen_internal(ξ)、ML-DSA.Sign_internal(sk, M′ = μ, rnd)、ML-DSA.Verify_internal(pk, μ, σ)
 * 和 ML-KEM 一样，引擎只做确定性运算：ξ 和 rnd 由主机提供，μ 由主机算（消息不经过引擎）。
 * 签名里的拒绝循环不可避免（FIPS 204 §7.3 的 ρ″ 依赖 w1），其余部分按常数时间写：
 * 比较结果用掩码、循环次数不依赖秘密、秘密缓冲区用 secure_wipe 清零。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#ifndef LATTICE_SIGNATURE_H
#define LATTICE_SIGNATURE_H

#include <stddef.h>
#include <stdint.h>
#include "lattice_arithmetic.h"

#define DSA_MAX_K           8
#define DSA_MAX_L           7
#define DSA_MAX_K_TIMES_L   56

/* 签名拒绝循环的迭代上限。FIPS 204 的 κ 上限是 2^16（κ = l·次数），单次被拒的概率 < 0.62，
 * 1000 次全部被拒的概率远小于 2^-256；超限按引擎内部错误处理（主机报错，不会得到错误签名）。 */
#define DSA_MAX_ATTEMPTS    1000

struct dsa_params {
    unsigned int alg;           /* YPQC_ALG_ML_DSA_* */
    const char *name;
    unsigned int k, l;
    unsigned int eta, tau, beta, omega;
    uint32_t gamma1, gamma2;
    unsigned int lambda;        /* λ：c̃ 的长度是 λ/4 字节 */
    unsigned int bits;          /* OpenSSL 的 bits 参数 = 8 × pk 长度，与默认 provider 一致 */
    unsigned int security_bits; /* 默认 provider 的 security-bits = λ */
    unsigned int category;      /* NIST 安全类别 */
    size_t pk_bytes, sk_bytes, sig_bytes;
};

/* 按算法号查参数集；不支持时返回 NULL */
const struct dsa_params *dsa_params_for(unsigned int alg);

/* 从私钥重算公钥（导入私钥时用）：返回 1 成功、0 私钥编码非法 */
int dsa_public_from_private(const struct dsa_params *p, uint8_t *pk, const uint8_t *sk);

/* Algorithm 6：ξ（32 字节）→ pk（pk_bytes）‖sk（sk_bytes），即 pk‖sk 连着写在一段缓冲里。返回 1 成功、0 内存分配失败 */
int dsa_keygen_internal(const struct dsa_params *p, uint8_t *pk, uint8_t *sk, const uint8_t xi[32]);

/* Algorithm 7：sk ‖ μ（64）‖ rnd（32）→ σ。返回 1 成功、0 迭代超限（DSA_MAX_ATTEMPTS）、-1 私钥编码非法 */
int dsa_sign_internal(const struct dsa_params *p, uint8_t *sig, const uint8_t *sk, const uint8_t *mu,
                      const uint8_t rnd[32]);

/* Algorithm 8：pk ‖ μ（64）‖ σ → 1 通过、0 不通过（含签名编码非法）。sk / sig 的长度由调用方检查 */
int dsa_verify_internal(const struct dsa_params *p, const uint8_t *pk, const uint8_t *mu, const uint8_t *sig);

#endif
