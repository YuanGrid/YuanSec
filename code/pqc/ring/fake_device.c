/*
 * 软件假设备（单元测试用）：在进程内模拟 S1-2 引擎环侧的行为
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#define _GNU_SOURCE
#include <errno.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/mman.h>

#include "fake_device.h"

/* 完成环第一圈相位（和设备 / 环库的约定一致，见 ring_interface.h） */
#define YUAN_FAKE_PHASE_START 1u

struct fake_ring {
	uint32_t entries, mask;
	uint32_t buf_bytes, buf_count;
	uint32_t cmpl_off, data_off;
	uint8_t *mem;
	size_t mem_bytes;
	uint64_t logical_bytes;
	volatile uint32_t *doorbell;
	uint32_t taken;                       /* 已取走的描述符总数 */
	uint32_t done;                        /* 已写出的完成记录总数 */
	uint32_t phase;                       /* 本圈写进完成记录的相位 */
	int policy;
	uint32_t pending[YPQC_RING_MAX_ENTRIES];  /* 已取、未完成的描述符槽号 */
	uint32_t head, count;
};

static uint32_t fake_next_id;

static int fake_range(const struct fake_ring *f, uint32_t off, uint32_t len)
{
	if (off < f->data_off || off > f->logical_bytes)
		return 0;
	if ((uint64_t)off + len > f->logical_bytes)
		return 0;
	return 1;
}

static void fake_complete_one(struct fake_ring *f, uint32_t slot)
{
	struct yring_descriptor *d = (struct yring_descriptor *)f->mem + slot;
	struct yring_completion *c =
		(struct yring_completion *)(f->mem + f->cmpl_off) + (f->done & f->mask);
	uint32_t status = YPQC_LST_DONE;
	uint32_t out_len = 0;
	uint32_t alg = YPQC_OPCODE_ALG(d->opcode);
	uint32_t op = YPQC_OPCODE_OP(d->opcode);

	/* 和 RTL 一样：先查偏移越界，再查算法 / 操作 / 容量 */
	if (!fake_range(f, d->in_off, d->in_len) || !fake_range(f, d->out_off, d->out_cap)) {
		status |= YPQC_LST_ERROR | (YPQC_ERR_LENGTH << 8);
	} else if (alg != YPQC_ALG_LOOPBACK) {
		status |= YPQC_LST_ERROR | (YPQC_ERR_ALGORITHM << 8);
	} else if (op != YPQC_OP_ECHO) {
		status |= YPQC_LST_ERROR | (YPQC_ERR_OPCODE << 8);
	} else if (d->out_cap < d->in_len) {
		status |= YPQC_LST_ERROR | (YPQC_ERR_LENGTH << 8);
	} else {
		if (d->in_len)
			memmove(f->mem + d->out_off, f->mem + d->in_off, d->in_len);
		out_len = d->in_len;
	}

	c->tag = d->tag;
	c->status = status;
	c->out_len = out_len;
	c->cycles = 0;
	c->buf = d->buf;
	c->reserved0 = 0;
	c->reserved1 = 0;
	/* 其余字段都写完才写相位：主机看到相位就知道整条记录已经就绪 */
	__atomic_store_n(&c->phase, f->phase, __ATOMIC_RELEASE);

	f->done++;
	if ((f->done & f->mask) == 0)
		f->phase ^= 1;
}

/* 按 doorbell 的 producer 把新描述符取进待完成队列（不做任何完成） */
static void fake_take(struct fake_ring *f)
{
	uint32_t prod = __atomic_load_n(f->doorbell, __ATOMIC_ACQUIRE);

	while (f->taken != prod && f->count < f->entries) {
		f->pending[(f->head + f->count) & f->mask] = f->taken & f->mask;
		f->count++;
		f->taken++;
	}
}

static void fake_drain(struct fake_ring *f, unsigned n, int lifo)
{
	while (n-- && f->count) {
		uint32_t slot;

		if (lifo) {
			slot = f->pending[(f->head + f->count - 1) & f->mask];
			f->count--;
		} else {
			slot = f->pending[f->head];
			f->head = (f->head + 1) & f->mask;
			f->count--;
		}
		fake_complete_one(f, slot);
	}
}

/* ---------------------------------------------------------------- 后端 */

static int fake_create(void *ctx, const struct yuan_ring_options *opt,
		       struct yuan_ring_region *reg)
{
	struct fake_ring *f;
	uint32_t cmpl_off, data_off;
	uint64_t total;
	size_t bytes;
	void *mem, *db;

	(void)ctx;
	yring_layout(opt->entries, opt->buf_bytes, opt->buf_count, &cmpl_off, &data_off, &total);
	bytes = (size_t)((total + YPQC_RING_DOORBELL_BYTES - 1) &
			 ~(uint64_t)(YPQC_RING_DOORBELL_BYTES - 1));

	mem = mmap(NULL, bytes, PROT_READ | PROT_WRITE,
		   MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	if (mem == MAP_FAILED)
		return -errno;
	db = mmap(NULL, YPQC_RING_DOORBELL_BYTES, PROT_READ | PROT_WRITE,
		  MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	if (db == MAP_FAILED) {
		int ret = -errno;

		munmap(mem, bytes);
		return ret;
	}

	f = calloc(1, sizeof(*f));
	if (!f) {
		munmap(db, YPQC_RING_DOORBELL_BYTES);
		munmap(mem, bytes);
		return -ENOMEM;
	}
	f->entries = opt->entries;
	f->mask = opt->entries - 1;
	f->buf_bytes = opt->buf_bytes;
	f->buf_count = opt->buf_count;
	f->cmpl_off = cmpl_off;
	f->data_off = data_off;
	f->mem = mem;
	f->mem_bytes = bytes;
	f->logical_bytes = total;
	f->doorbell = db;
	f->phase = YUAN_FAKE_PHASE_START;
	f->policy = YUAN_FAKE_FIFO;

	memset(reg, 0, sizeof(*reg));
	reg->mem = mem;
	reg->mem_bytes = bytes;
	reg->doorbell = db;
	reg->doorbell_bytes = YPQC_RING_DOORBELL_BYTES;
	reg->ring_id = __atomic_fetch_add(&fake_next_id, 1, __ATOMIC_RELAXED);
	reg->qid = YPQC_RING_QID_NONE;
	reg->ring_iova = 0;
	reg->desc_off = 0;
	reg->cmpl_off = cmpl_off;
	reg->data_off = data_off;
	reg->priv = f;
	return 0;
}

static void fake_destroy(void *ctx, struct yuan_ring_region *reg)
{
	(void)ctx;
	(void)reg;
	/* 假设备没有要注销的设备侧状态 */
}

static void fake_release(void *ctx, struct yuan_ring_region *reg)
{
	struct fake_ring *f = reg->priv;

	(void)ctx;
	if (!f)
		return;
	if (reg->doorbell)
		munmap(reg->doorbell, reg->doorbell_bytes);
	if (reg->mem)
		munmap(reg->mem, reg->mem_bytes);
	free(f);
	reg->priv = NULL;
}

static void fake_advance(void *ctx, struct yuan_ring_region *reg)
{
	struct fake_ring *f = reg->priv;

	(void)ctx;
	if (!f)
		return;
	fake_take(f);
	if (f->policy != YUAN_FAKE_MANUAL)
		fake_drain(f, f->count, f->policy == YUAN_FAKE_LIFO);
}

static const struct yuan_ring_backend fake_backend = {
	.name    = "fake",
	.create  = fake_create,
	.destroy = fake_destroy,
	.release = fake_release,
	.advance = fake_advance,
	.ctx     = NULL,
};

const struct yuan_ring_backend *yuan_ring_fake_backend(void)
{
	return &fake_backend;
}

/* ---------------------------------------------------------------- 测试钩子 */

static struct fake_ring *fake_of(struct yuan_ring *ring)
{
	return yuan_ring_backend_priv(ring);
}

void yuan_ring_fake_set_policy(struct yuan_ring *ring, int policy)
{
	struct fake_ring *f = fake_of(ring);

	if (!f || policy < YUAN_FAKE_FIFO || policy > YUAN_FAKE_MANUAL)
		return;
	f->policy = policy;
}

int yuan_ring_fake_complete(struct yuan_ring *ring, unsigned n, int lifo)
{
	struct fake_ring *f = fake_of(ring);

	if (!f)
		return -EINVAL;
	fake_take(f);
	fake_drain(f, n, lifo);
	return 0;
}

uint32_t yuan_ring_fake_completed(const struct yuan_ring *ring)
{
	const struct fake_ring *f = yuan_ring_backend_priv(ring);

	return f ? f->done : 0;
}
