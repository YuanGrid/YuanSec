/*
 * yuanpqc provider 内部接口
 *
 * 结构：provider_entry.c（入口、配置、计数）→ key_management.c / key_encapsulation.c（OpenSSL 算法接口）
 *      → device_backend.c（模拟器 / 设备 / 软件回退）→ simulator/（FPGA 引擎的 C 参考模型）
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#ifndef PROVIDER_INTERNAL_H
#define PROVIDER_INTERNAL_H

#include <stdint.h>
#include <sys/types.h>
#include <openssl/core.h>
#include <openssl/core_dispatch.h>
#include <openssl/types.h>
#include "lattice_encapsulation.h"
#include "lattice_signature.h"
#include "device_request.h"

#define YPQC_PROVIDER_NAME      "YuanGrid PQC Provider (yuanpqc)"
#define YPQC_PROVIDER_VERSION   "0.1.0"
#define YPQC_PROPERTY           "provider=yuanpqc"

/* 后端：simulator = 进程内软件设备模拟器；device = /dev/yuanpqc（yuannic.ko） */
enum backend_kind {
    BACKEND_SIMULATOR,
    BACKEND_DEVICE,
};

/* 计数器编号；provider 参数名为 "yuanpqc.<名字>"，见 provider_entry.c */
enum counter_id {
    COUNTER_KEYGEN,     /* 由后端（模拟器 / 设备）完成的运算 */
    COUNTER_ENCAPS,
    COUNTER_DECAPS,
    COUNTER_SIGN,       /* ML-DSA 签名（keygen 共用 COUNTER_KEYGEN） */
    COUNTER_VERIFY,
    COUNTER_FALLBACK,   /* 后端失败、改由默认 provider 完成的运算 */
    COUNTER_FAILURE,    /* 后端失败且没有回退成功、向调用方返回错误的运算 */
    COUNTER_ENCRYPT,    /* SM4 加密：交给后端的批次数 */
    COUNTER_DECRYPT,    /* SM4 解密：交给后端的批次数 */
    COUNTER_SCALAR,     /* SM2 标量乘：交给后端的次数（keymgmt 校验、asym cipher） */
    COUNTER_COUNT
};

/* 计数器分片：每个线程固定用一片，不同核上的线程不抢同一条 cache line（研究文档 §5.2 热路径要求） */
#define COUNTER_SHARDS  64

struct counter_shard {
    uint64_t value[COUNTER_COUNT];
} __attribute__((aligned(64)));

struct provider_ctx {
    const OSSL_CORE_HANDLE *handle;
    OSSL_LIB_CTX *libctx;           /* 子库上下文：取随机数、回退时调默认 provider */

    /* 配置（openssl.cnf 的 provider 段） */
    enum backend_kind backend;
    int fallback;                   /* 后端失败时回退到软件，默认开 */
    char *fallback_properties;      /* 回退用的属性查询，默认 "provider=default" */
    char *device_path;              /* 默认 /dev/yuanpqc */
    char *stats_file;               /* 进程退出时把计数追加写到这里（为空不写） */
    int retain_seed, prefer_seed;   /* 与默认 provider 的 ml-kem.retain_seed / prefer_seed 同义 */
    int import_pct;                 /* 0 不做、1 随机、2 固定熵（ml-kem.import_pct_type） */
    size_t sm4_min_offload;         /* SM4 数据长度超过它才交设备（sm4.min_offload_bytes，默认 1024） */
    int async_enabled;              /* ASYNC job 里把后端运算交给工作线程（async / YUANQ_C_ASYNC，默认开） */
    size_t async_threads;           /* 每个进程的异步工作线程上限（async_threads / YUANQ_C_ASYNC_THREADS） */
    size_t async_spin_us;           /* S4-1：异步任务提交后在调用线程忙等这么久，完成就不让出、不走 eventfd（默认 0） */
    size_t sim_delay_us;            /* 模拟器后端的人为时延，微秒（sim_delay_us / YUANQ_C_SIM_DELAY_US，默认 0） */
    int device_irq_wait;            /* 设备后端用 YPQC_IOCTL_EXECUTE_WAIT（中断等待）而不是轮询（device_wait = irq） */
    int async_attached;             /* 是否已计入异步线程池的 provider 引用计数 */

    /* 设备句柄：fork 之后在子进程里重新打开（nginx master 加载配置后 fork 出 worker）。
     * 2026-12-11 起改成**每线程一个句柄**：内核按 open 分配 lane，所以每个线程独占一条
     * lane，热路径上不同线程互不排队（device_request.h 的多 lane 说明）。
     * device_fd / device_pid 只保留给 device_close() 用，反映最后一个打开的句柄。 */
    void *lock;                     /* CRYPTO_RWLOCK，只在打开设备时用 */
    int device_fd;
    pid_t device_pid;
    uint64_t device_retry_ns;       /* 打开失败后，到这个时间之前不再重试 */
    uint32_t device_cap[4];         /* CAPABILITY 位图（128 位，0x040~0x04C）：加载后探测，不支持的算法直接回退 */
    int device_probed;              /* device_cap 是否已读取（1 = 已探测） */

    struct counter_shard shard[COUNTER_SHARDS];
};

/* provider_entry.c */
void counter_add(struct provider_ctx *ctx, enum counter_id id);
uint64_t counter_total(const struct provider_ctx *ctx, enum counter_id id);
const char *counter_name(enum counter_id id);

/* key_management.c */
struct kem_key {
    struct provider_ctx *provctx;
    const struct kem_params *params;
    char *propq;
    int have_pub, have_prv, have_seed;
    int retain_seed, prefer_seed, import_pct;
    uint8_t ek[KEM_MAX_EK_BYTES];
    uint8_t *dk;                    /* 安全堆：dk_bytes */
    uint8_t *seed;                  /* 安全堆：64 字节 d‖z */
};

/* ml_dsa_key_management.c */
struct dsa_key {
    struct provider_ctx *provctx;
    const struct dsa_params *params;
    char *propq;
    int have_pub, have_prv, have_seed;
    int prefer_seed;
    uint8_t pk[YPQC_ML_DSA_MAX_PUB_BYTES];
    uint8_t *sk;                    /* 安全堆：sk_bytes */
    uint8_t tr[YPQC_ML_DSA_TR_BYTES];  /* SHAKE256(pk, 64)，算 μ 用 */
    uint8_t seed[YPQC_ML_DSA_SEED_BYTES];
};

struct dsa_key *dsa_key_new(struct provider_ctx *ctx, unsigned int alg, const char *propq);
void dsa_key_free(void *vkey);

extern const OSSL_DISPATCH ml_dsa_44_keymgmt_functions[];
extern const OSSL_DISPATCH ml_dsa_65_keymgmt_functions[];
extern const OSSL_DISPATCH ml_dsa_87_keymgmt_functions[];

/* ml_dsa_signature.c */
extern const OSSL_DISPATCH ml_dsa_44_signature_functions[];
extern const OSSL_DISPATCH ml_dsa_65_signature_functions[];
extern const OSSL_DISPATCH ml_dsa_87_signature_functions[];

extern const OSSL_DISPATCH ml_kem_512_keymgmt_functions[];
extern const OSSL_DISPATCH ml_kem_768_keymgmt_functions[];
extern const OSSL_DISPATCH ml_kem_1024_keymgmt_functions[];

/* key_encapsulation.c */
extern const OSSL_DISPATCH ml_kem_kem_functions[];

/* sm2_key_management.c：SM2 密钥对象（GB/T 32918）。
 * pub 内部按引擎给引擎的格式存 64 字节 x‖y；参数层面和默认 provider 一致用 65 字节
 * （0x04 前缀），导入时两种都接受（TLS / PEM / 默认 provider 都传 65 字节）。 */
struct sm2_key {
    struct provider_ctx *provctx;
    char *propq;
    int have_pub, have_prv;
    uint8_t pub[YPQC_SM2_POINT_BYTES];
    uint8_t d[YPQC_SM2_SCALAR_BYTES];
    uint8_t dinv[YPQC_SM2_SCALAR_BYTES];   /* (1+d)⁻¹ mod n，导入私钥时预算 */
};

/* 取公钥的 64 字节 x‖y（调用方保证 have_pub） */
struct sm2_key *sm2_key_new(struct provider_ctx *ctx, const char *propq);
extern const uint8_t sm2_base_point[YPQC_SM2_POINT_BYTES];
void sm2_key_free(void *vkey);

extern const OSSL_DISPATCH sm2_keymgmt_functions[];
extern const OSSL_DISPATCH sm2_signature_functions[];
extern const OSSL_DISPATCH sm2_asym_cipher_functions[];
extern const OSSL_DISPATCH sm4_ecb_cipher_functions[];
extern const OSSL_DISPATCH sm4_cbc_cipher_functions[];
extern const OSSL_DISPATCH sm4_ctr_cipher_functions[];
extern const OSSL_DISPATCH sm4_gcm_cipher_functions[];

/* device_backend.c：返回 1 成功、0 失败。后端失败时按配置回退到默认 provider，并更新计数。 */
int engine_keygen(struct provider_ctx *ctx, const struct kem_params *p, const uint8_t seed[64],
                  uint8_t *ek, uint8_t *dk);
int engine_encaps(struct provider_ctx *ctx, const struct kem_params *p, const uint8_t *ek,
                  const uint8_t m[32], uint8_t *c, uint8_t K[32]);
int engine_decaps(struct provider_ctx *ctx, const struct kem_params *p, const uint8_t *dk,
                  const uint8_t *c, uint8_t K[32]);
int engine_dsa_keygen(struct provider_ctx *ctx, const struct dsa_params *p, const uint8_t seed[32],
                      uint8_t *pk, uint8_t *sk);
int engine_dsa_sign(struct provider_ctx *ctx, const struct dsa_params *p, const uint8_t *sk,
                    const uint8_t mu[64], const uint8_t rnd[32], uint8_t *sig);
int engine_dsa_verify(struct provider_ctx *ctx, const struct dsa_params *p, const uint8_t *pk,
                      const uint8_t mu[64], const uint8_t *sig, int *valid);
/* SM2：返回 1 成功、0 失败（含回退）。
 * sign 的返回值多一种：YPQC_ERR_RETRY 时返回 2，调用方要换 k 重交（概率约 2⁻²⁵⁶）。 */
#define ENGINE_RETRY 2
int engine_sm2_keygen(struct provider_ctx *ctx, const uint8_t d[32], uint8_t pub[64]);
int engine_sm2_sign(struct provider_ctx *ctx, const struct sm2_key *key, const uint8_t e[32],
                    int der, uint8_t *sig, size_t *sig_len);
int engine_sm2_verify(struct provider_ctx *ctx, const struct sm2_key *key, const uint8_t e[32],
                      const uint8_t *sig, size_t sig_len, int *valid);
int engine_sm2_scalar_mul(struct provider_ctx *ctx, const uint8_t k[32], const uint8_t point[64],
                          uint8_t out[64]);
int sm2_point_valid(const uint8_t point[64]);   /* 1 在曲线上 */
/* SM4：返回 1 成功、0 失败（含回退）。GCM 的 tag 单独回填。 */
int engine_sm4_crypt(struct provider_ctx *ctx, unsigned int alg, int decrypt, const uint8_t key[16],
                     const uint8_t iv[16], const uint8_t *aad, size_t aad_len, const uint8_t *in,
                     size_t in_len, uint8_t *out, uint8_t tag[16]);
void device_close(struct provider_ctx *ctx);
const char *backend_name(enum backend_kind kind);
/* 同步执行一条后端请求（模拟器 / 设备），不含 CAPABILITY 检查和回退；异步工作线程里也调用它 */
uint32_t backend_dispatch_sync(struct provider_ctx *ctx, uint32_t opcode, const uint8_t *in, size_t in_len,
                               uint8_t *out, size_t out_cap, size_t *out_len);

/* provider_async.c：OpenSSL ASYNC job 支持（S2-P6） */
void async_provider_attach(struct provider_ctx *ctx);
void async_provider_detach(struct provider_ctx *ctx);
/* 当前在 ASYNC job 且异步开关打开时，把 backend_dispatch_sync 交给工作线程并 ASYNC_pause_job，
 * 恢复后把结果写到 out / *out_len / *err_out 并返回 1；没有 job 或异步关闭时返回 0，调用方同步执行。 */
int async_backend_run(struct provider_ctx *ctx, uint32_t opcode, const uint8_t *in, size_t in_len,
                      uint8_t *out, size_t out_cap, size_t *out_len, uint32_t *err_out);

#endif
