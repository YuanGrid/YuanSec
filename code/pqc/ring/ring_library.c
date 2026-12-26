/*
 * 用户态 DMA 环库（S1-5 前半）
 *
 * 环的内存布局、描述符 / 完成记录的格式全在 include/ring_interface.h，这里只做状态机：
 * 空闲槽分配、提交（写描述符 + doorbell）、轮询完成（相位位）、fork 检测。
 *
 * 热路径要点：
 *   - submit：检查参数 → 写 64 字节描述符 → release 屏障 → 写 doorbell（一次 MMIO 存）。
 *     没有 ioctl、没有锁、没有内存分配。
 *   - poll：读完成记录的相位位（acquire）→ 相位对上才读其余字段。没有系统调用。
 *   - 完成环的相位约定：内存分配时是 0，主机期望的第一圈相位是 1，所以**没被设备写过的
 *     槽位永远读不出有效完成**；每绕回一圈翻转一次（1 → 0 → 1 …）。
 *
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/mman.h>

#include "ring_library.h"

/* 布局是驱动、环库、RTL 三方共用的硬约定 */
_Static_assert(sizeof(struct yring_descriptor) == YPQC_RING_DESC_BYTES, "描述符必须是 64 字节");
_Static_assert(sizeof(struct yring_completion) == YPQC_RING_CMPL_BYTES, "完成记录必须是 32 字节");

/* 完成环的第一圈相位是 1（见文件头） */
#define YUAN_RING_PHASE_START 1u

struct yuan_ring {
	pid_t      pid;                  /* 建环的进程；fork 后用来拒绝使用 */
	uint32_t   entries;
	uint32_t   mask;
	uint32_t   buf_bytes;
	uint32_t   buf_count;
	uint32_t   cmpl_off;
	uint32_t   data_off;
	size_t     mem_bytes;            /* mmap 出来的字节数（页对齐） */
	uint64_t   logical_bytes;        /* 布局实际用到的字节数（引擎的边界按这个算） */
	uint8_t   *mem;
	struct yring_descriptor *desc;
	struct yring_completion *cmpl;
	uint8_t   *data;
	volatile uint32_t *doorbell;
	uint32_t   prod;                 /* 已提交描述符总数（自由递增） */
	uint32_t   cons;                 /* 已消费完成记录总数 */
	uint32_t   cons_phase;           /* 期望的相位位 */
	uint32_t  *free_slots;
	uint32_t   free_count;
	uint8_t   *slot_used;
	const struct yuan_ring_backend *be;
	struct yuan_ring_region region;
	int        error;
};

/* ---------------------------------------------------------------- 真设备后端 */

struct device_ring {
	int fd;
};

static int device_create(void *ctx, const struct yuan_ring_options *opt,
			 struct yuan_ring_region *reg)
{
	const char *path = opt->device_path ? opt->device_path : YPQC_DEVICE_PATH;
	struct ypqc_ring_config cfg;
	struct device_ring *d;
	void *mem, *db;
	int fd;

	(void)ctx;
	fd = open(path, O_RDWR | O_CLOEXEC);
	if (fd < 0)
		return -errno;

	memset(&cfg, 0, sizeof(cfg));
	cfg.entries = opt->entries;
	cfg.buf_bytes = opt->buf_bytes;
	cfg.buf_count = opt->buf_count;

	if (ioctl(fd, YPQC_IOCTL_RING_CREATE, &cfg) != 0) {
		int ret = -errno;

		close(fd);
		return ret;
	}

	/* 环内存：一次 dma_alloc_coherent 的整块，按 create 回填的偏移和长度映射 */
	mem = mmap(NULL, (size_t)cfg.ring_bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd,
		   (off_t)cfg.ring_mmap_off);
	if (mem == MAP_FAILED) {
		int ret = -errno;
		uint32_t id = cfg.ring_id;

		ioctl(fd, YPQC_IOCTL_RING_DESTROY, &id);
		close(fd);
		return ret;
	}
	/* doorbell：BAR2 的一页 MMIO，写进去就是通知引擎 */
	db = mmap(NULL, YPQC_RING_DOORBELL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd,
		  (off_t)cfg.doorbell_mmap_off);
	if (db == MAP_FAILED) {
		int ret = -errno;
		uint32_t id = cfg.ring_id;

		ioctl(fd, YPQC_IOCTL_RING_DESTROY, &id);
		munmap(mem, (size_t)cfg.ring_bytes);
		close(fd);
		return ret;
	}

	d = calloc(1, sizeof(*d));
	if (!d) {
		uint32_t id = cfg.ring_id;

		ioctl(fd, YPQC_IOCTL_RING_DESTROY, &id);
		munmap(db, YPQC_RING_DOORBELL_BYTES);
		munmap(mem, (size_t)cfg.ring_bytes);
		close(fd);
		return -ENOMEM;
	}
	d->fd = fd;

	memset(reg, 0, sizeof(*reg));
	reg->mem = mem;
	reg->mem_bytes = (size_t)cfg.ring_bytes;
	reg->doorbell = db;
	reg->doorbell_bytes = YPQC_RING_DOORBELL_BYTES;
	reg->ring_id = cfg.ring_id;
	reg->qid = cfg.qid;
	reg->ring_iova = cfg.ring_iova;
	reg->desc_off = cfg.desc_off;
	reg->cmpl_off = cfg.cmpl_off;
	reg->data_off = cfg.data_off;
	reg->priv = d;
	return 0;
}

/* 设备侧注销：驱动会先停环、等在途 DMA 排空，再把共享内存清零 */
static void device_destroy(void *ctx, struct yuan_ring_region *reg)
{
	struct device_ring *d = reg->priv;
	uint32_t id = reg->ring_id;

	(void)ctx;
	if (!d)
		return;
	ioctl(d->fd, YPQC_IOCTL_RING_DESTROY, &id);
}

/* 进程侧清理：映射和 fd 都是本进程的，fork 出来的子进程也要做这一份 */
static void device_release(void *ctx, struct yuan_ring_region *reg)
{
	struct device_ring *d = reg->priv;

	(void)ctx;
	if (!d)
		return;
	if (reg->doorbell)
		munmap(reg->doorbell, reg->doorbell_bytes);
	if (reg->mem)
		munmap(reg->mem, reg->mem_bytes);
	close(d->fd);
	free(d);
	reg->priv = NULL;
}

static const struct yuan_ring_backend device_backend = {
	.name    = "device",
	.create  = device_create,
	.destroy = device_destroy,
	.release = device_release,
	.advance = NULL,
	.ctx     = NULL,
};

/* ---------------------------------------------------------------- 几何 */

static int yuan_ring_geometry(struct yuan_ring_options *o)
{
	uint32_t entries = o->entries ? o->entries : YUAN_RING_DEF_ENTRIES;
	uint32_t buf_bytes = o->buf_bytes ? o->buf_bytes : YUAN_RING_DEF_BUF_BYTES;
	uint32_t buf_count = o->buf_count ? o->buf_count : YUAN_RING_DEF_BUF_COUNT;
	uint64_t total;

	/* 和驱动同样的规则：2 的幂、在范围内 */
	if (entries < 2 || entries > YPQC_RING_MAX_ENTRIES || (entries & (entries - 1)))
		return -EINVAL;
	if (buf_bytes < YPQC_RING_DESC_BYTES || buf_bytes > YPQC_RING_MAX_BUF_BYTES ||
	    (buf_bytes & (buf_bytes - 1)))
		return -EINVAL;
	if (buf_count < 1 || buf_count > YPQC_RING_MAX_BUF_COUNT ||
	    (buf_count & (buf_count - 1)))
		return -EINVAL;

	yring_layout(entries, buf_bytes, buf_count, NULL, NULL, &total);
	if (total > YPQC_RING_MAX_TOTAL)
		return -EINVAL;

	o->entries = entries;
	o->buf_bytes = buf_bytes;
	o->buf_count = buf_count;
	return 0;
}

/* ---------------------------------------------------------------- 生命周期 */

struct yuan_ring *yuan_ring_create(const struct yuan_ring_options *opt)
{
	struct yuan_ring_options o;
	const struct yuan_ring_backend *be;
	struct yuan_ring *ring;
	struct yuan_ring_region reg;
	uint64_t total;
	uint32_t cmpl_off, data_off;
	uint32_t i;
	int ret;

	memset(&o, 0, sizeof(o));
	if (opt)
		o = *opt;
	ret = yuan_ring_geometry(&o);
	if (ret) {
		errno = -ret;
		return NULL;
	}

	be = o.backend ? o.backend : &device_backend;
	if (!be->create) {
		errno = EINVAL;
		return NULL;
	}

	ring = calloc(1, sizeof(*ring));
	if (!ring) {
		errno = ENOMEM;
		return NULL;
	}
	ring->free_slots = malloc(o.buf_count * sizeof(*ring->free_slots));
	ring->slot_used = calloc(o.buf_count, 1);
	if (!ring->free_slots || !ring->slot_used) {
		free(ring->free_slots);
		free(ring->slot_used);
		free(ring);
		errno = ENOMEM;
		return NULL;
	}

	memset(&reg, 0, sizeof(reg));
	ret = be->create(o.backend_ctx, &o, &reg);
	if (ret) {
		free(ring->free_slots);
		free(ring->slot_used);
		free(ring);
		errno = -ret;
		return NULL;
	}

	yring_layout(o.entries, o.buf_bytes, o.buf_count, &cmpl_off, &data_off, &total);
	if (!reg.mem || !reg.doorbell || reg.mem_bytes < total ||
	    reg.cmpl_off != cmpl_off || reg.data_off != data_off) {
		/* 驱动和环库的布局对不上（版本不同步）：不要硬用，走正常清理 */
		if (be->destroy)
			be->destroy(o.backend_ctx, &reg);
		be->release(o.backend_ctx, &reg);
		free(ring->free_slots);
		free(ring->slot_used);
		free(ring);
		errno = EPROTO;
		return NULL;
	}

	ring->pid = getpid();
	ring->entries = o.entries;
	ring->mask = o.entries - 1;
	ring->buf_bytes = o.buf_bytes;
	ring->buf_count = o.buf_count;
	ring->cmpl_off = cmpl_off;
	ring->data_off = data_off;
	ring->mem_bytes = reg.mem_bytes;
	ring->logical_bytes = total;
	ring->mem = reg.mem;
	ring->desc = (struct yring_descriptor *)reg.mem;
	ring->cmpl = (struct yring_completion *)(ring->mem + cmpl_off);
	ring->data = ring->mem + data_off;
	ring->doorbell = reg.doorbell;
	ring->cons_phase = YUAN_RING_PHASE_START;
	ring->be = be;
	ring->region = reg;

	/* 空闲槽倒着压栈，alloc 先给 0 号槽 */
	for (i = o.buf_count; i-- > 0;)
		ring->free_slots[ring->free_count++] = i;

	return ring;
}

void yuan_ring_destroy(struct yuan_ring *ring)
{
	if (!ring)
		return;

	/*
	 * fork 出来的子进程不能去注销父进程的环（内核里那个环是父进程的，销了会直接让
	 * 父进程的提交落空）。子进程只关自己的映射和 fd：fd 是引用计数，父进程还开着。
	 */
	if (ring->pid == getpid() && ring->be->destroy)
		ring->be->destroy(ring->be->ctx, &ring->region);
	if (ring->be->release)
		ring->be->release(ring->be->ctx, &ring->region);

	free(ring->free_slots);
	free(ring->slot_used);
	free(ring);
}

/* ---------------------------------------------------------------- 数据缓冲 */

int yuan_ring_alloc(struct yuan_ring *ring, struct yuan_ring_buf *buf)
{
	uint32_t slot;

	if (!ring || !buf)
		return -EINVAL;
	if (ring->free_count == 0)
		return -ENOSPC;

	slot = ring->free_slots[--ring->free_count];
	ring->slot_used[slot] = 1;
	buf->off = ring->data_off + slot * ring->buf_bytes;
	buf->len = ring->buf_bytes;
	return 0;
}

int yuan_ring_free(struct yuan_ring *ring, uint32_t off)
{
	uint32_t rel, slot;

	if (!ring)
		return -EINVAL;
	if (off < ring->data_off)
		return -EINVAL;
	rel = off - ring->data_off;
	if (rel % ring->buf_bytes || rel / ring->buf_bytes >= ring->buf_count)
		return -EINVAL;
	slot = rel / ring->buf_bytes;
	if (!ring->slot_used[slot])
		return -EINVAL;           /* 重复释放：拒绝，不动空闲表 */

	ring->slot_used[slot] = 0;
	ring->free_slots[ring->free_count++] = slot;
	return 0;
}

/* ---------------------------------------------------------------- 提交 / 轮询 */

/* 偏移 + 长度必须整段落在数据区里（引擎会再查一次，这里先挡掉明显的越界） */
static int yuan_ring_range_ok(const struct yuan_ring *ring, uint32_t off, uint32_t len)
{
	if (off < ring->data_off || off > ring->logical_bytes)
		return 0;
	if ((uint64_t)off + len > ring->logical_bytes)
		return 0;
	return 1;
}

static int yuan_ring_submit_common(struct yuan_ring *ring, uint32_t opcode, uint32_t tag,
				   uint32_t in_off, uint32_t in_len, uint32_t out_off,
				   uint32_t out_cap, uint32_t buf)
{
	struct yuan_ring_request req;

	req.opcode = opcode;
	req.tag = tag;
	req.in_off = in_off;
	req.in_len = in_len;
	req.out_off = out_off;
	req.out_cap = out_cap;
	req.buf = buf;
	return yuan_ring_submit_many(ring, &req, 1);
}

/*
 * 整批先查一遍再动手：参数 / 偏移 / 剩余槽位有任何一处不对都整批不提交，
 * 环状态保持不变（不会出现"前一半进去了、后一半被拒"的半批）。
 */
static int yuan_ring_check_many(struct yuan_ring *ring, const struct yuan_ring_request *req,
				unsigned n)
{
	unsigned i;

	if (!ring || !req || !n)
		return -EINVAL;
	if (ring->error)
		return ring->error;
	/* fork 之后继续用父进程的环会把父进程的内存写坏（映射是 MAP_SHARED） */
	if (ring->pid != getpid())
		return -ECHILD;
	if (n > ring->entries || ring->prod - ring->cons + n > ring->entries)
		return -ENOSPC;

	for (i = 0; i < n; i++) {
		if (!req[i].opcode)
			return -EINVAL;
		if (!yuan_ring_range_ok(ring, req[i].in_off, req[i].in_len) ||
		    !yuan_ring_range_ok(ring, req[i].out_off, req[i].out_cap))
			return -EINVAL;
	}
	return 0;
}

int yuan_ring_submit_many(struct yuan_ring *ring, const struct yuan_ring_request *req,
			  unsigned n)
{
	struct yring_descriptor *d;
	unsigned i;
	int ret;

	ret = yuan_ring_check_many(ring, req, n);
	if (ret)
		return ret;

	for (i = 0; i < n; i++) {
		d = &ring->desc[(ring->prod + i) & ring->mask];
		d->opcode = req[i].opcode;
		d->in_len = req[i].in_len;
		d->out_cap = req[i].out_cap;
		d->tag = req[i].tag;
		d->in_off = req[i].in_off;
		d->out_off = req[i].out_off;
		d->buf = req[i].buf;
		d->flags = 0;
		d->seq = 0;
		memset(d->reserved, 0, sizeof(d->reserved));
	}

	/*
	 * 描述符全部写完再通知引擎：release 屏障保证引擎（或假设备）看到 doorbell 时
	 * n 条描述符和它们指向的数据区都已经落内存。**doorbell 只写一次**，这是批量
	 * 提交省下来的那部分开销（单条 submit 每条都要一次 MMIO 写）。
	 */
	__atomic_thread_fence(__ATOMIC_RELEASE);
	ring->prod += n;
	__atomic_store_n(ring->doorbell, ring->prod, __ATOMIC_RELEASE);
	return 0;
}

int yuan_ring_submit(struct yuan_ring *ring, uint32_t opcode, uint32_t tag,
		     const struct yuan_ring_buf *in, const struct yuan_ring_buf *out)
{
	uint32_t in_off = ring ? ring->data_off : 0;
	uint32_t in_len = 0;
	uint32_t out_off = ring ? ring->data_off : 0;
	uint32_t out_cap = 0;
	uint32_t buf = 0;

	if (!ring)
		return -EINVAL;
	if (in) {
		in_off = in->off;
		in_len = in->len;
		/* 缓冲槽号回传给完成记录（不是 alloc 给的偏移时填 0，只当提示用） */
		if (in->off >= ring->data_off &&
		    (in->off - ring->data_off) % ring->buf_bytes == 0 &&
		    (in->off - ring->data_off) / ring->buf_bytes < ring->buf_count)
			buf = (in->off - ring->data_off) / ring->buf_bytes;
	}
	if (out) {
		out_off = out->off;
		out_cap = out->len;
	}
	return yuan_ring_submit_common(ring, opcode, tag, in_off, in_len, out_off, out_cap, buf);
}

int yuan_ring_submit_raw(struct yuan_ring *ring, uint32_t opcode, uint32_t tag,
			 uint32_t in_off, uint32_t in_len, uint32_t out_off, uint32_t out_cap)
{
	return yuan_ring_submit_common(ring, opcode, tag, in_off, in_len, out_off, out_cap, 0);
}

int yuan_ring_poll(struct yuan_ring *ring, struct yuan_ring_completion *out, unsigned max)
{
	unsigned n = 0;

	if (!ring)
		return -EINVAL;
	if (ring->error)
		return ring->error;
	if (ring->pid != getpid())
		return -ECHILD;

	/* 软件假设备在这里推进；真设备没事可做 */
	if (ring->be->advance)
		ring->be->advance(ring->be->ctx, &ring->region);

	while (n < max) {
		struct yring_completion *c = &ring->cmpl[ring->cons & ring->mask];
		uint32_t phase = __atomic_load_n(&c->phase, __ATOMIC_ACQUIRE);

		if ((phase & 1u) != ring->cons_phase)
			break;
		if (out) {
			out[n].tag = c->tag;
			out[n].status = c->status;
			out[n].out_len = c->out_len;
			out[n].cycles = c->cycles;
			out[n].buf = c->buf;
			out[n].reserved = 0;
		}
		ring->cons++;
		/* 绕回一圈相位翻转：设备写下一圈时用新的相位 */
		if ((ring->cons & ring->mask) == 0)
			ring->cons_phase ^= 1;
		n++;
	}
	return (int)n;
}

/* ---------------------------------------------------------------- 杂项 */

void *yuan_ring_ptr(const struct yuan_ring *ring, uint32_t off)
{
	if (!ring || off > ring->logical_bytes)
		return NULL;
	return (void *)(ring->mem + off);
}

uint32_t yuan_ring_offset(const struct yuan_ring *ring, const void *p)
{
	const uint8_t *q = p;

	if (!ring || !p || q < ring->mem || (size_t)(q - ring->mem) > ring->logical_bytes)
		return UINT32_MAX;
	return (uint32_t)(q - ring->mem);
}

volatile uint32_t *yuan_ring_doorbell_ptr(struct yuan_ring *ring)
{
	return ring ? ring->doorbell : NULL;
}

uint32_t yuan_ring_data_off(const struct yuan_ring *ring)
{
	return ring ? ring->data_off : 0;
}

uint64_t yuan_ring_mem_bytes(const struct yuan_ring *ring)
{
	return ring ? (uint64_t)ring->mem_bytes : 0;
}

uint32_t yuan_ring_entries(const struct yuan_ring *ring)
{
	return ring ? ring->entries : 0;
}

uint32_t yuan_ring_buf_bytes(const struct yuan_ring *ring)
{
	return ring ? ring->buf_bytes : 0;
}

void *yuan_ring_backend_priv(const struct yuan_ring *ring)
{
	return ring ? ring->region.priv : NULL;
}

int yuan_ring_error(const struct yuan_ring *ring)
{
	return ring ? ring->error : -EINVAL;
}
