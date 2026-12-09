/*
 * 后端：把 ML-KEM 运算交给软件设备模拟器或 /dev/yuanpqc，失败时回退到默认 provider
 *
 * 请求格式和硬件一致（include/device_request.h）：
 *   keygen  d‖z → ek‖dk     encaps  ek‖m → c‖K     decaps  dk‖c → K
 * 随机数（d、z、m）都由调用方从主机 DRBG 取好再传进来，后端只做确定性运算，
 * 所以回退到默认 provider（keygen 用 seed 参数、encaps 用 ikme 参数）得到的结果和后端逐位一致。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <openssl/core_names.h>
#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/params.h>
#include <openssl/proverr.h>
#include "device_request.h"
#include "device_simulator.h"
#include "provider_internal.h"

#define DEVICE_RETRY_NS  1000000000ull     /* 设备打不开时，1 秒内不再重试 open() */

const char *backend_name(enum backend_kind kind)
{
    return kind == BACKEND_SIMULATOR ? "simulator" : "device";
}

static uint64_t monotonic_ns(void)
{
    struct timespec ts;

    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

/* ---------- /dev/yuanpqc ---------- */

/*
 * 取本进程的设备句柄。快速路径不加锁；第一次使用、fork 之后（pid 变了）或重试时间到了才加锁打开。
 * fork 出的子进程不沿用父进程的句柄（研究文档 §5.2 fork 安全）。
 */
static int device_handle(struct provider_ctx *ctx)
{
    pid_t pid = getpid();
    int fd;

    if (__atomic_load_n(&ctx->device_pid, __ATOMIC_ACQUIRE) == pid) {
        fd = __atomic_load_n(&ctx->device_fd, __ATOMIC_RELAXED);
        if (fd >= 0 || monotonic_ns() < __atomic_load_n(&ctx->device_retry_ns, __ATOMIC_RELAXED))
            return fd;
    }
    if (!CRYPTO_THREAD_write_lock(ctx->lock))
        return -1;
    if (ctx->device_pid != pid) {
        if (ctx->device_fd >= 0)
            close(ctx->device_fd);      /* 从父进程继承来的，只关本进程这一份 */
        ctx->device_fd = -1;
        ctx->device_retry_ns = 0;
    }
    if (ctx->device_fd < 0 && monotonic_ns() >= ctx->device_retry_ns) {
        fd = open(ctx->device_path, O_RDWR | O_CLOEXEC);
        __atomic_store_n(&ctx->device_fd, fd, __ATOMIC_RELAXED);
        if (fd < 0)
            __atomic_store_n(&ctx->device_retry_ns, monotonic_ns() + DEVICE_RETRY_NS, __ATOMIC_RELAXED);
    }
    fd = ctx->device_fd;
    __atomic_store_n(&ctx->device_pid, pid, __ATOMIC_RELEASE);
    CRYPTO_THREAD_unlock(ctx->lock);
    return fd;
}

void device_close(struct provider_ctx *ctx)
{
    if (ctx->device_fd >= 0)
        close(ctx->device_fd);
    ctx->device_fd = -1;
    ctx->device_probed = 0;
    memset(ctx->device_cap, 0, sizeof(ctx->device_cap));
}

/*
 * device_probe - 首次打开设备后探测 CAPABILITY 并跑回环自检。
 *
 * 读 BAR2 0x040~0x04C（通过 YPQC_IOCTL_EXECUTE 间接访问）：S1-4 PIO 路径无法直接
 * mmap BAR2，所以用 OPCODE_LOOPBACK 请求验证通路是否正常，同时把算法号 0x7F 对应的位
 * 检查一下（bit 127 在 cap[3] 的 bit 31）。真正的 CAPABILITY 寄存器读取需要 BAR2 mmap
 * 或专门的 ioctl，待 S2 建环接口就绪后补充；目前先通过 loopback 自检来验证引擎可用性。
 *
 * 自检通过则 ctx->device_cap[3] |= (1u << 31)（设置回环算法位），表示引擎可用。
 * 返回 0 = 探测成功（引擎可用），-1 = 探测失败（引擎不可用，回退软件）。
 */
static int device_probe(struct provider_ctx *ctx)
{
    static const uint8_t loopback_in[8] = { 0x59, 0x50, 0x51, 0x43, 0x01, 0x02, 0x03, 0x04 };
    uint8_t loopback_out[8];
    struct ypqc_request req;
    int fd = ctx->device_fd;
    size_t i;

    if (ctx->device_probed)
        return 0;

    memset(&req, 0, sizeof(req));
    req.opcode  = YPQC_OPCODE(0x01, 0x7F);     /* 回环：op=0x01、alg=0x7F → OPCODE=0x7F01（与 RTL/仿真一致） */
    req.in_len  = sizeof(loopback_in);
    req.out_len = sizeof(loopback_out);
    req.in_ptr  = (uint64_t)(uintptr_t)loopback_in;
    req.out_ptr = (uint64_t)(uintptr_t)loopback_out;

    if (ioctl(fd, YPQC_IOCTL_EXECUTE, &req) != 0)
        goto fail;
    if (YPQC_STATUS_CODE(req.status) != YPQC_ERR_NONE)
        goto fail;
    if (req.out_len != sizeof(loopback_in))
        goto fail;
    for (i = 0; i < sizeof(loopback_in); i++) {
        if (loopback_out[i] != loopback_in[i])
            goto fail;
    }

    /*
     * 自检通过：标记回环算法位（bit 127 = cap[3] bit 31）。
     * S2 阶段会通过 BAR2 mmap 读真实的 CAPABILITY 寄存器（0x040~0x04C），届时覆盖此值。
     */
    ctx->device_cap[3] = (1u << 31);
    ctx->device_probed = 1;
    return 0;

fail:
    /*
     * 探测失败（镜像没有引擎 / 引擎时钟不在 / 通路坏）：节流 1 秒，期间所有请求
     * 直接回退软件。关掉 fd，让 device_handle 重新走打开路径（retry 窗口也拦住 open）。
     */
    close(ctx->device_fd);
    ctx->device_fd = -1;
    __atomic_store_n(&ctx->device_retry_ns, monotonic_ns() + DEVICE_RETRY_NS, __ATOMIC_RELAXED);
    return -1;
}

static uint32_t device_execute(struct provider_ctx *ctx, uint32_t opcode, const uint8_t *in, size_t in_len,
                               uint8_t *out, size_t out_cap, size_t *out_len)
{
    struct ypqc_request req;
    int fd = device_handle(ctx);

    *out_len = 0;
    if (fd < 0)
        return YPQC_ERR_UNAVAILABLE;

    /* 首次使用时探测引擎：回环自检失败则视为引擎不可用 */
    if (!ctx->device_probed && device_probe(ctx) != 0)
        return YPQC_ERR_UNAVAILABLE;

    memset(&req, 0, sizeof(req));
    req.opcode = opcode;
    req.in_len = (uint32_t)in_len;
    req.out_len = (uint32_t)out_cap;
    req.in_ptr = (uint64_t)(uintptr_t)in;
    req.out_ptr = (uint64_t)(uintptr_t)out;
    if (ioctl(fd, YPQC_IOCTL_EXECUTE, &req) != 0)
        return errno == EBUSY || errno == EAGAIN ? YPQC_ERR_BUSY : YPQC_ERR_UNAVAILABLE;
    if (YPQC_STATUS_CODE(req.status) != YPQC_ERR_NONE)
        return YPQC_STATUS_CODE(req.status);
    if (req.out_len > out_cap)
        return YPQC_ERR_INTERNAL;
    *out_len = req.out_len;
    return YPQC_ERR_NONE;
}

/* 执行一条请求，输出长度必须正好是 want */
static uint32_t backend_execute(struct provider_ctx *ctx, unsigned int op, const struct kem_params *p,
                                const uint8_t *in, size_t in_len, uint8_t *out, size_t want)
{
    uint32_t opcode = YPQC_OPCODE(op, p->alg), err;
    size_t got = 0;

    if (ctx->backend == BACKEND_SIMULATOR) {
        err = device_simulate(opcode, in, in_len, out, want, &got, NULL);
    } else {
        /*
         * 检查 CAPABILITY 位图：alg 编号对应位图里的第 alg 位（bit 0 = alg 0x00）。
         * device_cap 在 device_probe() 里填充，位图中只有算法 0x7F（bit 127 = cap[3] bit 31）
         * 是通过回环自检确认的；S2 阶段会读真实 CAPABILITY 寄存器（0x040~0x04C），届时覆盖。
         * 探测前（device_probed == 0）cap 全为 0 → 走 device_execute（由它负责触发 probe）。
         * 探测后若算法不在 cap 里 → 直接返回 YPQC_ERR_ALG，触发软件回退。
         */
        if (ctx->device_probed) {
            uint8_t alg = (uint8_t)(opcode >> 8);
            uint8_t word = alg / 32;
            uint8_t bit  = alg % 32;

            if (word < 4 && !(ctx->device_cap[word] & (1u << bit)))
                return YPQC_ERR_ALGORITHM;
        }
        err = device_execute(ctx, opcode, in, in_len, out, want, &got);
    }
    if (err == YPQC_ERR_NONE && got != want)
        err = YPQC_ERR_INTERNAL;
    if (err != YPQC_ERR_NONE)
        OPENSSL_cleanse(out, want);     /* 不能留下部分结果 */
    return err;
}

/* ---------- 软件回退（默认 provider，经子库上下文） ---------- */

static EVP_PKEY *software_key(struct provider_ctx *ctx, const struct kem_params *p,
                              const char *param, const uint8_t *data, size_t len)
{
    EVP_PKEY_CTX *pctx = EVP_PKEY_CTX_new_from_name(ctx->libctx, p->name, ctx->fallback_properties);
    EVP_PKEY *pkey = NULL;
    OSSL_PARAM params[2];

    params[0] = OSSL_PARAM_construct_octet_string(param, (void *)data, len);
    params[1] = OSSL_PARAM_construct_end();
    if (pctx == NULL || EVP_PKEY_fromdata_init(pctx) <= 0
        || EVP_PKEY_fromdata(pctx, &pkey, EVP_PKEY_KEYPAIR, params) <= 0)
        pkey = NULL;
    EVP_PKEY_CTX_free(pctx);
    return pkey;
}

static int software_keygen(struct provider_ctx *ctx, const struct kem_params *p, const uint8_t seed[64],
                           uint8_t *ek, uint8_t *dk)
{
    EVP_PKEY_CTX *pctx = EVP_PKEY_CTX_new_from_name(ctx->libctx, p->name, ctx->fallback_properties);
    EVP_PKEY *pkey = NULL;
    OSSL_PARAM params[2];
    size_t ek_len = 0, dk_len = 0;
    int ok;

    params[0] = OSSL_PARAM_construct_octet_string(OSSL_PKEY_PARAM_ML_KEM_SEED, (void *)seed, 64);
    params[1] = OSSL_PARAM_construct_end();
    ok = pctx != NULL && EVP_PKEY_keygen_init(pctx) > 0 && EVP_PKEY_CTX_set_params(pctx, params) > 0
         && EVP_PKEY_generate(pctx, &pkey) > 0
         && EVP_PKEY_get_octet_string_param(pkey, OSSL_PKEY_PARAM_PUB_KEY, ek, p->ek_bytes, &ek_len)
         && EVP_PKEY_get_octet_string_param(pkey, OSSL_PKEY_PARAM_PRIV_KEY, dk, p->dk_bytes, &dk_len)
         && ek_len == p->ek_bytes && dk_len == p->dk_bytes;
    EVP_PKEY_free(pkey);
    EVP_PKEY_CTX_free(pctx);
    return ok;
}

static int software_encaps(struct provider_ctx *ctx, const struct kem_params *p, const uint8_t *ek,
                           const uint8_t m[32], uint8_t *c, uint8_t K[32])
{
    EVP_PKEY *pkey = software_key(ctx, p, OSSL_PKEY_PARAM_PUB_KEY, ek, p->ek_bytes);
    EVP_PKEY_CTX *kctx = pkey == NULL ? NULL : EVP_PKEY_CTX_new_from_pkey(ctx->libctx, pkey,
                                                                          ctx->fallback_properties);
    OSSL_PARAM params[2];
    size_t c_len = p->ct_bytes, k_len = 32;
    int ok;

    params[0] = OSSL_PARAM_construct_octet_string(OSSL_KEM_PARAM_IKME, (void *)m, 32);
    params[1] = OSSL_PARAM_construct_end();
    ok = kctx != NULL && EVP_PKEY_encapsulate_init(kctx, params) > 0
         && EVP_PKEY_encapsulate(kctx, c, &c_len, K, &k_len) > 0
         && c_len == p->ct_bytes && k_len == 32;
    EVP_PKEY_CTX_free(kctx);
    EVP_PKEY_free(pkey);
    return ok;
}

/* 注意：默认 provider 导入私钥时会做一次配对测试（多一次封装 + 解封），回退路径比正常慢约 3 倍 */
static int software_decaps(struct provider_ctx *ctx, const struct kem_params *p, const uint8_t *dk,
                           const uint8_t *c, uint8_t K[32])
{
    EVP_PKEY *pkey = software_key(ctx, p, OSSL_PKEY_PARAM_PRIV_KEY, dk, p->dk_bytes);
    EVP_PKEY_CTX *kctx = pkey == NULL ? NULL : EVP_PKEY_CTX_new_from_pkey(ctx->libctx, pkey,
                                                                          ctx->fallback_properties);
    size_t k_len = 32;
    int ok;

    ok = kctx != NULL && EVP_PKEY_decapsulate_init(kctx, NULL) > 0
         && EVP_PKEY_decapsulate(kctx, K, &k_len, c, p->ct_bytes) > 0 && k_len == 32;
    EVP_PKEY_CTX_free(kctx);
    EVP_PKEY_free(pkey);
    return ok;
}

/* ---------- 对外接口 ---------- */

/* 后端失败后的统一处理：允许回退就调 soft() 用默认 provider 重算，并记账 */
static int conclude(struct provider_ctx *ctx, uint32_t err, enum counter_id done, int (*soft)(void *),
                    void *arg)
{
    if (err == YPQC_ERR_NONE) {
        counter_add(ctx, done);
        return 1;
    }
    if (ctx->fallback && soft(arg)) {
        counter_add(ctx, COUNTER_FALLBACK);
        return 1;
    }
    counter_add(ctx, COUNTER_FAILURE);
    ERR_raise_data(ERR_LIB_PROV, PROV_R_FAILED_DURING_DERIVATION,
                   "yuanpqc: %s backend error 0x%02x%s", backend_name(ctx->backend), err,
                   ctx->fallback ? ", software fallback failed" : ", fallback disabled");
    return 0;
}

struct keygen_args {
    struct provider_ctx *ctx;
    const struct kem_params *p;
    const uint8_t *seed;
    uint8_t *ek, *dk;
};

static int keygen_soft(void *v)
{
    struct keygen_args *a = v;

    return software_keygen(a->ctx, a->p, a->seed, a->ek, a->dk);
}

int engine_keygen(struct provider_ctx *ctx, const struct kem_params *p, const uint8_t seed[64],
                  uint8_t *ek, uint8_t *dk)
{
    uint8_t out[KEM_MAX_EK_BYTES + KEM_MAX_DK_BYTES];
    struct keygen_args a = { ctx, p, seed, ek, dk };
    uint32_t err = backend_execute(ctx, YPQC_OP_KEYGEN, p, seed, YPQC_ML_KEM_SEED_BYTES, out,
                                   p->ek_bytes + p->dk_bytes);

    if (err == YPQC_ERR_NONE) {
        memcpy(ek, out, p->ek_bytes);
        memcpy(dk, out + p->ek_bytes, p->dk_bytes);
    }
    OPENSSL_cleanse(out, sizeof(out));
    return conclude(ctx, err, COUNTER_KEYGEN, keygen_soft, &a);
}

struct encaps_args {
    struct provider_ctx *ctx;
    const struct kem_params *p;
    const uint8_t *ek, *m;
    uint8_t *c, *K;
};

static int encaps_soft(void *v)
{
    struct encaps_args *a = v;

    return software_encaps(a->ctx, a->p, a->ek, a->m, a->c, a->K);
}

int engine_encaps(struct provider_ctx *ctx, const struct kem_params *p, const uint8_t *ek,
                  const uint8_t m[32], uint8_t *c, uint8_t K[32])
{
    uint8_t in[KEM_MAX_EK_BYTES + 32], out[KEM_MAX_CT_BYTES + 32];
    struct encaps_args a = { ctx, p, ek, m, c, K };
    uint32_t err;

    memcpy(in, ek, p->ek_bytes);
    memcpy(in + p->ek_bytes, m, 32);
    err = backend_execute(ctx, YPQC_OP_ENCAPS, p, in, p->ek_bytes + 32, out, p->ct_bytes + 32);
    if (err == YPQC_ERR_NONE) {
        memcpy(c, out, p->ct_bytes);
        memcpy(K, out + p->ct_bytes, 32);
    }
    OPENSSL_cleanse(in + p->ek_bytes, 32);
    OPENSSL_cleanse(out, sizeof(out));
    return conclude(ctx, err, COUNTER_ENCAPS, encaps_soft, &a);
}

struct decaps_args {
    struct provider_ctx *ctx;
    const struct kem_params *p;
    const uint8_t *dk, *c;
    uint8_t *K;
};

static int decaps_soft(void *v)
{
    struct decaps_args *a = v;

    return software_decaps(a->ctx, a->p, a->dk, a->c, a->K);
}

int engine_decaps(struct provider_ctx *ctx, const struct kem_params *p, const uint8_t *dk,
                  const uint8_t *c, uint8_t K[32])
{
    uint8_t in[KEM_MAX_DK_BYTES + KEM_MAX_CT_BYTES];
    struct decaps_args a = { ctx, p, dk, c, K };
    uint32_t err;

    memcpy(in, dk, p->dk_bytes);
    memcpy(in + p->dk_bytes, c, p->ct_bytes);
    err = backend_execute(ctx, YPQC_OP_DECAPS, p, in, p->dk_bytes + p->ct_bytes, K, 32);
    OPENSSL_cleanse(in, p->dk_bytes);
    return conclude(ctx, err, COUNTER_DECAPS, decaps_soft, &a);
}
