// SPDX-License-Identifier: GPL-2.0
/*
 * Copyright (c) 2026 苏州垣易科技有限公司 (YuanGrid)
 *
 * engine_irq.c - PQC / 国密加速引擎的完成中断（MSI-X 向量 + 等待队列）
 *
 * 为什么和网卡队列不共用、又不用额外向量：
 *   - 网卡的队列向量上有 NAPI、会重新武装 QDMA 的 PIDX/CIDX，引擎的完成事件和它们没有任何关系，
 *     混在一条线上就要在网卡的中断处理里判断"这次是谁"，还会让引擎的完成时延受收包突发影响；
 *   - PF0 的 MSI-X 表只有 10 个（8 队列 + user + error），再单独占一个就得把队列挤成 7 个——
 *     实测（2026-12-22）PF0 7 队列时 HTTPS PQC 掉 60%，所以不占队列向量；
 *   - 改用 user 向量（编号 num_q_vectors，PF0 上是 8）：这个 RTL 里 user 向量没有接中断源
 *     （QDMA 的 usr_irq_in_vld 固定 0），原来只是挂了个只打印的 onic-user 处理函数。
 *     以后 RTL 把引擎 irq 接到 QDMA 的 usr_irq（usr_irq_in_vec=8、fnc=0）就走这条线。
 *   - 只由 master PF（PF0）申请：引擎是整张卡共用的一份（BAR2 两个 PF 看到同一套 shell 寄存器），
 *     申请两条向量没有意义。等待队列和计数器是模块级的，用哪个 PF 的 /dev/yuanpqc 都能被唤醒。
 *
 * 中断处理只做一件事：wake_up_all。**不在硬中断里读引擎寄存器**——引擎寄存器要过
 * engine_axil_bridge（引擎时钟不在时每次访问要等 2048 周期超时，约 16µs），在硬中断里
 * 连读 16 条 lane 的 STATUS 会把中断关得太久。被唤醒的线程自己读本 lane 的 STATUS 判断
 * done / error，所以这个中断只是一个"可能好了"的通知：
 *   - 共享向量、多 lane 并发时被唤醒的线程不是完成的那一条 → 它读自己的 STATUS 看到没完成，接着等；
 *   - 伪中断 / 别的事件落到这条线上 → 同上，什么都不坏；
 *   - 引擎根本没接中断（当前镜像） → 等到超时，由 crypto_device.c 按超时处理。
 *
 * 当前镜像（B0026）的状态：crypto_engine.sv 有 irq 输出（engine_core 的 `ctrl_ie & done`），
 * 但 shell_top.sv 里 `crypto_engine_inst` 的 `.irq ()` 是悬空的，QDMA 的 usr_irq 输入也固定为 0，
 * 所以**这条向量不会真的收到中断**。软件这边先按最终形态做好：最后一条 lane 的
 * `GET_IRQ` 会报 supported=1、events 一直是 0，engine_check 的 irq 后端据此如实报不可用，
 * RTL 把 irq 接到 QDMA 之后不用改任何软件。
 */

#include <linux/version.h>
#include <linux/module.h>
#include <linux/moduleparam.h>
#include <linux/kernel.h>
#include <linux/pci.h>
#include <linux/interrupt.h>
#include <linux/wait.h>
#include <linux/jiffies.h>
#include <linux/mutex.h>
#include <linux/atomic.h>
#include <linux/string.h>

#include "engine_irq.h"

#define YPQC_ENGINE_IRQ_NAME  "yuannic-pqc"
#define YPQC_IRQ_TIMEOUT_MIN  1U
#define YPQC_IRQ_TIMEOUT_MAX  60000U

/*
 * 1 = 让引擎完成事件用 PF0 的 user MSI-X 向量（默认）。
 * 这个 RTL 里 user 向量没有接中断源，给引擎不占队列向量（PF0 保持 8 队列）；
 * 设 0 就不申请，user 向量照旧挂 onic-user，/dev/yuanpqc 的中断等待模式返回 -EOPNOTSUPP。
 */
static int engine_irq_enable = 1;
module_param(engine_irq_enable, int, 0444);
MODULE_PARM_DESC(engine_irq_enable,
		 "引擎完成事件使用 PF0 user MSI-X 向量（1 = 使用，默认；0 = 不使用）");

/* 中断等待模式的单次超时；和轮询模式（crypto_device.c 的 ENGINE_POLL_MAX_US = 200ms）取齐 */
static int engine_irq_timeout_ms = 200;
module_param(engine_irq_timeout_ms, int, 0444);
MODULE_PARM_DESC(engine_irq_timeout_ms,
		 "中断等待模式的单次超时，毫秒（默认 200，和 udelay 轮询模式的超时一致）");

static DECLARE_WAIT_QUEUE_HEAD(ypqc_complete_wait);

static DEFINE_MUTEX(ypqc_irq_lock);
static struct pci_dev *ypqc_irq_pdev;      /* 申请了向量的卡；NULL = 还没申请 */
static int ypqc_irq_vid = -1;              /* MSI-X 向量号 */
static int ypqc_irq_number = -1;           /* Linux irq 号 */

/* 共享中断的 dev_id：只要地址唯一即可（free_irq 要用同一个） */
static int ypqc_irq_cookie;

static atomic_t ypqc_irq_events = ATOMIC_INIT(0);   /* 收到的中断次数 */
static atomic_t ypqc_irq_waits = ATOMIC_INIT(0);    /* 进入中断等待的次数 */
static atomic_t ypqc_irq_timeouts = ATOMIC_INIT(0); /* 等待超时的次数 */

int ypqc_engine_irq_wanted(void)
{
	return engine_irq_enable ? 1 : 0;
}

unsigned int ypqc_engine_irq_timeout_ms(void)
{
	int ms = engine_irq_timeout_ms;

	if (ms < (int)YPQC_IRQ_TIMEOUT_MIN)
		ms = YPQC_IRQ_TIMEOUT_MIN;
	if (ms > (int)YPQC_IRQ_TIMEOUT_MAX)
		ms = YPQC_IRQ_TIMEOUT_MAX;
	return (unsigned int)ms;
}

static irqreturn_t ypqc_engine_irq_handler(int irq, void *dev_id)
{
	atomic_inc(&ypqc_irq_events);
	/*
	 * 只发通知，不在这里读引擎寄存器（理由见文件头）。wake_up_all 在硬中断上下文里是安全的；
	 * 每个等待者的条件由它自己重新求值，所以"唤醒的是别人"不会丢事件。
	 */
	wake_up_all(&ypqc_complete_wait);
	return IRQ_HANDLED;
}

/**
 * ypqc_engine_irq_setup - 把引擎完成中断挂到一个 MSI-X 向量上
 * @pdev: 网卡（master PF）
 * @vid:  helper_library.c 预留出来的向量号
 *
 * 返回值：0 成功；负数失败（已有向量 -EBUSY、向量号不合法 -ENODEV / -EINVAL、request_irq 的错误）。
 * 失败不影响网卡：/dev/yuanpqc 只是没有中断等待模式。
 */
int ypqc_engine_irq_setup(struct pci_dev *pdev, int vid)
{
	int irq, ret = 0;

	if (!pdev)
		return -EINVAL;
	if (vid < 0)
		return -EINVAL;

	mutex_lock(&ypqc_irq_lock);
	if (ypqc_irq_pdev) {
		ret = -EBUSY;
		goto out;
	}

	irq = pci_irq_vector(pdev, (unsigned int)vid);
	if (irq < 0) {
		ret = -ENODEV;
		goto out;
	}

	/*
	 * IRQF_SHARED：这条向量和 PF0 的最后一条队列共用（QDMA 每个 function 只有 8 个向量，
	 * 向量号按 8 取模，详见 helper_library.c 的 onic_acquire_msix_vectors 注释）。
	 * 共享时 dev_id 必须唯一且非 NULL，这里用模块内的 ypqc_irq_cookie。
	 * 处理函数固定返回 IRQ_HANDLED（不读引擎寄存器，理由见文件头）；同一条线上的队列
	 * 处理函数也会正常返回 IRQ_HANDLED，不会被当成伪中断。
	 */
	ret = request_irq(irq, ypqc_engine_irq_handler, IRQF_SHARED,
			  YPQC_ENGINE_IRQ_NAME, &ypqc_irq_cookie);
	if (ret)
		goto out;

	ypqc_irq_pdev = pdev;
	ypqc_irq_vid = vid;
	ypqc_irq_number = irq;
	pr_info("yuanpqc: 引擎完成中断挂在 MSI-X 向量 %d（irq %d）\n", vid, irq);
out:
	mutex_unlock(&ypqc_irq_lock);
	return ret;
}

/**
 * ypqc_engine_irq_teardown - 释放引擎完成向量（幂等）
 * @pdev: 释放谁的向量；NULL = 无论是谁都释放
 *
 * 必须在 pci_free_irq_vectors 之前调用（否则 pci_irq_vector 已经查不到这个向量）。
 * 释放前把等待者全叫醒：它们会看到 supported 变成 0 / 自己的 STATUS 没完成，按超时处理。
 */
void ypqc_engine_irq_teardown(struct pci_dev *pdev)
{
	int irq = -1;

	mutex_lock(&ypqc_irq_lock);
	if (ypqc_irq_pdev && (!pdev || ypqc_irq_pdev == pdev)) {
		irq = ypqc_irq_number;
		ypqc_irq_pdev = NULL;
		ypqc_irq_vid = -1;
		ypqc_irq_number = -1;
	}
	mutex_unlock(&ypqc_irq_lock);

	if (irq >= 0) {
		free_irq(irq, &ypqc_irq_cookie);
		pr_info("yuanpqc: 引擎完成中断已释放\n");
	}
	wake_up_all(&ypqc_complete_wait);
}

wait_queue_head_t *ypqc_engine_irq_waitqueue(void)
{
	wait_queue_head_t *wq = NULL;

	mutex_lock(&ypqc_irq_lock);
	if (ypqc_irq_pdev)
		wq = &ypqc_complete_wait;
	mutex_unlock(&ypqc_irq_lock);
	return wq;
}

void ypqc_engine_irq_note_wait(void)
{
	atomic_inc(&ypqc_irq_waits);
}

void ypqc_engine_irq_note_timeout(void)
{
	atomic_inc(&ypqc_irq_timeouts);
}

void ypqc_engine_irq_stats(struct ypqc_irq_info *out)
{
	if (!out)
		return;

	memset(out, 0, sizeof(*out));
	mutex_lock(&ypqc_irq_lock);
	if (ypqc_irq_pdev) {
		out->supported = 1;
		out->vector = (uint32_t)ypqc_irq_vid;
		out->irq = (uint32_t)ypqc_irq_number;
	} else {
		out->supported = 0;
		out->vector = 0xFFFFFFFFu;
		out->irq = 0xFFFFFFFFu;
	}
	mutex_unlock(&ypqc_irq_lock);

	out->events = (uint32_t)atomic_read(&ypqc_irq_events);
	out->waits = (uint32_t)atomic_read(&ypqc_irq_waits);
	out->timeouts = (uint32_t)atomic_read(&ypqc_irq_timeouts);
}
