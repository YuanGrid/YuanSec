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
    COUNTER_FALLBACK,   /* 后端失败、改由默认 provider 完成的运算 */
    COUNTER_FAILURE,    /* 后端失败且没有回退成功、向调用方返回错误的运算 */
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

    /* 设备句柄：fork 之后在子进程里重新打开（nginx master 加载配置后 fork 出 worker） */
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

extern const OSSL_DISPATCH ml_kem_512_keymgmt_functions[];
extern const OSSL_DISPATCH ml_kem_768_keymgmt_functions[];
extern const OSSL_DISPATCH ml_kem_1024_keymgmt_functions[];

/* key_encapsulation.c */
extern const OSSL_DISPATCH ml_kem_kem_functions[];

/* device_backend.c：返回 1 成功、0 失败。后端失败时按配置回退到默认 provider，并更新计数。 */
int engine_keygen(struct provider_ctx *ctx, const struct kem_params *p, const uint8_t seed[64],
                  uint8_t *ek, uint8_t *dk);
int engine_encaps(struct provider_ctx *ctx, const struct kem_params *p, const uint8_t *ek,
                  const uint8_t m[32], uint8_t *c, uint8_t K[32]);
int engine_decaps(struct provider_ctx *ctx, const struct kem_params *p, const uint8_t *dk,
                  const uint8_t *c, uint8_t K[32]);
void device_close(struct provider_ctx *ctx);
const char *backend_name(enum backend_kind kind);

#endif
