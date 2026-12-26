/*
 * yuanpqc provider 入口：初始化、配置、算法表、计数
 *
 * openssl.cnf 的 provider 段可以设置（都可省略）：
 *   backend             = device | simulator      默认 device（/dev/yuanpqc）
 *   fallback            = yes | no                后端失败时回退到默认 provider，默认 yes
 *   fallback_properties = provider=default        回退用的属性查询
 *   device_path         = /dev/yuanpqc
 *   stats_file          = /path/stats.txt         进程退出时把计数追加写一行（计数全 0 不写）
 *   ml-kem.retain_seed / ml-kem.prefer_seed / ml-kem.import_pct_type   与默认 provider 同义
 *   sm4.min_offload_bytes = 1024                  SM4 单次数据超过它才交引擎，短消息在主机侧算
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <openssl/core_names.h>
#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/params.h>
#include <openssl/proverr.h>
#include <openssl/tls1.h>
#include "device_request.h"
#include "provider_internal.h"

static const char *const counter_names[COUNTER_COUNT] = {
    "keygen", "encaps", "decaps", "sign", "verify", "fallback", "failure", "encrypt", "decrypt", "scalar",
};

const char *counter_name(enum counter_id id)
{
    return counter_names[id];
}

/* 每个线程第一次计数时领一个分片号，之后一直用它 */
static unsigned int next_shard;
static __thread unsigned int thread_shard;

void counter_add(struct provider_ctx *ctx, enum counter_id id)
{
    unsigned int s = thread_shard;

    if (s == 0) {
        s = __atomic_add_fetch(&next_shard, 1, __ATOMIC_RELAXED);
        if (s == 0)
            s = __atomic_add_fetch(&next_shard, 1, __ATOMIC_RELAXED);
        thread_shard = s;
    }
    __atomic_fetch_add(&ctx->shard[s % COUNTER_SHARDS].value[id], 1, __ATOMIC_RELAXED);
}

uint64_t counter_total(const struct provider_ctx *ctx, enum counter_id id)
{
    uint64_t sum = 0;
    unsigned int i;

    for (i = 0; i < COUNTER_SHARDS; i++)
        sum += __atomic_load_n(&ctx->shard[i].value[id], __ATOMIC_RELAXED);
    return sum;
}

/* ---------- 配置 ---------- */

static OSSL_FUNC_core_get_params_fn *core_get_params;

static const char *config_string(const OSSL_CORE_HANDLE *handle, const char *name)
{
    const char *value = NULL;
    OSSL_PARAM params[2];

    params[0] = OSSL_PARAM_construct_utf8_ptr(name, (char **)&value, 0);
    params[1] = OSSL_PARAM_construct_end();
    if (core_get_params == NULL || !core_get_params(handle, params))
        return NULL;
    return value;
}

/* 返回 1 / 0；无法识别时返回 -1 */
static int parse_bool(const char *value)
{
    static const char *const yes[] = { "1", "yes", "on", "true" };
    static const char *const no[] = { "0", "no", "off", "false" };
    size_t i;

    for (i = 0; i < sizeof(yes) / sizeof(yes[0]); i++) {
        if (strcasecmp(value, yes[i]) == 0)
            return 1;
        if (strcasecmp(value, no[i]) == 0)
            return 0;
    }
    return -1;
}

static int config_bool(const OSSL_CORE_HANDLE *handle, const char *name, int def, int *out)
{
    const char *v = config_string(handle, name);
    int b;

    if (v == NULL || *v == '\0') {
        *out = def;
        return 1;
    }
    if ((b = parse_bool(v)) < 0) {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_CONFIG_DATA, "yuanpqc: %s = %s", name, v);
        return 0;
    }
    *out = b;
    return 1;
}

static char *config_dup(const OSSL_CORE_HANDLE *handle, const char *name, const char *def)
{
    const char *v = config_string(handle, name);

    if (v == NULL || *v == '\0')
        v = def;
    return v == NULL ? NULL : OPENSSL_strdup(v);
}

/* 环境变量形式的默认值：YUANQ_C_SIM_DELAY_US / YUANQ_C_ASYNC / YUANQ_C_ASYNC_THREADS。
 * openssl.cnf 的 provider 参数优先于环境变量。 */
static size_t env_size(const char *name, size_t def)
{
    const char *v = getenv(name);
    char *end = NULL;
    unsigned long long n;

    if (v == NULL || *v == '\0')
        return def;
    n = strtoull(v, &end, 0);
    if (end == NULL || *end != '\0' || n > (unsigned long long)SIZE_MAX)
        return def;
    return (size_t)n;
}

static int env_bool(const char *name, int def)
{
    const char *v = getenv(name);

    if (v == NULL || *v == '\0')
        return def;
    return strcasecmp(v, "0") != 0 && strcasecmp(v, "no") != 0 && strcasecmp(v, "off") != 0
        && strcasecmp(v, "false") != 0;
}

static int load_config(struct provider_ctx *ctx)
{
    const char *v;

    v = config_string(ctx->handle, "backend");
    if (v == NULL || *v == '\0' || strcasecmp(v, "device") == 0) {
        ctx->backend = BACKEND_DEVICE;
    } else if (strcasecmp(v, "simulator") == 0) {
        ctx->backend = BACKEND_SIMULATOR;
    } else {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_CONFIG_DATA,
                       "yuanpqc: backend = %s（只能是 device 或 simulator）", v);
        return 0;
    }

    v = config_string(ctx->handle, OSSL_PKEY_PARAM_ML_KEM_IMPORT_PCT_TYPE);
    if (v == NULL || *v == '\0' || strcasecmp(v, "random") == 0) {
        ctx->import_pct = 1;
    } else if (strcasecmp(v, "fixed") == 0) {
        ctx->import_pct = 2;
    } else if (strcasecmp(v, "none") == 0) {
        ctx->import_pct = 0;
    } else {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_CONFIG_DATA,
                       "yuanpqc: %s = %s", OSSL_PKEY_PARAM_ML_KEM_IMPORT_PCT_TYPE, v);
        return 0;
    }

    if (!config_bool(ctx->handle, "fallback", 1, &ctx->fallback)
        || !config_bool(ctx->handle, OSSL_PKEY_PARAM_ML_KEM_RETAIN_SEED, 1, &ctx->retain_seed)
        || !config_bool(ctx->handle, OSSL_PKEY_PARAM_ML_KEM_PREFER_SEED, 1, &ctx->prefer_seed))
        return 0;

    ctx->fallback_properties = config_dup(ctx->handle, "fallback_properties", "provider=default");
    ctx->device_path = config_dup(ctx->handle, "device_path", YPQC_DEVICE_PATH);
    ctx->stats_file = config_dup(ctx->handle, "stats_file", NULL);

    /* SM4 的卸载阈值：引擎每次运算有固定开销，短消息留在主机侧更划算（研究文档 §5.2） */
    ctx->sm4_min_offload = 1024;
    v = config_string(ctx->handle, "sm4.min_offload_bytes");
    if (v != NULL && *v != '\0') {
        char *end = NULL;
        unsigned long long n = strtoull(v, &end, 0);

        if (end == NULL || *end != '\0' || n > (unsigned long long)SIZE_MAX) {
            ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_CONFIG_DATA, "yuanpqc: sm4.min_offload_bytes = %s", v);
            return 0;
        }
        ctx->sm4_min_offload = (size_t)n;
    }

    /* 异步（S2-P6）：默认打开，YUANQ_C_ASYNC=0 或 async = no 可关掉，退回同步路径 */
    if (!config_bool(ctx->handle, "async", env_bool("YUANQ_C_ASYNC", 1), &ctx->async_enabled))
        return 0;
    ctx->async_threads = env_size("YUANQ_C_ASYNC_THREADS", 128);
    v = config_string(ctx->handle, "async_threads");
    if (v != NULL && *v != '\0') {
        char *end = NULL;
        unsigned long long n = strtoull(v, &end, 0);

        if (end == NULL || *end != '\0' || n > (unsigned long long)SIZE_MAX) {
            ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_CONFIG_DATA, "yuanpqc: async_threads = %s", v);
            return 0;
        }
        ctx->async_threads = (size_t)n;
    }
    /* S4-1：忙时轮询 / 空闲 eventfd 的混合通知。异步任务提交后先在调用线程忙等 async_spin_us 微秒：
     * 期间完成就直接返回（不让出、不经过事件循环）；没完成再按原来的 ASYNC_pause_job + eventfd
     * 路径处理。默认 0 = 关闭（和 S2-P6 行为完全一致）。只用 eventfd 通知，callback 路径不忙等。 */
    ctx->async_spin_us = env_size("YUANQ_C_ASYNC_SPIN_US", 0);
    v = config_string(ctx->handle, "async_spin_us");
    if (v != NULL && *v != '\0') {
        char *end = NULL;
        unsigned long long n = strtoull(v, &end, 0);

        if (end == NULL || *end != '\0' || n > (unsigned long long)SIZE_MAX) {
            ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_CONFIG_DATA,
                           "yuanpqc: async_spin_us = %s", v);
            return 0;
        }
        ctx->async_spin_us = (size_t)n;
    }
    /* 模拟器后端人为时延（微秒）：默认 0，不改变原有行为；只用于开发和测试异步通路 */
    /* 设备等待方式（S4-1）：poll = YPQC_IOCTL_EXECUTE 内核轮询（默认）；irq = EXECUTE_WAIT
     * 睡在完成中断上。内核报 EOPNOTSUPP 时 provider 自动退回轮询（见 device_execute）。 */
    v = config_string(ctx->handle, "device_wait");
    if (v == NULL || *v == '\0' || strcasecmp(v, "poll") == 0) {
        ctx->device_irq_wait = 0;
    } else if (strcasecmp(v, "irq") == 0) {
        ctx->device_irq_wait = 1;
    } else {
        ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_CONFIG_DATA,
                       "yuanpqc: device_wait = %s（只能是 poll 或 irq）", v);
        return 0;
    }
    ctx->sim_delay_us = env_size("YUANQ_C_SIM_DELAY_US", 0);
    v = config_string(ctx->handle, "sim_delay_us");
    if (v != NULL && *v != '\0') {
        char *end = NULL;
        unsigned long long n = strtoull(v, &end, 0);

        if (end == NULL || *end != '\0' || n > (unsigned long long)SIZE_MAX) {
            ERR_raise_data(ERR_LIB_PROV, PROV_R_INVALID_CONFIG_DATA, "yuanpqc: sim_delay_us = %s", v);
            return 0;
        }
        ctx->sim_delay_us = (size_t)n;
    }
    return ctx->fallback_properties != NULL && ctx->device_path != NULL;
}

/* ---------- 算法表 ---------- */

#define ML_KEM_512_NAMES  "ML-KEM-512:MLKEM512:id-alg-ml-kem-512:2.16.840.1.101.3.4.4.1"
#define ML_KEM_768_NAMES  "ML-KEM-768:MLKEM768:id-alg-ml-kem-768:2.16.840.1.101.3.4.4.2"
#define ML_KEM_1024_NAMES "ML-KEM-1024:MLKEM1024:id-alg-ml-kem-1024:2.16.840.1.101.3.4.4.3"

/* 名字和默认 provider 完全一致（prov/names.h），签名算法名要能被 OBJ_txt2nid 认出来 */
#define ML_DSA_44_NAMES   "ML-DSA-44:MLDSA44:2.16.840.1.101.3.4.3.17:id-ml-dsa-44"
#define ML_DSA_65_NAMES   "ML-DSA-65:MLDSA65:2.16.840.1.101.3.4.3.18:id-ml-dsa-65"
#define ML_DSA_87_NAMES   "ML-DSA-87:MLDSA87:2.16.840.1.101.3.4.3.19:id-ml-dsa-87"

/* 国密：名字照搬默认 provider（prov/names.h） */
#define SM2_NAMES         "SM2:1.2.156.10197.1.301"
#define SM4_ECB_NAMES     "SM4-ECB:1.2.156.10197.1.104.1"
#define SM4_CBC_NAMES     "SM4-CBC:SM4:1.2.156.10197.1.104.2"
#define SM4_CTR_NAMES     "SM4-CTR:1.2.156.10197.1.104.7"
#define SM4_GCM_NAMES     "SM4-GCM:1.2.156.10197.1.104.8"

static const OSSL_ALGORITHM keymgmt_algorithms[] = {
    { ML_KEM_512_NAMES, YPQC_PROPERTY, ml_kem_512_keymgmt_functions, "YuanGrid ML-KEM-512" },
    { ML_KEM_768_NAMES, YPQC_PROPERTY, ml_kem_768_keymgmt_functions, "YuanGrid ML-KEM-768" },
    { ML_KEM_1024_NAMES, YPQC_PROPERTY, ml_kem_1024_keymgmt_functions, "YuanGrid ML-KEM-1024" },
    { ML_DSA_44_NAMES, YPQC_PROPERTY, ml_dsa_44_keymgmt_functions, "YuanGrid ML-DSA-44" },
    { ML_DSA_65_NAMES, YPQC_PROPERTY, ml_dsa_65_keymgmt_functions, "YuanGrid ML-DSA-65" },
    { ML_DSA_87_NAMES, YPQC_PROPERTY, ml_dsa_87_keymgmt_functions, "YuanGrid ML-DSA-87" },
    { SM2_NAMES, YPQC_PROPERTY, sm2_keymgmt_functions, "YuanGrid SM2" },
    { NULL, NULL, NULL, NULL }
};

static const OSSL_ALGORITHM kem_algorithms[] = {
    { ML_KEM_512_NAMES, YPQC_PROPERTY, ml_kem_kem_functions, "YuanGrid ML-KEM-512" },
    { ML_KEM_768_NAMES, YPQC_PROPERTY, ml_kem_kem_functions, "YuanGrid ML-KEM-768" },
    { ML_KEM_1024_NAMES, YPQC_PROPERTY, ml_kem_kem_functions, "YuanGrid ML-KEM-1024" },
    { NULL, NULL, NULL, NULL }
};

static const OSSL_ALGORITHM signature_algorithms[] = {
    { ML_DSA_44_NAMES, YPQC_PROPERTY, ml_dsa_44_signature_functions, "YuanGrid ML-DSA-44" },
    { ML_DSA_65_NAMES, YPQC_PROPERTY, ml_dsa_65_signature_functions, "YuanGrid ML-DSA-65" },
    { ML_DSA_87_NAMES, YPQC_PROPERTY, ml_dsa_87_signature_functions, "YuanGrid ML-DSA-87" },
    { SM2_NAMES, YPQC_PROPERTY, sm2_signature_functions, "YuanGrid SM2" },
    { NULL, NULL, NULL, NULL }
};

static const OSSL_ALGORITHM asym_cipher_algorithms[] = {
    { SM2_NAMES, YPQC_PROPERTY, sm2_asym_cipher_functions, "YuanGrid SM2" },
    { NULL, NULL, NULL, NULL }
};

static const OSSL_ALGORITHM cipher_algorithms[] = {
    { SM4_ECB_NAMES, YPQC_PROPERTY, sm4_ecb_cipher_functions, "YuanGrid SM4-ECB" },
    { SM4_CBC_NAMES, YPQC_PROPERTY, sm4_cbc_cipher_functions, "YuanGrid SM4-CBC" },
    { SM4_CTR_NAMES, YPQC_PROPERTY, sm4_ctr_cipher_functions, "YuanGrid SM4-CTR" },
    { SM4_GCM_NAMES, YPQC_PROPERTY, sm4_gcm_cipher_functions, "YuanGrid SM4-GCM" },
    { NULL, NULL, NULL, NULL }
};

static const OSSL_ALGORITHM *provider_query(void *provctx, int operation_id, int *no_cache)
{
    (void)provctx;
    *no_cache = 0;
    switch (operation_id) {
    case OSSL_OP_KEYMGMT:
        return keymgmt_algorithms;
    case OSSL_OP_KEM:
        return kem_algorithms;
    case OSSL_OP_SIGNATURE:
        return signature_algorithms;
    case OSSL_OP_ASYM_CIPHER:
        return asym_cipher_algorithms;
    case OSSL_OP_CIPHER:
        return cipher_algorithms;
    default:
        return NULL;
    }
}

/* ---------- provider 参数 ---------- */

#define COUNTER_PARAM(n) OSSL_PARAM_uint64("yuanpqc." n, NULL)

static const OSSL_PARAM *provider_gettable_params(void *provctx)
{
    static const OSSL_PARAM params[] = {
        OSSL_PARAM_utf8_ptr(OSSL_PROV_PARAM_NAME, NULL, 0),
        OSSL_PARAM_utf8_ptr(OSSL_PROV_PARAM_VERSION, NULL, 0),
        OSSL_PARAM_utf8_ptr(OSSL_PROV_PARAM_BUILDINFO, NULL, 0),
        OSSL_PARAM_int(OSSL_PROV_PARAM_STATUS, NULL),
        OSSL_PARAM_utf8_ptr("yuanpqc.backend", NULL, 0),
        OSSL_PARAM_int("yuanpqc.async", NULL),
        OSSL_PARAM_uint64("yuanpqc.sim_delay_us", NULL),
        OSSL_PARAM_uint64("yuanpqc.async_spin_us", NULL),
        COUNTER_PARAM("keygen"),
        COUNTER_PARAM("encaps"),
        COUNTER_PARAM("decaps"),
        COUNTER_PARAM("sign"),
        COUNTER_PARAM("verify"),
        COUNTER_PARAM("fallback"),
        COUNTER_PARAM("failure"),
        COUNTER_PARAM("encrypt"),
        COUNTER_PARAM("decrypt"),
        COUNTER_PARAM("scalar"),
        OSSL_PARAM_END
    };

    (void)provctx;
    return params;
}

static int provider_get_params(void *provctx, OSSL_PARAM params[])
{
    struct provider_ctx *ctx = provctx;
    OSSL_PARAM *p;
    char name[64];
    int i;

    if ((p = OSSL_PARAM_locate(params, OSSL_PROV_PARAM_NAME)) != NULL
        && !OSSL_PARAM_set_utf8_ptr(p, YPQC_PROVIDER_NAME))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_PROV_PARAM_VERSION)) != NULL
        && !OSSL_PARAM_set_utf8_ptr(p, YPQC_PROVIDER_VERSION))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_PROV_PARAM_BUILDINFO)) != NULL
        && !OSSL_PARAM_set_utf8_ptr(p, YPQC_PROVIDER_VERSION " " __DATE__))
        return 0;
    if ((p = OSSL_PARAM_locate(params, OSSL_PROV_PARAM_STATUS)) != NULL
        && !OSSL_PARAM_set_int(p, 1))
        return 0;
    if ((p = OSSL_PARAM_locate(params, "yuanpqc.backend")) != NULL
        && !OSSL_PARAM_set_utf8_ptr(p, backend_name(ctx->backend)))
        return 0;
    if ((p = OSSL_PARAM_locate(params, "yuanpqc.async")) != NULL
        && !OSSL_PARAM_set_int(p, ctx->async_enabled))
        return 0;
    if ((p = OSSL_PARAM_locate(params, "yuanpqc.sim_delay_us")) != NULL
        && !OSSL_PARAM_set_uint64(p, ctx->sim_delay_us))
        return 0;
    if ((p = OSSL_PARAM_locate(params, "yuanpqc.async_spin_us")) != NULL
        && !OSSL_PARAM_set_uint64(p, ctx->async_spin_us))
        return 0;
    for (i = 0; i < COUNTER_COUNT; i++) {
        snprintf(name, sizeof(name), "yuanpqc.%s", counter_names[i]);
        if ((p = OSSL_PARAM_locate(params, name)) != NULL
            && !OSSL_PARAM_set_uint64(p, counter_total(ctx, (enum counter_id)i)))
            return 0;
    }
    return 1;
}

/* ---------- 初始化 / 退出 ---------- */

/* 计数有非 0 值时，向 stats_file 追加一行（O_APPEND 单次 write，多个 nginx worker 同时写不会交错） */
static void write_stats(struct provider_ctx *ctx)
{
    char line[512];
    int n, i, fd, any = 0;

    if (ctx->stats_file == NULL)
        return;
    n = snprintf(line, sizeof(line), "pid=%ld backend=%s", (long)getpid(), backend_name(ctx->backend));
    for (i = 0; i < COUNTER_COUNT; i++) {
        uint64_t v = counter_total(ctx, (enum counter_id)i);

        any |= v != 0;
        n += snprintf(line + n, sizeof(line) - (size_t)n, " %s=%llu", counter_names[i],
                      (unsigned long long)v);
    }
    n += snprintf(line + n, sizeof(line) - (size_t)n, "\n");
    if (!any)
        return;
    fd = open(ctx->stats_file, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0644);
    if (fd >= 0) {
        if (write(fd, line, (size_t)n) != n) {
            /* 统计写不进去不影响功能，忽略 */
        }
        close(fd);
    }
}

static void provider_free(struct provider_ctx *ctx)
{
    if (ctx == NULL)
        return;
    async_provider_detach(ctx);
    device_close(ctx);
    OSSL_LIB_CTX_free(ctx->libctx);
    CRYPTO_THREAD_lock_free(ctx->lock);
    OPENSSL_free(ctx->fallback_properties);
    OPENSSL_free(ctx->device_path);
    OPENSSL_free(ctx->stats_file);
    OPENSSL_free(ctx);
}

static void provider_teardown(void *provctx)
{
    struct provider_ctx *ctx = provctx;

    write_stats(ctx);
    provider_free(ctx);
}

/*
 * TLS-SIGALG capability：TLS 1.3 的 CertificateVerify 要用 ML-DSA 时必须从 provider 拿到
 * 签名算法名 / IANA 名字 / 码点 / OID。默认 provider 也报同样三条，重复注册是幂等的
 * （ssl/t1_lib.c 的 add_provider_sigalgs 会按名字去重）。
 */
static int provider_capabilities(void *provctx, const char *capability, OSSL_CALLBACK *cb, void *arg)
{
    /* OSSL_PARAM 构造 uint 需要可写指针，所以不能是 const */
    static struct {
        const char *iana, *name, *oid;
        unsigned int code_point, sec_bits;
    } sigalgs[] = {
        { "mldsa44", "ML-DSA-44", "2.16.840.1.101.3.4.3.17", 0x0904, 128 },
        { "mldsa65", "ML-DSA-65", "2.16.840.1.101.3.4.3.18", 0x0905, 192 },
        { "mldsa87", "ML-DSA-87", "2.16.840.1.101.3.4.3.19", 0x0906, 256 },
    };
    size_t i;

    (void)provctx;
    if (OPENSSL_strcasecmp(capability, "TLS-SIGALG") != 0)
        return 1;                        /* 不认识的能力直接回 1，和默认 provider 一样 */
    for (i = 0; i < sizeof(sigalgs) / sizeof(sigalgs[0]); i++) {
        OSSL_PARAM params[10];
        int min_tls = TLS1_3_VERSION, max_dtls = -1, min_dtls = -1, max_tls = 0;

        params[0] = OSSL_PARAM_construct_utf8_string(OSSL_CAPABILITY_TLS_SIGALG_IANA_NAME,
                                                     (char *)sigalgs[i].iana, 0);
        params[1] = OSSL_PARAM_construct_utf8_string(OSSL_CAPABILITY_TLS_SIGALG_NAME,
                                                     (char *)sigalgs[i].name, 0);
        params[2] = OSSL_PARAM_construct_utf8_string(OSSL_CAPABILITY_TLS_SIGALG_OID,
                                                     (char *)sigalgs[i].oid, 0);
        params[3] = OSSL_PARAM_construct_uint(OSSL_CAPABILITY_TLS_SIGALG_CODE_POINT,
                                              &sigalgs[i].code_point);
        params[4] = OSSL_PARAM_construct_uint(OSSL_CAPABILITY_TLS_SIGALG_SECURITY_BITS,
                                              &sigalgs[i].sec_bits);
        params[5] = OSSL_PARAM_construct_int(OSSL_CAPABILITY_TLS_SIGALG_MIN_TLS, &min_tls);
        params[6] = OSSL_PARAM_construct_int(OSSL_CAPABILITY_TLS_SIGALG_MAX_TLS, &max_tls);
        params[7] = OSSL_PARAM_construct_int(OSSL_CAPABILITY_TLS_SIGALG_MIN_DTLS, &min_dtls);
        params[8] = OSSL_PARAM_construct_int(OSSL_CAPABILITY_TLS_SIGALG_MAX_DTLS, &max_dtls);
        params[9] = OSSL_PARAM_construct_end();
        if (!cb(params, arg))
            return 0;
    }
    return 1;
}

static const OSSL_DISPATCH provider_functions[] = {
    { OSSL_FUNC_PROVIDER_TEARDOWN, (void (*)(void))provider_teardown },
    { OSSL_FUNC_PROVIDER_GETTABLE_PARAMS, (void (*)(void))provider_gettable_params },
    { OSSL_FUNC_PROVIDER_GET_PARAMS, (void (*)(void))provider_get_params },
    { OSSL_FUNC_PROVIDER_QUERY_OPERATION, (void (*)(void))provider_query },
    { OSSL_FUNC_PROVIDER_GET_CAPABILITIES, (void (*)(void))provider_capabilities },
    OSSL_DISPATCH_END
};

int OSSL_provider_init(const OSSL_CORE_HANDLE *handle, const OSSL_DISPATCH *in,
                       const OSSL_DISPATCH **out, void **provctx)
{
    struct provider_ctx *ctx;
    const OSSL_DISPATCH *f;

    for (f = in; f->function_id != 0; f++)
        if (f->function_id == OSSL_FUNC_CORE_GET_PARAMS)
            core_get_params = OSSL_FUNC_core_get_params(f);

    if ((ctx = OPENSSL_zalloc(sizeof(*ctx))) == NULL)
        return 0;
    ctx->handle = handle;
    ctx->device_fd = -1;
    if ((ctx->lock = CRYPTO_THREAD_lock_new()) == NULL
        || !load_config(ctx)
        || (ctx->libctx = OSSL_LIB_CTX_new_child(handle, in)) == NULL) {
        provider_free(ctx);
        return 0;
    }
    async_provider_attach(ctx);
    *out = provider_functions;
    *provctx = ctx;
    return 1;
}
