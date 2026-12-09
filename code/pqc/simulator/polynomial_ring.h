/*
 * ML-KEM 的多项式环 R_q = Z_q[X]/(X^256 + 1) 运算（FIPS 203 第 4 节）
 *
 * 软件设备模拟器的参考模型：按标准的算法编号逐条实现，追求和 FIPS 203 一一对应，不追求速度。
 * 系数一律存成 [0, q) 的 uint16_t。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#ifndef POLYNOMIAL_RING_H
#define POLYNOMIAL_RING_H

#include <stddef.h>
#include <stdint.h>

#define RING_N  256
#define RING_Q  3329

typedef struct {
    uint16_t c[RING_N];
} ring_poly;

/* Algorithm 9 / 10：NTT 和逆 NTT（就地） */
void ring_ntt(ring_poly *f);
void ring_inverse_ntt(ring_poly *f);
/* Algorithm 11：NTT 域乘法 h = f ∘ g；ring_multiply_add 为 h += f ∘ g */
void ring_multiply_ntt(ring_poly *h, const ring_poly *f, const ring_poly *g);
void ring_multiply_add(ring_poly *h, const ring_poly *f, const ring_poly *g);
void ring_add(ring_poly *h, const ring_poly *f, const ring_poly *g);
void ring_subtract(ring_poly *h, const ring_poly *f, const ring_poly *g);

/* Algorithm 7：SampleNTT(ρ‖j‖i)，输入 34 字节 */
void ring_sample_ntt(ring_poly *a, const uint8_t seed[34]);
/* Algorithm 8：SamplePolyCBD_η，输入 64η 字节 */
void ring_sample_cbd(ring_poly *f, const uint8_t *bytes, unsigned int eta);

/* Compress_d / Decompress_d（§4.2.1），就地处理全部系数 */
void ring_compress(ring_poly *f, unsigned int d);
void ring_decompress(ring_poly *f, unsigned int d);

/* Algorithm 5 / 6：ByteEncode_d / ByteDecode_d，32d 字节；d = 12 时解码结果模 q */
void ring_byte_encode(uint8_t *out, const ring_poly *f, unsigned int d);
void ring_byte_decode(ring_poly *f, const uint8_t *in, unsigned int d);

#endif
