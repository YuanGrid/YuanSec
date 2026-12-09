/*
 * 软件设备模拟器：FPGA PQC 引擎的 C 参考模型
 *
 * 和硬件用同一套请求 / 响应格式（include/device_request.h）：操作码 + 输入字节串 → 输出字节串 + 错误码。
 * provider 的 simulator 后端直接调用它；以后 RTL 仿真也用它生成期望输出。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#ifndef DEVICE_SIMULATOR_H
#define DEVICE_SIMULATOR_H

#include <stddef.h>
#include <stdint.h>

/* 执行一条请求。返回 YPQC_ERR_*；出错时不输出任何结果（*out_len = 0，输出缓冲清零）。
 * out_cap 是输出缓冲容量；cycles 可以为 NULL（模拟器总是填 0）。 */
uint32_t device_simulate(uint32_t opcode, const uint8_t *in, size_t in_len,
                         uint8_t *out, size_t out_cap, size_t *out_len, uint32_t *cycles);

/* CAPABILITY 寄存器的值：第 n 位表示支持算法号 n（YPQC_ALG_*，只用低 32 位的算法） */
uint64_t device_capability(void);

#endif
