/*
 * YuanNIC-NM100-A PQC 引擎请求格式（provider、软件设备模拟器、内核驱动、FPGA 引擎共用）
 *
 * 一次运算 = 操作码 + 输入字节串 + 输出字节串，对应 BAR2 0x100000 寄存器窗口
 * （private/docs/OPENSSL和PQC加速研究.md §5.4）：
 *   OPCODE   [7:0] 操作（YPQC_OP_*），[15:8] 算法和参数集（YPQC_ALG_*）
 *   IN_LEN / IN_BUF    输入，按 FIPS 规定的字节串顺序
 *   OUT_LEN / OUT_BUF  输出，引擎回填实际长度
 *   STATUS   [15:8] 错误码（YPQC_ERR_*）
 *   CYCLES   引擎时钟周期数（模拟器填 0）
 *
 * 引擎只做 FIPS 203 / 204 的确定性内部函数（*_internal），随机数由主机提供：
 *   ML-KEM keygen   输入 d‖z（64）           输出 ek‖dk
 *   ML-KEM encaps   输入 ek‖m（ek + 32）     输出 c‖K（c + 32）
 *   ML-KEM decaps   输入 dk‖c                输出 K（32）
 * 输入检查（FIPS 203 §7.2 ek 模数检查、§7.3 dk 哈希检查）由主机侧 provider 在导入密钥时做，引擎不做。
 *
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#ifndef DEVICE_REQUEST_H
#define DEVICE_REQUEST_H

#ifdef __KERNEL__
#include <linux/types.h>
#include <linux/ioctl.h>
#else
#include <stdint.h>
#include <sys/ioctl.h>
#endif

/* 引擎 ID 寄存器的固定值，ASCII "YPQC" */
#define YPQC_ENGINE_ID          0x59505143u

/* OPCODE[7:0]：操作 */
#define YPQC_OP_KEYGEN          0x01
#define YPQC_OP_ENCAPS          0x02
#define YPQC_OP_DECAPS          0x03
#define YPQC_OP_SIGN            0x04
#define YPQC_OP_VERIFY          0x05

/* OPCODE[15:8]：算法和参数集；CAPABILITY 寄存器第 n 位表示支持算法号 n */
#define YPQC_ALG_ML_KEM_512     0x01
#define YPQC_ALG_ML_KEM_768     0x02
#define YPQC_ALG_ML_KEM_1024    0x03
#define YPQC_ALG_ML_DSA_44      0x11
#define YPQC_ALG_ML_DSA_65      0x12
#define YPQC_ALG_ML_DSA_87      0x13

#define YPQC_OPCODE(op, alg)    ((uint32_t)(op) | ((uint32_t)(alg) << 8))
#define YPQC_OPCODE_OP(code)    ((code) & 0xff)
#define YPQC_OPCODE_ALG(code)   (((code) >> 8) & 0xff)

/* STATUS 寄存器：bit0 busy、bit1 done、bit2 error，[15:8] 错误码 */
#define YPQC_STATUS_BUSY        0x1u
#define YPQC_STATUS_DONE        0x2u
#define YPQC_STATUS_ERROR       0x4u
#define YPQC_STATUS_CODE(s)     (((s) >> 8) & 0xff)

/* 错误码。0x00–0x7f 由引擎（或模拟器）返回，0x80 以上只在主机侧出现 */
#define YPQC_ERR_NONE           0x00
#define YPQC_ERR_OPCODE         0x01    /* 不支持的操作 */
#define YPQC_ERR_ALGORITHM      0x02    /* 不支持的算法 / 参数集 */
#define YPQC_ERR_LENGTH         0x03    /* 输入长度不对，或输出缓冲不够 */
#define YPQC_ERR_INTERNAL       0x04    /* 引擎内部错误 */
#define YPQC_ERR_UNAVAILABLE    0x80    /* 设备不存在或没打开（主机侧） */
#define YPQC_ERR_BUSY           0x81    /* 队列满（主机侧） */

/* 缓冲区上限：输入 / 输出窗口各 64KB 地址空间 */
#define YPQC_BUFFER_MAX         65536

/* ML-KEM 的固定长度（字节） */
#define YPQC_ML_KEM_SEED_BYTES      64  /* d‖z */
#define YPQC_ML_KEM_RANDOM_BYTES    32  /* d、z、m 各 32 */
#define YPQC_ML_KEM_SECRET_BYTES    32  /* 共享密钥 K */

/*
 * 第一阶段的同步 ioctl 请求（/dev/yuanpqc，private/docs/OPENSSL和PQC加速研究.md §5.3）。
 * 驱动把 in_ptr 指向的 in_len 字节写进 IN_BUF，启动引擎，完成后把 OUT_BUF 读回 out_ptr，
 * 回填 out_len、status（STATUS 寄存器原值，错误码用 YPQC_STATUS_CODE 取）、cycles。
 * out_len 调用时是输出缓冲容量。ioctl 本身失败（设备拔出、超时等）时返回 -1 和 errno。
 */
struct ypqc_request {
    uint32_t opcode;
    uint32_t in_len;
    uint32_t out_len;
    uint32_t status;
    uint32_t cycles;
    uint32_t reserved;
    uint64_t in_ptr;
    uint64_t out_ptr;
};

#define YPQC_IOCTL_EXECUTE      _IOWR('Y', 0x40, struct ypqc_request)
#define YPQC_DEVICE_PATH        "/dev/yuanpqc"

#endif
