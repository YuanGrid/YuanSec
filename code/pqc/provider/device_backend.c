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
#include <limits.h>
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
#include <openssl/rand.h>
#include "device_request.h"
#include "device_simulator.h"
#include "elliptic_curve.h"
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
 * 每线程一个设备句柄。内核在 open 时轮转分配一条 lane，同一进程的多个线程各开各的 fd
 * 就各占一条 lane，提交 / 轮询全在自己的 lane 上，热路径无锁、无系统调用竞争。
 * 用线程局部存储：OpenSSL 会在线程池里并发调 provider，句柄必须跟线程走。
 *
 * 注意 fd 是进程级的：线程退出时它仍留在进程的 fd 表里（内核只在 close 时才释放），
 * 所以不会有线程间串用的问题，只是要等进程退出才回收。线程数稳定的服务（nginx worker）
 * 不受影响；线程频繁创建销毁的场景下 fd 会攒到进程退出，这是已知的取舍。
 */
static __thread int tls_fd = -1;
static __thread pid_t tls_pid = 0;
static __thread int tls_probed = 0;
static __thread uint32_t tls_cap[4];
static __thread uint32_t tls_lanes = YPQC_MAX_LANES;     /* 镜像实际 lane 数（GET_INFO 读回） */
static __thread uint32_t tls_lane_buf = YPQC_LANE_BUF_BYTES;

static int device_open_one(struct provider_ctx *ctx)
{
    int fd;

    if (monotonic_ns() < __atomic_load_n(&ctx->device_retry_ns, __ATOMIC_RELAXED))
        return -1;
    fd = open(ctx->device_path, O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        /* 打不开：节流，期间所有请求直接回退软件 */
        __atomic_store_n(&ctx->device_retry_ns, monotonic_ns() + DEVICE_RETRY_NS, __ATOMIC_RELAXED);
        return -1;
    }
    tls_pid = getpid();
    return fd;
}

/*
 * 取本线程的设备句柄。快速路径一个 TLS 判断就返回；
 * fork 之后（pid 变了）本线程的句柄作废，重新打开（研究文档 §5.2 fork 安全）。
 */
static int device_handle(struct provider_ctx *ctx)
{
    pid_t pid = getpid();

    if (tls_pid == pid && tls_fd >= 0)
        return tls_fd;
    if (tls_fd >= 0) {
        close(tls_fd);              /* 从父进程继承来的，只关本线程这一份 */
        tls_fd = -1;
    }
    tls_fd = device_open_one(ctx);
    return tls_fd;
}

void device_close(struct provider_ctx *ctx)
{
    (void)ctx;
    if (tls_fd >= 0)
        close(tls_fd);
    tls_fd = -1;
    tls_pid = 0;
    tls_probed = 0;
    tls_lanes = YPQC_MAX_LANES;
    tls_lane_buf = YPQC_LANE_BUF_BYTES;
    memset(tls_cap, 0, sizeof(tls_cap));
    ctx->device_fd = -1;
    ctx->device_probed = 0;
    memset(ctx->device_cap, 0, sizeof(ctx->device_cap));
}

/*
 * device_probe - 本线程首次打开设备后跑回环自检。
 *
 * 用 OPCODE_LOOPBACK 请求验证通路是否正常（内核侧在 open 时已按 lane 分配，回环落在本线程那条 lane 上）。
 * 真正的 CAPABILITY 寄存器读取（BAR2 0x040~0x04C）需要直接 mmap BAR2，待 S2 建环接口就绪后补充；
 * 目前只把算法号 0x7F 对应的位（bit 127 = cap[3] bit 31）标记为可用。
 *
 * 自检通过则 tls_cap[3] |= (1u << 31)，表示引擎可用；结果按线程缓存（tls_probed）。
 * 返回 0 = 探测成功（引擎可用），-1 = 探测失败（引擎不可用，回退软件）。
 */
static int device_probe(struct provider_ctx *ctx)
{
    static const uint8_t loopback_in[8] = { 0x59, 0x50, 0x51, 0x43, 0x01, 0x02, 0x03, 0x04 };
    uint8_t loopback_out[8];
    struct ypqc_request req;
    int fd = tls_fd;
    size_t i;

    if (tls_probed)
        return 0;

    memset(&req, 0, sizeof(req));
    req.opcode  = YPQC_OPCODE(YPQC_OP_ECHO, YPQC_ALG_LOOPBACK);     /* 回环：op=0x01、alg=0x7F → OPCODE=0x7F01（与 RTL/仿真一致） */
    req.in_len  = sizeof(loopback_in);
    req.out_len = sizeof(loopback_out);
    req.lane    = YPQC_LANE_AUTO;                                  /* 用本线程 fd 分到的 lane */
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
     * 自检通过：读真实的 CAPABILITY（YPQC_IOCTL_GET_INFO，BAR2 0x040~0x04C 的 128 位位图）。
     * 读不到就退回只标记回环位（bit 127 = cap[3] bit 31），保证至少能走回环。
     */
    {
        struct ypqc_info info;

        memset(&info, 0, sizeof(info));
        if (ioctl(fd, YPQC_IOCTL_GET_INFO, &info) == 0 && info.id == YPQC_ENGINE_ID) {
            memcpy(tls_cap, info.capability, sizeof(tls_cap));
            tls_lanes = info.lanes;
            tls_lane_buf = info.lane_buf_bytes;
        } else {
            tls_cap[3] = (1u << 31);
        }
    }
    tls_probed = 1;
    ctx->device_probed = 1;
    memcpy(ctx->device_cap, tls_cap, sizeof(tls_cap));
    return 0;

fail:
    /*
     * 探测失败（镜像没有引擎 / 引擎时钟不在 / 通路坏）：节流 1 秒，期间所有请求
     * 直接回退软件。关掉本线程的 fd，下一次请求重新走打开路径。
     */
    if (tls_fd >= 0)
        close(tls_fd);
    tls_fd = -1;
    tls_pid = 0;
    __atomic_store_n(&ctx->device_retry_ns, monotonic_ns() + DEVICE_RETRY_NS, __ATOMIC_RELAXED);
    return -1;
}

static uint32_t device_execute(struct provider_ctx *ctx, uint32_t opcode, const uint8_t *in, size_t in_len,
                               uint8_t *out, size_t out_cap, size_t *out_len)
{
    struct ypqc_request req;
    int fd;

    *out_len = 0;
    if (in_len > tls_lane_buf || out_cap > tls_lane_buf)
        return YPQC_ERR_LENGTH;     /* lane 缓冲放不下（ML-DSA 的长 sk），交给软件 */

    fd = device_handle(ctx);
    if (fd < 0)
        return YPQC_ERR_UNAVAILABLE;

    /* 本线程首次使用：回环自检 */
    if (!tls_probed && device_probe(ctx) != 0)
        return YPQC_ERR_UNAVAILABLE;

    memset(&req, 0, sizeof(req));
    req.opcode = opcode;
    req.in_len = (uint32_t)in_len;
    req.out_len = (uint32_t)out_cap;
    req.lane = YPQC_LANE_AUTO;      /* 本线程 fd 分到的 lane */
    req.in_ptr = (uint64_t)(uintptr_t)in;
    req.out_ptr = (uint64_t)(uintptr_t)out;
    /* device_wait = irq 时走中断等待；内核不支持（没有完成向量）自动退回轮询并记住 */
    if (__atomic_load_n(&ctx->device_irq_wait, __ATOMIC_RELAXED)
        && ioctl(fd, YPQC_IOCTL_EXECUTE_WAIT, &req) == 0)
        goto executed;
    if (ctx->device_irq_wait && errno == EOPNOTSUPP)
        __atomic_store_n(&ctx->device_irq_wait, 0, __ATOMIC_RELAXED);
    if (ioctl(fd, YPQC_IOCTL_EXECUTE, &req) != 0)
        return errno == EINVAL ? YPQC_ERR_LENGTH
             : (errno == EBUSY || errno == EAGAIN) ? YPQC_ERR_BUSY : YPQC_ERR_UNAVAILABLE;
executed:
    if (YPQC_STATUS_CODE(req.status) != YPQC_ERR_NONE)
        return YPQC_STATUS_CODE(req.status);
    if (req.out_len > out_cap)
        return YPQC_ERR_INTERNAL;
    *out_len = req.out_len;
    return YPQC_ERR_NONE;
}

/* 模拟器后端的人为时延（YUANQ_C_SIM_DELAY_US / sim_delay_us），只用于开发和测试异步通路 */
static void simulator_delay(struct provider_ctx *ctx)
{
    struct timespec req, rem;

    if (ctx->sim_delay_us == 0)
        return;
    req.tv_sec = (time_t)(ctx->sim_delay_us / 1000000);
    req.tv_nsec = (long)((ctx->sim_delay_us % 1000000) * 1000);
    while (nanosleep(&req, &rem) != 0 && errno == EINTR)
        req = rem;
}

/* 同步执行一条后端请求（模拟器 / 设备），不检查 CAPABILITY、不做回退。
 * 异步路径在工作线程里调它；同步路径在调用线程里直接调。 */
uint32_t backend_dispatch_sync(struct provider_ctx *ctx, uint32_t opcode, const uint8_t *in, size_t in_len,
                               uint8_t *out, size_t out_cap, size_t *out_len)
{
    if (ctx->backend == BACKEND_SIMULATOR) {
        simulator_delay(ctx);
        return device_simulate(opcode, in, in_len, out, out_cap, out_len, NULL);
    }
    return device_execute(ctx, opcode, in, in_len, out, out_cap, out_len);
}

/* 执行一条请求，输出长度必须正好是 want（ML-KEM / ML-DSA / SM2 / SM4 共用） */
static uint32_t backend_execute(struct provider_ctx *ctx, unsigned int op, unsigned int alg,
                                const uint8_t *in, size_t in_len, uint8_t *out, size_t want)
{
    uint32_t opcode = YPQC_OPCODE(op, alg), err;
    size_t got = 0;

    if (ctx->backend != BACKEND_SIMULATOR) {
        /*
         * 检查 CAPABILITY 位图（本线程缓存的 tls_cap）：alg 编号对应第 alg 位（bit 0 = alg 0x00）。
         * 位图里目前只有回环算法 0x7F（bit 127 = tls_cap[3] bit 31）是自检确认过的；
         * 未探测（tls_probed == 0）时先放行，由 device_execute 触发 probe。
         * 探测后若算法不在位图里 → 直接返回 YPQC_ERR_ALGORITHM，触发软件回退。
         */
        if (tls_probed) {
            uint8_t bit_alg = (uint8_t)(opcode >> 8);
            uint8_t word = bit_alg / 32;
            uint8_t bit  = bit_alg % 32;

            if (word < 4 && !(tls_cap[word] & (1u << bit)))
                return YPQC_ERR_ALGORITHM;
        }
    }
    if (async_backend_run(ctx, opcode, in, in_len, out, want, &got, &err)) {
        /* 已由异步工作线程完成 */
    } else {
        err = backend_dispatch_sync(ctx, opcode, in, in_len, out, want, &got);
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
    uint32_t err = backend_execute(ctx, YPQC_OP_KEYGEN, p->alg, seed, YPQC_ML_KEM_SEED_BYTES, out,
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
    err = backend_execute(ctx, YPQC_OP_ENCAPS, p->alg, in, p->ek_bytes + 32, out, p->ct_bytes + 32);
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
    err = backend_execute(ctx, YPQC_OP_DECAPS, p->alg, in, p->dk_bytes + p->ct_bytes, K, 32);
    OPENSSL_cleanse(in, p->dk_bytes);
    return conclude(ctx, err, COUNTER_DECAPS, decaps_soft, &a);
}

/* ---------- ML-DSA ---------- */

/* 软件回退：默认 provider 的 ML-DSA，同样只做确定性内部函数（seed / μ + test-entropy） */
static EVP_PKEY *software_dsa_key(struct provider_ctx *ctx, const struct dsa_params *p, int priv,
                                  const uint8_t *data, size_t len)
{
    EVP_PKEY_CTX *pctx = EVP_PKEY_CTX_new_from_name(ctx->libctx, p->name, ctx->fallback_properties);
    EVP_PKEY *pkey = NULL;
    OSSL_PARAM params[2];

    params[0] = OSSL_PARAM_construct_octet_string(priv ? OSSL_PKEY_PARAM_PRIV_KEY : OSSL_PKEY_PARAM_PUB_KEY,
                                                  (void *)data, len);
    params[1] = OSSL_PARAM_construct_end();
    if (pctx == NULL || EVP_PKEY_fromdata_init(pctx) <= 0
        || EVP_PKEY_fromdata(pctx, &pkey, EVP_PKEY_KEYPAIR, params) <= 0)
        pkey = NULL;
    EVP_PKEY_CTX_free(pctx);
    return pkey;
}

static int software_dsa_keygen(struct provider_ctx *ctx, const struct dsa_params *p, const uint8_t seed[32],
                               uint8_t *pk, uint8_t *sk)
{
    EVP_PKEY_CTX *pctx = EVP_PKEY_CTX_new_from_name(ctx->libctx, p->name, ctx->fallback_properties);
    EVP_PKEY *pkey = NULL;
    OSSL_PARAM params[2];
    size_t pk_len = 0, sk_len = 0;
    int ok;

    params[0] = OSSL_PARAM_construct_octet_string(OSSL_PKEY_PARAM_ML_DSA_SEED, (void *)seed, 32);
    params[1] = OSSL_PARAM_construct_end();
    ok = pctx != NULL && EVP_PKEY_keygen_init(pctx) > 0 && EVP_PKEY_CTX_set_params(pctx, params) > 0
         && EVP_PKEY_generate(pctx, &pkey) > 0
         && EVP_PKEY_get_octet_string_param(pkey, OSSL_PKEY_PARAM_PUB_KEY, pk, p->pk_bytes, &pk_len)
         && EVP_PKEY_get_octet_string_param(pkey, OSSL_PKEY_PARAM_PRIV_KEY, sk, p->sk_bytes, &sk_len)
         && pk_len == p->pk_bytes && sk_len == p->sk_bytes;
    EVP_PKEY_free(pkey);
    EVP_PKEY_CTX_free(pctx);
    return ok;
}

/* μ 直通（mu = 1）+ test-entropy = rnd，得到和引擎一样的确定性签名。
 * 默认 provider 没有注册 SIGN_INIT / VERIFY_INIT（只有 sign_message / digest_sign 两条路），
 * 所以走 EVP_DigestSign(md = NULL) —— 和 TLS 1.3 CertificateVerify 同一条路径。 */
static int software_dsa_sign(struct provider_ctx *ctx, const struct dsa_params *p, const uint8_t *sk,
                             const uint8_t mu[64], const uint8_t rnd[32], uint8_t *sig)
{
    EVP_PKEY *pkey = software_dsa_key(ctx, p, 1, sk, p->sk_bytes);
    EVP_MD_CTX *mctx = EVP_MD_CTX_new();
    EVP_PKEY_CTX *sctx = NULL;
    OSSL_PARAM params[3];
    size_t sig_len = p->sig_bytes;
    int mu_flag = 1;
    int ok;

    params[0] = OSSL_PARAM_construct_int(OSSL_SIGNATURE_PARAM_MU, &mu_flag);
    params[1] = OSSL_PARAM_construct_octet_string(OSSL_SIGNATURE_PARAM_TEST_ENTROPY, (void *)rnd, 32);
    params[2] = OSSL_PARAM_construct_end();
    ok = pkey != NULL && mctx != NULL
         && EVP_DigestSignInit_ex(mctx, &sctx, NULL, ctx->libctx, ctx->fallback_properties, pkey, params) > 0
         && EVP_DigestSign(mctx, sig, &sig_len, mu, 64) > 0 && sig_len == p->sig_bytes;
    EVP_MD_CTX_free(mctx);
    EVP_PKEY_free(pkey);
    return ok;
}

static int software_dsa_verify(struct provider_ctx *ctx, const struct dsa_params *p, const uint8_t *pk,
                               const uint8_t mu[64], const uint8_t *sig, int *valid)
{
    EVP_PKEY *pkey = software_dsa_key(ctx, p, 0, pk, p->pk_bytes);
    EVP_MD_CTX *mctx = EVP_MD_CTX_new();
    EVP_PKEY_CTX *sctx = NULL;
    OSSL_PARAM params[2];
    int mu_flag = 1;
    int ret;

    params[0] = OSSL_PARAM_construct_int(OSSL_SIGNATURE_PARAM_MU, &mu_flag);
    params[1] = OSSL_PARAM_construct_end();
    ret = pkey != NULL && mctx != NULL
          && EVP_DigestVerifyInit_ex(mctx, &sctx, NULL, ctx->libctx, ctx->fallback_properties, pkey, params) > 0
          && EVP_DigestVerify(mctx, sig, p->sig_bytes, mu, 64) > 0;
    EVP_MD_CTX_free(mctx);
    EVP_PKEY_free(pkey);
    *valid = ret;
    return 1;
}

struct dsa_args {
    struct provider_ctx *ctx;
    const struct dsa_params *p;
    const uint8_t *a, *b;
    uint8_t *pk, *sk, *sig;
    int *valid;
};

static int dsa_keygen_soft(void *v)
{
    struct dsa_args *a = v;

    return software_dsa_keygen(a->ctx, a->p, a->a, a->pk, a->sk);
}

static int dsa_sign_soft(void *v)
{
    struct dsa_args *a = v;

    return software_dsa_sign(a->ctx, a->p, a->a, a->b, a->b + 64, a->sig);
}

static int dsa_verify_soft(void *v)
{
    struct dsa_args *a = v;

    return software_dsa_verify(a->ctx, a->p, a->a, a->b, a->b + 64, a->valid);
}

int engine_dsa_keygen(struct provider_ctx *ctx, const struct dsa_params *p, const uint8_t seed[32],
                      uint8_t *pk, uint8_t *sk)
{
    uint8_t out[YPQC_ML_DSA_MAX_PUB_BYTES + YPQC_ML_DSA_MAX_PRIV_BYTES];
    struct dsa_args a = { ctx, p, seed, NULL, pk, sk, NULL, NULL };
    uint32_t err = backend_execute(ctx, YPQC_OP_KEYGEN, p->alg, seed, YPQC_ML_DSA_SEED_BYTES, out,
                                   p->pk_bytes + p->sk_bytes);

    if (err == YPQC_ERR_NONE) {
        memcpy(pk, out, p->pk_bytes);
        memcpy(sk, out + p->pk_bytes, p->sk_bytes);
    }
    OPENSSL_cleanse(out, sizeof(out));
    return conclude(ctx, err, COUNTER_KEYGEN, dsa_keygen_soft, &a);
}

static __thread uint8_t dsa_request[YPQC_ML_DSA_MAX_PUB_BYTES + YPQC_ML_DSA_MU_BYTES
                                     + YPQC_ML_DSA_MAX_SIG_BYTES];

int engine_dsa_sign(struct provider_ctx *ctx, const struct dsa_params *p, const uint8_t *sk,
                    const uint8_t mu[64], const uint8_t rnd[32], uint8_t *sig)
{
    uint8_t *in = dsa_request;
    /* 请求串是 sk‖μ‖rnd；回退路径在同一段缓冲上就地取 sk 和 μ‖rnd */
    struct dsa_args a = { ctx, p, in, in + p->sk_bytes, NULL, NULL, sig, NULL };
    size_t in_len = p->sk_bytes + YPQC_ML_DSA_MU_BYTES + YPQC_ML_DSA_RANDOM_BYTES;
    uint32_t err;

    memcpy(in, sk, p->sk_bytes);
    memcpy(in + p->sk_bytes, mu, YPQC_ML_DSA_MU_BYTES);
    memcpy(in + p->sk_bytes + YPQC_ML_DSA_MU_BYTES, rnd, YPQC_ML_DSA_RANDOM_BYTES);
    err = backend_execute(ctx, YPQC_OP_SIGN, p->alg, in, in_len, sig, p->sig_bytes);
    err = conclude(ctx, err, COUNTER_SIGN, dsa_sign_soft, &a);
    OPENSSL_cleanse(in, in_len);
    return err;
}

int engine_dsa_verify(struct provider_ctx *ctx, const struct dsa_params *p, const uint8_t *pk,
                      const uint8_t mu[64], const uint8_t *sig, int *valid)
{
    uint8_t *in = dsa_request;
    uint8_t out[1];
    /* 请求串是 pk‖μ‖σ；回退路径在同一段缓冲上就地取 pk 和 μ‖σ */
    struct dsa_args a = { ctx, p, in, in + p->pk_bytes, NULL, NULL, NULL, valid };
    size_t in_len = p->pk_bytes + YPQC_ML_DSA_MU_BYTES + p->sig_bytes;
    uint32_t err;

    memcpy(in, pk, p->pk_bytes);
    memcpy(in + p->pk_bytes, mu, YPQC_ML_DSA_MU_BYTES);
    memcpy(in + p->pk_bytes + YPQC_ML_DSA_MU_BYTES, sig, p->sig_bytes);
    err = backend_execute(ctx, YPQC_OP_VERIFY, p->alg, in, in_len, out, 1);
    if (err == YPQC_ERR_NONE)
        *valid = out[0] != 0;
    err = conclude(ctx, err, COUNTER_VERIFY, dsa_verify_soft, &a);
    OPENSSL_cleanse(in, in_len);
    return err;
}

/* ---------- SM2（GB/T 32918） ---------- */

/*
 * 签名格式：der = 1 输出 DER 的 ECDSA-SIG-Value（默认 provider、TLS、应用都要这个）；
 * der = 0 输出 r‖s 各 32 字节大端（和引擎请求格式一致，测试和 RTL 向量用）。
 * 回退路径走默认 provider 的 SM2（它自己取 k），所以和引擎的签名值不会逐位相同——
 * 两边 e 相同、都满足 GB/T 32918.2，验签互通。provider_check 按“互验”验这一点。
 */
static int der_from_rs(const uint8_t rs[64], uint8_t *sig, size_t sig_cap, size_t *sig_len)
{
    size_t r = 0, s = 0, rlen, slen, need;
    int rneg, sneg;

    while (r < 32 && rs[r] == 0)
        r++;
    while (s < 32 && rs[32 + s] == 0)
        s++;
    if (r == 32 && s == 32)
        return 0;                       /* r 或 s 为 0：引擎不会给出（RETRY） */
    if (r == 32)
        r = 31;
    if (s == 32)
        s = 31;
    rlen = 32 - r;
    slen = 32 - s;
    rneg = (rs[r] & 0x80) != 0;
    sneg = (rs[32 + s] & 0x80) != 0;
    need = 2 + 2 + rlen + rneg + 2 + slen + sneg;
    if (need > sig_cap)
        return 0;
    sig[0] = 0x30;
    sig[1] = (uint8_t)(need - 2);
    sig[2] = 0x02;
    sig[3] = (uint8_t)(rlen + rneg);
    sig += 4;
    if (rneg)
        *sig++ = 0;
    memcpy(sig, rs + r, rlen);
    sig += rlen;
    *sig++ = 0x02;
    *sig++ = (uint8_t)(slen + sneg);
    if (sneg)
        *sig++ = 0;
    memcpy(sig, rs + 32 + s, slen);
    *sig_len = need;
    return 1;
}

/* 解析 DER 的 ECDSA-SIG-Value（只接受最短编码，r、s 各 1~33 字节） */
static int parse_der_sig(const uint8_t *sig, size_t sig_len, uint8_t rs[64])
{
    size_t i, n;

    if (sig_len < 8 || sig_len > 72 || sig[0] != 0x30 || sig[1] != sig_len - 2)
        return 0;
    i = 2;
    if (sig[i] != 0x02)
        return 0;
    n = sig[i + 1];
    i += 2;
    if (n == 0 || n > 33 || i + n + 2 > sig_len)
        return 0;
    memset(rs, 0, 32);
    if (n == 33) {
        if (sig[i] != 0)
            return 0;
        memcpy(rs, sig + i + 1, 32);
    } else {
        memcpy(rs + 32 - n, sig + i, n);
    }
    i += n;
    if (sig[i] != 0x02)
        return 0;
    n = sig[i + 1];
    i += 2;
    if (n == 0 || n > 33 || i + n != sig_len)
        return 0;
    if (n == 33) {
        if (sig[i] != 0)
            return 0;
        memcpy(rs + 32, sig + i + 1, 32);
    } else {
        memcpy(rs + 64 - n, sig + i, n);
    }
    return 1;
}

/* e 已经含 Z，告诉默认 provider 别再算一遍（sm2-za = "no"），否则它会算 Z‖e */
static OSSL_PARAM *sm2_no_z_params(OSSL_PARAM params[2])
{
    params[0] = OSSL_PARAM_construct_utf8_string(OSSL_PKEY_PARAM_SM2_ZA, (char *)"no", 0);
    params[1] = OSSL_PARAM_construct_end();
    return params;
}

static EVP_PKEY *software_sm2_key(struct provider_ctx *ctx, const struct sm2_key *key, int priv)
{
    EVP_PKEY_CTX *pctx = EVP_PKEY_CTX_new_from_name(ctx->libctx, "SM2", ctx->fallback_properties);
    EVP_PKEY *pkey = NULL;
    uint8_t pub65[65], dbuf[32];
    OSSL_PARAM kp[3];
    int sel;

    pub65[0] = 0x04;
    memcpy(pub65 + 1, key->pub, 64);
    kp[0] = OSSL_PARAM_construct_utf8_string(OSSL_PKEY_PARAM_GROUP_NAME, (char *)"SM2", 0);
    if (priv) {
        /* 默认 provider 的 SM2 只认 BN 类型的 priv，且必须同时给 DOMAIN_PARAMETERS。
         * **OSSL_PARAM_construct_BN 的字节是本机字节序**（crypto/params.c 走 BN_native2bn），
         * 直接塞大端的 d 会得到一把"字节反序"的私钥：签名照样能出，但谁都验不过
         * （2026-12-11 实测：大端私钥签的名默认 provider 和 yuanpqc 都拒绝，
         * native 字节序的通过）。用 BN_bn2nativepad 显式转一次，和主机字节序无关。 */
        BIGNUM *bn = BN_bin2bn(key->d, YPQC_SM2_SCALAR_BYTES, NULL);
        int n = bn == NULL ? -1 : BN_bn2nativepad(bn, dbuf, sizeof(dbuf));

        BN_free(bn);
        if (n <= 0)
            goto err;
        kp[1] = OSSL_PARAM_construct_BN(OSSL_PKEY_PARAM_PRIV_KEY, dbuf, (size_t)n);
        sel = OSSL_KEYMGMT_SELECT_DOMAIN_PARAMETERS | OSSL_KEYMGMT_SELECT_KEYPAIR;
    } else {
        kp[1] = OSSL_PARAM_construct_octet_string(OSSL_PKEY_PARAM_PUB_KEY, pub65, sizeof(pub65));
        sel = OSSL_KEYMGMT_SELECT_DOMAIN_PARAMETERS | OSSL_KEYMGMT_SELECT_PUBLIC_KEY;
    }
    kp[2] = OSSL_PARAM_construct_end();
    if (pctx != NULL && EVP_PKEY_fromdata_init(pctx) > 0
        && EVP_PKEY_fromdata(pctx, &pkey, sel, kp) <= 0)
        pkey = NULL;
err:
    EVP_PKEY_CTX_free(pctx);
    return pkey;
}

static int software_sm2_keygen(struct provider_ctx *ctx, const uint8_t d[32], uint8_t pub[64])
{
    (void)ctx;
    /* GB/T 32918 的 keygen 就是 P = [d]G：直接用参考模型（和硬件逐位一致），
       不需要绕默认 provider 再随机生成一把不配对的钥匙 */
    return sm2_scalar_mul(d, NULL, pub) == YPQC_ERR_NONE;
}

static int software_sm2_sign(struct provider_ctx *ctx, const struct sm2_key *key, const uint8_t e[32],
                             int der, uint8_t *sig, size_t *sig_len)
{
    EVP_PKEY *pkey = software_sm2_key(ctx, key, 1);
    EVP_PKEY_CTX *sctx = pkey == NULL ? NULL : EVP_PKEY_CTX_new_from_pkey(ctx->libctx, pkey,
                                                                          ctx->fallback_properties);
    OSSL_PARAM zparams[2];
    uint8_t der_sig[80], rs[64];
    size_t len = sizeof(der_sig);
    int ok;

    ok = sctx != NULL && EVP_PKEY_sign_init_ex2(sctx, NULL, sm2_no_z_params(zparams)) > 0
         && EVP_PKEY_sign(sctx, der_sig, &len, e, 32) > 0;
    EVP_PKEY_CTX_free(sctx);
    EVP_PKEY_free(pkey);
    if (!ok)
        return 0;
    if (der) {
        memcpy(sig, der_sig, len);
        *sig_len = len;
        return 1;
    }
    if (!parse_der_sig(der_sig, len, rs))
        return 0;
    memcpy(sig, rs, 64);
    *sig_len = 64;
    return 1;
}

static int software_sm2_verify(struct provider_ctx *ctx, const struct sm2_key *key, const uint8_t e[32],
                               const uint8_t *sig, size_t sig_len, int *valid)
{
    EVP_PKEY *pkey = software_sm2_key(ctx, key, 0);
    EVP_PKEY_CTX *sctx = pkey == NULL ? NULL : EVP_PKEY_CTX_new_from_pkey(ctx->libctx, pkey,
                                                                          ctx->fallback_properties);
    OSSL_PARAM zparams[2];
    uint8_t der_sig[80];

    *valid = 0;
    if (pkey == NULL)
        return 0;
    if (sig_len == 64) {
        if (!der_from_rs(sig, der_sig, sizeof(der_sig), &sig_len)) {
            EVP_PKEY_CTX_free(sctx);
            EVP_PKEY_free(pkey);
            return 1;                   /* r、s 全 0：不通过，不是错误 */
        }
        sig = der_sig;
    }
    *valid = sctx != NULL && EVP_PKEY_verify_init_ex2(sctx, NULL, sm2_no_z_params(zparams)) > 0
             && EVP_PKEY_verify(sctx, sig, sig_len, e, 32) > 0;
    EVP_PKEY_CTX_free(sctx);
    EVP_PKEY_free(pkey);
    ERR_clear_error();                  /* 验签不通过不是错误 */
    return 1;
}

/* 标量乘 [k]P：默认 provider 不暴露这个运算，回退用引擎的 C 参考模型（和硬件逐位一致） */
static int software_sm2_scalar_mul(const uint8_t k[32], const uint8_t point[64], uint8_t out[64])
{
    return sm2_scalar_mul(k, point, out) == YPQC_ERR_NONE;
}

/* 点是否在 SM2 曲线上（keymgmt 导入公钥时做，不经过后端：它不花时间，也不该计入计数） */
int sm2_point_valid(const uint8_t point[64])
{
    return ecc_point_check(ECC_CURVE_SM2, point);
}

struct sm2_args {
    struct provider_ctx *ctx;
    const struct sm2_key *key;
    const uint8_t *d, *e, *sig;
    uint8_t *pub, *rs;
    size_t sig_len;
    int der, *valid;
};

static int sm2_keygen_soft(void *v)
{
    struct sm2_args *a = v;

    return software_sm2_keygen(a->ctx, a->d, a->pub);
}

static int sm2_sign_soft(void *v)
{
    struct sm2_args *a = v;

    return software_sm2_sign(a->ctx, a->key, a->e, a->der, a->rs, &a->sig_len);
}

static int sm2_verify_soft(void *v)
{
    struct sm2_args *a = v;

    return software_sm2_verify(a->ctx, a->key, a->e, a->sig, a->sig_len, a->valid);
}

static int sm2_scalar_soft(void *v)
{
    struct sm2_args *a = v;

    return software_sm2_scalar_mul(a->d, a->e, a->rs);
}

int engine_sm2_keygen(struct provider_ctx *ctx, const uint8_t d[32], uint8_t pub[64])
{
    struct sm2_args a = { ctx, NULL, d, NULL, NULL, pub, NULL, 0, 0, NULL };

    /* 请求串就是 32 字节的 d，直接引用调用方的缓冲，不在栈上再留一份 */
    return conclude(ctx, backend_execute(ctx, YPQC_OP_KEYGEN, YPQC_ALG_SM2, d, 32, pub, 64),
                    COUNTER_KEYGEN, sm2_keygen_soft, &a);
}

int engine_sm2_sign(struct provider_ctx *ctx, const struct sm2_key *key, const uint8_t e[32],
                    int der, uint8_t *sig, size_t *sig_len)
{
    uint8_t in[4 * 32], rs[64], k[32];
    struct sm2_args a = { ctx, key, NULL, e, NULL, NULL, sig, 64, der, NULL };
    uint32_t err = YPQC_ERR_NONE;
    int tries;

    *sig_len = 0;
    a.rs = sig;                         /* 回退路径直接把结果写进调用方的缓冲 */
    for (tries = 0; tries < 16; tries++) {
        if (RAND_priv_bytes_ex(ctx->libctx, k, sizeof(k), 256) <= 0) {
            err = YPQC_ERR_INTERNAL;
            break;
        }
        memcpy(in, key->d, 32);
        memcpy(in + 32, key->dinv, 32);
        memcpy(in + 64, e, 32);
        memcpy(in + 96, k, 32);
        err = backend_execute(ctx, YPQC_OP_SIGN, YPQC_ALG_SM2, in, sizeof(in), rs, 64);
        if (err != YPQC_ERR_RETRY)
            break;
    }
    OPENSSL_cleanse(in, sizeof(in));
    OPENSSL_cleanse(k, sizeof(k));
    if (err == YPQC_ERR_RETRY) {
        /* r = 0 / r + k = n 连中 16 次：概率 < 2⁻⁴⁰⁰⁰，只可能是引擎或随机数坏了 */
        OPENSSL_cleanse(rs, sizeof(rs));
        counter_add(ctx, COUNTER_FAILURE);
        ERR_raise_data(ERR_LIB_PROV, PROV_R_FAILED_DURING_DERIVATION,
                       "yuanpqc: SM2 signature RETRY 16 times");
        return 0;
    }
    if (err == YPQC_ERR_NONE) {
        int ok;

        counter_add(ctx, COUNTER_SIGN);
        if (!der) {
            *sig_len = 64;
            OPENSSL_cleanse(rs, sizeof(rs));
            return 1;
        }
        ok = der_from_rs(rs, sig, 72, sig_len);
        OPENSSL_cleanse(rs, sizeof(rs));
        return ok;
    }
    OPENSSL_cleanse(rs, sizeof(rs));
    {
        /* 回退路径的长度写在 a.sig_len 上（sm2_sign_soft 传的是数组成员的地​址），
         * 不传回来调用方会拿到 0 长度——签名内容对、但没人能用 */
        int ok = conclude(ctx, err, COUNTER_SIGN, sm2_sign_soft, &a);

        if (ok)
            *sig_len = a.sig_len;
        return ok;
    }
}

int engine_sm2_verify(struct provider_ctx *ctx, const struct sm2_key *key, const uint8_t e[32],
                      const uint8_t *sig, size_t sig_len, int *valid)
{
    uint8_t in[64 + 32 + 64], rs[64], out[1];
    struct sm2_args a = { ctx, key, NULL, e, sig, NULL, NULL, sig_len, 0, valid };
    uint32_t err;

    *valid = 0;
    if (sig_len == 64) {
        memcpy(rs, sig, 64);
    } else if (!parse_der_sig(sig, sig_len, rs)) {
        return 1;                       /* 编码非法：算“不通过”，不是错误（和默认 provider 一致） */
    }
    memcpy(in, key->pub, 64);
    memcpy(in + 64, e, 32);
    memcpy(in + 96, rs, 64);
    err = backend_execute(ctx, YPQC_OP_VERIFY, YPQC_ALG_SM2, in, sizeof(in), out, 1);
    OPENSSL_cleanse(in, sizeof(in));
    if (err == YPQC_ERR_NONE)
        *valid = out[0] != 0;
    return conclude(ctx, err, COUNTER_VERIFY, sm2_verify_soft, &a);
}

int engine_sm2_scalar_mul(struct provider_ctx *ctx, const uint8_t k[32], const uint8_t point[64],
                          uint8_t out[64])
{
    uint8_t in[32 + 64];
    struct sm2_args a = { ctx, NULL, k, point, NULL, NULL, out, 0, 0, NULL };

    memcpy(in, k, 32);
    memcpy(in + 32, point, 64);
    return conclude(ctx, backend_execute(ctx, YPQC_OP_SCALAR_MUL, YPQC_ALG_SM2, in, sizeof(in), out, 64),
                    COUNTER_SCALAR, sm2_scalar_soft, &a);
}

/* ---------- SM4（GB/T 32907 / GB/T 17964 / RFC 8998） ---------- */

static const char *const sm4_names[] = { "SM4-ECB", "SM4-CBC", "SM4-CTR", "SM4-GCM" };

/* 软件回退：默认 provider 的 SM4（ECB / CBC 不填充，由调用方保证 16 的整数倍） */
static int software_sm4_crypt(struct provider_ctx *ctx, unsigned int alg, int decrypt,
                              const uint8_t key[16], const uint8_t iv[16], const uint8_t *aad,
                              size_t aad_len, const uint8_t *in, size_t in_len, uint8_t *out,
                              uint8_t tag[16])
{
    const char *name = sm4_names[alg - YPQC_ALG_SM4_ECB];
    EVP_CIPHER *cipher = EVP_CIPHER_fetch(ctx->libctx, name, ctx->fallback_properties);
    EVP_CIPHER_CTX *cctx = EVP_CIPHER_CTX_new();
    int len = 0, total = 0, ok = 0;

    if (cipher == NULL || cctx == NULL || in_len > INT_MAX)
        goto end;
    if (EVP_CipherInit_ex2(cctx, cipher, key, iv, !decrypt, NULL) <= 0)
        goto end;
    if (alg != YPQC_ALG_SM4_GCM && !EVP_CIPHER_CTX_set_padding(cctx, 0))
        goto end;
    if (alg == YPQC_ALG_SM4_GCM && decrypt
        && EVP_CIPHER_CTX_ctrl(cctx, EVP_CTRL_AEAD_SET_TAG, YPQC_SM4_TAG_BYTES, tag) <= 0)
        goto end;
    if (aad_len != 0 && EVP_CipherUpdate(cctx, NULL, &len, aad, (int)aad_len) <= 0)
        goto end;
    if (EVP_CipherUpdate(cctx, out, &len, in, (int)in_len) <= 0)
        goto end;
    total = len;
    if (EVP_CipherFinal_ex(cctx, out + total, &len) <= 0)
        goto end;
    total += len;
    if (alg == YPQC_ALG_SM4_GCM && !decrypt
        && EVP_CIPHER_CTX_ctrl(cctx, EVP_CTRL_AEAD_GET_TAG, YPQC_SM4_TAG_BYTES, tag) <= 0)
        goto end;
    ok = total == (int)in_len;
end:
    EVP_CIPHER_CTX_free(cctx);
    EVP_CIPHER_free(cipher);
    return ok;
}

int engine_sm4_crypt(struct provider_ctx *ctx, unsigned int alg, int decrypt, const uint8_t key[16],
                     const uint8_t iv[16], const uint8_t *aad, size_t aad_len, const uint8_t *in,
                     size_t in_len, uint8_t *out, uint8_t tag[16])
{
    size_t aad_padded = (aad_len + 15) & ~(size_t)15;
    size_t need = YPQC_SM4_HEADER_BYTES + aad_padded + in_len;
    size_t want = in_len + (alg == YPQC_ALG_SM4_GCM ? YPQC_SM4_TAG_BYTES : 0);
    enum counter_id counter = decrypt ? COUNTER_DECRYPT : COUNTER_ENCRYPT;
    uint8_t *inbuf, *outbuf;
    uint32_t err;
    size_t got = 0;
    int ok;

    /* 模拟器后端：直接调 device_simulate，省掉 ioctl 的形状（硬件路径见下） */
    if (ctx->backend == BACKEND_SIMULATOR) {
        if ((inbuf = OPENSSL_malloc(need)) == NULL)
            return 0;
        goto build;
    }
    /* 设备路径：lane 缓冲放不下就走软件（SM4 是逐包运算，回退代价可控） */
    if (need > tls_lane_buf || want > tls_lane_buf)
        return software_sm4_crypt(ctx, alg, decrypt, key, iv, aad, aad_len, in, in_len, out, tag);
    /* CAPABILITY 位不在 → 回退（和 backend_execute 同样的判断，但输出长度可变，不能复用它） */
    if (tls_probed) {
        uint8_t word = (uint8_t)(alg / 32), bit = (uint8_t)(alg % 32);

        if (word < 4 && !(tls_cap[word] & (1u << bit)))
            return software_sm4_crypt(ctx, alg, decrypt, key, iv, aad, aad_len, in, in_len, out, tag);
    }
    if ((inbuf = OPENSSL_malloc(need)) == NULL)
        return 0;
build:
    memset(inbuf, 0, YPQC_SM4_HEADER_BYTES);
    memcpy(inbuf, key, YPQC_SM4_KEY_BYTES);
    memcpy(inbuf + YPQC_SM4_KEY_BYTES, iv, YPQC_SM4_KEY_BYTES);
    inbuf[YPQC_SM4_AAD_LEN_OFFSET + 0] = (uint8_t)(aad_len & 0xff);
    inbuf[YPQC_SM4_AAD_LEN_OFFSET + 1] = (uint8_t)((aad_len >> 8) & 0xff);
    inbuf[YPQC_SM4_AAD_LEN_OFFSET + 2] = (uint8_t)((aad_len >> 16) & 0xff);
    inbuf[YPQC_SM4_AAD_LEN_OFFSET + 3] = (uint8_t)((aad_len >> 24) & 0xff);
    if (aad_padded != 0) {
        memset(inbuf + YPQC_SM4_HEADER_BYTES, 0, aad_padded);
        if (aad_len != 0)
            memcpy(inbuf + YPQC_SM4_HEADER_BYTES, aad, aad_len);
    }
    if (in_len != 0)
        memcpy(inbuf + YPQC_SM4_HEADER_BYTES + aad_padded, in, in_len);

    if ((outbuf = OPENSSL_malloc(want == 0 ? 1 : want)) == NULL) {
        OPENSSL_cleanse(inbuf, need);
        OPENSSL_free(inbuf);
        return 0;
    }
    {
        uint32_t opcode = YPQC_OPCODE(decrypt ? YPQC_OP_DECRYPT : YPQC_OP_ENCRYPT, alg);

        if (!async_backend_run(ctx, opcode, inbuf, need, outbuf, want, &got, &err))
            err = backend_dispatch_sync(ctx, opcode, inbuf, need, outbuf, want, &got);
    }
    OPENSSL_cleanse(inbuf, need);
    OPENSSL_free(inbuf);
    if (err != YPQC_ERR_NONE || got != want) {
        /* 设备失败：按配置回退；fallback = no 时直接报错（和 conclude 的语义一致） */
        OPENSSL_cleanse(outbuf, want == 0 ? 1 : want);
        OPENSSL_free(outbuf);
        if (!ctx->fallback) {
            counter_add(ctx, COUNTER_FAILURE);
            ERR_raise_data(ERR_LIB_PROV, PROV_R_FAILED_DURING_DERIVATION,
                           "yuanpqc: %s SM4 backend error 0x%02x, fallback disabled",
                           backend_name(ctx->backend), err);
            return 0;
        }
        ok = software_sm4_crypt(ctx, alg, decrypt, key, iv, aad, aad_len, in, in_len, out, tag);
        if (!ok) {
            counter_add(ctx, COUNTER_FAILURE);
            ERR_raise_data(ERR_LIB_PROV, PROV_R_FAILED_DURING_DERIVATION,
                           "yuanpqc: %s SM4 backend error 0x%02x, software fallback failed",
                           backend_name(ctx->backend), err);
            return 0;
        }
        counter_add(ctx, COUNTER_FALLBACK);
        return 1;
    }
    if (in_len != 0)
        memcpy(out, outbuf, in_len);
    if (alg == YPQC_ALG_SM4_GCM)
        memcpy(tag, outbuf + in_len, YPQC_SM4_TAG_BYTES);
    OPENSSL_cleanse(outbuf, want == 0 ? 1 : want);
    OPENSSL_free(outbuf);
    counter_add(ctx, counter);
    return 1;
}
