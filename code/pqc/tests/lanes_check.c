/*
 * lanes_check — 多 lane 并行引擎的板上测试工具（S1-2 验收）
 *
 * 和 engine_check 的区别：
 *   engine_check 走 /dev/yuanpqc 的同步 ioctl（一次一笔、内核参与），量的是"PIO 路径"；
 *   lanes_check **不开 /dev/yuanpqc**，直接 mmap /dev/yuannic 的 BAR2，
 *   在用户态按 lane 号访问各自的寄存器和缓冲，多个线程各占一个 lane 同时提交。
 *   热路径上没有任何系统调用和内核拷贝，这就是 provider 实际要走的路。
 *
 * 用法：
 *   lanes_check [-d /dev/yuannic] [-B <BAR2 基址>] [-l 字节] [-n 次数] [-t 线程数] [-v]
 *
 *   -d  字符设备，默认 /dev/yuannic（选卡后 mmap BAR2）
 *   -B  BAR2 在设备文件里的 mmap 偏移，默认 0（驱动已把它映射成整块 BAR2）
 *   -l  每个 lane 的输入长度（默认 64）
 *   -n  每个 lane 的请求次数（默认 1000）
 *   -t  同时使用的 lane 数（默认 8，上限 64）
 *   -v  打印每 lane 的统计
 *
 * 地址（相对 BAR2 基址，与 RTL 的 engine_lanes 一致）：
 *   NET 寄存器区   0x100000 + 0x00000（ID/VERSION/PIO，属于旧 engine_core）
 *   lane 寄存器组  0x100000 + 0x30000 + L*0x40
 *   lane 缓冲区    0x100000 + 0x40000 + L*0x4000 + (IN: 0, OUT: 0x2000)   ← 每块 8KB
 *
 * 每 lane 每块缓冲 8KB（2026-12-12 从 4KB 改上来，见 private/docs/FPGA加速研发计划.md §2.1 第 4 条）。
 * 默认长度取 64B（只测通路）；-l 最大到编译时的 LANE_BUF_BYTES（8192）。实际值以镜像为准：
 * mmap 之后读 lane 0 的 IN_SIZE 覆盖 g_buf_bytes / g_buf_stride，-l 超过镜像的缓冲会被压下来，
 * 所以本工具跑在 4KB 老镜像上也不会写进相邻 lane。
 *
 * 测试内容：
 *   1. 引擎在位：读 0x100000 的 ID = "YPQC"
 *   2. lane 寄存器：每个 lane 写 TAG / OPCODE / IN_LEN 再读回，互不串扰
 *   3. 并行回环：t 个线程各绑一个 lane，同时各跑 n 次，逐字节校验，统计总吞吐
 *   4. 单 lane 时延与 t 路并行时延对比（并行时每路时延不应该成倍上升）
 *
 * 返回值：0 = 全部通过；1 = 有失败。
 *
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/mman.h>

#include "device_request.h"

/* 驱动 /dev/yuannic 的选卡 ioctl（与 control_device.c 的 IOCTL_SET_NET_ID 一致） */
#define YNIC_IOCTL_SET_NET_ID   _IOW('P', 1, uint32_t)   /* code/kernel/include/control_interface.h */

#define ENG_BASE        0x100000u
#define LANE_REG_BASE   0x30000u
#define LANE_BUF_BASE   0x40000u
#define LANE_REG_STRIDE 0x40u
/* 编译时默认值：镜像里每块缓冲 8KB、每 lane 跨度 = 2 块（IN ‖ OUT）。
 * 运行时以镜像为准：mmap 之后读 lane 0 的 IN_SIZE（0x24），据此算步长和 OUT 偏移并压 opt_len，
 * 这样 4KB 老镜像（BUF_WORDS=1024）也不会写进相邻 lane 的缓冲。 */
#define LANE_BUF_STRIDE 0x4000u   /* IN 8KB + OUT 8KB，与 RTL 的 BUF_STRIDE 一致（4KB 老镜像是 0x2000） */
#define LANE_BUF_BYTES  0x2000u   /* 每块缓冲 8KB */
#define LANE_BUF_MAX    LANE_BUF_BYTES   /* 本工具栈上缓冲的尺寸上限；镜像比这更大就拒绝运行 */

#define REG_OPCODE  0x00
#define REG_IN_LEN  0x04
#define REG_OUT_LEN 0x08
#define REG_STATUS  0x0C
#define REG_CONTROL 0x10
#define REG_CYCLES  0x14
#define REG_TAG     0x18
#define REG_OP_CNT  0x1C
#define REG_ERR_CNT 0x20
#define REG_IN_SIZE 0x24
#define REG_OUT_SIZE 0x28

#define ST_BUSY 0x1u
#define ST_DONE 0x2u
#define ST_ERR  0x4u

// 工具上限（数组尺寸），不是镜像里的实际 lane 数。实际 lane 数由镜像决定：
// 2026-12-10 起是 16（B0025 LUT 86.6% 不收敛，从 64 降下来）。超出的 lane 地址未译码、读回 0，
// 第 2 步的寄存器独立性检查会先失败并报出来，不会读到乱数据。
#define MAX_LANES    64

static volatile uint32_t *bar2;
static uint32_t g_buf_bytes  = LANE_BUF_BYTES;    /* 镜像里的每块缓冲（探测后覆盖） */
static uint32_t g_buf_stride = LANE_BUF_STRIDE;   /* 每 lane 跨度 = 2 × 每块缓冲（RTL 定死的） */
static int      opt_len  = 64;
static int      opt_iters = 1000;
static int      opt_lanes = 8;
static int      opt_verbose = 0;
static int      opt_bdf = 0;

static uint64_t now_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static inline void wr(uint32_t off, uint32_t v)
{
    bar2[off >> 2] = v;
    __sync_synchronize();
}

static inline uint32_t rd(uint32_t off)
{
    uint32_t v = bar2[off >> 2];
    __sync_synchronize();
    return v;
}

static inline uint32_t lane_reg(int L, uint32_t r) { return ENG_BASE + LANE_REG_BASE + (uint32_t)L * LANE_REG_STRIDE + r; }
static inline uint32_t lane_in (int L)             { return ENG_BASE + LANE_BUF_BASE + (uint32_t)L * g_buf_stride; }
static inline uint32_t lane_out(int L)             { return lane_in(L) + g_buf_bytes; }

/* ---------------------------------------------------------------- 单 lane 一次回环 */

static int lane_roundtrip(int L, const uint8_t *in, int len)
{
    uint8_t out[LANE_BUF_MAX + 4];     /* max len g_buf_bytes + 最多 3 字节对齐填充 */
    if (len <= 0 || len > (int)g_buf_bytes)
        return -1;
    size_t n = (size_t)len;
    int nw = (len + 3) / 4;

    /* 写输入 */
    for (int i = 0; i < nw; i++) {
        uint32_t w = 0;
        for (int b = 0; b < 4; b++) {
            int k = i * 4 + b;
            if (k < len) w |= (uint32_t)in[k] << (8 * b);
        }
        wr(lane_in(L) + 4u * i, w);
    }
    wr(lane_reg(L, REG_TAG), 0);
    wr(lane_reg(L, REG_OPCODE), YPQC_OPCODE(YPQC_OP_ECHO, YPQC_ALG_LOOPBACK));
    wr(lane_reg(L, REG_IN_LEN), (uint32_t)len);
    wr(lane_reg(L, REG_CONTROL), 1);

    /* 轮询本 lane 的 done（用户态 MMIO，无系统调用）。
     * 有超时：板上一旦卡住（镜像 lane 数不够、时钟没起来、状态没清），
     * 无限轮询会让整个测试静默死等，先超时退出才能看到是哪条 lane。 */
    uint32_t st;
    uint64_t t0 = now_ns();
    do {
        st = rd(lane_reg(L, REG_STATUS));
        if (st & (ST_DONE | ST_ERR))
            break;
        if (now_ns() - t0 > 2000000000ull) {
            fprintf(stderr, "lane %d 2 秒没出 done（status=0x%08x）。"
                    "检查镜像 lane 数是否 >= %d、引擎时钟是否起来\n", L, st, L + 1);
            return -1;
        }
    } while (1);

    if (st & ST_ERR) {
        fprintf(stderr, "lane %d 报错 status=0x%08x code=%u\n", L, st, (st >> 8) & 0xFF);
        return -1;
    }
    uint32_t olen = rd(lane_reg(L, REG_OUT_LEN));
    if ((int)olen != len) {
        fprintf(stderr, "lane %d OUT_LEN=%u 期望 %d\n", L, olen, len);
        return -1;
    }
    for (int i = 0; i < nw; i++)
        *(uint32_t *)(out + 4 * i) = rd(lane_out(L) + 4u * i);
    if (memcmp(out, in, n) != 0) {
        fprintf(stderr, "lane %d 数据不一致（前 16 字节）\n", L);
        for (int i = 0; i < 16 && i < len; i++)
            fprintf(stderr, "  [%02d] got %02x want %02x\n", i, out[i], in[i]);
        return -1;
    }
    /* 清 done，给下一次 */
    wr(lane_reg(L, REG_STATUS), ST_DONE);
    return 0;
}

/* ---------------------------------------------------------------- 并行线程 */

struct warg {
    int      lane;
    int      iters;
    int      len;
    uint8_t *data;
    uint64_t elapsed_ns;
    int      rc;
};

static void *worker(void *p)
{
    struct warg *a = p;
    cpu_set_t set;
    CPU_ZERO(&set);
    CPU_SET(a->lane % sysconf(_SC_NPROCESSORS_ONLN), &set);
    pthread_setaffinity_np(pthread_self(), sizeof(set), &set);

    uint64_t t0 = now_ns();
    for (int i = 0; i < a->iters; i++) {
        /* 每次改一个字节，确保不是同一次请求被缓存 */
        a->data[0] = (uint8_t)(i * 31 + a->lane);
        if (lane_roundtrip(a->lane, a->data, a->len) != 0) {
            a->rc = -1;
            break;
        }
    }
    a->elapsed_ns = now_ns() - t0;
    return NULL;
}

/* ---------------------------------------------------------------- 主流程 */

static void usage(const char *p)
{
    fprintf(stderr,
        "用法: %s [-d dev] [-B bar2_off] [-b bdf] [-l 字节] [-n 次数] [-t lane数] [-v]\n"
        "  -d 字符设备（默认 /dev/yuannic）\n"
        "  -B BAR2 的 mmap 偏移（默认 0）\n"
        "  -b 卡号，走 IOCTL_SET_NET_ID 选卡（默认 0）\n"
        "  -l 每个 lane 的输入长度（默认 64）\n"
        "  -n 每个 lane 的请求次数（默认 1000）\n"
        "  -t 并行 lane 数（默认 8，上限 %d）\n"
        "  -v 打印每 lane 统计\n", p, MAX_LANES);
}

int main(int argc, char **argv)
{
    const char *dev = "/dev/yuannic";
    uint32_t bar2_off = 0;
    int c;

    while ((c = getopt(argc, argv, "d:B:b:l:n:t:vh")) != -1) {
        switch (c) {
        case 'd': dev = optarg; break;
        case 'B': bar2_off = (uint32_t)strtoul(optarg, NULL, 0); break;
        case 'b': opt_bdf = atoi(optarg); break;
        case 'l': opt_len = atoi(optarg); break;
        case 'n': opt_iters = atoi(optarg); break;
        case 't': opt_lanes = atoi(optarg); break;
        case 'v': opt_verbose = 1; break;
        case 'h': usage(argv[0]); return 0;
        default:  usage(argv[0]); return 2;
        }
    }
    if (opt_len <= 0 || opt_len > (int)LANE_BUF_MAX) {
        fprintf(stderr, "长度 1..%u（本工具栈上缓冲上限；镜像更小时运行时会压到镜像大小）\n", LANE_BUF_MAX);
        return 2;
    }
    if (opt_lanes < 1 || opt_lanes > MAX_LANES) {
        fprintf(stderr, "lane 数 1..%d\n", MAX_LANES);
        return 2;
    }

    int fd = open(dev, O_RDWR | O_SYNC);
    if (fd < 0) {
        fprintf(stderr, "打不开 %s: %s\n", dev, strerror(errno));
        return 1;
    }
    if (ioctl(fd, YNIC_IOCTL_SET_NET_ID, &opt_bdf) < 0) {
        fprintf(stderr, "IOCTL_SET_NET_ID(%d) 失败: %s\n", opt_bdf, strerror(errno));
        close(fd);
        return 1;
    }
    long pg = sysconf(_SC_PAGESIZE);
    size_t map_len = (4u << 20) + (size_t)bar2_off;   /* BAR2 共 4MB */
    void *m = mmap(NULL, map_len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, (off_t)bar2_off);
    if (m == MAP_FAILED) {
        fprintf(stderr, "mmap BAR2 失败: %s\n", strerror(errno));
        close(fd);
        return 1;
    }
    bar2 = (volatile uint32_t *)m;
    (void)pg;

    /* ---- 1. 引擎在位 */
    uint32_t id = rd(ENG_BASE + 0x000);
    uint32_t ver = rd(ENG_BASE + 0x004);
    printf("引擎 ID = 0x%08x (%c%c%c%c)  VERSION = 0x%08x\n",
           id, (id >> 24) & 0xFF, (id >> 16) & 0xFF, (id >> 8) & 0xFF, id & 0xFF, ver);
    if (id != YPQC_ENGINE_ID) {
        fprintf(stderr, "引擎不在位（期望 0x%08x）。0xE0E0DEAD = 引擎时钟没起来\n", YPQC_ENGINE_ID);
        return 1;
    }

    /* ---- 1b. 按镜像探测每块缓冲大小（RTL 的 IN_SIZE = BUF_WORDS * 4，4KB 或 8KB） */
    {
        uint32_t isz = rd(lane_reg(0, REG_IN_SIZE));
        if (isz >= 1024 && isz <= LANE_BUF_MAX && (isz & (isz - 1)) == 0) {
            g_buf_bytes  = isz;
            g_buf_stride = isz * 2;
        } else if (isz != 0) {
            fprintf(stderr, "镜像的 lane 0 IN_SIZE=%u 不在 1024..%u 或不是 2 的幂，拒绝运行\n",
                    isz, LANE_BUF_MAX);
            return 1;
        }
        if ((uint32_t)opt_len > g_buf_bytes) {
            printf("镜像每块缓冲 %u 字节，输入长度从 %d 压到 %u\n",
                   g_buf_bytes, opt_len, g_buf_bytes);
            opt_len = (int)g_buf_bytes;
        }
        printf("镜像每块缓冲 %u 字节、每 lane 跨度 0x%x\n", g_buf_bytes, g_buf_stride);
    }

    /* ---- 2. lane 寄存器独立性 */
    printf("lane 寄存器互不串扰检查（%d 个 lane）…\n", opt_lanes);
    for (int L = 0; L < opt_lanes; L++) {
        wr(lane_reg(L, REG_TAG), 0xA5A50000u + (uint32_t)L);
        wr(lane_reg(L, REG_IN_LEN), 0x100u + (uint32_t)L);
    }
    for (int L = 0; L < opt_lanes; L++) {
        uint32_t tag = rd(lane_reg(L, REG_TAG));
        uint32_t il  = rd(lane_reg(L, REG_IN_LEN));
        if (tag != 0xA5A50000u + (uint32_t)L || il != 0x100u + (uint32_t)L) {
            fprintf(stderr, "lane %d 寄存器串扰：TAG=0x%08x IN_LEN=0x%x\n", L, tag, il);
            return 1;
        }
        uint32_t isz = rd(lane_reg(L, REG_IN_SIZE));
        if (isz != g_buf_bytes) {
            fprintf(stderr, "lane %d IN_SIZE=%u 期望 %u\n", L, isz, g_buf_bytes);
            return 1;
        }
    }
    printf("  OK：TAG / IN_LEN / IN_SIZE 各 lane 独立\n");

    /* ---- 3. t 路并行回环 */
    printf("\n并行回环：%d 个 lane × %d 次 × %d 字节\n", opt_lanes, opt_iters, opt_len);
    pthread_t th[MAX_LANES];
    struct warg wa[MAX_LANES];
    uint8_t *bufs = aligned_alloc(64, (size_t)opt_lanes * g_buf_bytes);
    if (!bufs) { fprintf(stderr, "内存不足\n"); return 1; }

    for (int L = 0; L < opt_lanes; L++) {
        for (int i = 0; i < opt_len; i++)
            bufs[(size_t)L * g_buf_bytes + i] = (uint8_t)(L * 7 + i);
        wa[L] = (struct warg){ .lane = L, .iters = opt_iters, .len = opt_len,
                               .data = bufs + (size_t)L * g_buf_bytes, .rc = 0, .elapsed_ns = 0 };
    }
    uint64_t t_all0 = now_ns();
    for (int L = 0; L < opt_lanes; L++)
        pthread_create(&th[L], NULL, worker, &wa[L]);
    for (int L = 0; L < opt_lanes; L++)
        pthread_join(th[L], NULL);
    uint64_t wall = now_ns() - t_all0;

    int fails = 0;
    for (int L = 0; L < opt_lanes; L++)
        if (wa[L].rc != 0) fails++;

    if (fails) {
        fprintf(stderr, "  FAIL：%d 个 lane 出错\n", fails);
        return 1;
    }

    double total_ops = (double)opt_lanes * opt_iters;
    double wall_s    = wall / 1e9;
    double ops_s     = total_ops / wall_s;
    double mb_s      = ops_s * opt_len / 1e6;

    printf("  总请求 %.0f 次，墙钟 %.3f s\n", total_ops, wall_s);
    printf("  聚合吞吐 %.0f 次/秒， %.2f MB/s（%d 路并行）\n", ops_s, mb_s, opt_lanes);
    printf("  平均每 lane 往返 %.2f µs\n", wall_s * 1e6 / opt_iters);

    if (opt_verbose) {
        printf("\n每 lane 明细：\n");
        for (int L = 0; L < opt_lanes; L++)
            printf("  lane %2d: %8.2f µs/次\n", L, wa[L].elapsed_ns / 1e3 / opt_iters);
    }

    /* ---- 4. 单 lane 对照 */
    if (opt_lanes > 1) {
        struct warg one = { .lane = 0, .iters = opt_iters, .len = opt_len,
                            .data = bufs, .rc = 0 };
        worker(&one);
        double one_s = one.elapsed_ns / 1e9;
        double one_ops = opt_iters / one_s;
        printf("\n单 lane 对照：%.0f 次/秒，%.2f µs/次\n",
               one_ops, one.elapsed_ns / 1e3 / opt_iters);
        /* 聚合吞吐 ÷ 单 lane 吞吐：理想值 = 路数（每 lane 的时延不因并行而上升） */
        printf("  并行加速比 %.2fx / %d 路（%.0f%% 线性）\n",
               ops_s / one_ops, opt_lanes, 100.0 * (ops_s / one_ops) / opt_lanes);
    }

    printf("\n结论：PASS\n");
    munmap(m, map_len);
    close(fd);
    return 0;
}
