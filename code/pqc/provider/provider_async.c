/*
 * yuanpqc provider 异步支持（S2-P6）：OpenSSL ASYNC job + 进程内工作线程池
 *
 * 应用（如 asynch_mode_nginx）在 ASYNC_start_job 里调 SSL_do_handshake / EVP 接口时，
 * provider 的后端运算跑在 job 的协程上下文里。耗时运算（ML-KEM / ML-DSA / SM2 / SM4 等）
 * 在这里检测 ASYNC_get_current_job()：
 *   - 没有 job（同步调用、配置加载、openssl 命令行）：返回 0，调用方按原来的同步路径直接算；
 *   - 有 job：把请求拷进任务，交给工作线程池，向 ASYNC_WAIT_CTX 注册一个 eventfd（或复用应用设的
 *     回调），然后 ASYNC_pause_job() 让出线程；工作线程算完写 eventfd / 调回调，应用事件循环
 *     看到 fd 可读后再次调 ASYNC_start_job，恢复后取回结果。
 *
 * 线程安全 / fork：
 *   - 任务自带输入输出缓冲的副本，工作线程不碰 job 栈和 __thread 缓冲，job 暂停期间调用方线程
 *     可以继续跑别的 job；
 *   - 每个 job 的 eventfd 只建一次，随 ASYNC_WAIT_CTX 释放时关闭（cleanup 回调），job 恢复时
 *     只把计数读空；不会在 worker 还在写的时候关 fd；
 *   - fork 后子进程用 getpid() 发现 pid 变了就重建锁和队列（父进程的工作线程在子进程里不存在）；
 *   - 最后一个 provider 卸载时停止并 join 工作线程，避免 provider 模块 dlclose 后线程还在跑。
 * Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
 */
#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <time.h>
#include <unistd.h>
#include <openssl/async.h>
#include <openssl/crypto.h>
#include "provider_internal.h"

#define ASYNC_MAX_WORKERS_LIMIT 256
#define ASYNC_STACK_BYTES       (512 * 1024)

struct async_task {
    struct provider_ctx *ctx;
    uint32_t opcode;
    uint8_t *in;
    size_t in_len;
    uint8_t *out;
    size_t out_cap;
    size_t out_len;
    uint32_t err;
    int done;
    int wake_done;              /* 唤醒动作（写 eventfd / 调回调）已完成 */
    /* 通知方式：应用设了 async callback 就调回调，否则写 eventfd */
    int use_cb;
    ASYNC_callback_fn cb;
    void *cb_arg;
    int efd;
    struct async_task *next;
};

static struct {
    pthread_mutex_t lock;
    pthread_cond_t cond;
    struct async_task *head, *tail;
    int total_threads;          /* 活着的（含空闲）工作线程数 */
    int idle_threads;
    int stopping;
    int thread_count;           /* threads[] 里已创建、待 join 的线程数 */
    int reinit;
    pid_t pid;
    pthread_t threads[ASYNC_MAX_WORKERS_LIMIT];
} pool = {
    .lock = PTHREAD_MUTEX_INITIALIZER,
    .cond = PTHREAD_COND_INITIALIZER,
};

static int provider_refs;

/* eventfd 在 ASYNC_WAIT_CTX 里用这个 key 登记（地址唯一） */
static const char async_fd_key;

static void async_fd_cleanup(ASYNC_WAIT_CTX *ctx, const void *key, OSSL_ASYNC_FD fd, void *custom)
{
    (void)ctx;
    (void)key;
    (void)custom;
    if (fd >= 0)
        close(fd);
}

/* fork 之后（pid 变了）重建锁和队列：父进程的工作线程在子进程里不存在，继承来的锁可能还被
 * 父进程的某个线程持着，不能去拿它。用 CAS 让子进程里第一个进来的线程做初始化。 */
static void pool_check_fork(void)
{
    pid_t pid = getpid();

    if (__atomic_load_n(&pool.pid, __ATOMIC_ACQUIRE) == pid)
        return;
    if (__atomic_exchange_n(&pool.reinit, 1, __ATOMIC_ACQ_REL) != 0) {
        while (__atomic_load_n(&pool.pid, __ATOMIC_ACQUIRE) != pid)
            sched_yield();
        return;
    }
    memset(&pool.lock, 0, sizeof(pool.lock));
    memset(&pool.cond, 0, sizeof(pool.cond));
    pthread_mutex_init(&pool.lock, NULL);
    pthread_cond_init(&pool.cond, NULL);
    pool.head = pool.tail = NULL;
    pool.total_threads = 0;
    pool.idle_threads = 0;
    pool.stopping = 0;
    pool.thread_count = 0;
    __atomic_store_n(&pool.pid, pid, __ATOMIC_RELEASE);
    __atomic_store_n(&pool.reinit, 0, __ATOMIC_RELEASE);
}

static void task_execute(struct async_task *t)
{
    int use_cb, efd;
    ASYNC_callback_fn cb;
    void *cb_arg;

    t->err = backend_dispatch_sync(t->ctx, t->opcode, t->in, t->in_len, t->out, t->out_cap, &t->out_len);
    /* 先把唤醒要用的信息拷到局部变量，再置 done：job 恢复后看到 done 就可以释放任务，
     * 工作线程此后不再碰 t */
    use_cb = t->use_cb;
    cb = t->cb;
    cb_arg = t->cb_arg;
    efd = t->efd;
    __atomic_store_n(&t->done, 1, __ATOMIC_RELEASE);
    if (use_cb) {
        if (cb != NULL)
            cb(cb_arg);
    } else if (efd >= 0) {
        uint64_t one = 1;
        ssize_t n = write(efd, &one, sizeof(one));

        (void)n;                    /* 计数满（EAGAIN）说明已经有唤醒信号，忽略 */
    }
    __atomic_store_n(&t->wake_done, 1, __ATOMIC_RELEASE);
}

static void *worker_main(void *arg)
{
    (void)arg;
    for (;;) {
        struct async_task *t;

        pthread_mutex_lock(&pool.lock);
        while (pool.head == NULL && !pool.stopping) {
            pool.idle_threads++;
            pthread_cond_wait(&pool.cond, &pool.lock);
            pool.idle_threads--;
        }
        if (pool.head == NULL && pool.stopping) {
            pool.total_threads--;
            pthread_mutex_unlock(&pool.lock);
            return NULL;
        }
        t = pool.head;
        pool.head = t->next;
        if (pool.head == NULL)
            pool.tail = NULL;
        pthread_mutex_unlock(&pool.lock);

        task_execute(t);
    }
}

/* 把任务排进队列；没有空闲线程且没到上限就新建一个。返回 0 表示线程池不可用（调用方同步执行） */
static int pool_submit(struct async_task *t, size_t max_threads)
{
    int spawn = 0;

    if (max_threads == 0)
        max_threads = 1;
    if (max_threads > ASYNC_MAX_WORKERS_LIMIT)
        max_threads = ASYNC_MAX_WORKERS_LIMIT;
    t->next = NULL;

    pthread_mutex_lock(&pool.lock);
    if (pool.stopping) {
        pthread_mutex_unlock(&pool.lock);
        return 0;
    }
    if (pool.idle_threads == 0 && (size_t)pool.total_threads < max_threads
        && pool.thread_count < ASYNC_MAX_WORKERS_LIMIT)
        spawn = 1;
    if (spawn) {
        pthread_attr_t attr;
        int rc;

        pthread_attr_init(&attr);
        pthread_attr_setstacksize(&attr, ASYNC_STACK_BYTES);
        rc = pthread_create(&pool.threads[pool.thread_count], &attr, worker_main, NULL);
        pthread_attr_destroy(&attr);
        if (rc == 0) {
            pool.thread_count++;
            pool.total_threads++;
        } else if (pool.total_threads == 0) {
            pthread_mutex_unlock(&pool.lock);
            return 0;
        }
    } else if (pool.total_threads == 0) {
        pthread_mutex_unlock(&pool.lock);
        return 0;
    }
    if (pool.tail != NULL)
        pool.tail->next = t;
    else
        pool.head = t;
    pool.tail = t;
    pthread_cond_signal(&pool.cond);
    pthread_mutex_unlock(&pool.lock);
    return 1;
}

static void pool_shutdown(void)
{
    int i, n;

    pool_check_fork();
    pthread_mutex_lock(&pool.lock);
    pool.stopping = 1;
    pthread_cond_broadcast(&pool.cond);
    n = pool.thread_count;
    pthread_mutex_unlock(&pool.lock);
    for (i = 0; i < n; i++)
        pthread_join(pool.threads[i], NULL);
    pthread_mutex_lock(&pool.lock);
    pool.thread_count = 0;
    pool.total_threads = 0;
    pool.idle_threads = 0;
    pool.stopping = 0;
    pthread_mutex_unlock(&pool.lock);
}

void async_provider_attach(struct provider_ctx *ctx)
{
    if (ctx->async_attached)
        return;
    pool_check_fork();
    if (__atomic_add_fetch(&provider_refs, 1, __ATOMIC_ACQ_REL) == 1) {
        pthread_mutex_lock(&pool.lock);
        pool.stopping = 0;
        pthread_mutex_unlock(&pool.lock);
    }
    ctx->async_attached = 1;
}

void async_provider_detach(struct provider_ctx *ctx)
{
    if (!ctx->async_attached)
        return;
    ctx->async_attached = 0;
    if (__atomic_sub_fetch(&provider_refs, 1, __ATOMIC_ACQ_REL) == 0)
        pool_shutdown();
}

/* 给当前 job 准备唤醒通道：应用设了 async callback 就用回调，否则建（或复用）eventfd 登记到 wait ctx */
static int setup_notify(ASYNC_JOB *job, struct async_task *t)
{
    ASYNC_WAIT_CTX *wctx = ASYNC_get_wait_ctx(job);
    ASYNC_callback_fn cb = NULL;
    void *cb_arg = NULL;
    OSSL_ASYNC_FD efd;
    void *custom = NULL;

    if (wctx == NULL)
        return 0;
    if (ASYNC_WAIT_CTX_get_callback(wctx, &cb, &cb_arg)) {
        t->use_cb = 1;
        t->cb = cb;
        t->cb_arg = cb_arg;
        t->efd = -1;
        return 1;
    }
    if (ASYNC_WAIT_CTX_get_fd(wctx, &async_fd_key, &efd, &custom) == 0) {
        efd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
        if (efd < 0)
            return 0;
        if (!ASYNC_WAIT_CTX_set_wait_fd(wctx, &async_fd_key, efd, NULL, async_fd_cleanup)) {
            close(efd);
            return 0;
        }
    }
    t->use_cb = 0;
    t->efd = efd;
    return 1;
}

/* S4-1 忙等：返回 1 = 任务在 spin_us 内完成；0 = 超时，交给原来的 pause + eventfd 路径 */
static int spin_for_done(struct async_task *t, size_t spin_us)
{
    struct timespec ts;
    uint64_t deadline;

    if (spin_us == 0)
        return 0;
    if (__atomic_load_n(&t->done, __ATOMIC_ACQUIRE))
        return 1;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    deadline = (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec
             + (uint64_t)spin_us * 1000ull;
    for (;;) {
        if (__atomic_load_n(&t->done, __ATOMIC_ACQUIRE))
            return 1;
        clock_gettime(CLOCK_MONOTONIC, &ts);
        if ((uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec >= deadline)
            return 0;
        sched_yield();
    }
}

static void drain_eventfd(int fd)
{
    uint64_t v;

    while (read(fd, &v, sizeof(v)) > 0)
        ;
}

int async_backend_run(struct provider_ctx *ctx, uint32_t opcode, const uint8_t *in, size_t in_len,
                      uint8_t *out, size_t out_cap, size_t *out_len, uint32_t *err_out)
{
    ASYNC_JOB *job;
    struct async_task *t;
    size_t cap = out_cap == 0 ? 1 : out_cap;
    uint32_t err;

    *out_len = 0;
    *err_out = YPQC_ERR_NONE;
    if (!ctx->async_enabled)
        return 0;
    job = ASYNC_get_current_job();
    if (job == NULL)
        return 0;

    pool_check_fork();
    t = OPENSSL_zalloc(sizeof(*t));
    if (t == NULL)
        return 0;
    t->in = OPENSSL_malloc(in_len == 0 ? 1 : in_len);
    t->out = OPENSSL_malloc(cap);
    if (t->in == NULL || t->out == NULL) {
        OPENSSL_clear_free(t->in, in_len == 0 ? 1 : in_len);
        OPENSSL_clear_free(t->out, cap);
        OPENSSL_free(t);
        return 0;
    }
    if (in_len != 0)
        memcpy(t->in, in, in_len);
    t->ctx = ctx;
    t->opcode = opcode;
    t->in_len = in_len;
    t->out_cap = cap;
    t->efd = -1;
    if (!setup_notify(job, t) || !pool_submit(t, ctx->async_threads)) {
        OPENSSL_clear_free(t->in, in_len == 0 ? 1 : in_len);
        OPENSSL_clear_free(t->out, cap);
        OPENSSL_free(t);
        return 0;
    }

    /*
     * S4-1：忙时轮询。只在 eventfd 通知路径上做（应用用 callback 时，callback 本身就是
     * 通知手段，不能在任务没 pause 时就提前回调）。在调用线程里等一小段：完成了就根本
     * 不让出，直接把结果拿走；超时再走原来的 pause + eventfd 让事件循环接管。
     * 完成后和下面恢复路径一样：等 worker 把 eventfd 写完再读空，避免留下一个假的可读事件。
     */
    if (!t->use_cb && spin_for_done(t, ctx->async_spin_us)) {
        while (__atomic_load_n(&t->wake_done, __ATOMIC_ACQUIRE) == 0)
            sched_yield();
        drain_eventfd(t->efd);
    } else {
        for (;;) {
            if (ASYNC_pause_job() == 0) {
                /* 协程切换失败：等任务结束再释放，返回内部错误（不留下悬空引用） */
                while (__atomic_load_n(&t->done, __ATOMIC_ACQUIRE) == 0) {
                    struct timespec ts = { 0, 1000000 };

                    nanosleep(&ts, NULL);
                }
                err = YPQC_ERR_INTERNAL;
                break;
            }
            if (!t->use_cb)
                drain_eventfd(t->efd);
            if (__atomic_load_n(&t->done, __ATOMIC_ACQUIRE)) {
                /* 等唤醒动作做完再返回：应用随后可能释放 ASYNC_WAIT_CTX 并关闭 eventfd。
                 * 期间 worker 可能刚把信号写进 eventfd（job 是被别的 fd 提前唤醒的），再读空一次。
                 * callback 路径也要等：worker 是先置 done 再调回调，不等的话回调可能在
                 * 任务/等待上下文释放之后才执行。 */
                while (__atomic_load_n(&t->wake_done, __ATOMIC_ACQUIRE) == 0)
                    sched_yield();
                if (!t->use_cb)
                    drain_eventfd(t->efd);
                break;
            }
            /* 应用被别的 fd 唤醒后提前恢复了 job：任务还没完，继续让出 */
        }
    }
    err = t->err;
    *err_out = err;
    if (err == YPQC_ERR_NONE) {
        *out_len = t->out_len;
        if (out_cap != 0)
            memcpy(out, t->out, out_cap);
    }
    OPENSSL_clear_free(t->in, in_len == 0 ? 1 : in_len);
    OPENSSL_clear_free(t->out, cap);
    OPENSSL_cleanse(t, sizeof(*t));
    OPENSSL_free(t);
    return 1;
}
