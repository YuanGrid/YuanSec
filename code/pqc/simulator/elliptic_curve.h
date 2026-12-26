/*
 * 椭圆曲线运算和 SM2 引擎内运算（GB/T 32918）：FPGA ECC 核的 C 参考模型
 *
 * 结构就是计划给 RTL 的结构（private/docs/FPGA加速研发计划.md S3-G1）：
 *   - 256 位 Montgomery 模乘（R = 2^256），模 p（坐标）和模 n（标量）各一套参数；
 *   - 射影坐标 (X:Y:Z) + Renes–Costello–Batina 完备加法 / 倍点公式（a = −3，eprint 2015/1060 算法 4 / 6），
 *     没有分支，无穷远点、P = Q、P = −Q 都不用特殊处理；
 *   - 标量乘固定 256 次 Montgomery ladder + 条件交换，周期数和标量无关。
 * 曲线参数可配，要求 a = −3、p 和 n 都大于 2^255（SM2、P-256 都满足）；P-256 只用于测试参数化。
 * 所有函数都不保留状态（Montgomery 参数每次现算），可以多线程调用。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#ifndef ELLIPTIC_CURVE_H
#define ELLIPTIC_CURVE_H

#include <stdint.h>

#define ECC_SCALAR_BYTES    32
#define ECC_POINT_BYTES     64      /* x‖y，各 32 字节大端 */

enum ecc_curve_id {
    ECC_CURVE_SM2 = 0,              /* GB/T 32918.5 推荐曲线 */
    ECC_CURVE_P256 = 1,             /* NIST P-256（只用于测试） */
};

/*
 * 通用运算，返回 0 成功、-1 输入无效（标量为 0 或 ≥ n、点坐标 ≥ p 或不在曲线上、结果是无穷远点）。
 * point 为 NULL 时用基点 G。
 */
int ecc_point_mul(enum ecc_curve_id id, const uint8_t k[ECC_SCALAR_BYTES], const uint8_t *point,
                  uint8_t out[ECC_POINT_BYTES]);
int ecc_point_check(enum ecc_curve_id id, const uint8_t point[ECC_POINT_BYTES]);   /* 1 在曲线上，0 不在 */

/* SM2 引擎内运算，格式和检查见 include/device_request.h；返回 YPQC_ERR_* */
uint32_t sm2_keygen(const uint8_t d[32], uint8_t pub[64]);
uint32_t sm2_sign(const uint8_t d[32], const uint8_t dinv[32], const uint8_t e[32], const uint8_t k[32],
                  uint8_t sig[64]);
uint32_t sm2_verify(const uint8_t pub[64], const uint8_t e[32], const uint8_t sig[64], uint8_t *valid);
uint32_t sm2_scalar_mul(const uint8_t k[32], const uint8_t point[64], uint8_t out[64]);

/* 主机侧（引擎不做）：签名私钥的预算量 dinv = (1+d)⁻¹ mod n；d ∉ [1, n−2] 返回 YPQC_ERR_INPUT */
uint32_t sm2_sign_setup(const uint8_t d[32], uint8_t dinv[32]);

#endif
