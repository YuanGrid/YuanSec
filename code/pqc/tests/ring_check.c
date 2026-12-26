/*
 * ring_check — 用户态 DMA 环库的单元测试（S1-5，离线，不需要卡、不需要铜锁）
 *
 * 用法：
 *   ring_check                     用软件假设备跑全部用例
 *   ring_check -d /dev/yuanpqc     真设备冒烟（建环 / mmap / 提交一条回环 / 轮询；
 *                                  需要 S1-2 的环控制器 RTL，当前镜像会超时）
 *
 * 覆盖：正常提交 / 完成（含相位翻转）、乱序完成（按 tag 配对）、环满、越界偏移被拒绝
 *       （环库侧和"引擎侧"各一次）、fork 后重建、带在途请求销环、缓冲池分配 / 重复释放、
 *       参数校验、**批量提交（b = 1 / 8 / 32，一次 doorbell，LIFO 完成后按 tag 配对，
 *       全有或全无）**。
 *
 * 返回值：0 = 全部通过；1 = 有失败。
 *
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#define _GNU_SOURCE
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/wait.h>

#include "device_request.h"
#include "ring_interface.h"
#include "ring_library.h"
#include "fake_device.h"

static int g_failures;

#define CHECK(cond, ...)                                              \
	do {                                                          \
		if (!(cond)) {                                        \
			fprintf(stderr, "  FAIL %s:%d: ", __FILE__, __LINE__); \
			fprintf(stderr, __VA_ARGS__);                 \
			fprintf(stderr, "\n");                        \
			g_failures++;                                 \
		}                                                     \
	} while (0)

#define RING_OPCODE YPQC_OPCODE(YPQC_OP_ECHO, YPQC_ALG_LOOPBACK)

static void fill_pattern(uint8_t *p, size_t len, uint32_t seed)
{
	size_t i;

	for (i = 0; i < len; i++)
		p[i] = (uint8_t)(seed * 31u + i * 7u + 1u);
}

static struct yuan_ring *new_fake_ring(uint32_t entries, uint32_t buf_bytes, uint32_t buf_count)
{
	struct yuan_ring_options o;

	memset(&o, 0, sizeof(o));
	o.entries = entries;
	o.buf_bytes = buf_bytes;
	o.buf_count = buf_count;
	o.backend = yuan_ring_fake_backend();
	return yuan_ring_create(&o);
}

/* ---------------------------------------------------------------- 1. 正常往返 */

static void test_roundtrip(void)
{
	struct yuan_ring *r = new_fake_ring(8, 128, 4);
	struct yuan_ring_completion c;
	struct yuan_ring_buf in, out;
	uint8_t pattern[128];
	int i;

	printf("[1] 正常提交 / 完成（8 槽跑 100 轮，覆盖相位翻转）\n");
	CHECK(r != NULL, "建环失败（errno %d）", errno);
	if (!r)
		return;

	for (i = 0; i < 100; i++) {
		size_t len = 16 + (size_t)((i * 7) % 100);
		int got;

		fill_pattern(pattern, len, (uint32_t)i);
		CHECK(yuan_ring_alloc(r, &in) == 0, "第 %d 轮取 in 缓冲失败", i);
		CHECK(yuan_ring_alloc(r, &out) == 0, "第 %d 轮取 out 缓冲失败", i);
		if (in.len < len || out.len < len)
			break;
		memcpy(yuan_ring_ptr(r, in.off), pattern, len);
		memset(yuan_ring_ptr(r, out.off), 0xAA, len);
		in.len = (uint32_t)len;      /* 本次实际发送的长度；out.len 保持容量 */

		CHECK(yuan_ring_submit(r, RING_OPCODE, (uint32_t)i, &in, &out) == 0,
		      "第 %d 轮提交失败", i);
		got = yuan_ring_poll(r, &c, 1);
		CHECK(got == 1, "第 %d 轮 poll 返回 %d", i, got);
		if (got == 1) {
			CHECK(c.tag == (uint32_t)i, "tag %u != %d", c.tag, i);
			CHECK((c.status & YPQC_LST_DONE) &&
			      YPQC_STATUS_CODE(c.status) == YPQC_ERR_NONE,
			      "status 0x%x", c.status);
			CHECK(c.out_len == len, "out_len %u != %zu", c.out_len, len);
			CHECK(c.buf < 4, "buf 槽号 %u 越界", c.buf);
			CHECK(memcmp(yuan_ring_ptr(r, out.off), pattern, len) == 0,
			      "第 %d 轮数据不一致", i);
		}
		CHECK(yuan_ring_free(r, in.off) == 0, "释放 in 失败");
		CHECK(yuan_ring_free(r, out.off) == 0, "释放 out 失败");
	}
	yuan_ring_destroy(r);
}

/* ---------------------------------------------------------------- 2. 乱序完成 */

static void test_out_of_order(void)
{
	struct yuan_ring *r = new_fake_ring(8, 256, 16);
	struct yuan_ring_completion c[8];
	struct {
		uint32_t in_off, out_off, len;
		uint8_t pattern[256];
	} req[8];
	uint8_t pattern[256];
	int i, got;

	printf("[2] 乱序完成（LIFO，按 tag 配对）\n");
	CHECK(r != NULL, "建环失败（errno %d）", errno);
	if (!r)
		return;

	yuan_ring_fake_set_policy(r, YUAN_FAKE_MANUAL);
	for (i = 0; i < 8; i++) {
		struct yuan_ring_buf in, out;

		req[i].len = 32 + (uint32_t)i * 16;
		fill_pattern(pattern, req[i].len, (uint32_t)(100 + i));
		memcpy(req[i].pattern, pattern, req[i].len);
		CHECK(yuan_ring_alloc(r, &in) == 0, "取 in 缓冲失败");
		CHECK(yuan_ring_alloc(r, &out) == 0, "取 out 缓冲失败");
		memcpy(yuan_ring_ptr(r, in.off), pattern, req[i].len);
		in.len = req[i].len;
		req[i].in_off = in.off;
		req[i].out_off = out.off;
		CHECK(yuan_ring_submit(r, RING_OPCODE, (uint32_t)(100 + i), &in, &out) == 0,
		      "第 %d 条提交失败", i);
	}

	/* 先完成最新的 4 条：完成顺序和提交顺序相反，tag 仍然对得上 */
	CHECK(yuan_ring_fake_complete(r, 4, 1) == 0, "手动完成失败");
	got = yuan_ring_poll(r, c, 8);
	CHECK(got == 4, "第一批完成 %d 条，应为 4", got);
	for (i = 0; i < got && i < 4; i++) {
		uint32_t tag = c[i].tag;

		CHECK(tag == (uint32_t)(107 - i), "第 %d 条 tag 应为 %d，实际 %u",
		      i, 107 - i, tag);
		if (tag < 100 || tag > 107)
			continue;
		CHECK(YPQC_STATUS_CODE(c[i].status) == YPQC_ERR_NONE, "status 0x%x", c[i].status);
		CHECK(c[i].out_len == req[tag - 100].len, "tag %u 的 out_len %u", tag,
		      c[i].out_len);
		CHECK(memcmp(yuan_ring_ptr(r, req[tag - 100].out_off),
			     req[tag - 100].pattern, req[tag - 100].len) == 0,
		      "tag %u 的数据不一致", tag);
	}

	/* 再完成剩下的 4 条，同样是从新到旧 */
	CHECK(yuan_ring_fake_complete(r, 4, 1) == 0, "第二批完成失败");
	got = yuan_ring_poll(r, c, 8);
	CHECK(got == 4, "第二批完成 %d 条，应为 4", got);
	for (i = 0; i < got && i < 4; i++) {
		uint32_t tag = c[i].tag;

		CHECK(tag == (uint32_t)(103 - i), "剩余第 %d 条 tag 应为 %d，实际 %u",
		      i, 103 - i, tag);
		if (tag < 100 || tag > 107)
			continue;
		CHECK(memcmp(yuan_ring_ptr(r, req[tag - 100].out_off),
			     req[tag - 100].pattern, req[tag - 100].len) == 0,
		      "tag %u 的数据不一致", tag);
	}
	CHECK(yuan_ring_fake_completed(r) == 8, "完成计数 %u", yuan_ring_fake_completed(r));
	yuan_ring_destroy(r);
}

/* ---------------------------------------------------------------- 3. 环满 */

static void test_ring_full(void)
{
	struct yuan_ring *r = new_fake_ring(4, 128, 16);
	struct yuan_ring_buf b[8];
	struct yuan_ring_completion c, ca[4];
	int i, got;

	printf("[3] 环满 → 拒绝 → 腾出槽位后再提交\n");
	CHECK(r != NULL, "建环失败（errno %d）", errno);
	if (!r)
		return;

	/* 手动完成：否则每次 poll 都会让假设备把在途请求一次性做完，看不到"环满"的中间态 */
	yuan_ring_fake_set_policy(r, YUAN_FAKE_MANUAL);
	for (i = 0; i < 4; i++) {
		CHECK(yuan_ring_alloc(r, &b[i * 2]) == 0, "取 in 缓冲失败");
		CHECK(yuan_ring_alloc(r, &b[i * 2 + 1]) == 0, "取 out 缓冲失败");
		CHECK(yuan_ring_submit(r, RING_OPCODE, (uint32_t)i, &b[i * 2], &b[i * 2 + 1]) == 0,
		      "第 %d 条提交失败", i);
	}
	CHECK(yuan_ring_submit_raw(r, RING_OPCODE, 4, b[0].off, 16, b[1].off, 64) == -ENOSPC,
	      "环满时应返回 -ENOSPC");

	CHECK(yuan_ring_fake_complete(r, 1, 0) == 0, "手动完成失败");
	got = yuan_ring_poll(r, &c, 1);
	CHECK(got == 1 && c.tag == 0, "poll 返回 %d，tag %u", got, c.tag);
	CHECK(yuan_ring_submit_raw(r, RING_OPCODE, 4, b[0].off, 16, b[1].off, 64) == 0,
	      "腾出槽位后应能提交");

	CHECK(yuan_ring_fake_complete(r, 3, 0) == 0, "第二批完成失败");
	got = yuan_ring_poll(r, ca, 4);
	CHECK(got == 3, "第二批 poll 返回 %d，应为 3", got);
	CHECK(got >= 1 && ca[0].tag == 1, "tag 顺序不对：%u", got >= 1 ? ca[0].tag : 0);
	CHECK(yuan_ring_fake_complete(r, 1, 0) == 0, "第三批完成失败");
	got = yuan_ring_poll(r, ca, 4);
	CHECK(got == 1 && ca[0].tag == 4, "最后一条 poll 返回 %d，tag %u", got,
	      got >= 1 ? ca[0].tag : 0);
	yuan_ring_destroy(r);
}

/* ---------------------------------------------------------------- 4. 越界偏移 */

static void test_bad_offsets(void)
{
	struct yuan_ring *r = new_fake_ring(8, 128, 4);
	struct yuan_ring_buf in, out;
	struct yuan_ring_completion c[2];
	uint32_t data_off;
	uint32_t bytes;
	int got;

	printf("[4] 越界偏移：环库侧拒绝\n");
	CHECK(r != NULL, "建环失败（errno %d）", errno);
	if (!r)
		return;

	data_off = yuan_ring_data_off(r);
	/* 数据区的逻辑末尾（映射按页对齐，页内填充不算数据区） */
	bytes = data_off + yuan_ring_entries(r) * yuan_ring_buf_bytes(r);
	CHECK(yuan_ring_alloc(r, &in) == 0, "取 in 缓冲失败");
	CHECK(yuan_ring_alloc(r, &out) == 0, "取 out 缓冲失败");

	CHECK(yuan_ring_submit_raw(r, RING_OPCODE, 1, 0, 8, out.off, 64) == -EINVAL,
	      "描述符区当输入应被拒绝");
	CHECK(yuan_ring_submit_raw(r, RING_OPCODE, 2, in.off, 16, bytes - 4, 8) == -EINVAL,
	      "输出跨过环末尾应被拒绝");
	CHECK(yuan_ring_submit_raw(r, RING_OPCODE, 3, bytes, 8, out.off, 64) == -EINVAL,
	      "输入起点在环外应被拒绝");
	CHECK(yuan_ring_submit_raw(r, RING_OPCODE, 4, UINT32_MAX, 4, out.off, 64) == -EINVAL,
	      "偏移回绕应被拒绝");
	CHECK(yuan_ring_submit_raw(r, RING_OPCODE, 5, data_off, 16, out.off, 64) == 0,
	      "合法偏移应被接受");
	got = yuan_ring_poll(r, c, 2);
	CHECK(got == 1 && c[0].tag == 5, "poll 返回 %d，tag %u", got, got >= 1 ? c[0].tag : 0);
	yuan_ring_destroy(r);
}

/* 引擎侧检查：直接往描述符槽里塞一条越界请求，绕开环库的校验 */
static void test_device_bounds(void)
{
	struct yuan_ring *r = new_fake_ring(8, 128, 4);
	struct yring_descriptor *d;
	struct yuan_ring_completion c;
	uint32_t data_off;
	uint32_t bytes;
	int got;

	printf("[5] 越界偏移：设备侧（模拟 RTL）拒绝\n");
	CHECK(r != NULL, "建环失败（errno %d）", errno);
	if (!r)
		return;

	data_off = yuan_ring_data_off(r);
	bytes = data_off + yuan_ring_entries(r) * yuan_ring_buf_bytes(r);
	d = yuan_ring_ptr(r, 0);

	memset(d, 0, sizeof(*d));
	d->opcode = RING_OPCODE;
	d->in_off = bytes - 4;              /* 最后 4 字节之后还要读 16 字节 */
	d->in_len = 16;
	d->out_off = data_off;
	d->out_cap = 64;
	d->tag = 77;
	__atomic_store_n(yuan_ring_doorbell_ptr(r), 1u, __ATOMIC_RELEASE);
	got = yuan_ring_poll(r, &c, 1);
	CHECK(got == 1, "poll 返回 %d", got);
	CHECK(c.tag == 77, "tag %u", c.tag);
	CHECK((c.status & YPQC_LST_ERROR) &&
	      YPQC_STATUS_CODE(c.status) == YPQC_ERR_LENGTH,
	      "设备应报长度错，status 0x%x", c.status);

	d++;
	memset(d, 0, sizeof(*d));
	d->opcode = YPQC_OPCODE(YPQC_OP_ECHO, 0x99);   /* 不支持的算法 */
	d->in_off = data_off;
	d->in_len = 16;
	d->out_off = data_off + 16;
	d->out_cap = 64;
	d->tag = 78;
	__atomic_store_n(yuan_ring_doorbell_ptr(r), 2u, __ATOMIC_RELEASE);
	got = yuan_ring_poll(r, &c, 1);
	CHECK(got == 1 && c.tag == 78, "poll 返回 %d，tag %u", got, c.tag);
	CHECK(YPQC_STATUS_CODE(c.status) == YPQC_ERR_ALGORITHM,
	      "设备应报算法错，status 0x%x", c.status);
	yuan_ring_destroy(r);
}

/* ---------------------------------------------------------------- 6. fork 后重建 */

static void test_fork_rebuild(void)
{
	struct yuan_ring *r = new_fake_ring(8, 128, 4);
	struct yuan_ring_buf in, out;
	struct yuan_ring_completion c;
	pid_t pid;
	int status, got;

	printf("[6] fork 后重建（子进程拒绝继承的环，各自建新环）\n");
	CHECK(r != NULL, "建环失败（errno %d）", errno);
	if (!r)
		return;

	CHECK(yuan_ring_alloc(r, &in) == 0, "取 in 缓冲失败");
	CHECK(yuan_ring_alloc(r, &out) == 0, "取 out 缓冲失败");
	memset(yuan_ring_ptr(r, in.off), 0x5A, 32);
	CHECK(yuan_ring_submit(r, RING_OPCODE, 1, &in, &out) == 0, "父进程提交失败");
	CHECK(yuan_ring_poll(r, &c, 1) == 1 && c.tag == 1, "父进程 poll 失败");

	pid = fork();
	if (pid == 0) {
		int code = 0;
		struct yuan_ring *r2;

		/* 继承来的环只能关掉，不能继续用 */
		if (yuan_ring_submit(r, RING_OPCODE, 2, &in, &out) != -ECHILD)
			code |= 1;
		if (yuan_ring_poll(r, &c, 1) != -ECHILD)
			code |= 2;
		yuan_ring_destroy(r);        /* 只关子进程自己的映射，不能碰父进程的环 */

		r2 = new_fake_ring(8, 128, 4);
		if (!r2) {
			code |= 4;
		} else {
			struct yuan_ring_buf i2, o2;
			struct yuan_ring_completion c2;

			if (yuan_ring_alloc(r2, &i2) != 0 || yuan_ring_alloc(r2, &o2) != 0 ||
			    yuan_ring_submit(r2, RING_OPCODE, 3, &i2, &o2) != 0 ||
			    yuan_ring_poll(r2, &c2, 1) != 1 || c2.tag != 3)
				code |= 8;
			yuan_ring_destroy(r2);
		}
		_exit(code);
	}
	CHECK(pid > 0, "fork 失败：%d", errno);
	if (pid > 0) {
		CHECK(waitpid(pid, &status, 0) == pid, "waitpid 失败");
		CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0,
		      "子进程返回 0x%x（1 继承环提交、2 继承环 poll、4 建新环、8 新环往返）",
		      WIFEXITED(status) ? WEXITSTATUS(status) : -1);
	}

	/* 子进程折腾完，父进程的环必须还能用 */
	CHECK(yuan_ring_submit(r, RING_OPCODE, 4, &in, &out) == 0, "父进程再次提交失败");
	got = yuan_ring_poll(r, &c, 1);
	CHECK(got == 1 && c.tag == 4, "父进程 poll 返回 %d，tag %u", got, c.tag);
	yuan_ring_destroy(r);
}

/* ---------------------------------------------------------------- 7. 带在途请求销环 */

static void test_destroy_pending(void)
{
	struct yuan_ring *r = new_fake_ring(8, 128, 8);
	struct yuan_ring_buf in, out;
	int i;

	printf("[7] 不轮询直接销环（模拟进程退出，在途请求留给驱动排空）\n");
	CHECK(r != NULL, "建环失败（errno %d）", errno);
	if (!r)
		return;

	yuan_ring_fake_set_policy(r, YUAN_FAKE_MANUAL);
	for (i = 0; i < 4; i++) {
		CHECK(yuan_ring_alloc(r, &in) == 0, "取 in 缓冲失败");
		CHECK(yuan_ring_alloc(r, &out) == 0, "取 out 缓冲失败");
		CHECK(yuan_ring_submit(r, RING_OPCODE, (uint32_t)i, &in, &out) == 0,
		      "提交失败");
	}
	yuan_ring_destroy(r);
	printf("  销环返回，无崩溃\n");
}

/* ---------------------------------------------------------------- 8. 缓冲池 */

static void test_buffer_pool(void)
{
	struct yuan_ring *r = new_fake_ring(4, 64, 4);
	struct yuan_ring_buf b[5];
	uint32_t first;
	int i;

	printf("[8] 缓冲池：取光、重复释放、错位释放\n");
	CHECK(r != NULL, "建环失败（errno %d）", errno);
	if (!r)
		return;

	for (i = 0; i < 4; i++)
		CHECK(yuan_ring_alloc(r, &b[i]) == 0, "第 %d 块取失败", i);
	CHECK(yuan_ring_alloc(r, &b[4]) == -ENOSPC, "取光后应返回 -ENOSPC");
	first = b[0].off;
	CHECK(yuan_ring_free(r, first) == 0, "释放失败");
	CHECK(yuan_ring_free(r, first) == -EINVAL, "重复释放应被拒绝");
	CHECK(yuan_ring_free(r, yuan_ring_data_off(r) + 1) == -EINVAL, "错位释放应被拒绝");
	CHECK(yuan_ring_free(r, 0) == -EINVAL, "描述符区偏移应被拒绝");
	CHECK(yuan_ring_alloc(r, &b[4]) == 0 && b[4].off == first, "释放后应能再取到同一块");
	yuan_ring_destroy(r);
}

/* ---------------------------------------------------------------- 9. 参数校验 */

static void test_geometry(void)
{
	struct yuan_ring_options o;

	printf("[9] 参数校验（非 2 的幂、超范围、布局不匹配）\n");

	memset(&o, 0, sizeof(o));
	o.entries = 3;
	o.backend = yuan_ring_fake_backend();
	CHECK(yuan_ring_create(&o) == NULL && errno == EINVAL, "entries=3 应返回 EINVAL");

	memset(&o, 0, sizeof(o));
	o.buf_bytes = 100;
	o.backend = yuan_ring_fake_backend();
	CHECK(yuan_ring_create(&o) == NULL && errno == EINVAL, "buf_bytes=100 应返回 EINVAL");

	memset(&o, 0, sizeof(o));
	o.entries = YPQC_RING_MAX_ENTRIES * 2;
	o.backend = yuan_ring_fake_backend();
	CHECK(yuan_ring_create(&o) == NULL && errno == EINVAL, "槽数超上限应返回 EINVAL");
}

/* ---------------------------------------------------------------- 10. 批量提交 */

/*
 * 批量提交（yuan_ring_submit_many）：一次写 n 条描述符、只写一次 doorbell。
 * 这里用假设备 + 手动 LIFO 完成，证明：
 *   - b = 1 / 8 / 32 都能一次提交、一次通知（doorbell 一次前进 b）；
 *   - 完成顺序和提交顺序相反时，靠 tag 仍能逐条配对回正确的输入 / 输出缓冲；
 *   - 全有或全无：一条越界整批被拒，环状态（producer / doorbell）不变。
 */
static void test_submit_many(void)
{
	static const unsigned batches[] = { 1, 8, 32 };
	struct yuan_ring *r = new_fake_ring(64, 512, 128);
	struct yuan_ring_completion c[32];
	unsigned bi;
	int round;

	printf("[10] 批量提交（b = 1 / 8 / 32，一次 doorbell，乱序完成后按 tag 配对）\n");
	CHECK(r != NULL, "建环失败（errno %d）", errno);
	if (!r)
		return;

	for (bi = 0; bi < sizeof(batches) / sizeof(batches[0]); bi++) {
		unsigned b = batches[bi];

		for (round = 0; round < 3; round++) {
			struct yuan_ring_request req[32];
			uint32_t in_off[32], out_off[32], len[32];
			uint32_t prod0, got;
			unsigned i, allocated = 0;

			yuan_ring_fake_set_policy(r, YUAN_FAKE_MANUAL);
			prod0 = __atomic_load_n(yuan_ring_doorbell_ptr(r), __ATOMIC_ACQUIRE);

			for (i = 0; i < b; i++) {
				struct yuan_ring_buf in, out;
				uint8_t pattern[512];

				if (yuan_ring_alloc(r, &in) != 0 || yuan_ring_alloc(r, &out) != 0)
					break;
				len[i] = 16 + (uint32_t)((i * 29u + b * 7u + (unsigned)round) % 200u);
				fill_pattern(pattern, len[i], b * 1000u + (unsigned)round * 100u + i);
				memcpy(yuan_ring_ptr(r, in.off), pattern, len[i]);
				memset(yuan_ring_ptr(r, out.off), 0xAA, len[i]);
				in.len = len[i];          /* 本次实际发送长度；out.len 保持容量 */
				in_off[i] = in.off;
				out_off[i] = out.off;

				req[i].opcode = RING_OPCODE;
				req[i].tag = 1000u * b + (unsigned)round * 100u + i;
				req[i].in_off = in.off;
				req[i].in_len = len[i];
				req[i].out_off = out.off;
				req[i].out_cap = out.len;
				req[i].buf = i;           /* 缓冲槽号由提交方自己填 */
				allocated++;
			}
			CHECK(allocated == b, "batch %u：只取到 %u 组缓冲", b, allocated);
			if (allocated != b)
				break;

			CHECK(yuan_ring_submit_many(r, req, b) == 0, "batch %u：批量提交失败", b);
			/* 一次 doorbell：producer 一步前进 b，而不是 b 次各写一次 */
			CHECK(__atomic_load_n(yuan_ring_doorbell_ptr(r), __ATOMIC_ACQUIRE) == prod0 + b,
			      "batch %u：doorbell %u，期望 %u",
			      b, __atomic_load_n(yuan_ring_doorbell_ptr(r), __ATOMIC_ACQUIRE),
			      prod0 + b);

			/* 让设备从新到旧完成：完成顺序和提交顺序相反，只能靠 tag 配对 */
			CHECK(yuan_ring_fake_complete(r, b, 1) == 0, "batch %u：手动完成失败", b);
			got = (uint32_t)yuan_ring_poll(r, c, b);
			CHECK(got == b, "batch %u：poll 返回 %u 条，应为 %u", b, got, b);

			for (i = 0; i < got && i < b; i++) {
				uint32_t tag = c[i].tag;
				uint32_t idx = tag % 100u;

				/* LIFO：第 i 条完成的应该是第 b-1-i 条提交的 */
				CHECK(tag == req[b - 1 - i].tag,
				      "batch %u 第 %u 条完成 tag %u，期望 %u", b, i, tag,
				      req[b - 1 - i].tag);
				if (idx >= b)
					continue;
				CHECK((c[i].status & YPQC_LST_DONE) &&
				      YPQC_STATUS_CODE(c[i].status) == YPQC_ERR_NONE,
				      "batch %u tag %u：status 0x%x", b, tag, c[i].status);
				CHECK(c[i].out_len == len[idx], "batch %u tag %u：out_len %u 期望 %u",
				      b, tag, c[i].out_len, len[idx]);
				CHECK(c[i].buf == idx, "batch %u tag %u：buf %u 期望 %u",
				      b, tag, c[i].buf, idx);
				CHECK(memcmp(yuan_ring_ptr(r, out_off[idx]),
					     yuan_ring_ptr(r, in_off[idx]), len[idx]) == 0,
				      "batch %u tag %u：回环数据不一致", b, tag);
			}
			for (i = 0; i < b; i++) {
				CHECK(yuan_ring_free(r, in_off[i]) == 0, "释放 in 失败");
				CHECK(yuan_ring_free(r, out_off[i]) == 0, "释放 out 失败");
			}
		}
	}

	/* 全有或全无：一条越界 → 整批不提交，环状态不变 */
	{
		struct yuan_ring_request req[2];
		uint32_t prod0;

		printf("[11] 批量提交：一条越界整批被拒（全有或全无）\n");
		yuan_ring_fake_set_policy(r, YUAN_FAKE_FIFO);
		prod0 = __atomic_load_n(yuan_ring_doorbell_ptr(r), __ATOMIC_ACQUIRE);

		req[0].opcode = RING_OPCODE;
		req[0].tag = 1;
		req[0].in_off = yuan_ring_data_off(r);
		req[0].in_len = 16;
		req[0].out_off = yuan_ring_data_off(r) + 64;
		req[0].out_cap = 16;
		req[0].buf = 0;
		req[1] = req[0];
		req[1].tag = 2;
		req[1].out_off = 0;               /* 描述符区当输出 → 越界 */
		req[1].out_cap = 16;

		CHECK(yuan_ring_submit_many(r, req, 2) == -EINVAL, "越界的一条应让整批返回 -EINVAL");
		CHECK(__atomic_load_n(yuan_ring_doorbell_ptr(r), __ATOMIC_ACQUIRE) == prod0,
		      "被拒的批次不该写 doorbell");
		CHECK(yuan_ring_poll(r, c, 2) == 0, "被拒的批次不该产生完成记录");

		/* 修好之后同一批能进，而且只产生两条完成 */
		req[1].out_off = yuan_ring_data_off(r) + 128;
		CHECK(yuan_ring_submit_many(r, req, 2) == 0, "修正后应能提交");
		CHECK(yuan_ring_fake_complete(r, 2, 0) == 0, "手动完成失败");
		CHECK(yuan_ring_poll(r, c, 4) == 2, "应收到 2 条完成");

		/* 超过环深（entries = 64）一次提交 → -ENOSPC，不写 doorbell */
		{
			struct yuan_ring_request many[65];
			unsigned i;

			for (i = 0; i < 65; i++) {
				many[i] = req[0];
				many[i].tag = 100 + i;
			}
			prod0 = __atomic_load_n(yuan_ring_doorbell_ptr(r), __ATOMIC_ACQUIRE);
			CHECK(yuan_ring_submit_many(r, many, 65) == -ENOSPC,
			      "超过环深应返回 -ENOSPC");
			CHECK(__atomic_load_n(yuan_ring_doorbell_ptr(r), __ATOMIC_ACQUIRE) == prod0,
			      "被拒的批次不该写 doorbell");
		}
	}

	yuan_ring_destroy(r);
}

/* ---------------------------------------------------------------- main */

int main(int argc, char **argv)
{
	const char *device = NULL;
	int opt;

	while ((opt = getopt(argc, argv, "d:h")) != -1) {
		switch (opt) {
		case 'd':
			device = optarg;
			break;
		default:
			printf("用法：%s [-d /dev/yuanpqc]\n", argv[0]);
			return 2;
		}
	}

	if (device) {
		struct yuan_ring_options o;
		struct yuan_ring *r;
		struct yuan_ring_buf in, out;
		struct yuan_ring_completion c;

		/* 真设备冒烟：需要模块已加载、镜像有环控制器 */
		memset(&o, 0, sizeof(o));
		o.device_path = device;
		o.entries = 16;
		o.buf_bytes = 1024;
		o.buf_count = 4;
		r = yuan_ring_create(&o);
		if (!r) {
			fprintf(stderr, "建环失败（errno %d），设备 %s\n", errno, device);
			return 1;
		}
		if (yuan_ring_alloc(r, &in) != 0 || yuan_ring_alloc(r, &out) != 0) {
			fprintf(stderr, "取缓冲失败\n");
			yuan_ring_destroy(r);
			return 1;
		}
		memset(yuan_ring_ptr(r, in.off), 0xA5, 256);
		if (yuan_ring_submit(r, RING_OPCODE, 1, &in, &out) != 0) {
			fprintf(stderr, "提交失败\n");
			yuan_ring_destroy(r);
			return 1;
		}
		{
			int got = 0, i;

			for (i = 0; i < 1000 && got == 0; i++)
				got = yuan_ring_poll(r, &c, 1);
			if (got != 1 || c.tag != 1) {
				fprintf(stderr, "超时（镜像还没有环控制器 RTL？）\n");
				yuan_ring_destroy(r);
				return 1;
			}
			printf("真设备回环通过：tag %u，out_len %u\n", c.tag, c.out_len);
		}
		yuan_ring_destroy(r);
		return 0;
	}

	test_roundtrip();
	test_out_of_order();
	test_ring_full();
	test_bad_offsets();
	test_device_bounds();
	test_fork_rebuild();
	test_destroy_pending();
	test_buffer_pool();
	test_geometry();
	test_submit_many();

	if (g_failures) {
		printf("\n失败 %d 项\n", g_failures);
		return 1;
	}
	printf("\n全部通过\n");
	return 0;
}
