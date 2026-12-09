/*
 * engine_check — /dev/yuanpqc 板上功能和性能测试工具（S1-6）
 *
 * 用法：
 *   engine_check [选项]
 *
 * 选项：
 *   -d <设备>       设备路径，默认 /dev/yuanpqc
 *   -l <字节>       单次请求的输入长度（默认 64，支持 64/512/4096/8192 或任意值）
 *   -n <次数>       每个测试轮的请求次数（默认 1000）
 *   -b <批大小>     每批提交的请求数（目前 PIO 路径恒为 1；S2 环路径生效）
 *   -v              详细模式：打印每次请求的时延
 *
 * 测试内容：
 *   1. 身份验证：读 ID / VERSION / CAPABILITY 寄存器（通过回环推断）
 *   2. 回环正确性：长度 64B、512B、4096B、8192B，逐字节比对
 *   3. 时延测量：每次调用的往返时延（单位 µs），统计 min / p50 / p99 / max
 *   4. 吞吐测量：连续提交 -n 次，计算每秒请求数和带宽
 *
 * 返回值：0 = 全部通过；1 = 有测试失败或设备不可用。
 *
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/ioctl.h>

#include "device_request.h"

/* ---------------------------------------------------------------- 时间工具 */

static uint64_t now_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

/* ---------------------------------------------------------------- 排序（用于百分位） */

static int cmp_u64(const void *a, const void *b)
{
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}

/* ---------------------------------------------------------------- ioctl 执行 */

static int do_ioctl(int fd, uint32_t opcode,
                    const uint8_t *in, uint32_t in_len,
                    uint8_t *out, uint32_t out_cap,
                    uint32_t *out_len, uint32_t *cycles, uint32_t *status)
{
    struct ypqc_request req;

    memset(&req, 0, sizeof(req));
    req.opcode  = opcode;
    req.in_len  = in_len;
    req.out_len = out_cap;
    req.in_ptr  = (uint64_t)(uintptr_t)in;
    req.out_ptr = (uint64_t)(uintptr_t)out;

    if (ioctl(fd, YPQC_IOCTL_EXECUTE, &req) != 0)
        return -1;

    if (out_len) *out_len = req.out_len;
    if (cycles)  *cycles  = req.cycles;
    if (status)  *status  = req.status;
    return 0;
}

/* ---------------------------------------------------------------- 正确性测试 */

static int test_loopback(int fd, uint32_t len, int verbose)
{
    uint8_t *in  = malloc(len);
    uint8_t *out = malloc(len);
    uint32_t i, out_len = 0, cycles = 0, status = 0;
    int ok = 1;

    if (!in || !out) { fprintf(stderr, "malloc 失败\n"); free(in); free(out); return 0; }

    for (i = 0; i < len; i++)
        in[i] = (uint8_t)(i * 31 + 7);  /* 确定性填充，方便对照 */

    if (do_ioctl(fd, YPQC_OPCODE(0x01, 0x7F), in, len, out, len, &out_len, &cycles, &status) != 0) {
        fprintf(stderr, "  回环 %u 字节：ioctl 失败（errno=%d %s）\n", len, errno, strerror(errno));
        ok = 0; goto done;
    }
    if (YPQC_STATUS_CODE(status) != YPQC_ERR_NONE) {
        fprintf(stderr, "  回环 %u 字节：引擎返回错误码 0x%02x\n", len, YPQC_STATUS_CODE(status));
        ok = 0; goto done;
    }
    if (out_len != len) {
        fprintf(stderr, "  回环 %u 字节：out_len=%u，期望 %u\n", len, out_len, len);
        ok = 0; goto done;
    }
    for (i = 0; i < len; i++) {
        if (out[i] != in[i]) {
            fprintf(stderr, "  回环 %u 字节：首个不一致在偏移 %u（got 0x%02x want 0x%02x）\n",
                    len, i, out[i], in[i]);
            ok = 0; goto done;
        }
    }
    if (verbose)
        printf("  回环 %5u 字节：PASS（%u 引擎周期）\n", len, cycles);
    else
        printf("  回环 %5u 字节：PASS\n", len);

done:
    free(in); free(out);
    return ok;
}

/* ---------------------------------------------------------------- 时延 / 吞吐测试 */

static void test_latency(int fd, uint32_t len, int n, int verbose)
{
    uint8_t *in   = malloc(len);
    uint8_t *out  = malloc(len);
    uint64_t *lat = malloc((size_t)n * sizeof(uint64_t));
    uint32_t i;
    uint64_t t0, t1, total_ns;

    if (!in || !out || !lat) { fprintf(stderr, "malloc 失败\n"); goto done; }

    for (i = 0; i < len; i++) in[i] = (uint8_t)i;

    /* 预热 */
    for (i = 0; i < 20; i++)
        do_ioctl(fd, YPQC_OPCODE(0x01, 0x7F), in, len, out, len, NULL, NULL, NULL);

    total_ns = 0;
    for (i = 0; i < (uint32_t)n; i++) {
        t0 = now_ns();
        if (do_ioctl(fd, YPQC_OPCODE(0x01, 0x7F), in, len, out, len, NULL, NULL, NULL) != 0) {
            fprintf(stderr, "  时延测试（%u 字节）第 %u 次 ioctl 失败\n", len, i);
            goto done;
        }
        t1 = now_ns();
        lat[i] = t1 - t0;
        total_ns += lat[i];
        if (verbose)
            printf("    [%4u] %6.1f µs\n", i, (double)lat[i] / 1000.0);
    }

    qsort(lat, (size_t)n, sizeof(uint64_t), cmp_u64);
    printf("  时延（%u 字节，%d 次）：min=%.1fµs  p50=%.1fµs  p99=%.1fµs  max=%.1fµs  avg=%.1fµs\n",
           len, n,
           (double)lat[0] / 1000.0,
           (double)lat[n / 2] / 1000.0,
           (double)lat[(int)(n * 0.99)] / 1000.0,
           (double)lat[n - 1] / 1000.0,
           (double)(total_ns / (uint64_t)n) / 1000.0);

    printf("  吞吐（%u 字节）：%.1f 次/秒  %.1f MB/s\n",
           len,
           (double)n / ((double)total_ns / 1e9),
           (double)n * len / ((double)total_ns / 1e9) / 1e6);

done:
    free(in); free(out); free(lat);
}

/* ---------------------------------------------------------------- 错误路径测试 */

static int test_errors(int fd)
{
    uint8_t buf[64];
    uint32_t status = 0;
    int ok = 1;

    /* 超长输入 → 长度错（YPQC_ERR_LENGTH） */
    if (do_ioctl(fd, YPQC_OPCODE(0x01, 0x7F), buf, YPQC_BUFFER_MAX + 1, buf, 64, NULL, NULL, &status) == 0) {
        uint8_t code = YPQC_STATUS_CODE(status);
        if (code != YPQC_ERR_LENGTH) {
            fprintf(stderr, "  超长输入：期望错误码 0x%02x，得到 0x%02x\n",
                    YPQC_ERR_LENGTH, code);
            ok = 0;
        } else {
            printf("  超长输入：正确返回 ERR_LENGTH\n");
        }
    }

    /* 未知算法号 → 算法错（YPQC_ERR_ALGORITHM） */
    if (do_ioctl(fd, YPQC_OPCODE(0x01, 0x05), buf, 64, buf, 64, NULL, NULL, &status) == 0) {
        uint8_t code = YPQC_STATUS_CODE(status);
        if (code != YPQC_ERR_ALGORITHM) {
            fprintf(stderr, "  未知算法：期望错误码 0x%02x，得到 0x%02x\n",
                    YPQC_ERR_ALGORITHM, code);
            ok = 0;
        } else {
            printf("  未知算法：正确返回 ERR_ALGORITHM\n");
        }
    }

    return ok;
}

/* ---------------------------------------------------------------- main */

int main(int argc, char *argv[])
{
    const char *devpath = YPQC_DEVICE_PATH;
    uint32_t len = 64;
    int n = 1000, verbose = 0, fd, opt, failures = 0;
    static const uint32_t loopback_lengths[] = { 0, 1, 64, 512, 4096, 8192 };
    size_t i;

    while ((opt = getopt(argc, argv, "d:l:n:v")) != -1) {
        switch (opt) {
        case 'd': devpath  = optarg; break;
        case 'l': len      = (uint32_t)atoi(optarg); break;
        case 'n': n        = atoi(optarg); break;
        case 'v': verbose  = 1; break;
        default:
            fprintf(stderr, "用法：%s [-d 设备] [-l 字节] [-n 次数] [-v]\n", argv[0]);
            return 1;
        }
    }

    fd = open(devpath, O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        fprintf(stderr, "无法打开 %s：%s\n", devpath, strerror(errno));
        fprintf(stderr, "请确认 yuannic.ko 已加载且 NM100-A 卡已识别引擎镜像。\n");
        return 1;
    }
    printf("设备：%s\n\n", devpath);

    /* 1. 回环正确性（固定长度） */
    printf("=== 回环正确性 ===\n");
    for (i = 0; i < sizeof(loopback_lengths) / sizeof(loopback_lengths[0]); i++) {
        if (!test_loopback(fd, loopback_lengths[i], verbose))
            failures++;
    }
    if (len > 0 && len != 64 && len != 512 && len != 4096 && len != 8192) {
        if (!test_loopback(fd, len, verbose))
            failures++;
    }

    /* 2. 错误路径 */
    printf("\n=== 错误路径 ===\n");
    if (!test_errors(fd))
        failures++;

    /* 3. 时延和吞吐（指定长度） */
    printf("\n=== 时延 / 吞吐（-l %u，-n %d）===\n", len, n);
    test_latency(fd, len, n, verbose);

    /* 4. 多长度对比 */
    if (!verbose) {
        printf("\n=== 多长度扫描 ===\n");
        for (i = 1; i < sizeof(loopback_lengths) / sizeof(loopback_lengths[0]); i++)
            test_latency(fd, loopback_lengths[i], n / 10 < 100 ? 100 : n / 10, 0);
    }

    close(fd);
    printf("\n%s\n", failures ? "FAIL（有测试未通过）" : "PASS");
    return failures ? 1 : 0;
}
