/*
 * 用户态 DMA 环库（S1-5 前半）：提交、轮询完成，热路径无锁、无系统调用
 *
 * 用法（每个线程自己建一个环）：
 *      struct yuan_ring *r = yuan_ring_create(NULL);        // 真设备 /dev/yuanpqc
 *      struct yuan_ring_buf in, out;
 *      yuan_ring_alloc(r, &in);
 *      yuan_ring_alloc(r, &out);
 *      memcpy(yuan_ring_ptr(r, in.off), data, len);
 *      yuan_ring_submit(r, YPQC_OPCODE(YPQC_OP_ECHO, YPQC_ALG_LOOPBACK), tag, &in, &out);
 *      while (yuan_ring_poll(r, &c, 1) == 0) { 忙时直接轮询，空闲时交给上层做别的事 }
 *      yuan_ring_destroy(r);
 *
 * 约定：
 *   - 一个环只能被创建它的线程用（和 provider 每个线程一个 fd 的模型一致）。
 *   - fork 之后子进程**不能**继续用继承来的环：submit / poll 返回 -ECHILD，必须
 *     yuan_ring_destroy（子进程里只关自己的映射和 fd，不会影响父进程）+ yuan_ring_create。
 *   - 热路径（submit / poll）里只有内存读写和一次 doorbell MMIO 写；没有 ioctl、没有锁。
 *     getpid() 只用来发现 fork，glibc ≥ 2.25 缓存了 pid，不产生系统调用。
 *   - 数据缓冲用 yuan_ring_alloc 从环的数据区取，偏移相对环基址；submit 会检查偏移和长度
 *     都落在数据区里（硬件侧还会再查一次，见 ring_interface.h）。
 *
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#ifndef YUAN_RING_LIBRARY_H
#define YUAN_RING_LIBRARY_H

#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

#include "ring_interface.h"

#define YUAN_RING_DEF_ENTRIES   128u
#define YUAN_RING_DEF_BUF_BYTES 8192u
#define YUAN_RING_DEF_BUF_COUNT 32u

struct yuan_ring;
struct yuan_ring_backend;

/* 环的几何和来源；传 NULL 用默认值 + 真设备 */
struct yuan_ring_options {
	const char *device_path;              /* NULL = YPQC_DEVICE_PATH */
	uint32_t entries;                     /* 0 = YUAN_RING_DEF_ENTRIES */
	uint32_t buf_bytes;                   /* 0 = YUAN_RING_DEF_BUF_BYTES */
	uint32_t buf_count;                   /* 0 = YUAN_RING_DEF_BUF_COUNT */
	const struct yuan_ring_backend *backend; /* NULL = 真设备；测试用假设备 */
	void *backend_ctx;
};

/* 环内的一块数据缓冲：off 相对环基址；len 是本次实际用到的字节数（≤ alloc 给的容量） */
struct yuan_ring_buf {
	uint32_t off;
	uint32_t len;
};

/* 一条完成记录（和 struct yring_completion 一一对应，相位位不暴露） */
struct yuan_ring_completion {
	uint32_t tag;
	uint32_t status;     /* YPQC_STATUS_*，[15:8] 是错误码 */
	uint32_t out_len;
	uint32_t cycles;
	uint32_t buf;        /* 提交时的缓冲槽号（submit_raw 为 0） */
	uint32_t reserved;
};

/* 后端看到的环（真设备 = mmap 出来的内存，假设备 = 进程内匿名共享内存） */
struct yuan_ring_region {
	void *mem;
	size_t mem_bytes;
	void *doorbell;
	size_t doorbell_bytes;
	uint32_t ring_id;
	uint32_t qid;
	uint64_t ring_iova;
	uint32_t desc_off;
	uint32_t cmpl_off;
	uint32_t data_off;
	void *priv;                          /* 后端私有，环库不碰 */
};

/*
 * 后端接口。真设备（默认）走 ioctl + mmap；测试用 fake_device.c。
 *   create  分配环并填 region
 *   destroy 设备侧注销（真设备 = RING_DESTROY ioctl）。fork 出来的子进程不调它
 *   release 进程侧清理（munmap / close / free priv），fork 之后也要调
 *   advance 软件设备推进状态机；真设备为 NULL（完成记录由硬件写）
 */
struct yuan_ring_backend {
	const char *name;
	int  (*create)(void *ctx, const struct yuan_ring_options *opt,
		       struct yuan_ring_region *reg);
	void (*destroy)(void *ctx, struct yuan_ring_region *reg);
	void (*release)(void *ctx, struct yuan_ring_region *reg);
	void (*advance)(void *ctx, struct yuan_ring_region *reg);
	void *ctx;
};

/* 建环 / 销环。失败返回 NULL，errno 是负的 errno 值（-ENODEV、-ENOMEM、-EINVAL…） */
struct yuan_ring *yuan_ring_create(const struct yuan_ring_options *opt);
void yuan_ring_destroy(struct yuan_ring *ring);

/* 数据缓冲：alloc 从空闲槽里取一块（-ENOSPC 用完），free 归还（-EINVAL 偏移不对或重复） */
int  yuan_ring_alloc(struct yuan_ring *ring, struct yuan_ring_buf *buf);
int  yuan_ring_free(struct yuan_ring *ring, uint32_t off);

/* 提交：0 成功；-ECHILD fork 后、-ENOSPC 环满、-EINVAL 参数 / 偏移越界 */
int  yuan_ring_submit(struct yuan_ring *ring, uint32_t opcode, uint32_t tag,
		      const struct yuan_ring_buf *in, const struct yuan_ring_buf *out);
int  yuan_ring_submit_raw(struct yuan_ring *ring, uint32_t opcode, uint32_t tag,
			  uint32_t in_off, uint32_t in_len, uint32_t out_off, uint32_t out_cap);

/*
 * 批量提交（S1-6 ③，2026-12-12）：一次写 n 条描述符，**只写一次 doorbell**。
 *
 * 批量语义的价值就在这一次 doorbell：单条 submit 每条都要写一次 doorbell（一次 MMIO 写，
 * 在 PCIe 上是几百 ns 量级），n 条就是 n 次；批量提交把 n 条压成一次通知。
 *
 * 全有或全无：先检查整批（参数、偏移、环上剩余槽位），有一处不对就整批不提交、返回
 * -EINVAL / -ENOSPC，环状态不变——不会出现"前一半进去了、后一半被拒"的半批。
 * 描述符按给定顺序排列，完成顺序仍然由设备决定，用 tag 配对。
 */
struct yuan_ring_request {
	uint32_t opcode;
	uint32_t tag;
	uint32_t in_off;
	uint32_t in_len;
	uint32_t out_off;
	uint32_t out_cap;
	uint32_t buf;        /* 主机自用，设备在完成记录里原样回传 */
};

int  yuan_ring_submit_many(struct yuan_ring *ring, const struct yuan_ring_request *req,
			   unsigned n);

/* 轮询完成：返回取到的条数（≥0），<0 是错误；按设备完成顺序返回，用 tag 配对 */
int  yuan_ring_poll(struct yuan_ring *ring, struct yuan_ring_completion *out, unsigned max);

/* 偏移 ↔ 用户态地址；偏移不在环内返回 NULL / 0。yuan_ring_offset 失败返回 UINT32_MAX */
void *yuan_ring_ptr(const struct yuan_ring *ring, uint32_t off);
uint32_t yuan_ring_offset(const struct yuan_ring *ring, const void *p);

/* 几何（诊断和测试用）：数据区起点、环内存总字节数、槽数、每槽字节数 */
uint32_t yuan_ring_data_off(const struct yuan_ring *ring);
uint64_t yuan_ring_mem_bytes(const struct yuan_ring *ring);
uint32_t yuan_ring_entries(const struct yuan_ring *ring);
uint32_t yuan_ring_buf_bytes(const struct yuan_ring *ring);

/* doorbell 页的指针（S4 直写描述符用；平时由 submit 代写） */
volatile uint32_t *yuan_ring_doorbell_ptr(struct yuan_ring *ring);

/* 后端私有数据（假设备的测试钩子用） */
void *yuan_ring_backend_priv(const struct yuan_ring *ring);

/* 环是否已经出错（fork 后被用过等） */
int  yuan_ring_error(const struct yuan_ring *ring);

#endif /* YUAN_RING_LIBRARY_H */
