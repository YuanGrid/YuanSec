/*
 * 用户态直通 DMA 环的接口（S1-4 ② / S1-5）：描述符、完成记录、doorbell 页、环控制寄存器和建环 ioctl
 *
 * 驱动（yuannic.ko）、用户态环库（code/pqc/ring/）、FPGA 引擎（S1-2 RTL）三方共用，
 * 改这里必须同时改三方和 code/kernel/AGENTS.md、code/pqc/AGENTS.md。
 * 和 device_request.h 的分工：那里是「一次运算的请求格式」，这里是「一次运算怎么在主机和引擎之间传递」。
 *
 * ---------------------------------------------------------------- 一次运算的两种路径
 *   PIO（S1-4 ①，`YPQC_IOCTL_EXECUTE`）：驱动把请求拷进 lane 缓冲、轮询 done、拷回结果。
 *   环（本文件，S1-4 ②）：引擎经 QDMA descriptor bypass 主动 DMA 主机内存，热路径没有系统调用。
 *
 * ---------------------------------------------------------------- 环内存布局（驱动分配，mmap 给进程）
 *
 *   偏移 0                     请求环：entries × 64 字节描述符（struct yring_descriptor）
 *   cmpl_off = entries × 64    完成环：entries × 32 字节完成记录（struct yring_completion）
 *   data_off = cmpl_off + entries × 32
 *                              数据区：buf_count × buf_bytes（输入的 out 缓冲都在这里）
 *
 * 三块都在同一次 dma_alloc_coherent 里，页对齐、连续、IOMMU 只映射一次；entries 和 buf_count 都是
 * 2 的幂，所以每个区域都自然按 64 字节（cache line）对齐。
 *
 * 描述符里的 in_off / out_off 一律是**相对环基址的偏移**，不是主机虚拟地址、也不是 IOVA。
 * 引擎自己加上驱动登记在特权寄存器里的环基址，并检查「偏移 + 长度 ≤ 环总字节数」——
 * 这是进程隔离的唯一手段（本卡没有 PASID，所有进程共用一个设备地址空间，见执行计划 §2.1 第 2 条）。
 *
 * ---------------------------------------------------------------- doorbell 页（BAR2）
 *
 * 每环一页 4KB，BAR2 偏移 YPQC_RING_DOORBELL_BASE + ring_id × 0x1000，只有驱动能登记、
 * 用户态只 map 自己那一页（不把 QDMA 自己的 BAR0 doorbell 映射出去，理由见执行计划 §2.1 第 2 条）。
 *   页内偏移 0x000  uint32  已提交描述符总数（自由递增的 producer，按 entries 取模定位）
 *   页内偏移 0x004  uint32  保留（S4 用 MOVDIR64B 直写描述符时放参数）
 *   页内偏移 0x008–0xFFF     保留
 * 引擎把每一页和自己的环号绑定：写别的页不会触发本环。
 *
 * ---------------------------------------------------------------- 环控制寄存器（BAR2 引擎窗口）
 *
 * 偏移相对 BAR2 0x100000（和 device_request.h 的 lane 寄存器同一个窗口），走 engine_axil_bridge：
 *   0x32000  RING_ID      RO  0x59524E47（"YRNG"），环控制器存在
 *   0x32004  RING_COUNT   RO  本镜像支持的环数（≤ YPQC_RING_MAX）
 *   0x32008  RING_CTRL    RW  bit0 全局停止（可选，调试用）
 *   0x32100 + ring_id × 0x20   每环寄存器（YPQC_RING_MAX = 64 环 → 0x32100–0x328FF）
 *     +0x00  BASE_LO    RW  环 IOVA 低 32 位（4KB 对齐）
 *     +0x04  BASE_HI    RW  环 IOVA 高 32 位
 *     +0x08  ENTRIES    RW  请求环槽数（2 的幂）
 *     +0x0C  DATA_OFF   RW  数据区相对环基址的偏移
 *     +0x10  DATA_BYTES RW  数据区字节数
 *     +0x14  QID        RW  本环使用的预留 qid（0xFFFFFFFF = 未分配）
 *     +0x18  CONTROL    WO  bit0 start、bit1 stop、bit2 reset
 *     +0x1C  STATUS     RO  bit0 busy（还有在途工作）、bit1 error、bit2 ready
 *
 * 这些寄存器**只有驱动能写**（不映射给用户态）。当前镜像（B0026）还没有环控制器：
 * 读 0x32000 不是 `YRNG` 时驱动按「环控制器不在」处理，只分配内存和 doorbell 页，不碰寄存器。
 * RTL 接入时要同步 active/src/AGENTS.md 的 BAR2 地址表（doorbell 页占用原 rx_pkt 的 0x200000 段）
 * 和 crypto_engine/AGENTS.md 的寄存器表。
 *
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#ifndef RING_INTERFACE_H
#define RING_INTERFACE_H

#ifdef __KERNEL__
#include <linux/types.h>
#include <linux/ioctl.h>
#else
#include <stdint.h>
#include <sys/ioctl.h>
#endif

#include "device_request.h"

/* ---------------------------------------------------------------- 布局常量 */

#define YPQC_RING_DESC_BYTES      64u   /* 描述符：一个 cache line */
#define YPQC_RING_CMPL_BYTES      32u   /* 完成记录：半个 cache line */
#define YPQC_RING_DOORBELL_BYTES  4096u /* 每环一页 */

#define YPQC_RING_MAX             64u   /* 环控制器最多支持几个环（寄存器表的槽数） */
#define YPQC_RING_MAX_ENTRIES     1024u /* 请求环 / 完成环最大槽数（必须是 2 的幂） */
#define YPQC_RING_MAX_BUF_BYTES   65536u
#define YPQC_RING_MAX_BUF_COUNT   1024u
#define YPQC_RING_MAX_TOTAL       (4u << 20)  /* 单环一次 dma_alloc_coherent 的上限 */

#define YPQC_RING_QID_NONE        0xFFFFFFFFu

/* 环号 → 寄存器表项偏移（相对 BAR2 引擎窗口 0x100000） */
#define YPQC_RING_REG_BASE        0x32000u
#define YPQC_RING_REG_ID          0x000u
#define YPQC_RING_REG_COUNT       0x004u
#define YPQC_RING_REG_GLOBAL      0x008u
#define YPQC_RING_REG_TABLE       0x100u
#define YPQC_RING_REG_STRIDE      0x20u

/* 每环寄存器（相对该环表项） */
#define YPQC_RREG_BASE_LO         0x00u
#define YPQC_RREG_BASE_HI         0x04u
#define YPQC_RREG_ENTRIES         0x08u
#define YPQC_RREG_DATA_OFF        0x0Cu
#define YPQC_RREG_DATA_BYTES      0x10u
#define YPQC_RREG_QID             0x14u
#define YPQC_RREG_CONTROL         0x18u
#define YPQC_RREG_STATUS          0x1Cu

#define YPQC_RING_ID_VALUE        0x59524E47u   /* "YRNG" */

/* CONTROL / STATUS 位 */
#define YPQC_RCTL_START           0x1u
#define YPQC_RCTL_STOP            0x2u
#define YPQC_RCTL_RESET           0x4u
#define YPQC_RST_BUSY             0x1u
#define YPQC_RST_ERROR            0x2u
#define YPQC_RST_READY            0x4u

/* doorbell 页在 BAR2 里的位置 */
#define YPQC_RING_DOORBELL_BASE   0x200000u   /* 原 rx_pkt 槽位，1MB = 256 页 */
#define YPQC_RING_DOORBELL_STRIDE 0x1000u
#define YPQC_RING_DOORBELL_PROD   0x000u      /* 页内偏移：已提交描述符总数 */
#define YPQC_RING_DOORBELL_ARGS   0x004u

/* mmap 的偏移（字节，调用 mmap 时直接传给 offset 参数；由 create ioctl 回填） */
#define YPQC_RING_MMAP_RING_BASE      0x10000000ull
#define YPQC_RING_MMAP_RING_STRIDE    0x10000ull
#define YPQC_RING_MMAP_DOORBELL_BASE  0x20000000ull
#define YPQC_RING_MMAP_DOORBELL_STRIDE 0x1000ull

/* ---------------------------------------------------------------- 描述符 / 完成记录 */

/*
 * 请求描述符（64 字节，主机写、引擎读）。
 *
 * 主机先把数据写进数据区，再填描述符，最后写 doorbell（三者之间要有 release 屏障）。
 * 引擎按 doorbell 的 producer 依次取描述符，取到之后主机可以继续用环上更早的槽位。
 */
struct yring_descriptor {
    uint32_t opcode;     /* YPQC_OPCODE(op, alg)，和 PIO 路径完全一致 */
    uint32_t in_len;     /* 输入字节数 */
    uint32_t out_cap;    /* 输出缓冲容量 */
    uint32_t tag;        /* 主机标识，引擎在完成记录里原样回传（乱序完成靠它配对） */
    uint32_t in_off;     /* 输入在环里的偏移（相对环基址） */
    uint32_t out_off;    /* 输出在环里的偏移 */
    uint32_t buf;        /* 主机自用（数据缓冲槽号），引擎原样回传，不解释 */
    uint32_t flags;      /* 保留，填 0 */
    uint32_t seq;        /* 保留，填 0 */
    uint32_t reserved[7];/* 凑满 64 字节 */
};

/*
 * 完成记录（32 字节，引擎写、主机读）。
 *
 * 引擎的顺序：写数据区的输出 → 写 tag / status / out_len / cycles → 最后写 phase（release）。
 * 主机只读 phase 等于本槽位期望相位的记录，读到的其余字段一定已经是本次的结果。
 * 完成环和请求环同深，绕回一次相位翻转一次。**第一圈是相位 1**：驱动分配的内存是 0，
 * 于是没被设备写过的槽位永远读不出有效完成（环库的初始期望相位也是 1）。
 */
struct yring_completion {
    uint32_t tag;        /* 提交时描述符里的 tag */
    uint32_t status;     /* STATUS 原值：bit1 done、bit2 error，[15:8] 错误码（YPQC_STATUS_CODE 取） */
    uint32_t out_len;    /* 实际输出字节数（出错时为 0） */
    uint32_t cycles;     /* 引擎周期数（模拟器 / 假设备填 0） */
    uint32_t buf;        /* 描述符里的 buf 原样回传 */
    uint32_t reserved0;
    uint32_t reserved1;
    uint32_t phase;      /* bit0 相位位；设备最后写这个字段 */
};

/* 环的几何 → 各区域偏移和总字节数（驱动和环库各自算一遍，结果必须一致） */
static inline void yring_layout(uint32_t entries, uint32_t buf_bytes, uint32_t buf_count,
                                uint32_t *cmpl_off, uint32_t *data_off, uint64_t *total)
{
    uint64_t c = (uint64_t)entries * YPQC_RING_DESC_BYTES;
    uint64_t d = c + (uint64_t)entries * YPQC_RING_CMPL_BYTES;

    if (cmpl_off)
        *cmpl_off = (uint32_t)c;
    if (data_off)
        *data_off = (uint32_t)d;
    if (total)
        *total = d + (uint64_t)buf_bytes * buf_count;
}

/* ---------------------------------------------------------------- ioctl */

/*
 * 建环（YPQC_IOCTL_RING_CREATE）。一个 fd 同时只能有一个环，destroy 或 close(fd) 时释放。
 *
 * 入参：entries / buf_bytes / buf_count（都要 2 的幂，0 表示用默认值
 *       128 槽 × 32 块 × 8KB）。flags 保留，填 0。
 * 出参：ring_id、qid（0xFFFFFFFF = 驱动没配预留 qid）、ring_bytes（页对齐后的实际大小）、
 *       ring_iova（环的 DMA 地址，调试用）、desc_off / cmpl_off / data_off（布局）、
 *       ring_mmap_off / doorbell_mmap_off（直接传给 mmap 的字节偏移）。
 *
 * 失败：-ENODEV 引擎窗口不可用、-ENOMEM 没有连续 DMA 内存（CMA 不够）、-EINVAL 参数不对、
 *       -EBUSY 本 fd 已经有环、-EOPNOTSUPP 环数用完了。
 */
struct ypqc_ring_config {
    uint32_t ring_id;           /* out */
    uint32_t entries;           /* in/out */
    uint32_t buf_bytes;         /* in/out */
    uint32_t buf_count;         /* in/out */
    uint32_t qid;               /* out，YPQC_RING_QID_NONE = 未分配 */
    uint32_t flags;             /* in，填 0 */
    uint32_t desc_off;          /* out，恒 0 */
    uint32_t cmpl_off;          /* out */
    uint32_t data_off;          /* out */
    uint32_t reserved0;         /* 保留，0 */
    uint64_t ring_bytes;        /* out，页对齐后的内存大小（mmap 的长度） */
    uint64_t ring_iova;         /* out，调试用 */
    uint64_t ring_mmap_off;     /* out */
    uint64_t doorbell_mmap_off; /* out */
};

#define YPQC_IOCTL_RING_CREATE  _IOWR('Y', 0x50, struct ypqc_ring_config)

/*
 * 销环（YPQC_IOCTL_RING_DESTROY，参数是 ring_id，uint32_t）。
 * 驱动先停环、等在途 DMA 排空，再把共享内存清零并释放；进程退出 / kill -9 时由 close(fd) 走同一条路。
 * 已经销掉的环号再销一次返回 -EINVAL。
 */
#define YPQC_IOCTL_RING_DESTROY _IOW('Y', 0x51, uint32_t)

#endif /* RING_INTERFACE_H */
