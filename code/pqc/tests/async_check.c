/*
 * yuanpqc provider 异步测试（S2-P6）
 *
 * 用 libcrypto 的 ASYNC_start_job 跑 EVP 运算，配合模拟器后端的人为时延（YUANQ_C_SIM_DELAY_US），
 * 验证：
 *   1. 没有 ASYNC job 时同步调用仍然正确（且确实等满了时延）；
 *   2. 有 ASYNC job 时第一次 ASYNC_start_job 很快返回 ASYNC_PAUSE（不阻塞调用线程），
 *      ASYNC_WAIT_CTX 里能拿到 eventfd，完成后恢复，结果和同步逐位一致；
 *   3. 多个 job 并发时总耗时约等于一个时延（运算重叠），不是串行相加；
 *   4. 应用提前恢复 job（任务还没完）时继续让出，最终结果正确；
 *   5. 多线程各跑自己的 job，共享 libctx / 密钥对象；
 *   6. fork 之后子进程仍能异步执行（工作线程池重建）；
 *   7. async = no 时回到同步路径（第一次 ASYNC_start_job 直接 ASYNC_FINISH）；
 *   8. 覆盖 ML-KEM（keygen / encaps / decaps）、ML-DSA（keygen / sign）、SM4-GCM 大批量；
 *   9. S4-1：async_spin_us 忙时轮询命中（不让出）/ 超时回落 eventfd，以及 ASYNC callback 通知路径。
 *
 * 用法：async_check <yuanpqc.so 所在目录>
 * 全部通过返回 0。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#define _GNU_SOURCE
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <openssl/async.h>
#include <openssl/core_names.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/params.h>
#include <openssl/provider.h>

static int failures;
static const char *moddir;
static long delay_us = 20000;          /* 20 ms 人为时延 */
static OSSL_LIB_CTX *lib;

#define CHECK(cond, ...)                                                    \
    do {                                                                    \
        if (!(cond)) {                                                      \
            printf("FAIL %s:%d: ", __FILE__, __LINE__);                     \
            printf(__VA_ARGS__);                                            \
            printf("\n");                                                   \
            ERR_print_errors_fp(stdout);                                    \
            failures++;                                                     \
        }                                                                   \
    } while (0)

static long long now_us(void)
{
    struct timespec ts;

    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000000ll + ts.tv_nsec / 1000;
}

/* ASYNC_start_job 的 args/size 是按值拷贝的参数块，回调收到的是拷贝后的地址；
 * 这里拷贝一个指针值，job 函数入口再从参数块里取出指针。 */
static int start_job(ASYNC_JOB **job, ASYNC_WAIT_CTX *wctx, int *funcret, int (*fn)(void *), void *arg)
{
    void *a = arg;

    return ASYNC_start_job(job, wctx, funcret, fn, &a, sizeof(a));
}

/* ---------- provider / libctx ---------- */

static OSSL_PROVIDER *loaded[16];
static int nloaded;

static int keep(OSSL_PROVIDER *p)
{
    if (p == NULL || nloaded == (int)(sizeof(loaded) / sizeof(loaded[0])))
        return 0;
    loaded[nloaded++] = p;
    return 1;
}

/* spin_us / delay_us 非空时作为 provider 配置传入（测试 S4-1 的忙时轮询混合通知） */
static OSSL_LIB_CTX *make_libctx_ex(const char *async_value, const char *spin_us, const char *delay)
{
    OSSL_LIB_CTX *l = OSSL_LIB_CTX_new();
    OSSL_PARAM params[6];
    int n = 0;

    if (l == NULL)
        return NULL;
    params[n++] = OSSL_PARAM_construct_utf8_string("backend", (char *)"simulator", 0);
    if (async_value != NULL)
        params[n++] = OSSL_PARAM_construct_utf8_string("async", (char *)async_value, 0);
    if (spin_us != NULL)
        params[n++] = OSSL_PARAM_construct_utf8_string("async_spin_us", (char *)spin_us, 0);
    if (delay != NULL)
        params[n++] = OSSL_PARAM_construct_utf8_string("sim_delay_us", (char *)delay, 0);
    params[n] = OSSL_PARAM_construct_end();
    if (!OSSL_PROVIDER_set_default_search_path(l, moddir)
        || !keep(OSSL_PROVIDER_load_ex(l, "yuanpqc", params))
        || !keep(OSSL_PROVIDER_load(l, "default"))
        || !EVP_set_default_properties(l, "?provider=yuanpqc")) {
        ERR_print_errors_fp(stdout);
        OSSL_LIB_CTX_free(l);
        return NULL;
    }
    return l;
}

static OSSL_LIB_CTX *make_libctx(const char *async_value)
{
    return make_libctx_ex(async_value, NULL, NULL);
}

/* ---------- ASYNC job 运行器 ---------- */

struct job_run {
    int pauses;             /* ASYNC_start_job 返回 ASYNC_PAUSE 的次数 */
    long long first_pause_us;
    long long total_us;
    int funcret;
    int finished;
};

/* 等待 wait ctx 里注册的 fd 可读 */
static int wait_waitctx_fds(ASYNC_WAIT_CTX *wctx, int timeout_ms)
{
    OSSL_ASYNC_FD fds[4];
    struct pollfd pfd[4];
    size_t n = 0, i;

    if (!ASYNC_WAIT_CTX_get_all_fds(wctx, fds, &n) || n == 0)
        return 0;
    if (n > 4)
        n = 4;
    for (i = 0; i < n; i++) {
        pfd[i].fd = fds[i];
        pfd[i].events = POLLIN;
        pfd[i].revents = 0;
    }
    return poll(pfd, (nfds_t)n, timeout_ms) > 0;
}

/* 跑一个 ASYNC job；expect_async=1 时要求至少让出一次、首次让出远小于时延 */
static void run_job(int (*fn)(void *), void *arg, int expect_async, int early_resume, struct job_run *out)
{
    ASYNC_JOB *job = NULL;
    ASYNC_WAIT_CTX *wctx = ASYNC_WAIT_CTX_new();
    int ret, funcret = -1;
    long long t0 = now_us(), tfirst = 0;
    int pauses = 0;

    memset(out, 0, sizeof(*out));
    CHECK(wctx != NULL, "ASYNC_WAIT_CTX_new");
    if (wctx == NULL)
        return;
    ret = start_job(&job, wctx, &funcret, fn, arg);
    if (ret == ASYNC_PAUSE) {
        tfirst = now_us() - t0;
        pauses++;
        if (expect_async) {
            /* 同步执行会等满时延；让出应当在时延的一半以内（留出调度余量） */
            CHECK(tfirst < delay_us * 3 / 4, "第一次 ASYNC_start_job 让出太慢：%lld us（时延 %ld us）",
                  tfirst, delay_us);
        }
        if (early_resume) {
            /* 不等完成就再调一次：任务没完，应该再次 ASYNC_PAUSE */
            ret = start_job(&job, wctx, &funcret, fn, arg);
            if (ret == ASYNC_PAUSE)
                pauses++;
        }
        while (ret != ASYNC_FINISH) {
            if (ret != ASYNC_PAUSE) {
                CHECK(0, "ASYNC_start_job 返回 %d", ret);
                break;
            }
            if (!wait_waitctx_fds(wctx, (int)(delay_us / 1000) + 5000)) {
                CHECK(0, "等待异步完成超时");
                break;
            }
            ret = start_job(&job, wctx, &funcret, fn, arg);
            if (ret == ASYNC_PAUSE)
                pauses++;
        }
    }
    out->finished = ret == ASYNC_FINISH;
    out->funcret = funcret;
    out->pauses = pauses;
    out->first_pause_us = tfirst;
    out->total_us = now_us() - t0;
    CHECK(out->finished, "job 未正常结束（ret=%d）", ret);
    if (expect_async)
        CHECK(pauses >= 1, "期望至少让出一次，实际 %d", pauses);
    ASYNC_WAIT_CTX_free(wctx);
}

/* ---------- ML-KEM-768 ---------- */

#define EK_MAX 1184
#define DK_MAX 2400
#define CT_MAX 1088

struct kem_job {
    OSSL_LIB_CTX *lib;
    const char *propq;
    int op;                     /* 0 keygen, 1 encaps, 2 decaps */
    unsigned char seed[64];
    unsigned char ek[EK_MAX];
    size_t ek_len;
    unsigned char dk[DK_MAX];
    size_t dk_len;
    unsigned char ikme[32];
    unsigned char ct[CT_MAX];
    size_t ct_len;
    unsigned char k[32];
    int ok;
};

static int kem_job_fn(void *v)
{
    struct kem_job *a = v;
    EVP_PKEY *pkey = NULL;
    EVP_PKEY_CTX *ctx = NULL;
    OSSL_PARAM params[2];
    int ok = 0;

    a->ok = 0;
    if (a->op == 0) {
        ctx = EVP_PKEY_CTX_new_from_name(a->lib, "ML-KEM-768", a->propq);
        params[0] = OSSL_PARAM_construct_octet_string(OSSL_PKEY_PARAM_ML_KEM_SEED, a->seed, 64);
        params[1] = OSSL_PARAM_construct_end();
        ok = ctx != NULL && EVP_PKEY_keygen_init(ctx) > 0 && EVP_PKEY_CTX_set_params(ctx, params) > 0
             && EVP_PKEY_generate(ctx, &pkey) > 0
             && EVP_PKEY_get_octet_string_param(pkey, OSSL_PKEY_PARAM_PUB_KEY, a->ek, sizeof(a->ek), &a->ek_len)
             && EVP_PKEY_get_octet_string_param(pkey, OSSL_PKEY_PARAM_PRIV_KEY, a->dk, sizeof(a->dk), &a->dk_len)
             && a->ek_len == EK_MAX && a->dk_len == DK_MAX;
    } else if (a->op == 1) {
        ctx = EVP_PKEY_CTX_new_from_name(a->lib, "ML-KEM-768", a->propq);
        params[0] = OSSL_PARAM_construct_octet_string(OSSL_PKEY_PARAM_PUB_KEY, a->ek, a->ek_len);
        params[1] = OSSL_PARAM_construct_end();
        ok = ctx != NULL && EVP_PKEY_fromdata_init(ctx) > 0
             && EVP_PKEY_fromdata(ctx, &pkey, EVP_PKEY_KEYPAIR, params) > 0;
        EVP_PKEY_CTX_free(ctx);
        ctx = ok ? EVP_PKEY_CTX_new_from_pkey(a->lib, pkey, a->propq) : NULL;
        params[0] = OSSL_PARAM_construct_octet_string(OSSL_KEM_PARAM_IKME, a->ikme, 32);
        params[1] = OSSL_PARAM_construct_end();
        {
            size_t klen = sizeof(a->k);

            a->ct_len = sizeof(a->ct);
            ok = ctx != NULL && EVP_PKEY_encapsulate_init(ctx, params) > 0
                 && EVP_PKEY_encapsulate(ctx, a->ct, &a->ct_len, a->k, &klen) > 0
                 && a->ct_len == CT_MAX && klen == 32;
        }
    } else {
        ctx = EVP_PKEY_CTX_new_from_name(a->lib, "ML-KEM-768", a->propq);
        params[0] = OSSL_PARAM_construct_octet_string(OSSL_PKEY_PARAM_PRIV_KEY, a->dk, a->dk_len);
        params[1] = OSSL_PARAM_construct_end();
        ok = ctx != NULL && EVP_PKEY_fromdata_init(ctx) > 0
             && EVP_PKEY_fromdata(ctx, &pkey, EVP_PKEY_KEYPAIR, params) > 0;
        EVP_PKEY_CTX_free(ctx);
        ctx = ok ? EVP_PKEY_CTX_new_from_pkey(a->lib, pkey, a->propq) : NULL;
        {
            size_t klen = sizeof(a->k);

            ok = ctx != NULL && EVP_PKEY_decapsulate_init(ctx, NULL) > 0
                 && EVP_PKEY_decapsulate(ctx, a->k, &klen, a->ct, a->ct_len) > 0 && klen == 32;
        }
    }
    EVP_PKEY_CTX_free(ctx);
    EVP_PKEY_free(pkey);
    a->ok = ok;
    return ok;
}

static int kem_job_tramp(void *v)
{
    return kem_job_fn(*(struct kem_job **)v);
}

static void fill_seed(unsigned char seed[64], int op)
{
    int i;

    for (i = 0; i < 64; i++)
        seed[i] = (unsigned char)(0x10 * (op + 1) + i);
}

static void test_kem(OSSL_LIB_CTX *l)
{
    struct kem_job sync_k, sync_e, sync_d, async_k, async_e, async_d;
    struct job_run run;
    const char *prop = "provider=yuanpqc";
    long long t0;
    int i;

    printf("[1] ML-KEM-768：同步 / 异步结果一致\n");
    memset(&sync_k, 0, sizeof(sync_k));
    memset(&sync_e, 0, sizeof(sync_e));
    memset(&sync_d, 0, sizeof(sync_d));
    memset(&async_k, 0, sizeof(async_k));
    memset(&async_e, 0, sizeof(async_e));
    memset(&async_d, 0, sizeof(async_d));

    sync_k.lib = async_k.lib = l;
    sync_k.propq = async_k.propq = prop;
    sync_k.op = async_k.op = 0;
    fill_seed(sync_k.seed, 0);
    memcpy(async_k.seed, sync_k.seed, 64);

    /* 同步路径（没有 ASYNC job）：正确，并且真的等了人为时延 */
    t0 = now_us();
    CHECK(kem_job_fn(&sync_k) && sync_k.ok, "同步 keygen");
    CHECK(now_us() - t0 >= delay_us * 3 / 4, "同步 keygen 没有走人为时延");

    /* 异步 keygen */
    run_job(kem_job_tramp, &async_k, 1, 0, &run);
    CHECK(async_k.ok, "异步 keygen 返回失败");
    CHECK(async_k.ek_len == sync_k.ek_len && memcmp(async_k.ek, sync_k.ek, sync_k.ek_len) == 0,
          "异步 keygen ek 和同步不一致");
    CHECK(async_k.dk_len == sync_k.dk_len && memcmp(async_k.dk, sync_k.dk, sync_k.dk_len) == 0,
          "异步 keygen dk 和同步不一致");

    /* 同步 encaps / decaps 作为对照 */
    sync_e.lib = async_e.lib = l;
    sync_e.propq = async_e.propq = prop;
    sync_e.op = async_e.op = 1;
    memcpy(sync_e.ek, sync_k.ek, EK_MAX);
    sync_e.ek_len = EK_MAX;
    for (i = 0; i < 32; i++)
        sync_e.ikme[i] = (unsigned char)(0xa0 + i);
    memcpy(async_e.ek, sync_e.ek, EK_MAX);
    async_e.ek_len = EK_MAX;
    memcpy(async_e.ikme, sync_e.ikme, 32);
    CHECK(kem_job_fn(&sync_e) && sync_e.ok, "同步 encaps");

    run_job(kem_job_tramp, &async_e, 1, 0, &run);
    CHECK(async_e.ok, "异步 encaps 返回失败");
    CHECK(async_e.ct_len == sync_e.ct_len && memcmp(async_e.ct, sync_e.ct, sync_e.ct_len) == 0
          && memcmp(async_e.k, sync_e.k, 32) == 0, "异步 encaps 和同步不一致");

    sync_d.lib = async_d.lib = l;
    sync_d.propq = async_d.propq = prop;
    sync_d.op = async_d.op = 2;
    memcpy(sync_d.dk, sync_k.dk, DK_MAX);
    sync_d.dk_len = DK_MAX;
    memcpy(sync_d.ct, sync_e.ct, CT_MAX);
    sync_d.ct_len = CT_MAX;
    memcpy(async_d.dk, sync_d.dk, DK_MAX);
    async_d.dk_len = DK_MAX;
    memcpy(async_d.ct, sync_d.ct, CT_MAX);
    async_d.ct_len = CT_MAX;
    CHECK(kem_job_fn(&sync_d) && sync_d.ok && memcmp(sync_d.k, sync_e.k, 32) == 0, "同步 decaps");

    run_job(kem_job_tramp, &async_d, 1, 0, &run);
    CHECK(async_d.ok && memcmp(async_d.k, sync_d.k, 32) == 0, "异步 decaps 和同步不一致");
    printf("  ok   同步/异步 keygen、encaps、decaps 逐位一致，首次让出 %lld us（时延 %ld us）\n",
           run.first_pause_us, delay_us);
}

/* ---------- 并发 / 提前恢复 / 多线程 / fork ---------- */

struct job_slot {
    struct kem_job job;
    ASYNC_JOB *async_job;
    ASYNC_WAIT_CTX *wctx;
    int funcret;
    int ret;
    long long t_start;
    long long t_pause;
};

static void test_parallel_and_early(void)
{
    const int n = 4;
    struct job_slot slots[4];
    long long t0 = now_us(), total;
    int i, done;
    const char *prop = "provider=yuanpqc";

    printf("[2] %d 个 job 并发 + 提前恢复\n", n);
    for (i = 0; i < n; i++) {
        memset(&slots[i], 0, sizeof(slots[i]));
        slots[i].job.lib = lib;
        slots[i].job.propq = prop;
        slots[i].job.op = 0;
        fill_seed(slots[i].job.seed, i);
        slots[i].wctx = ASYNC_WAIT_CTX_new();
        CHECK(slots[i].wctx != NULL, "waitctx");
    }
    t0 = now_us();
    /* 全部启动：都应该很快让出 */
    for (i = 0; i < n; i++) {
        slots[i].ret = start_job(&slots[i].async_job, slots[i].wctx, &slots[i].funcret,
                                 kem_job_tramp, &slots[i].job);
        slots[i].t_start = now_us();
        CHECK(slots[i].ret == ASYNC_PAUSE, "并发 job %d 第一次没有让出（ret=%d）", i, slots[i].ret);
    }
    /* 第 0 个不等完成再恢复一次：任务没完，应该再次让出 */
    slots[0].ret = start_job(&slots[0].async_job, slots[0].wctx, &slots[0].funcret,
                             kem_job_tramp, &slots[0].job);
    CHECK(slots[0].ret == ASYNC_PAUSE, "提前恢复时应当继续让出（ret=%d）", slots[0].ret);

    done = 0;
    while (done < n) {
        int progress = 0;

        for (i = 0; i < n; i++) {
            if (slots[i].ret == ASYNC_FINISH)
                continue;
            if (wait_waitctx_fds(slots[i].wctx, 20)) {
                slots[i].ret = start_job(&slots[i].async_job, slots[i].wctx, &slots[i].funcret,
                                         kem_job_tramp, &slots[i].job);
                if (slots[i].ret == ASYNC_FINISH) {
                    done++;
                    progress = 1;
                } else if (slots[i].ret != ASYNC_PAUSE) {
                    CHECK(0, "并发 job %d 返回 %d", i, slots[i].ret);
                    slots[i].ret = ASYNC_FINISH;
                    done++;
                }
            }
        }
        if (!progress && now_us() - t0 > (long long)delay_us * 20) {
            CHECK(0, "并发 job 超时（done=%d）", done);
            break;
        }
    }
    total = now_us() - t0;
    for (i = 0; i < n; i++) {
        CHECK(slots[i].job.ok, "并发 job %d 结果失败", i);
        ASYNC_WAIT_CTX_free(slots[i].wctx);
    }
    /* 4 个 20ms 的 job 串行要 80ms，并发应当明显小于 3 个时延 */
    CHECK(total < (long long)delay_us * 3, "并发 job 总耗时 %lld us，没有重叠", total);
    printf("  ok   %d 个 job 并发总耗时 %lld us（单个时延 %ld us，串行应约 %ld us）\n",
           n, total, delay_us, delay_us * n);
}

struct thread_arg {
    OSSL_LIB_CTX *lib;
    int index;
    int ok;
};

static void *thread_main(void *v)
{
    struct thread_arg *a = v;
    struct kem_job job;
    struct job_run run;

    memset(&job, 0, sizeof(job));
    job.lib = a->lib;
    job.propq = "provider=yuanpqc";
    job.op = 0;
    fill_seed(job.seed, 10 + a->index);
    run_job(kem_job_tramp, &job, 1, 0, &run);
    a->ok = job.ok && run.finished && run.pauses >= 1;
    return NULL;
}

static void test_threads(void)
{
    pthread_t th[4];
    struct thread_arg args[4];
    int i;

    printf("[3] 多线程各自跑 ASYNC job\n");
    for (i = 0; i < 4; i++) {
        args[i].lib = lib;
        args[i].index = i;
        args[i].ok = 0;
        CHECK(pthread_create(&th[i], NULL, thread_main, &args[i]) == 0, "pthread_create");
    }
    for (i = 0; i < 4; i++) {
        pthread_join(th[i], NULL);
        CHECK(args[i].ok, "线程 %d 异步 job 失败", i);
    }
    printf("  ok   4 个线程的异步 job 全部完成\n");
}

static void test_fork(void)
{
    pid_t pid;
    int status = 0;

    printf("[4] fork 后子进程异步执行\n");
    pid = fork();
    if (pid == 0) {
        struct kem_job job;
        struct job_run run;

        memset(&job, 0, sizeof(job));
        job.lib = lib;
        job.propq = "provider=yuanpqc";
        job.op = 0;
        fill_seed(job.seed, 20);
        run_job(kem_job_tramp, &job, 1, 0, &run);
        _exit(job.ok && run.finished && run.pauses >= 1 && failures == 0 ? 0 : 1);
    }
    CHECK(pid > 0, "fork");
    if (pid > 0) {
        CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0,
              "子进程异步 job 失败（status=%d）", status);
        printf("  ok   子进程异步 keygen 成功\n");
    }
}

/* ---------- ML-DSA / SM4 ---------- */

struct dsa_job {
    OSSL_LIB_CTX *lib;
    int op;                     /* 0 keygen, 1 sign */
    unsigned char seed[32];
    unsigned char pk[2592], sk[4896];
    size_t pk_len, sk_len;
    unsigned char sig[8192];
    size_t sig_len;
    int ok;
};

static const unsigned char dsa_msg[] = "yuanpqc async job ML-DSA-65 sign test message";

static int dsa_job_fn(void *v)
{
    struct dsa_job *a = v;
    EVP_PKEY *pkey = NULL;
    EVP_PKEY_CTX *ctx = NULL;
    OSSL_PARAM params[2];
    int ok = 0;

    a->ok = 0;
    if (a->op == 0) {
        ctx = EVP_PKEY_CTX_new_from_name(a->lib, "ML-DSA-65", "provider=yuanpqc");
        params[0] = OSSL_PARAM_construct_octet_string(OSSL_PKEY_PARAM_ML_DSA_SEED, a->seed, 32);
        params[1] = OSSL_PARAM_construct_end();
        ok = ctx != NULL && EVP_PKEY_keygen_init(ctx) > 0 && EVP_PKEY_CTX_set_params(ctx, params) > 0
             && EVP_PKEY_generate(ctx, &pkey) > 0
             && EVP_PKEY_get_octet_string_param(pkey, OSSL_PKEY_PARAM_PUB_KEY, a->pk, sizeof(a->pk), &a->pk_len)
             && EVP_PKEY_get_octet_string_param(pkey, OSSL_PKEY_PARAM_PRIV_KEY, a->sk, sizeof(a->sk), &a->sk_len);
    } else {
        int det = 1;

        ctx = EVP_PKEY_CTX_new_from_name(a->lib, "ML-DSA-65", "provider=yuanpqc");
        params[0] = OSSL_PARAM_construct_octet_string(OSSL_PKEY_PARAM_PRIV_KEY, a->sk, a->sk_len);
        params[1] = OSSL_PARAM_construct_end();
        ok = ctx != NULL && EVP_PKEY_fromdata_init(ctx) > 0
             && EVP_PKEY_fromdata(ctx, &pkey, EVP_PKEY_KEYPAIR, params) > 0;
        EVP_PKEY_CTX_free(ctx);
        ctx = ok ? EVP_PKEY_CTX_new_from_pkey(a->lib, pkey, "provider=yuanpqc") : NULL;
        {
            OSSL_PARAM sp[2];

            sp[0] = OSSL_PARAM_construct_int(OSSL_SIGNATURE_PARAM_DETERMINISTIC, &det);
            sp[1] = OSSL_PARAM_construct_end();
            a->sig_len = sizeof(a->sig);
            ok = ctx != NULL && EVP_PKEY_sign_init_ex2(ctx, NULL, sp) > 0
                 && EVP_PKEY_sign(ctx, a->sig, &a->sig_len, dsa_msg, sizeof(dsa_msg) - 1) > 0;
        }
    }
    EVP_PKEY_CTX_free(ctx);
    EVP_PKEY_free(pkey);
    a->ok = ok;
    return ok;
}

static int dsa_job_tramp(void *v)
{
    return dsa_job_fn(*(struct dsa_job **)v);
}

static void test_dsa(void)
{
    struct dsa_job sync_k, async_k, sync_s, async_s;
    struct job_run run;
    EVP_MD_CTX *mctx;
    EVP_PKEY_CTX *pctx = NULL;
    EVP_PKEY *pkey;
    OSSL_PARAM params[2];
    int i;

    printf("[5] ML-DSA-65：keygen / deterministic sign 同步与异步一致\n");
    memset(&sync_k, 0, sizeof(sync_k));
    memset(&async_k, 0, sizeof(async_k));
    memset(&sync_s, 0, sizeof(sync_s));
    memset(&async_s, 0, sizeof(async_s));
    for (i = 0; i < 32; i++)
        sync_k.seed[i] = (unsigned char)(0x40 + i);
    memcpy(async_k.seed, sync_k.seed, 32);
    sync_k.lib = async_k.lib = lib;
    sync_k.op = async_k.op = 0;
    CHECK(dsa_job_fn(&sync_k) && sync_k.ok, "同步 ML-DSA keygen");

    run_job(dsa_job_tramp, &async_k, 1, 0, &run);
    CHECK(async_k.ok && async_k.pk_len == sync_k.pk_len && async_k.sk_len == sync_k.sk_len
          && memcmp(async_k.pk, sync_k.pk, sync_k.pk_len) == 0
          && memcmp(async_k.sk, sync_k.sk, sync_k.sk_len) == 0, "异步 ML-DSA keygen 不一致");

    sync_s.lib = async_s.lib = lib;
    sync_s.op = async_s.op = 1;
    memcpy(sync_s.sk, sync_k.sk, sync_k.sk_len);
    sync_s.sk_len = sync_k.sk_len;
    memcpy(async_s.sk, sync_k.sk, sync_k.sk_len);
    async_s.sk_len = sync_k.sk_len;
    CHECK(dsa_job_fn(&sync_s) && sync_s.ok, "同步 ML-DSA sign");

    run_job(dsa_job_tramp, &async_s, 1, 0, &run);
    CHECK(async_s.ok && async_s.sig_len == sync_s.sig_len
          && memcmp(async_s.sig, sync_s.sig, sync_s.sig_len) == 0, "异步 ML-DSA sign 不一致");

    /* 4 个异步 ML-DSA sign 并发：验证模拟器和 provider 在 worker 线程里没有共享可变状态
     * （lattice_signature.c 以前用函数内 static 数组，并发签名会互相覆盖，TLS 握手会报 decrypt error） */
    {
        const int n = 4;
        struct {
            struct dsa_job job;
            ASYNC_JOB *async_job;
            ASYNC_WAIT_CTX *wctx;
            int funcret, ret;
        } slots[4];
        long long t0 = now_us();
        int done = 0, k;

        for (i = 0; i < n; i++) {
            memset(&slots[i], 0, sizeof(slots[i]));
            slots[i].job = async_s;
            slots[i].job.ok = 0;
            slots[i].wctx = ASYNC_WAIT_CTX_new();
            CHECK(slots[i].wctx != NULL, "waitctx");
            slots[i].ret = start_job(&slots[i].async_job, slots[i].wctx, &slots[i].funcret,
                                     dsa_job_tramp, &slots[i].job);
            CHECK(slots[i].ret == ASYNC_PAUSE, "并发 ML-DSA job %d 第一次没有让出（ret=%d）", i, slots[i].ret);
        }
        while (done < n) {
            int progress = 0;

            for (i = 0; i < n; i++) {
                if (slots[i].ret == ASYNC_FINISH)
                    continue;
                if (wait_waitctx_fds(slots[i].wctx, 20)) {
                    slots[i].ret = start_job(&slots[i].async_job, slots[i].wctx, &slots[i].funcret,
                                             dsa_job_tramp, &slots[i].job);
                    if (slots[i].ret == ASYNC_FINISH) {
                        done++;
                        progress = 1;
                    } else if (slots[i].ret != ASYNC_PAUSE) {
                        CHECK(0, "并发 ML-DSA job %d 返回 %d", i, slots[i].ret);
                        slots[i].ret = ASYNC_FINISH;
                        done++;
                    }
                }
            }
            if (!progress && now_us() - t0 > (long long)delay_us * 20) {
                CHECK(0, "并发 ML-DSA job 超时（done=%d）", done);
                for (k = 0; k < n; k++) {
                    if (slots[k].ret != ASYNC_FINISH) {
                        slots[k].ret = ASYNC_FINISH;
                        done++;
                    }
                }
            }
        }
        for (i = 0; i < n; i++) {
            CHECK(slots[i].job.ok && slots[i].job.sig_len == sync_s.sig_len
                  && memcmp(slots[i].job.sig, sync_s.sig, sync_s.sig_len) == 0,
                  "并发 ML-DSA job %d 签名不一致", i);
            ASYNC_WAIT_CTX_free(slots[i].wctx);
        }
        printf("  ok   4 个并发 ML-DSA-65 异步签名与同步结果逐位一致\n");
    }

    /* 用默认 provider 验签，确认异步签名结果可用 */
    {
        EVP_PKEY_CTX *kctx = EVP_PKEY_CTX_new_from_name(lib, "ML-DSA-65", "provider=default");

        pkey = NULL;
        params[0] = OSSL_PARAM_construct_octet_string(OSSL_PKEY_PARAM_PUB_KEY, sync_k.pk, sync_k.pk_len);
        params[1] = OSSL_PARAM_construct_end();
        if (kctx != NULL && EVP_PKEY_fromdata_init(kctx) > 0)
            EVP_PKEY_fromdata(kctx, &pkey, EVP_PKEY_PUBLIC_KEY, params);
        EVP_PKEY_CTX_free(kctx);
    }
    mctx = EVP_MD_CTX_new();
    CHECK(pkey != NULL && mctx != NULL
          && EVP_DigestVerifyInit_ex(mctx, &pctx, NULL, lib, "provider=default", pkey, NULL) > 0
          && EVP_DigestVerify(mctx, async_s.sig, async_s.sig_len, dsa_msg, sizeof(dsa_msg) - 1) > 0,
          "默认 provider 验异步 ML-DSA 签名");
    EVP_MD_CTX_free(mctx);
    EVP_PKEY_free(pkey);
    printf("  ok   ML-DSA-65 keygen / sign 同步异步逐位一致，默认 provider 验签通过\n");
}

struct sm4_job {
    OSSL_LIB_CTX *lib;
    int op;                     /* 0 encrypt, 1 decrypt */
    unsigned char key[16], iv[12], aad[13];
    unsigned char in[4096], out[4096], tag[16];
    int out_len;
    int ok;
};

static int sm4_job_fn(void *v)
{
    struct sm4_job *a = v;
    EVP_CIPHER *cipher = NULL;
    EVP_CIPHER_CTX *ctx = NULL;
    int len = 0, total = 0, ok = 0;

    a->ok = 0;
    cipher = EVP_CIPHER_fetch(a->lib, "SM4-GCM", "provider=yuanpqc");
    ctx = EVP_CIPHER_CTX_new();
    if (cipher == NULL || ctx == NULL)
        goto end;
    if (a->op == 0) {
        ok = EVP_EncryptInit_ex2(ctx, cipher, a->key, a->iv, NULL) > 0
             && EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_AEAD_SET_IVLEN, sizeof(a->iv), NULL) > 0
             && EVP_EncryptUpdate(ctx, NULL, &len, a->aad, sizeof(a->aad)) > 0
             && EVP_EncryptUpdate(ctx, a->out, &len, a->in, sizeof(a->in)) > 0;
        total = len;
        ok = ok && EVP_EncryptFinal_ex(ctx, a->out + total, &len) > 0;
        total += len;
        ok = ok && EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_AEAD_GET_TAG, sizeof(a->tag), a->tag) > 0;
    } else {
        ok = EVP_DecryptInit_ex2(ctx, cipher, a->key, a->iv, NULL) > 0
             && EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_AEAD_SET_IVLEN, sizeof(a->iv), NULL) > 0
             && EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_AEAD_SET_TAG, sizeof(a->tag), a->tag) > 0
             && EVP_DecryptUpdate(ctx, NULL, &len, a->aad, sizeof(a->aad)) > 0
             && EVP_DecryptUpdate(ctx, a->out, &len, a->in, sizeof(a->in)) > 0;
        total = len;
        ok = ok && EVP_DecryptFinal_ex(ctx, a->out + total, &len) > 0;
        total += len;
    }
    a->out_len = total;
    a->ok = ok && total == (int)sizeof(a->in);
end:
    EVP_CIPHER_CTX_free(ctx);
    EVP_CIPHER_free(cipher);
    return a->ok;
}

static int sm4_job_tramp(void *v)
{
    return sm4_job_fn(*(struct sm4_job **)v);
}

static void test_sm4(void)
{
    struct sm4_job sync_e, async_e, async_d;
    struct job_run run;
    int i;

    printf("[6] SM4-GCM 4KB：加密 / 解密同步与异步一致\n");
    memset(&sync_e, 0, sizeof(sync_e));
    memset(&async_e, 0, sizeof(async_e));
    memset(&async_d, 0, sizeof(async_d));
    for (i = 0; i < 16; i++)
        sync_e.key[i] = (unsigned char)(i * 7 + 1);
    for (i = 0; i < 12; i++)
        sync_e.iv[i] = (unsigned char)(i + 3);
    for (i = 0; i < 13; i++)
        sync_e.aad[i] = (unsigned char)(0x20 + i);
    for (i = 0; i < (int)sizeof(sync_e.in); i++)
        sync_e.in[i] = (unsigned char)(i * 13 + 5);
    sync_e.lib = async_e.lib = async_d.lib = lib;
    sync_e.op = async_e.op = 0;
    async_d.op = 1;
    memcpy(async_e.key, sync_e.key, 16);
    memcpy(async_e.iv, sync_e.iv, 12);
    memcpy(async_e.aad, sync_e.aad, 13);
    memcpy(async_e.in, sync_e.in, sizeof(sync_e.in));
    CHECK(sm4_job_fn(&sync_e) && sync_e.ok, "同步 SM4-GCM 加密");

    run_job(sm4_job_tramp, &async_e, 1, 0, &run);
    CHECK(async_e.ok && async_e.out_len == sync_e.out_len
          && memcmp(async_e.out, sync_e.out, sync_e.out_len) == 0
          && memcmp(async_e.tag, sync_e.tag, 16) == 0, "异步 SM4-GCM 加密不一致");

    memcpy(async_d.key, sync_e.key, 16);
    memcpy(async_d.iv, sync_e.iv, 12);
    memcpy(async_d.aad, sync_e.aad, 13);
    memcpy(async_d.in, sync_e.out, sizeof(async_d.in));
    memcpy(async_d.tag, sync_e.tag, 16);
    run_job(sm4_job_tramp, &async_d, 1, 0, &run);
    CHECK(async_d.ok && memcmp(async_d.out, sync_e.in, sizeof(sync_e.in)) == 0,
          "异步 SM4-GCM 解密不一致");
    printf("  ok   SM4-GCM 加密 / 解密同步异步逐位一致\n");
}

/* ---------- async = no：回同步路径 ---------- */

static void test_async_off(void)
{
    OSSL_LIB_CTX *l2 = make_libctx("no");
    struct kem_job job;
    struct job_run run;
    long long t0;

    printf("[7] async = no 时回到同步路径\n");
    CHECK(l2 != NULL, "加载 async=no 的 libctx");
    if (l2 == NULL)
        return;
    memset(&job, 0, sizeof(job));
    job.lib = l2;
    job.propq = "provider=yuanpqc";
    job.op = 0;
    fill_seed(job.seed, 30);
    t0 = now_us();
    run_job(kem_job_tramp, &job, 0, 0, &run);
    CHECK(job.ok, "async=no 的 keygen 失败");
    CHECK(run.pauses == 0, "async=no 不应让出（实际让出 %d 次）", run.pauses);
    CHECK(now_us() - t0 >= delay_us * 3 / 4, "async=no 没有走同步路径");
    OSSL_LIB_CTX_free(l2);
    printf("  ok   async = no：第一次 ASYNC_start_job 直接完成，耗时 %lld us\n", run.total_us);
}

/* S4-1：忙时轮询 / 空闲 eventfd 的混合通知（async_spin_us） */
static void test_hybrid(void)
{
    struct kem_job sync_k, spin_k, wait_k;
    struct job_run spin_run, wait_run;
    OSSL_LIB_CTX *l_spin, *l_wait;
    long saved_delay = delay_us;

    printf("[8] S4-1 混合通知：async_spin_us 内完成则不让出，超时回落 eventfd\n");
    l_spin = make_libctx_ex(NULL, "5000", "2000");
    l_wait = make_libctx_ex(NULL, "1000", "20000");
    CHECK(l_spin != NULL && l_wait != NULL, "加载 hybrid libctx");
    if (l_spin == NULL || l_wait == NULL)
        return;

    memset(&sync_k, 0, sizeof(sync_k));
    memset(&spin_k, 0, sizeof(spin_k));
    memset(&wait_k, 0, sizeof(wait_k));
    sync_k.lib = spin_k.lib = l_spin;
    sync_k.propq = spin_k.propq = "provider=yuanpqc";
    sync_k.op = spin_k.op = 0;
    fill_seed(sync_k.seed, 8);
    memcpy(spin_k.seed, sync_k.seed, 64);

    /* 时延 2ms < 忙等 5ms：第一次 ASYNC_start_job 直接 ASYNC_FINISH，不让出 */
    delay_us = 2000;
    run_job(kem_job_tramp, &spin_k, 0, 0, &spin_run);
    CHECK(spin_k.ok, "忙等命中：keygen 失败");
    CHECK(spin_run.finished && spin_run.pauses == 0, "忙等命中时不应让出（pauses=%d）", spin_run.pauses);
    CHECK(spin_run.total_us >= delay_us * 3 / 4, "忙等命中耗时 %lld us，未等到完成", spin_run.total_us);
    CHECK(kem_job_fn(&sync_k) && sync_k.ok, "忙等对照的一次同步 keygen 失败");
    CHECK(spin_k.ek_len == sync_k.ek_len && memcmp(spin_k.ek, sync_k.ek, sync_k.ek_len) == 0
          && spin_k.dk_len == sync_k.dk_len && memcmp(spin_k.dk, sync_k.dk, spin_k.dk_len) == 0,
          "忙等命中的结果和同步不一致");

    /* 时延 20ms > 忙等 1ms：忙等超时后回落 ASYNC_pause_job + eventfd */
    delay_us = 20000;
    wait_k.lib = l_wait;
    wait_k.propq = "provider=yuanpqc";
    wait_k.op = 0;
    fill_seed(wait_k.seed, 8);
    run_job(kem_job_tramp, &wait_k, 1, 0, &wait_run);
    CHECK(wait_k.ok, "忙等超时回落：keygen 失败");
    CHECK(wait_run.pauses >= 1, "忙等超时后应当让出并走 eventfd（pauses=%d）", wait_run.pauses);
    CHECK(wait_run.first_pause_us >= 700 && wait_run.first_pause_us < delay_us * 3 / 4,
          "首次让出 %lld us，应约等于忙等预算 1000 us", wait_run.first_pause_us);
    CHECK(wait_k.ek_len == sync_k.ek_len && memcmp(wait_k.ek, sync_k.ek, wait_k.ek_len) == 0
          && wait_k.dk_len == sync_k.dk_len && memcmp(wait_k.dk, sync_k.dk, wait_k.dk_len) == 0,
          "忙等超时回落的结果和同步不一致");
    printf("  ok   命中：0 次让出、耗时 %lld us；超时：让出 %d 次、首次让出 %lld us、总耗时 %lld us（时延 %ld us）\n",
           spin_run.total_us, wait_run.pauses, wait_run.first_pause_us, wait_run.total_us, delay_us);

    delay_us = saved_delay;
    OSSL_LIB_CTX_free(l_spin);
    OSSL_LIB_CTX_free(l_wait);
}

/* 应用用 ASYNC callback 通知时，worker 必须先跑完回调再让 job 返回（等 wake_done） */
static int callback_hit;

static int async_callback(void *arg)
{
    (void)arg;
    __atomic_store_n(&callback_hit, 1, __ATOMIC_RELEASE);
    return 1;
}

static void test_callback(OSSL_LIB_CTX *l)
{
    ASYNC_JOB *job = NULL;
    ASYNC_WAIT_CTX *wctx = ASYNC_WAIT_CTX_new();
    struct kem_job k;
    int funcret = -1, ret;
    long long t0 = now_us();

    printf("[9] ASYNC callback 通知路径\n");
    CHECK(wctx != NULL, "wait ctx");
    if (wctx == NULL)
        return;
    memset(&k, 0, sizeof(k));
    k.lib = l;
    k.propq = "provider=yuanpqc";
    k.op = 0;
    fill_seed(k.seed, 9);
    CHECK(ASYNC_WAIT_CTX_set_callback(wctx, async_callback, NULL), "set_callback");
    __atomic_store_n(&callback_hit, 0, __ATOMIC_RELEASE);
    ret = start_job(&job, wctx, &funcret, kem_job_tramp, &k);
    CHECK(ret == ASYNC_PAUSE, "callback 路径第一次没有让出（ret=%d）", ret);
    while (!__atomic_load_n(&callback_hit, __ATOMIC_ACQUIRE) && now_us() - t0 < delay_us * 3)
        usleep(200);
    CHECK(__atomic_load_n(&callback_hit, __ATOMIC_ACQUIRE), "callback 没被调用");
    if (ret == ASYNC_PAUSE) {
        ret = start_job(&job, wctx, &funcret, kem_job_tramp, &k);
        CHECK(ret == ASYNC_FINISH, "callback 后恢复返回 %d", ret);
    }
    CHECK(k.ok, "callback 路径 keygen 失败");
    ASYNC_WAIT_CTX_free(wctx);
    printf("  ok   callback 在完成时被调用，恢复后结果正确\n");
}

int main(int argc, char **argv)
{
    int i;

    if (argc < 2) {
        fprintf(stderr, "用法：%s <yuanpqc.so 所在目录>\n", argv[0]);
        return 2;
    }
    moddir = argv[1];
    setvbuf(stdout, NULL, _IONBF, 0);
    /* 环境变量形式的人为时延（默认 0，这里设成 20ms 用来观察异步让出） */
    {
        char buf[32];

        snprintf(buf, sizeof(buf), "%ld", delay_us);
        setenv("YUANQ_C_SIM_DELAY_US", buf, 1);
        setenv("YUANQ_C_ASYNC_THREADS", "32", 1);
    }
    lib = make_libctx(NULL);
    CHECK(lib != NULL, "加载 yuanpqc provider（backend=simulator）");
    if (lib == NULL)
        return 1;

    test_kem(lib);
    test_parallel_and_early();
    test_threads();
    test_fork();
    test_dsa();
    test_sm4();
    test_async_off();
    test_hybrid();
    test_callback(lib);

    for (i = 0; i < nloaded; i++)
        OSSL_PROVIDER_unload(loaded[i]);
    OSSL_LIB_CTX_free(lib);
    if (failures == 0) {
        printf("PASS\n");
        return 0;
    }
    printf("FAILED: %d\n", failures);
    return 1;
}
