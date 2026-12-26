/*
 * engine_check — 加速引擎提交路径基准 + 板上功能自检（S1-6）
 *
 * 目的：用数据回答“拷贝和系统调用到底占多少”，替换
 * private/docs/FPGA加速研发计划.md §2.1 拆账表和研究文档 §5.4 / 风险 #1 里的估计。
 *
 * 对比的提交路径（-m 选择）：
 *   ioctl  现有 /dev/yuanpqc 同步 ioctl（PIO：写 IN_BUF → start → 等 done → 读 OUT_BUF）。
 *          **注意：当前驱动用 ENGINE_POLL_STEP_US 的 udelay 轮询 done，不是中断等待**，
 *          所以这条路实际是“ioctl + 内核轮询”，轮询期间调用线程的 CPU 时间是满的。
 *   irq    ioctl + 完成中断等待（YPQC_IOCTL_EXECUTE_WAIT）：驱动为引擎完成事件申请了一个
 *          MSI-X 向量和等待队列，调用线程在 wait_event 上睡，中断来了再自己读 STATUS。
 *          **注意：当前镜像（26.12.02-B0026）的 RTL 没把 crypto_engine.irq 接到 QDMA
 *          （shell_top.sv 的 .irq() 是悬空的），所以中断永远不会来；本工具先用一条 64 字节
 *          探测请求确认，等不到就如实报 unavailable，不冒充有数据。**
 *   ring   用户态环（建环 ioctl + 提交 / 完成环 + doorbell 页，S1-4 ② / S1-5）：
 *          一次 doorbell 提交整批、一次轮询收整批完成，批量 1 / 8 / 32 的差别是真实的。
 *          -B fake 用 ring/fake_device.c 的软件假设备（进程内，不走 PCIe），没卡时验证
 *          批量提交 / 完成配对的语义用；输出里标“假设备”。
 *   sim    软件设备模拟器 device_simulate()：没卡时跑通工具、给出对照数字用。
 *          **这是 CPU 上的 C 参考模型，不是 FPGA 实测**，输出里一律标注“模拟器”。
 *
 * 测量内容（每个 后端 × 批量 × 长度档）：
 *   - 每次调用的 wall 时间（CLOCK_MONOTONIC，即往返时延）和 CPU 时间
 *     （CLOCK_THREAD_CPUTIME_ID，含内核在这个线程里花的时间：copy_from_user、udelay 轮询）
 *   - 分布 min / p50 / p90 / p99 / max，吞吐（次/秒、MB/s），CPU 占用
 *   - 批量 1 / 8 / 32：批量只在有提交队列的路径（ring）上有真实意义；ioctl / sim 上
 *     每条请求仍是完整的一遍（系统调用 + 拷贝 + 等结果），批量只改变测量分组，
 *     用来确认“没有队列时批量不省开销”。
 *
 * 长度：默认 64B–64KB 随机。-r 改范围，-l 固定长度；-U 改成全区间均匀随机（默认按长度档分层，
 * 否则 64B 档在 64–64KB 的均匀分布里只占 0.3%，百分位没有意义）。
 * PIO 路径有 lane 缓冲上限（当前镜像 8KB，取自 GET_INFO 的 lane_buf_bytes，不写死），
 * 默认长度上限会压到该值并打印出来；显式给 -r / -l 时按用户的来，超限的请求计入“错误”列。
 *
 * 用法：
 *   engine_check [-d 设备] [-m auto|ioctl|irq|ring|sim|all] [-n 次数] [-b 1,8,32]
 *                [-B device|fake] [-r 64:65536 | -l 字节] [-s 种子]
 *                [-o 汇总.csv] [-R 明细.csv] [-L lane|-1] [-T 线程数] [-U] [-q] [-v]
 *
 *   -n   每个配置的请求次数（默认 1000）
 *   -b   批量大小列表（默认 1）
 *   -B   环后端的来源：device（默认，真设备 / 建环 ioctl）| fake（软件假设备，仅测试用）
 *   -L   lane：0..15 指定；-1 = 旧 engine_core 单实例路径；默认 -1（ioctl 后端）
 *   -T   多 lane 并发测试的线程数（每线程一个 fd、各占一条 lane；只对 ioctl 后端）
 *   -q   跳过功能自检，只做基准
 *   -U   长度在全区间均匀随机（默认按长度档分层）
 *
 * 返回值：0 = 功能自检全过且基准无错误；1 = 有失败，或请求了不可用的后端。
 *
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <inttypes.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/ioctl.h>

#include "device_request.h"
#include "device_simulator.h"
#include "ring_library.h"
#include "fake_device.h"

#define LOOPBACK_OPCODE  YPQC_OPCODE(YPQC_OP_ECHO, YPQC_ALG_LOOPBACK)
#define MAX_BATCHES      8
#define MAX_BUCKETS      6
#define SEED_DEFAULT     20261211ull

/* 环后端的几何：64 个数据缓冲 × 32KB（批量 32 需要 2×32 个缓冲，一次 doorbell），
 * 请求环 128 槽。数据区 2MB，在驱动的单环 4MB 上限里 */
#define RING_ENTRIES     128u
#define RING_BUF_BYTES   32768u
#define RING_BUF_COUNT   64u
#define RING_MAX_BATCH   32     /* 一轮最多提交几条（受缓冲池 2 条 / 请求限制） */
#define RING_POLL_MS     200    /* 一轮完成的轮询上限；超时记为失败，不无限等 */

/* ---------------------------------------------------------------- 时间 / 随机数 / 统计 */

static uint64_t now_ns(clockid_t clk)
{
    struct timespec ts;

    clock_gettime(clk, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

/* xorshift64*：各后端、各批量用同一个种子，输入序列逐字节一致，比较才有意义 */
static uint64_t g_rng;

static uint64_t rng_next(void)
{
    g_rng ^= g_rng >> 12;
    g_rng ^= g_rng << 25;
    g_rng ^= g_rng >> 27;
    return g_rng * 2685821657736338717ull;
}

static int cmp_u64(const void *a, const void *b)
{
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;

    return (x > y) - (x < y);
}

/* 已排序数组的百分位（nearest-rank），返回 µs */
static double pct_us(const uint64_t *sorted, int n, double p)
{
    int i;

    if (n <= 0)
        return 0.0;
    i = (int)(p * (double)n);
    if (i >= n)
        i = n - 1;
    if (i < 0)
        i = 0;
    return (double)sorted[i] / 1000.0;
}

/* 每采样点 4 次 clock_gettime 的开销（wall 跨度），读 64B 档时要减掉 */
static uint64_t measure_timer_overhead(void)
{
    uint64_t sum = 0;
    int i;

    for (i = 0; i < 2000; i++) {
        uint64_t t0 = now_ns(CLOCK_MONOTONIC);
        uint64_t c0 = now_ns(CLOCK_THREAD_CPUTIME_ID);
        uint64_t c1 = now_ns(CLOCK_THREAD_CPUTIME_ID);
        uint64_t t1 = now_ns(CLOCK_MONOTONIC);

        sum += t1 - t0;
        (void)c0;
        (void)c1;
    }
    return sum / 2000;
}

/* ---------------------------------------------------------------- 后端抽象 */

enum backend_id {
    BE_IOCTL = 0,
    BE_SIM,
    BE_IRQ,
    BE_RING,
    BE_COUNT
};

struct backend {
    enum backend_id id;
    const char *name;       /* 命令行 / CSV 里的名字 */
    const char *kind;       /* CSV 的 kind 列 */
    const char *label;      /* 中文标签 */
    int fd;                 /* ioctl / irq 后端用 */
    int ok;                 /* 0 = 不可用，原因在 why */
    uint32_t lane_buf;      /* GET_INFO 报告的单块缓冲字节数；0 = 未知 */
    struct yuan_ring *ring; /* 环后端建好的环 */
    int ring_fake;          /* 环后端是不是软件假设备 */
    uint32_t irq_vector;    /* irq 后端拿到的 MSI-X 向量号 */
    uint32_t irq_no;        /* irq 后端拿到的 Linux irq 号 */
    char why[192];
};

static int g_lane = -1;     /* -1 = YPQC_LANE_LEGACY；其余 0..15 指定 lane */
static int g_ring_fake;     /* -B fake：环后端用软件假设备 */

/*
 * 一条请求怎么提交。irq 用驱动新增的 EXECUTE_WAIT（睡在等待队列上，中断来了再读 STATUS），
 * ioctl 用原来的 EXECUTE（内核 udelay 轮询）。两者其余字段完全一样，所以只差命令字。
 */
static int exec_request(struct backend *b, unsigned long cmd, uint32_t opcode,
                        const void *in, uint32_t len,
                        void *out, uint32_t out_cap,
                        uint32_t *out_len, uint32_t *status)
{
    struct ypqc_request req;

    memset(&req, 0, sizeof(req));
    req.opcode  = opcode;
    req.in_len  = len;
    req.out_len = out_cap;
    req.lane    = (g_lane < 0) ? YPQC_LANE_LEGACY : (uint32_t)g_lane;
    req.in_ptr  = (uint64_t)(uintptr_t)in;
    req.out_ptr = (uint64_t)(uintptr_t)out;

    if (ioctl(b->fd, cmd, &req) != 0)
        return -1;
    *out_len = req.out_len;
    *status  = YPQC_STATUS_CODE(req.status);
    return 0;
}

/* 一条请求走环：取两块缓冲 → 写一条描述符（一次 doorbell）→ 轮询到完成 → 拷回结果 */
static int ring_exec_one(struct backend *b, uint32_t opcode,
                         const void *in, uint32_t len,
                         void *out, uint32_t out_cap,
                         uint32_t *out_len, uint32_t *status)
{
    struct yuan_ring_request req;
    struct yuan_ring_completion c;
    struct yuan_ring_buf bin, bout;
    uint64_t deadline;
    unsigned spin = 0;
    int got, ret = -1;

    if (len > RING_BUF_BYTES || out_cap > RING_BUF_BYTES) {
        errno = EMSGSIZE;           /* 一块缓冲只有 RING_BUF_BYTES */
        return -1;
    }
    if (yuan_ring_alloc(b->ring, &bin) != 0 || yuan_ring_alloc(b->ring, &bout) != 0) {
        errno = ENOSPC;
        return -1;
    }
    if (len)
        memcpy(yuan_ring_ptr(b->ring, bin.off), in, len);

    memset(&req, 0, sizeof(req));
    req.opcode  = opcode;
    req.tag     = 1;
    req.in_off  = bin.off;
    req.in_len  = len;
    req.out_off = bout.off;
    req.out_cap = out_cap;
    req.buf     = 0;

    ret = yuan_ring_submit_many(b->ring, &req, 1);
    if (ret) {
        errno = -ret;
        goto out;
    }

    /* 忙轮询完成环：真设备上一次 PCIe 读，假设备上是进程内内存；每 1024 圈看一次钟 */
    deadline = now_ns(CLOCK_MONOTONIC) + (uint64_t)RING_POLL_MS * 1000000ull;
    for (;;) {
        got = yuan_ring_poll(b->ring, &c, 1);
        if (got == 1)
            break;
        if (got < 0) {
            errno = -got;
            goto out;
        }
        if ((spin++ & 0x3ff) == 0 && now_ns(CLOCK_MONOTONIC) > deadline) {
            errno = ETIMEDOUT;      /* 设备侧没回完成：如实报，不伪造 */
            goto out;
        }
    }

    if (!(c.status & YPQC_LST_DONE)) {
        errno = EIO;
        goto out;
    }
    *out_len = c.out_len;
    *status  = YPQC_STATUS_CODE(c.status);
    if (*out_len && *out_len <= out_cap && out)
        memcpy(out, yuan_ring_ptr(b->ring, bout.off), *out_len);
    ret = 0;

out:
    yuan_ring_free(b->ring, bin.off);
    yuan_ring_free(b->ring, bout.off);
    return ret;
}

/* 探测一条 64 字节回环：确认这条路今天真的能走通（中断来不来 / 设备侧回不回完成） */
static int probe_backend(struct backend *b, uint32_t opcode)
{
    uint8_t in[64], out[64];
    uint32_t out_len = 0, status = 0, i;

    for (i = 0; i < sizeof(in); i++)
        in[i] = (uint8_t)(i * 31 + 7);
    memset(out, 0, sizeof(out));
    if (b->id == BE_RING)
        return ring_exec_one(b, opcode, in, sizeof(in), out, sizeof(out), &out_len, &status);
    return exec_request(b, b->id == BE_IRQ ? YPQC_IOCTL_EXECUTE_WAIT : YPQC_IOCTL_EXECUTE,
                        opcode, in, sizeof(in), out, sizeof(out), &out_len, &status);
}

static int backend_init(struct backend *b, enum backend_id id, const char *devpath)
{
    memset(b, 0, sizeof(*b));
    b->id = id;
    b->fd = -1;
    b->ring = NULL;

    switch (id) {
    case BE_IOCTL:
        b->name  = "ioctl";
        b->kind  = "ioctl";
        b->label = "ioctl（内核轮询）";
        b->fd = open(devpath, O_RDWR | O_CLOEXEC);
        if (b->fd < 0) {
            snprintf(b->why, sizeof(b->why), "打不开 %s（errno=%d %s）",
                     devpath, errno, strerror(errno));
            return 0;
        }
        {
            struct ypqc_info info;

            memset(&info, 0, sizeof(info));
            if (ioctl(b->fd, YPQC_IOCTL_GET_INFO, &info) == 0) {
                b->lane_buf = info.lane_buf_bytes;
                printf("  %s：ID=0x%08x VERSION=%u lanes=%u lane_buf=%u 字节\n",
                       b->label, info.id, info.version, info.lanes, info.lane_buf_bytes);
            } else {
                printf("  %s：GET_INFO 失败（%s），按旧 engine_core 路径测\n",
                       b->label, strerror(errno));
            }
        }
        b->ok = 1;
        return 1;

    case BE_SIM:
        b->name  = "sim";
        b->kind  = "simulator";
        b->label = "模拟器";
        snprintf(b->why, sizeof(b->why),
                 "软件参考模型，CPU 上执行，不是 FPGA 实测");
        b->ok = 1;
        return 1;

    case BE_IRQ: {
        struct ypqc_info info;
        struct ypqc_irq_info irq;

        b->name  = "irq";
        b->kind  = "ioctl-irq";
        b->label = "ioctl + 中断等待";
        b->fd = open(devpath, O_RDWR | O_CLOEXEC);
        if (b->fd < 0) {
            snprintf(b->why, sizeof(b->why), "打不开 %s（errno=%d %s）",
                     devpath, errno, strerror(errno));
            return 0;
        }
        memset(&info, 0, sizeof(info));
        if (ioctl(b->fd, YPQC_IOCTL_GET_INFO, &info) == 0)
            b->lane_buf = info.lane_buf_bytes;

        memset(&irq, 0, sizeof(irq));
        if (ioctl(b->fd, YPQC_IOCTL_GET_IRQ, &irq) != 0) {
            snprintf(b->why, sizeof(b->why),
                     "驱动没有 YPQC_IOCTL_GET_IRQ（旧版驱动只有轮询模式，errno=%d %s）",
                     errno, strerror(errno));
            return 0;
        }
        b->irq_vector = irq.vector;
        b->irq_no     = irq.irq;
        if (!irq.supported) {
            snprintf(b->why, sizeof(b->why),
                     "驱动没申请到完成向量（engine_irq_enable=0，或本设备不是 PF0 主 PF）");
            return 0;
        }
        printf("  %s：MSI-X 向量 %u，irq %u，累计收到 %u 次完成中断、%u 次等待\n",
               b->label, irq.vector, irq.irq, irq.events, irq.waits);

        /*
         * 向量申请到了不等于中断会来：当前镜像的 RTL 把 crypto_engine.irq 悬空，
         * 等待只能等满超时。用一条 64 字节请求探测，等不到就说清楚为什么。
         */
        if (probe_backend(b, LOOPBACK_OPCODE) != 0) {
            if (errno == ETIMEDOUT) {
                snprintf(b->why, sizeof(b->why),
                         "等待完成中断超时：本镜像 RTL 没把 crypto_engine.irq 接到 QDMA");
                printf("    原因：shell_top.sv 的 .irq() 是悬空的，crypto_engine 的 irq 出不来，\n"
                       "    QDMA 的 usr_irq_in_vld 也一直是 0；向量申请到了、中断永远不会来。\n"
                       "    要量引擎延迟请用 -m ioctl（内核轮询）或用 -m ring -B fake 验证环的语义。\n");
            } else if (errno == EOPNOTSUPP) {
                snprintf(b->why, sizeof(b->why),
                         "驱动拒绝：这一版 /dev/yuanpqc 没有中断等待路径（EOPNOTSUPP）");
            } else {
                snprintf(b->why, sizeof(b->why),
                         "探测请求失败（errno=%d %s）", errno, strerror(errno));
            }
            return 0;
        }
        b->ok = 1;
        return 1;
    }

    case BE_RING: {
        struct yuan_ring_options o;

        b->name     = "ring";
        b->kind     = g_ring_fake ? "ring-fake" : "ring";
        b->label    = g_ring_fake ? "用户态环（软件假设备）" : "用户态环";
        b->ring_fake = g_ring_fake;

        memset(&o, 0, sizeof(o));
        o.device_path = devpath;
        o.entries     = RING_ENTRIES;
        o.buf_bytes   = RING_BUF_BYTES;
        o.buf_count   = RING_BUF_COUNT;
        if (g_ring_fake)
            o.backend = yuan_ring_fake_backend();

        b->ring = yuan_ring_create(&o);
        if (!b->ring) {
            int e = errno;

            if (e == ENOENT)
                snprintf(b->why, sizeof(b->why),
                         "打不开 %s（模块没加载，或这台机器没有卡；没卡请加 -B fake）", devpath);
            else if (e == ENOTTY || e == EINVAL)
                snprintf(b->why, sizeof(b->why),
                         "建环失败（errno=%d %s）：驱动没有 YPQC_IOCTL_RING_CREATE（旧版驱动）",
                         e, strerror(e));
            else
                snprintf(b->why, sizeof(b->why), "建环失败（errno=%d %s）", e, strerror(e));
            return 0;
        }
        b->lane_buf = RING_BUF_BYTES;
        b->ok = 1;

        if (probe_backend(b, LOOPBACK_OPCODE) != 0) {
            if (errno == ETIMEDOUT)
                snprintf(b->why, sizeof(b->why),
                         "环建起来了但设备侧没有回完成（%d ms 超时）：当前镜像的 RTL 还没接环控制器",
                         RING_POLL_MS);
            else
                snprintf(b->why, sizeof(b->why),
                         "探测请求失败（errno=%d %s）", errno, strerror(errno));
            b->ok = 0;
            return 0;
        }
        printf("  %s：%u 槽 / 每块 %u 字节 / %u 块数据缓冲，批量上限 %d%s\n",
               b->label, RING_ENTRIES, RING_BUF_BYTES, RING_BUF_COUNT, RING_MAX_BATCH,
               g_ring_fake ? "（软件假设备，不是硬件）" : "");
        return 1;
    }

    default:
        snprintf(b->why, sizeof(b->why), "未知后端");
        return 0;
    }
}

static void backend_close(struct backend *b)
{
    if (b->ring) {
        yuan_ring_destroy(b->ring);
        b->ring = NULL;
    }
    if (b->fd >= 0) {
        close(b->fd);
        b->fd = -1;
    }
}

/*
 * 提交一条请求。
 * 返回 0 = 提交成功（算法错误看 *status，取值是 YPQC_ERR_*）；
 *      -1 = 主机侧提交失败（errno：EINVAL/EMSGSIZE 长度超上限、ETIMEDOUT 超时……）。
 * 入参 *out_cap 是输出缓冲容量。
 */
static int backend_exec(struct backend *b, uint32_t opcode,
                        const void *in, uint32_t len,
                        void *out, uint32_t out_cap,
                        uint32_t *out_len, uint32_t *status)
{
    if (!b->ok) {
        errno = ENODEV;
        return -1;
    }

    switch (b->id) {
    case BE_IOCTL:
        return exec_request(b, YPQC_IOCTL_EXECUTE, opcode, in, len, out, out_cap,
                            out_len, status);

    case BE_IRQ:
        return exec_request(b, YPQC_IOCTL_EXECUTE_WAIT, opcode, in, len, out, out_cap,
                            out_len, status);

    case BE_RING:
        return ring_exec_one(b, opcode, in, len, out, out_cap, out_len, status);

    case BE_SIM: {
        size_t n = 0;

        *status  = device_simulate(opcode, in, len, out, out_cap, &n, NULL);
        *out_len = (uint32_t)n;
        return 0;
    }

    default:
        errno = ENOSYS;
        return -1;
    }
}

/* ---------------------------------------------------------------- 功能自检 */

static int check_loopback(struct backend *b, uint32_t len, int verbose)
{
    uint8_t *in  = malloc(len ? len : 1);
    uint8_t *out = malloc(len ? len : 1);
    uint32_t i, out_len = 0, status = 0;
    int ok = 1;

    if (!in || !out) {
        fprintf(stderr, "malloc 失败\n");
        free(in);
        free(out);
        return 0;
    }
    for (i = 0; i < len; i++)
        in[i] = (uint8_t)(i * 31 + 7);      /* 确定性填充，方便对照 */

    if (backend_exec(b, LOOPBACK_OPCODE, in, len, out, len, &out_len, &status) != 0) {
        fprintf(stderr, "  [%s] 回环 %u 字节：提交失败（errno=%d %s）\n",
                b->name, len, errno, strerror(errno));
        ok = 0;
        goto done;
    }
    if (status != YPQC_ERR_NONE) {
        fprintf(stderr, "  [%s] 回环 %u 字节：返回错误码 0x%02x\n", b->name, len, status);
        ok = 0;
        goto done;
    }
    if (out_len != len) {
        fprintf(stderr, "  [%s] 回环 %u 字节：out_len=%u，期望 %u\n", b->name, len, out_len, len);
        ok = 0;
        goto done;
    }
    for (i = 0; i < len; i++) {
        if (out[i] != in[i]) {
            fprintf(stderr, "  [%s] 回环 %u 字节：首个不一致在偏移 %u（got 0x%02x want 0x%02x）\n",
                    b->name, len, i, out[i], in[i]);
            ok = 0;
            goto done;
        }
    }
    printf("  [%s] 回环 %5u 字节：PASS\n", b->name, len);
    (void)verbose;

done:
    free(in);
    free(out);
    return ok;
}

static int check_errors(struct backend *b)
{
    uint8_t *big = calloc((size_t)YPQC_BUFFER_MAX + 8, 1);
    uint8_t small[64];
    uint32_t out_len = 0, status = 0;
    int ok = 1, rc;

    if (!big) {
        fprintf(stderr, "malloc 失败\n");
        return 0;
    }

    /* 超长输入：lane 路径由驱动按缓冲上限拒（EINVAL / EMSGSIZE），模拟器返回 ERR_LENGTH */
    rc = backend_exec(b, LOOPBACK_OPCODE, big, YPQC_BUFFER_MAX + 1,
                      small, sizeof(small), &out_len, &status);
    if (rc != 0) {
        if (errno == EINVAL || errno == EMSGSIZE) {
            printf("  [%s] 超长输入：提交被拒（%s），符合预期\n", b->name, strerror(errno));
        } else {
            fprintf(stderr, "  [%s] 超长输入：非预期失败（errno=%d %s）\n",
                    b->name, errno, strerror(errno));
            ok = 0;
        }
    } else if (status != YPQC_ERR_LENGTH) {
        fprintf(stderr, "  [%s] 超长输入：期望错误码 0x%02x，得到 0x%02x\n",
                b->name, YPQC_ERR_LENGTH, status);
        ok = 0;
    } else if (out_len != 0) {
        fprintf(stderr, "  [%s] 超长输入：出错时 out_len 应为 0，得到 %u\n", b->name, out_len);
        ok = 0;
    } else {
        printf("  [%s] 超长输入：正确返回 ERR_LENGTH\n", b->name);
    }

    /* 未知算法号 → 算法不支持（0x05 不是任何已定义的算法） */
    out_len = 0;
    status = 0;
    rc = backend_exec(b, YPQC_OPCODE(YPQC_OP_ECHO, 0x05), small, sizeof(small),
                      small, sizeof(small), &out_len, &status);
    if (rc != 0) {
        fprintf(stderr, "  [%s] 未知算法：提交失败（errno=%d %s），期望返回 ERR_ALGORITHM\n",
                b->name, errno, strerror(errno));
        ok = 0;
    } else if (status != YPQC_ERR_ALGORITHM) {
        fprintf(stderr, "  [%s] 未知算法：期望错误码 0x%02x，得到 0x%02x\n",
                b->name, YPQC_ERR_ALGORITHM, status);
        ok = 0;
    } else {
        printf("  [%s] 未知算法：正确返回 ERR_ALGORITHM\n", b->name);
    }

    free(big);
    return ok;
}

static int run_selftest(struct backend *b, int verbose)
{
    static const uint32_t sim_lengths[] = { 0, 1, 64, 512, 4096, 16384, 65536 };
    static const uint32_t dev_lengths[] = { 0, 1, 64, 512, 1024, 2048, 4096, 8192 };
    const uint32_t *lengths;
    size_t n, i;
    int failures = 0;

    if (b->id == BE_SIM) {
        lengths = sim_lengths;
        n = sizeof(sim_lengths) / sizeof(sim_lengths[0]);
    } else {
        lengths = dev_lengths;
        n = sizeof(dev_lengths) / sizeof(dev_lengths[0]);
    }

    printf("=== 功能自检（%s）===\n", b->label);
    for (i = 0; i < n; i++) {
        /* PIO 路径受 lane 缓冲限制，超过的直接跳过（基准里会按错误统计） */
        if (b->lane_buf && lengths[i] > b->lane_buf)
            continue;
        if (!check_loopback(b, lengths[i], verbose))
            failures++;
    }
    if (!check_errors(b))
        failures++;
    return failures;
}

/* ---------------------------------------------------------------- 多 lane 并发（ioctl） */

struct par_arg {
    const char *devpath;
    int         len;
    int         iters;
    int         idx;
    int         lane;       /* 驱动回填的实际 lane */
    uint64_t    elapsed_ns;
    int         rc;
};

/* 每个线程自己 open 一个 fd：内核按 open 轮转分配 lane，线程之间因此各占一条 lane */
static void *par_worker(void *v)
{
    struct par_arg *a = v;
    uint8_t *in  = malloc(a->len ? (size_t)a->len : 1);
    uint8_t *out = malloc(a->len ? (size_t)a->len : 1);
    uint32_t out_len = 0, status = 0, i;
    uint64_t t0;
    int fd, k;

    if (!in || !out) {
        a->rc = -1;
        goto done;
    }
    for (i = 0; i < (uint32_t)a->len; i++)
        in[i] = (uint8_t)(i * 17 + (uint32_t)a->idx);

    fd = open(a->devpath, O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        a->rc = -1;
        goto done;
    }

    t0 = now_ns(CLOCK_MONOTONIC);
    for (k = 0; k < a->iters; k++) {
        struct ypqc_request req;
        int rc;

        in[0] = (uint8_t)(k + a->idx);      /* 每次换一个字节，确保不是同一次请求被缓存 */
        memset(&req, 0, sizeof(req));
        req.opcode  = LOOPBACK_OPCODE;
        req.in_len  = (uint32_t)a->len;
        req.out_len = (uint32_t)a->len;
        req.lane    = YPQC_LANE_AUTO;       /* 每个线程用自己 fd 分到的 lane */
        req.in_ptr  = (uint64_t)(uintptr_t)in;
        req.out_ptr = (uint64_t)(uintptr_t)out;

        rc = ioctl(fd, YPQC_IOCTL_EXECUTE, &req);
        if (rc != 0) {
            fprintf(stderr, "  线程 %d 第 %d 次 ioctl 失败（errno=%d %s）\n",
                    a->idx, k, errno, strerror(errno));
            a->rc = -1;
            goto close_fd;
        }
        a->lane = (int)req.lane;
        out_len = req.out_len;
        status = req.status;
        if (YPQC_STATUS_CODE(status) != YPQC_ERR_NONE) {
            fprintf(stderr, "  线程 %d 引擎错误码 0x%02x\n", a->idx, YPQC_STATUS_CODE(status));
            a->rc = -1;
            goto close_fd;
        }
        if ((int)out_len != a->len || memcmp(in, out, (size_t)a->len) != 0) {
            fprintf(stderr, "  线程 %d 数据不一致\n", a->idx);
            a->rc = -1;
            goto close_fd;
        }
    }
    a->elapsed_ns = now_ns(CLOCK_MONOTONIC) - t0;
    a->rc = 0;

close_fd:
    close(fd);
done:
    free(in);
    free(out);
    return NULL;
}

/* 起 T 个线程并行提交，看聚合吞吐能不能随线程数上去；相同 lane 上排队会明显拖慢 */
static int test_parallel(const char *devpath, int threads, int len, int iters)
{
    pthread_t      *tid;
    struct par_arg *arg;
    uint64_t total_ns = 0, bytes = 0, t_wall;
    int i, ok = 1, lanes_seen = 0;
    int lanes[YPQC_MAX_LANES];

    if (threads > (int)YPQC_MAX_LANES)
        threads = (int)YPQC_MAX_LANES;
    tid = calloc((size_t)threads, sizeof(*tid));
    arg = calloc((size_t)threads, sizeof(*arg));

    if (!tid || !arg) {
        free(tid);
        free(arg);
        return 0;
    }

    t_wall = now_ns(CLOCK_MONOTONIC);
    for (i = 0; i < threads; i++) {
        arg[i].devpath = devpath;
        arg[i].len     = len;
        arg[i].iters   = iters;
        arg[i].idx     = i;
        arg[i].rc      = -1;
        if (pthread_create(&tid[i], NULL, par_worker, &arg[i]) != 0) {
            fprintf(stderr, "  线程 %d 创建失败\n", i);
            threads = i;
            break;
        }
    }
    for (i = 0; i < threads; i++)
        pthread_join(tid[i], NULL);
    t_wall = now_ns(CLOCK_MONOTONIC) - t_wall;

    for (i = 0; i < threads; i++) {
        int j, dup = 0;

        if (arg[i].rc != 0) {
            ok = 0;
            continue;
        }
        total_ns += arg[i].elapsed_ns;
        bytes    += (uint64_t)len * (uint64_t)iters;
        for (j = 0; j < lanes_seen; j++)
            if (lanes[j] == arg[i].lane)
                dup = 1;
        if (!dup)
            lanes[lanes_seen++] = arg[i].lane;
        if (arg[i].lane >= (int)YPQC_MAX_LANES) {
            fprintf(stderr, "  线程 %d 落在 lane %d（超出 %u 条）\n",
                    i, arg[i].lane, YPQC_MAX_LANES);
            ok = 0;
        }
    }

    if (threads > 0) {
        double gbps = t_wall ? (double)bytes * 8.0 / (double)t_wall : 0.0;
        double avg_us = (total_ns && threads) ? (double)total_ns / (double)threads
                                                / (double)(iters ? iters : 1) / 1000.0 : 0.0;

        printf("  [ioctl] %d 线程 × %d 次 × %d 字节：%s\n", threads, iters, len,
               ok ? "PASS" : "FAIL");
        printf("  实际用到 %d 条不同的 lane（%s）\n", lanes_seen,
               lanes_seen == threads ? "全部独立" : "**有线程共用 lane，会排队**");
        printf("  墙钟 %.2f ms，聚合 %.2f Gbit/s，平均每次 %.2f µs\n",
               (double)t_wall / 1e6, gbps, avg_us);
        if (len > 0 && threads > 1 && lanes_seen < threads)
            printf("  提示：线程数超过 lane 数（%u）时必然共用，属正常\n", YPQC_MAX_LANES);
    }

    free(tid);
    free(arg);
    return ok;
}

/* ---------------------------------------------------------------- 长度档 */

struct bucket_def {
    const char *name;
    uint32_t low;
    uint32_t high;
};

static const struct bucket_def g_buckets[MAX_BUCKETS] = {
    { "1-63",     1,     63    },      /* 只有显式 -l / -r 到 64 以下时才用到；默认分层不会选它 */
    { "64-255",   64,    255   },
    { "256-1023", 256,   1023  },
    { "1K-4K",    1024,  4095  },
    { "4K-16K",   4096,  16383 },
    { "16K-64K",  16384, 65536 },
};

static int bucket_of(uint32_t len)
{
    int i;

    for (i = 0; i < MAX_BUCKETS; i++)
        if (len >= g_buckets[i].low && len <= g_buckets[i].high)
            return i;
    return len < g_buckets[0].low ? 0 : MAX_BUCKETS - 1;
}

/*
 * 取一个长度。默认按长度档分层（先均匀挑档，再档内均匀取），保证 64B–64KB 每档都有足够样本；
 * 否则 64–255 这一档在 64–65536 的均匀分布里只占 0.3%。
 * 用户给了 -r / -l 时只在给定区间内取。
 */
static uint32_t pick_length(int stratified, uint32_t lmin, uint32_t lmax)
{
    uint32_t span, lo, hi;
    int i, n = 0, idx[MAX_BUCKETS];

    if (lmin >= lmax)
        return lmin;

    if (!stratified) {
        span = lmax - lmin + 1;
        return lmin + (uint32_t)(rng_next() % span);
    }

    for (i = 0; i < MAX_BUCKETS; i++) {
        lo = g_buckets[i].low > lmin ? g_buckets[i].low : lmin;
        hi = g_buckets[i].high < lmax ? g_buckets[i].high : lmax;
        if (lo <= hi)
            idx[n++] = i;
    }
    if (n == 0) {
        span = lmax - lmin + 1;
        return lmin + (uint32_t)(rng_next() % span);
    }
    i = idx[rng_next() % (uint64_t)n];
    lo = g_buckets[i].low > lmin ? g_buckets[i].low : lmin;
    hi = g_buckets[i].high < lmax ? g_buckets[i].high : lmax;
    span = hi - lo + 1;
    return lo + (uint32_t)(rng_next() % span);
}

/* ---------------------------------------------------------------- 基准结果 */

struct result {
    const char *backend;
    const char *kind;
    int batch;
    int bucket;
    int unavailable;        /* 1 = 这个后端本分支没有实现 */
    uint64_t calls;         /* 有效（成功）样本数 */
    uint64_t errs;
    double wall_p50, wall_p90, wall_p99, wall_max, wall_mean;
    double cpu_p50, cpu_p99, cpu_mean;
    double cpu_pct;
    double rps, mbps;
    char note[128];
};

static struct result *g_res;
static int g_nres, g_cap_res;
static FILE *g_raw;         /* 逐次明细 CSV，可空 */

/* CSV note 的前缀：后端来源（别把假设备 / 模拟器的数字当成硬件实测） */
static const char *backend_tag(const struct backend *b)
{
    switch (b->id) {
    case BE_SIM:  return "simulator";
    case BE_IRQ:  return "kernel-irq";
    case BE_RING: return b->ring_fake ? "ring-fake" : "userspace-ring";
    default:      return "kernel-poll";
    }
}

static struct result *res_push(void)
{
    if (g_nres == g_cap_res) {
        int cap = g_cap_res ? g_cap_res * 2 : 32;
        struct result *p = realloc(g_res, (size_t)cap * sizeof(*p));

        if (!p)
            return NULL;
        g_res = p;
        g_cap_res = cap;
    }
    memset(&g_res[g_nres], 0, sizeof(g_res[0]));
    return &g_res[g_nres++];
}

struct sample {
    uint32_t len;
    int bucket;
    uint32_t status;
    int ok;
    uint64_t wall;
    uint64_t cpu;
};

/*
 * 环后端的一轮批量（真正的批量语义）：
 *   取 2n 块数据缓冲 → 写 n 条描述符 → **一次 doorbell** → 一次轮询收满 n 条完成
 *   → 每条按 tag 配回自己的完成记录、校验数据 → 还缓冲。
 *
 * 整轮只做一次 MMIO 通知，所以 wall / cpu 时间按条数摊到每条样本上：n 条是一起下发的，
 * 单条的往返就是这样被摊薄的——这正是批量路径要比 ioctl / sim 省下来的那部分。
 * 完成顺序由设备决定（可以乱序），这里按 tag 配回提交顺序，从不假设 FIFO。
 * 返回值：这一轮里通过校验的条数。
 */
static int ring_run_round(struct backend *b, const uint8_t *in,
                          struct sample *s, int n)
{
    struct yuan_ring_buf bin[RING_MAX_BATCH], bout[RING_MAX_BATCH];
    struct yuan_ring_request req[RING_MAX_BATCH];
    struct yuan_ring_completion c[RING_MAX_BATCH];
    uint64_t w0 = 0, c0 = 0, w1, c1, deadline;
    unsigned spin = 0;
    int i, j, k, got, nalloc = 0, nok = 0, ret, timedout = 0;

    if (n > RING_MAX_BATCH)
        n = RING_MAX_BATCH;

    for (i = 0; i < n; i++) {
        s[i].ok     = 0;
        s[i].status = 0xfb;             /* 0xfb = 这一轮没收到它的完成 */
        s[i].wall   = 0;
        s[i].cpu    = 0;
    }

    for (i = 0; i < n; i++) {
        if (yuan_ring_alloc(b->ring, &bin[i]) != 0)
            break;
        if (yuan_ring_alloc(b->ring, &bout[i]) != 0) {
            yuan_ring_free(b->ring, bin[i].off);
            break;
        }
        nalloc = i + 1;
    }
    if (nalloc != n) {
        for (i = 0; i < nalloc; i++) {
            yuan_ring_free(b->ring, bin[i].off);
            yuan_ring_free(b->ring, bout[i].off);
        }
        for (i = 0; i < n; i++)
            s[i].status = 0xfc;         /* 0xfc = 缓冲池不够，整批没提交 */
        return 0;
    }

    for (i = 0; i < n; i++) {
        uint32_t len = s[i].len;

        if (len)
            memcpy(yuan_ring_ptr(b->ring, bin[i].off), in, len);
        memset(&req[i], 0, sizeof(req[i]));
        req[i].opcode  = LOOPBACK_OPCODE;
        req[i].tag     = (uint32_t)i + 1;   /* 配对用：完成记录里原样回来 */
        req[i].in_off  = bin[i].off;
        req[i].in_len  = len;
        req[i].out_off = bout[i].off;
        req[i].out_cap = len;
        req[i].buf     = (uint32_t)i + 1;
    }

    w0 = now_ns(CLOCK_MONOTONIC);
    c0 = now_ns(CLOCK_THREAD_CPUTIME_ID);
    ret = yuan_ring_submit_many(b->ring, req, n);
    if (ret) {
        /* 整批被拒（全有或全无）：环状态没动，账面上按提交失败记 */
        w1 = now_ns(CLOCK_MONOTONIC);
        c1 = now_ns(CLOCK_THREAD_CPUTIME_ID);
        for (i = 0; i < n; i++)
            s[i].status = 0xfe;
        goto out;
    }

    deadline = now_ns(CLOCK_MONOTONIC) + (uint64_t)RING_POLL_MS * 1000000ull;
    k = 0;
    while (k < n) {
        got = yuan_ring_poll(b->ring, c, (unsigned)(n - k));
        if (got < 0) {
            for (i = 0; i < n; i++)
                s[i].status = 0xfe;
            break;
        }
        for (j = 0; j < got; j++) {
            int idx = (int)c[j].tag - 1;
            struct sample *p;

            if (idx < 0 || idx >= n || s[idx].ok || s[idx].status != 0xfb)
                continue;               /* 不认识的 tag：不是这一轮的有效完成 */
            p = &s[idx];
            if (!(c[j].status & YPQC_LST_DONE)) {
                p->status = 0xfe;
                continue;
            }
            p->status = YPQC_STATUS_CODE(c[j].status);
            if (p->status != YPQC_ERR_NONE) {
                continue;               /* 引擎报错，原样记录 */
            }
            if (c[j].out_len != p->len ||
                (p->len && memcmp(in, yuan_ring_ptr(b->ring, bout[idx].off), p->len) != 0)) {
                p->status = 0xfd;       /* 数据不一致 */
                continue;
            }
            p->ok = 1;
            nok++;
        }
        k += got;
        if (got == 0 && (spin++ & 0x3ff) == 0 && now_ns(CLOCK_MONOTONIC) > deadline) {
            timedout = 1;
            break;
        }
    }

    w1 = now_ns(CLOCK_MONOTONIC);
    c1 = now_ns(CLOCK_THREAD_CPUTIME_ID);
    for (i = 0; i < n; i++) {
        s[i].wall = (w1 - w0) / (uint64_t)n;
        s[i].cpu  = (c1 - c0) / (uint64_t)n;
    }
    (void)timedout;             /* 没完成的样本停在 0xfb，外面按失败统计 */

out:
    for (i = 0; i < nalloc; i++) {
        yuan_ring_free(b->ring, bin[i].off);
        yuan_ring_free(b->ring, bout[i].off);
    }
    return nok;
}

/*
 * 跑一组基准：同一后端、同一批量、同一长度范围。
 * 每个配置都从同一个种子开始，所以各后端 / 各批量拿到的长度序列完全一致。
 */
static int bench_run(struct backend *b, int batch, int calls,
                     uint32_t lmin, uint32_t lmax, int stratified, uint64_t seed)
{
    struct sample *s;
    uint64_t *wbuf, *cbuf;
    uint8_t *in, *out;
    int i, k, done, nerr = 0, nrejected = 0;
    uint64_t span_wall = 0;

    if (calls <= 0)
        return 1;
    if (batch < 1)
        batch = 1;
    if (batch > calls)
        batch = calls;

    s     = calloc((size_t)calls, sizeof(*s));
    wbuf  = calloc((size_t)calls, sizeof(*wbuf));
    cbuf  = calloc((size_t)calls, sizeof(*cbuf));
    in    = malloc(lmax ? lmax : 1);
    out   = malloc(lmax ? lmax : 1);
    if (!s || !wbuf || !cbuf || !in || !out) {
        fprintf(stderr, "malloc 失败\n");
        free(s);
        free(wbuf);
        free(cbuf);
        free(in);
        free(out);
        return 0;
    }
    for (i = 0; i < (int)lmax; i++)
        in[i] = (uint8_t)(i * 31 + 7);

    g_rng = seed;

    /*
     * 环先预热一轮：把这一批要用到的数据缓冲都摸一遍（2n 块 × 32KB 是第一次缺页），
     * 否则第一轮的缺页会落在 p99 / max 上，看起来像设备抖了一下。
     */
    if (b->id == BE_RING) {
        struct sample warm[RING_MAX_BATCH];
        int wn = batch < (int)RING_MAX_BATCH ? batch : (int)RING_MAX_BATCH;

        memset(warm, 0, sizeof(warm));
        for (k = 0; k < wn; k++)
            warm[k].len = lmin;
        ring_run_round(b, in, warm, wn);
    }

    done = 0;
    while (done < calls) {
        uint64_t rw0 = now_ns(CLOCK_MONOTONIC);
        int n = calls - done;

        if (n > batch)
            n = batch;

        if (b->id == BE_RING) {
            /*
             * 环：一轮 = 一次 doorbell + 一次轮询，n 条一起（真正的批量）。
             * 缓冲池 2 块 / 条，一轮最多 RING_MAX_BATCH 条。
             *
             * 一轮里用同一个长度：每条的时间是整轮摊下来的，混长度会让 64B 的样本摊到
             * 32KB 的拷贝上，百分位就没意义了。所以长度按轮抽，一个长度档 = 一轮样本。
             */
            uint32_t rlen = pick_length(stratified, lmin, lmax);
            int q;

            if (n > RING_MAX_BATCH)
                n = RING_MAX_BATCH;
            for (q = 0; q < n; q++) {
                s[done + q].len    = rlen;
                s[done + q].bucket = bucket_of(rlen);
            }
            if (rlen > RING_BUF_BYTES)
                nrejected += n;
            ring_run_round(b, in, &s[done], n);
            for (q = 0; q < n; q++) {
                if (!s[done + q].ok)
                    nerr++;
                if (g_raw)
                    fprintf(g_raw, "%s,%d,%d,%u,%" PRIu64 ",%" PRIu64 ",0x%02x\n",
                            b->name, batch, done + q, s[done + q].len,
                            s[done + q].wall, s[done + q].cpu, s[done + q].status);
            }
        } else {
            for (k = 0; k < n; k++) {
                struct sample *p = &s[done + k];
                uint32_t out_len = 0, status = 0;
                uint64_t w0, c0, w1, c1;
                int rc;

                p->len    = pick_length(stratified, lmin, lmax);
                p->bucket = bucket_of(p->len);

                w0 = now_ns(CLOCK_MONOTONIC);
                c0 = now_ns(CLOCK_THREAD_CPUTIME_ID);
                rc = backend_exec(b, LOOPBACK_OPCODE, in, p->len, out, p->len, &out_len, &status);
                c1 = now_ns(CLOCK_THREAD_CPUTIME_ID);
                w1 = now_ns(CLOCK_MONOTONIC);

                p->wall   = w1 - w0;
                p->cpu    = c1 - c0;
                p->status = status;
                p->ok     = 0;
                if (rc != 0) {
                    p->status = 0xfe;           /* 主机侧提交失败 */
                    if (errno == EINVAL || errno == EMSGSIZE)
                        nrejected++;
                } else if (status != YPQC_ERR_NONE) {
                    /* 引擎 / 模拟器报错，原样记录 */
                } else if (out_len != p->len || memcmp(in, out, p->len) != 0) {
                    p->status = 0xfd;           /* 数据不一致 */
                } else {
                    p->ok = 1;
                }
                if (!p->ok)
                    nerr++;

                if (g_raw)
                    fprintf(g_raw, "%s,%d,%d,%u,%" PRIu64 ",%" PRIu64 ",0x%02x\n",
                            b->name, batch, done + k, p->len, p->wall, p->cpu, p->status);
            }
        }
        span_wall += now_ns(CLOCK_MONOTONIC) - rw0;
        done += n;
    }

    /* 分档汇总 */
    for (i = 0; i < MAX_BUCKETS; i++) {
        struct result *r;
        uint64_t bytes = 0, sum_wall = 0, sum_cpu = 0, n = 0, errs = 0;
        double wall_mean = 0.0, cpu_mean = 0.0;

        for (k = 0; k < calls; k++) {
            if (s[k].bucket != i)
                continue;
            if (!s[k].ok) {
                errs++;
                continue;
            }
            wbuf[n] = s[k].wall;
            cbuf[n] = s[k].cpu;
            n++;
            bytes    += s[k].len;
            sum_wall += s[k].wall;
            sum_cpu  += s[k].cpu;
        }
        if (n == 0) {
            if (errs == 0)
                continue;
            /* 整档全是拒绝：也留一行，方便看出 PIO 路径的长度上限 */
            r = res_push();
            if (!r)
                continue;
            r->backend = b->name;
            r->kind    = b->kind;
            r->batch   = batch;
            r->bucket  = i;
            r->calls   = 0;
            r->errs    = errs;
            if (nrejected && errs == (uint64_t)nrejected)
                snprintf(r->note, sizeof(r->note), "%s;len-over-buffer", backend_tag(b));
            else
                snprintf(r->note, sizeof(r->note), "%s;all-calls-failed", backend_tag(b));
            continue;
        }

        qsort(wbuf, (size_t)n, sizeof(*wbuf), cmp_u64);
        qsort(cbuf, (size_t)n, sizeof(*cbuf), cmp_u64);

        wall_mean = (double)sum_wall / (double)n / 1000.0;
        cpu_mean  = (double)sum_cpu / (double)n / 1000.0;

        r = res_push();
        if (!r)
            continue;
        r->backend   = b->name;
        r->kind      = b->kind;
        r->batch     = batch;
        r->bucket    = i;
        r->calls     = n;
        r->errs      = errs;
        r->wall_p50  = pct_us(wbuf, (int)n, 0.50);
        r->wall_p90  = pct_us(wbuf, (int)n, 0.90);
        r->wall_p99  = pct_us(wbuf, (int)n, 0.99);
        r->wall_max  = pct_us(wbuf, (int)n, 1.00);
        r->wall_mean = wall_mean;
        r->cpu_p50   = pct_us(cbuf, (int)n, 0.50);
        r->cpu_p99   = pct_us(cbuf, (int)n, 0.99);
        r->cpu_mean  = cpu_mean;
        r->cpu_pct   = sum_wall ? (double)sum_cpu / (double)sum_wall * 100.0 : 0.0;
        r->rps       = sum_wall ? (double)n / ((double)sum_wall / 1e9) : 0.0;
        r->mbps      = sum_wall ? (double)bytes / ((double)sum_wall / 1e9) / 1e6 : 0.0;
        if (b->id == BE_SIM)
            snprintf(r->note, sizeof(r->note), "simulator;no-queue");
        else if (b->id == BE_IRQ)
            snprintf(r->note, sizeof(r->note), "kernel-irq;wait-queue");
        else if (b->id == BE_RING)
            snprintf(r->note, sizeof(r->note), "%s;batch", backend_tag(b));
        else
            snprintf(r->note, sizeof(r->note), "kernel-poll;no-queue");
        if (errs)
            snprintf(r->note + strlen(r->note),
                     sizeof(r->note) - strlen(r->note), ";errs=%" PRIu64, errs);
    }

    if (span_wall && nerr)
        printf("  [%s] 批量 %d：%d 次调用里 %d 次失败（其中 %d 次长度超上限）\n",
               b->name, batch, calls, nerr, nrejected);

    free(s);
    free(wbuf);
    free(cbuf);
    free(in);
    free(out);
    return 1;
}

/* ---------------------------------------------------------------- 输出 */

static int find_result(const char *backend, int batch, int bucket)
{
    int i;

    for (i = 0; i < g_nres; i++)
        if (!strcmp(g_res[i].backend, backend) && g_res[i].batch == batch &&
            g_res[i].bucket == bucket)
            return i;
    return -1;
}

static void print_summary(const char *devpath, const char *mode,
                          uint32_t lmin, uint32_t lmax, int explicit_len,
                          uint64_t timer_ns)
{
    int i, b, j;

    printf("\n=== 汇总 ===\n");
    printf("设备 / 模式：%s / %s\n", devpath, mode);
    printf("长度：%u–%u 字节（%s）\n", lmin, lmax,
           explicit_len ? "按 -r / -l 指定" : "默认 64–65536；ioctl 后端会按 lane 缓冲再压上限");
    printf("计时开销：每次采样 4 次 clock_gettime，约 %" PRIu64 " ns，64B 档的读数要减掉它\n",
           timer_ns);
    printf("说明：CPU/次 是 CLOCK_THREAD_CPUTIME_ID 的差值，包含内核在调用线程里花的时间");
    printf("（copy_from_user、udelay 轮询）；ioctl 路径没有完成中断，轮询期间 CPU 是满的。\n\n");

    printf("%-8s %4s %-9s %7s %6s %9s %9s %9s %9s %8s %8s %11s\n",
           "后端", "批量", "长度档", "次数", "错误", "wall p50", "wall p99", "wall max",
           "CPU/次", "CPU%", "吞吐", "带宽MB/s");
    for (i = 0; i < g_nres; i++) {
        const struct result *r = &g_res[i];

        if (r->unavailable) {
            printf("%-8s %4s %-9s %7s %6s %9s %9s %9s %9s %8s %8s %11s  (%s)\n",
                   r->backend, "-", "全部", "-", "-", "-", "-", "-", "-", "-", "-", "-",
                   r->note);
            continue;
        }
        if (r->calls == 0) {
            printf("%-8s %4d %-9s %7" PRIu64 " %6" PRIu64 " %9s %9s %9s %9s %8s %8s %11s  (%s)\n",
                   r->backend, r->batch, g_buckets[r->bucket].name, r->calls, r->errs,
                   "-", "-", "-", "-", "-", "-", "-", r->note);
            continue;
        }
        printf("%-8s %4d %-9s %7" PRIu64 " %6" PRIu64 " %9.2f %9.2f %9.2f %9.2f %7.1f%% %8.0f %11.1f\n",
               r->backend, r->batch, g_buckets[r->bucket].name, r->calls, r->errs,
               r->wall_p50, r->wall_p99, r->wall_max, r->cpu_mean, r->cpu_pct,
               r->rps, r->mbps);
    }

    /* 批量效果：同后端、同长度档，per-call wall p50 与批量 1 的比值 */
    printf("\n=== 批量效果（每次调用 wall p50，µs；比值 = 该批量 / 批量 1）===\n");
    printf("%-8s %-9s %10s %10s %10s %8s\n", "后端", "长度档", "b=1", "b=8", "b=32", "32/1");
    for (b = 0; b < BE_COUNT; b++) {
        static const char *names[BE_COUNT] = { "ioctl", "sim", "irq", "ring" };

        for (j = 0; j < MAX_BUCKETS; j++) {
            int i1  = find_result(names[b], 1, j);
            int i8  = find_result(names[b], 8, j);
            int i32 = find_result(names[b], 32, j);
            double r1  = i1 >= 0 ? g_res[i1].wall_p50 : 0.0;
            double r8  = i8 >= 0 ? g_res[i8].wall_p50 : 0.0;
            double r32 = i32 >= 0 ? g_res[i32].wall_p50 : 0.0;

            if (r1 <= 0.0 && r8 <= 0.0 && r32 <= 0.0)
                continue;
            if (r1 > 0.0 && r8 > 0.0 && r32 > 0.0) {
                printf("%-8s %-9s %10.3f %10.3f %10.3f %8.2f\n",
                       names[b], g_buckets[j].name, r1, r8, r32, r32 / r1);
            } else {
                /* 缺的批量（没抽到这个长度档）打 "-"，不要拿 0 冒充 */
                char s1[16], s8[16], s32[16], ratio[16];

                if (r1 > 0.0)
                    snprintf(s1, sizeof(s1), "%.3f", r1);
                else
                    snprintf(s1, sizeof(s1), "-");
                if (r8 > 0.0)
                    snprintf(s8, sizeof(s8), "%.3f", r8);
                else
                    snprintf(s8, sizeof(s8), "-");
                if (r32 > 0.0)
                    snprintf(s32, sizeof(s32), "%.3f", r32);
                else
                    snprintf(s32, sizeof(s32), "-");
                if (r1 > 0.0 && r32 > 0.0)
                    snprintf(ratio, sizeof(ratio), "%.2f", r32 / r1);
                else
                    snprintf(ratio, sizeof(ratio), "-");
                printf("%-8s %-9s %10s %10s %10s %8s\n",
                       names[b], g_buckets[j].name, s1, s8, s32, ratio);
            }
        }
    }

    printf("\n注：ioctl / irq / sim 后端没有提交队列，批量 8 / 32 只改变测量分组，单次开销不会下降——\n");
    printf("    这正是“没有队列时批量不省开销”的对照。ring 后端的一轮是“一次 doorbell 提交 b 条、\n");
    printf("    一次轮询收 b 条”，per-call 时间是整轮摊下来的：小包上批量越大单条越便宜才是队列该有的样子。\n");
    printf("    ring -B fake 的数字里，设备那半边（按描述符搬数据）是 CPU 上的 memmove，算在轮询时间里；\n");
    printf("    32KB 档一轮要搬 2×32×32KB，受内存带宽限制，批量反而更慢——FPGA 不付这笔钱，勿当真机结论。\n");
    printf("    环后端的样本按轮聚合：-n 200 -b 32 只有 7 轮，一个大包轮就能把整档拉高。\n");
}

static void print_csv(FILE *fp)
{
    int i;

    fprintf(fp, "backend,kind,status,batch,length_bucket,calls,errs,"
                "wall_p50_us,wall_p90_us,wall_p99_us,wall_max_us,"
                "cpu_p50_us,cpu_p99_us,cpu_mean_us,cpu_pct,req_per_s,mb_per_s,note\n");
    for (i = 0; i < g_nres; i++) {
        const struct result *r = &g_res[i];

        if (r->unavailable) {
            fprintf(fp, "%s,%s,unavailable,0,all,0,0,0,0,0,0,0,0,0,0,0,0,%s\n",
                    r->backend, r->kind, r->note);
            continue;
        }
        fprintf(fp, "%s,%s,%s,%d,%s,%" PRIu64 ",%" PRIu64 ",%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.1f,%.0f,%.1f,%s\n",
                r->backend, r->kind, r->calls ? (r->errs ? "partial" : "ok") : "failed",
                r->batch, g_buckets[r->bucket].name, r->calls, r->errs,
                r->wall_p50, r->wall_p90, r->wall_p99, r->wall_max,
                r->cpu_p50, r->cpu_p99, r->cpu_mean, r->cpu_pct,
                r->rps, r->mbps, r->note);
    }
}

/* ---------------------------------------------------------------- main */

static int parse_batches(const char *arg, int *out, int max)
{
    char *copy = strdup(arg), *tok, *save = NULL;
    int n = 0;

    if (!copy)
        return 0;
    for (tok = strtok_r(copy, ",", &save); tok && n < max; tok = strtok_r(NULL, ",", &save)) {
        int v = atoi(tok);

        if (v >= 1)
            out[n++] = v;
    }
    free(copy);
    return n;
}

int main(int argc, char *argv[])
{
    const char *devpath = YPQC_DEVICE_PATH;
    const char *mode = "auto";
    const char *csv_path = NULL;
    const char *raw_path = NULL;
    struct backend be[BE_COUNT];
    int nbe = 0, i, j, opt, failures = 0;
    int calls = 1000, selftest = 1, verbose = 0, stratified = 1;
    int batches[MAX_BATCHES] = { 1 };
    int nbatches = 1;
    int threads = 0;
    int explicit_len = 0;
    uint32_t lmin = 64, lmax = YPQC_BUFFER_MAX;
    uint64_t seed = SEED_DEFAULT;
    uint64_t timer_ns;
    FILE *csv = NULL;

    while ((opt = getopt(argc, argv, "d:m:n:b:B:r:l:s:o:R:L:T:Uqvh")) != -1) {
        switch (opt) {
        case 'd':
            devpath = optarg;
            break;
        case 'B':
            if (!strcmp(optarg, "fake"))
                g_ring_fake = 1;
            else if (!strcmp(optarg, "device"))
                g_ring_fake = 0;
            else {
                fprintf(stderr, "-B 只接受 device 或 fake（收到 %s）\n", optarg);
                return 1;
            }
            break;
        case 'm':
            mode = optarg;
            break;
        case 'n':
            calls = atoi(optarg);
            if (calls < 1)
                calls = 1;
            break;
        case 'b':
            nbatches = parse_batches(optarg, batches, MAX_BATCHES);
            if (nbatches < 1) {
                batches[0] = 1;
                nbatches = 1;
            }
            break;
        case 'r':
            if (sscanf(optarg, "%u:%u", &lmin, &lmax) != 2) {
                fprintf(stderr, "-r 的格式是 最小:最大，例如 64:65536\n");
                return 1;
            }
            explicit_len = 1;
            break;
        case 'l':
            lmin = lmax = (uint32_t)strtoul(optarg, NULL, 0);
            explicit_len = 1;
            break;
        case 's':
            seed = strtoull(optarg, NULL, 0);
            break;
        case 'o':
            csv_path = optarg;
            break;
        case 'R':
            raw_path = optarg;
            break;
        case 'L':
            g_lane = atoi(optarg);
            break;
        case 'T':
            threads = atoi(optarg);
            break;
        case 'U':
            stratified = 0;
            break;
        case 'q':
            selftest = 0;
            break;
        case 'v':
            verbose = 1;
            break;
        case 'h':
        default:
            printf("用法：%s [-d 设备] [-m auto|ioctl|irq|ring|sim|all] [-n 次数] [-b 1,8,32]\n"
                   "         [-B device|fake] [-r 64:65536 | -l 字节] [-s 种子]\n"
                   "         [-o 汇总.csv] [-R 明细.csv] [-L lane|-1] [-T 线程数] [-U] [-q] [-v]\n",
                   argv[0]);
            return opt == 'h' ? 0 : 1;
        }
    }

    if (lmin < 1)
        lmin = 1;
    if (lmax > YPQC_BUFFER_MAX)
        lmax = YPQC_BUFFER_MAX;
    if (lmin > lmax)
        lmin = lmax;

    printf("engine_check — 提交路径基准（S1-6）\n");
    printf("模式 %s，每配置 %d 次请求，批量", mode, calls);
    for (i = 0; i < nbatches; i++)
        printf(" %d", batches[i]);
    printf("，长度 %u–%u（%s）\n", lmin, lmax, stratified ? "按长度档分层随机" : "全区间均匀随机");

    /* ---- 选后端 ---- */
    if (!strcmp(mode, "auto")) {
        backend_init(&be[nbe++], BE_IOCTL, devpath);
        if (!be[0].ok) {
            printf("设备不可用（%s），改用模拟器后端；下面的数字是模拟器，不是硬件实测。\n",
                   be[0].why);
            backend_close(&be[0]);
            backend_init(&be[nbe - 1], BE_SIM, devpath);
        }
    } else if (!strcmp(mode, "all")) {
        static const enum backend_id order[4] = { BE_IOCTL, BE_SIM, BE_IRQ, BE_RING };

        for (i = 0; i < 4; i++)
            backend_init(&be[nbe++], order[i], devpath);
    } else {
        enum backend_id id;

        if (!strcmp(mode, "ioctl"))
            id = BE_IOCTL;
        else if (!strcmp(mode, "sim"))
            id = BE_SIM;
        else if (!strcmp(mode, "irq"))
            id = BE_IRQ;
        else if (!strcmp(mode, "ring"))
            id = BE_RING;
        else {
            fprintf(stderr, "未知后端 %s（auto|ioctl|irq|ring|sim|all）\n", mode);
            return 1;
        }
        backend_init(&be[nbe++], id, devpath);
        if (!be[0].ok && id == BE_IOCTL) {
            printf("设备不可用（%s），改用模拟器后端；下面的数字是模拟器，不是硬件实测。\n",
                   be[0].why);
            backend_close(&be[0]);
            backend_init(&be[nbe - 1], BE_SIM, devpath);
        }
    }

    /* ---- 不可用的后端：报出来，不伪造数据 ---- */
    for (i = 0; i < nbe; i++) {
        struct result *r;

        if (be[i].ok)
            continue;
        printf("\n[%s] 不可用：%s\n", be[i].label, be[i].why);
        r = res_push();
        if (r) {
            r->backend     = be[i].name;
            r->kind        = be[i].kind;
            r->batch       = 0;
            r->bucket      = 0;
            r->unavailable = 1;
            snprintf(r->note, sizeof(r->note), "unavailable;%.100s", be[i].why);
        }
        /* 显式点名要测这条路径却没实现 = 失败；-m all 只是顺带报告 */
        if (strcmp(mode, "all") != 0 && strcmp(mode, "auto") != 0)
            failures++;
    }

    /* ---- 功能自检 ---- */
    if (selftest) {
        for (i = 0; i < nbe; i++) {
            if (!be[i].ok)
                continue;
            if (run_selftest(&be[i], verbose))
                failures++;
        }
    }

    /* ---- 基准 ---- */
    timer_ns = measure_timer_overhead();
    printf("\n=== 基准 ===\n");
    if (raw_path) {
        g_raw = fopen(raw_path, "w");
        if (!g_raw) {
            fprintf(stderr, "打不开 %s：%s\n", raw_path, strerror(errno));
            failures++;
        } else {
            fprintf(g_raw, "backend,batch,seq,len,wall_ns,cpu_ns,status\n");
        }
    }

    for (i = 0; i < nbe; i++) {
        uint32_t emax = lmax;
        uint32_t emin = lmin;

        if (!be[i].ok)
            continue;
        /*
         * PIO 路径：没显式给长度时，把上限压到 lane 缓冲，否则绝大多数请求只会拿到
         * EINVAL，量不到东西。显式给了 -r / -l 就按用户的来，超限的计入错误列。
         * 环路径同理：一块数据缓冲只有 RING_BUF_BYTES。
         */
        if (be[i].id == BE_IOCTL && be[i].lane_buf && !explicit_len && emax > be[i].lane_buf) {
            emax = be[i].lane_buf;
            if (emin > emax)
                emin = emax;
            printf("[ioctl] 长度上限按 lane 缓冲压到 %u 字节（当前镜像的 PIO 上限；要测更长请走环 / DMA）\n",
                   emax);
        }
        if (be[i].id == BE_RING && !explicit_len && emax > RING_BUF_BYTES) {
            emax = RING_BUF_BYTES;
            if (emin > emax)
                emin = emax;
            printf("[ring] 长度上限按单块缓冲压到 %u 字节（环的数据块就那么大）\n", emax);
        }
        for (j = 0; j < nbatches; j++) {
            printf("[%s] 批量 %d，%d 次……\n", be[i].label, batches[j], calls);
            fflush(stdout);
            if (!bench_run(&be[i], batches[j], calls, emin, emax, stratified, seed))
                failures++;
        }
    }

    if (g_raw) {
        fclose(g_raw);
        g_raw = NULL;
    }

    /* ---- 多 lane 并发（只对 ioctl 后端有意义）---- */
    if (threads > 0) {
        int ioctl_ok = 0;

        for (i = 0; i < nbe; i++)
            if (be[i].ok && be[i].id == BE_IOCTL)
                ioctl_ok = 1;
        if (!ioctl_ok) {
            printf("\n=== 多 lane 并发：跳过（没有可用的 ioctl 后端）===\n");
        } else {
            int plen = (int)(lmin < 64 ? 64 : lmin);
            int pmax = (int)YPQC_LANE_BUF_BYTES;   /* 编译默认值，下面用 GET_INFO 的实测值覆盖 */

            for (i = 0; i < nbe; i++)
                if (be[i].ok && be[i].id == BE_IOCTL && be[i].lane_buf)
                    pmax = (int)be[i].lane_buf;    /* 当前镜像是 8KB（老镜像是 4KB） */
            if (plen > pmax)
                plen = pmax;
            printf("\n=== 多 lane 并发（-T %d，%d 字节）===\n", threads, plen);
            if (!test_parallel(devpath, threads, plen, calls))
                failures++;
        }
    }

    /* ---- 输出 ---- */
    print_summary(devpath, mode, lmin, lmax, explicit_len, timer_ns);

    if (csv_path) {
        csv = fopen(csv_path, "w");
        if (!csv) {
            fprintf(stderr, "打不开 %s：%s\n", csv_path, strerror(errno));
            failures++;
        } else {
            print_csv(csv);
            fclose(csv);
            printf("\nCSV 已写到 %s\n", csv_path);
        }
    } else {
        printf("\n--- CSV ---\n");
        print_csv(stdout);
    }

    for (i = 0; i < nbe; i++)
        backend_close(&be[i]);
    free(g_res);

    printf("\n%s\n", failures ? "FAIL（有测试未通过或后端不可用）" : "PASS");
    return failures ? 1 : 0;
}
