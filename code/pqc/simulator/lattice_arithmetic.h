/*
 * ML-DSA 的多项式环运算（FIPS 204 §7.2）：NTT、舍入、位打包
 *
 * 软件设备模拟器的参考模型，对应 FPGA 引擎里要做的事：R_q = Z_q[X]/(X^256 + 1)，q = 8380417 = 2^23 − 2^13 + 1。
 * 系数一律存成 [0, q) 的 uint32_t（负数 c 存成 q − |c|），和 FIPS 204 的 mod± 写法一一对应。
 * 位打包一律 LSB-first，和 FIPS 204 的字节串顺序一致。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#ifndef LATTICE_ARITHMETIC_H
#define LATTICE_ARITHMETIC_H

#include <stddef.h>
#include <stdint.h>

#define LATTICE_DEGREE     256
#define LATTICE_MODULUS    8380417u
#define LATTICE_D_BITS     13      /* Power2Round 丢掉的位数 */
#define LATTICE_Q_HALF     4190208u   /* (q − 1) / 2，LowBits / 绝对值用 */

typedef struct {
    uint32_t c[LATTICE_DEGREE];
} lattice_poly;

/* ---------- 模 q 运算（编译期常数，不随数据分支） ---------- */

static inline uint32_t lattice_reduce_once(uint32_t x)
{
    return x < LATTICE_MODULUS ? x : x - LATTICE_MODULUS;
}

static inline uint32_t lattice_mod_add(uint32_t a, uint32_t b)
{
    return lattice_reduce_once(a + b);
}

/* (a − b) mod q，入参都在 [0, q) */
static inline uint32_t lattice_mod_sub(uint32_t a, uint32_t b)
{
    return lattice_reduce_once(LATTICE_MODULUS + a - b);
}

static inline uint32_t lattice_mod_mul(uint32_t a, uint32_t b)
{
    return (uint32_t)(((uint64_t)a * b) % LATTICE_MODULUS);
}

/* 数据无关的“小于”掩码（0 或 0xFFFFFFFF），入参 < 2^31；用来代替 if 做常数时间选择 */
static inline uint32_t lattice_lt_mask(uint32_t a, uint32_t b)
{
    return (uint32_t)0 - (uint32_t)((a - b) >> 31);
}

/* 阻止编译器把常数时间比较重新变成分支 */
static inline uint32_t lattice_barrier(uint32_t x)
{
#if defined(__GNUC__)
    __asm__ volatile("" : "+r"(x));
#endif
    return x;
}

/* ---------- 多项式 ---------- */

void lattice_zero(lattice_poly *p);
void lattice_copy(lattice_poly *dst, const lattice_poly *src);
void lattice_add(lattice_poly *h, const lattice_poly *f, const lattice_poly *g);
void lattice_subtract(lattice_poly *h, const lattice_poly *f, const lattice_poly *g);

/* Algorithm 41 / 42：NTT 和逆 NTT（就地）。ζ = 1753，zetas[k] = ζ^BitRev8(k)，k = 1..255 */
void lattice_ntt(lattice_poly *p);
void lattice_inverse_ntt(lattice_poly *p);
/* NTT 域逐点乘：h = f ∘ g（三个都是 NTT 域） */
void lattice_multiply_ntt(lattice_poly *h, const lattice_poly *f, const lattice_poly *g);
/* 所有系数乘 2^13（verify 里算 c·t1·2^13 用） */
void lattice_scale_power2(lattice_poly *p);

/* ---------- 舍入和 hint（FIPS 204 Algorithm 35–40） ---------- */

/* Power2Round：r = r1·2^13 + r0，r0 以 [0, q) 表示（负数加 q） */
void lattice_power2_round(uint32_t r, uint32_t *r1, uint32_t *r0);
/* Decompose：r = r1·(2γ2) + r0 mod q，r0 是有符号值 */
void lattice_decompose(uint32_t r, uint32_t gamma2, uint32_t *r1, int32_t *r0);
uint32_t lattice_high_bits(uint32_t r, uint32_t gamma2);
int32_t lattice_low_bits(uint32_t r, uint32_t gamma2);
/* MakeHint(−ct0, w − cs2 + ct0)：ct0 / cs2 / w 都是模 q 表示 */
uint32_t lattice_make_hint(uint32_t ct0, uint32_t cs2, uint32_t gamma2, uint32_t w);
uint32_t lattice_use_hint(uint32_t hint, uint32_t r, uint32_t gamma2);

/* 多项式系数的最大 |c|（模 q 意义，用于 z / ct0）和最大有符号绝对值（用于 r0） */
uint32_t lattice_max_abs(const lattice_poly *p);
uint32_t lattice_count_ones(const lattice_poly *p);

/* ---------- 位打包（FIPS 204 Algorithm 16–26） ---------- */

/* t1：10 位无符号，256 个系数 → 320 字节 */
void lattice_pack_t1(uint8_t *out, const lattice_poly *t1);
void lattice_unpack_t1(lattice_poly *t1, const uint8_t *in);

/* w1：6 位（γ2 = (q−1)/32 → 192 字节）或 4 位（γ2 = (q−1)/88 → 128 字节），无符号 */
void lattice_pack_w1(uint8_t *out, const lattice_poly *w1, uint32_t gamma2);

/* z：20 位（γ1 = 2^19，640 字节）或 18 位（γ1 = 2^17，576 字节），v = γ1 − z */
void lattice_pack_z(uint8_t *out, const lattice_poly *z, uint32_t gamma1);
void lattice_unpack_z(lattice_poly *z, const uint8_t *in, uint32_t gamma1);

/* s1 / s2：η = 4 → 4 位（128 字节）、η = 2 → 3 位（96 字节），v = η − s；解码时检查范围 */
void lattice_pack_secret(uint8_t *out, const lattice_poly *s, unsigned int eta);
int lattice_unpack_secret(lattice_poly *s, const uint8_t *in, unsigned int eta);

/* t0：13 位，v = 2^12 − t0，256 个系数 → 416 字节 */
void lattice_pack_t0(uint8_t *out, const lattice_poly *t0);
void lattice_unpack_t0(lattice_poly *t0, const uint8_t *in);

/* hint：ω 个索引字节 ‖ k 个累计计数（Algorithm 20 / 21）；解码检查单调、严格递增、尾部为零 */
void lattice_pack_hint(uint8_t *out, const lattice_poly *hint, unsigned int k, unsigned int omega);
int lattice_unpack_hint(lattice_poly *hint, const uint8_t *in, unsigned int k, unsigned int omega);

#endif
