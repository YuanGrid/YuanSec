// SPDX-License-Identifier: GPL-2.0
/*
 * Copyright (c) 2026 苏州垣易科技有限公司 (YuanGrid)
 *
 * crypto_device.c - PQC / 国密加速引擎字符设备 /dev/yuanpqc（与 yuannic.ko 合并）
 *
 * 功能：
 *   同步 ioctl YPQC_IOCTL_EXECUTE（带超时轮询），通过 BAR2 0x100000 寄存器窗口
 *   把请求写进引擎 IN_BUF，启动，完成后把结果从 OUT_BUF 读回用户空间。
 *   此为 S1-4 "PIO 路径"，用于 bring-up、KAT 和错误对照。
 *   同一套请求还有中断等待模式 YPQC_IOCTL_EXECUTE_WAIT（S1-6 ②，2026-12-12）：不轮询，
 *   睡在 engine_irq.c 的完成等待队列上，由引擎完成中断唤醒后再读 STATUS 确认。
 *   数据面 DMA 环（建环 / 销环 / mmap / 生命周期）在 ring_device.c，本文件只做转发，
 *   两条路径互不影响。
 *
 * 两条路径（device_request.h 的 lane 字段选）：
 *   - lane 0..N-1：engine_lanes 的并行 lane。每 lane 独立寄存器组 / 一块 IN / 一块 OUT
 *     （当前镜像各 8KB；大小由 lane 0 的 IN_SIZE 在 open 时探测，4KB 老镜像同一模块可用），
 *     不同 lane 同时可用。**每个 open 分到自己的 lane**，所以同一进程的多个线程各开一个 fd
 *     就是各自独占一个 lane，天然无锁；只有两个 fd 撞到同一 lane 时才会在 lane 锁上排队。
 *   - YPQC_LANE_LEGACY：旧的 engine_core 单实例（0x000 寄存器 + 0x10000/0x20000 各 8KB），
 *     一把全局锁串行。留着是为了 S1-1 的 engine_check 和现场排障，正常不再使用。
 *
 * 寄存器偏移（相对 BAR2 0x100000，定义见 device_request.h）：
 *   旧路径  ENGINE_ID 0x000  ENGINE_STATUS 0x014  ENGINE_OPCODE 0x018
 *           ENGINE_IN_BUF 0x10000 (8KB)  ENGINE_OUT_BUF 0x20000 (8KB)
 *   lane 路径  0x30000 + L*0x40 的寄存器组  0x40000 + L*(2*IN_SIZE) 的 IN(0)/OUT(IN_SIZE)
 *              （8KB 镜像：跨度 0x4000，OUT 偏移 0x2000；4KB 老镜像：跨度 0x2000，OUT 偏移 0x1000）
 *
 * 安全：
 *   - 每个 lane 一次只跑一个请求（lane 锁），缓冲按 in_len / out_len 精确读写，不越界。
 *   - 出错时 FPGA 保证两块缓冲整块清零，驱动不再单独清。
 *   - 引擎不在（镜像没有引擎、引擎时钟不在）时 ioctl 返回 -ENODEV，provider 据此回退软件。
 */

#include <linux/version.h>
#include <linux/module.h>
#include <linux/fs.h>
#include <linux/cdev.h>
#include <linux/uaccess.h>
#include <linux/slab.h>
#include <linux/pci.h>
#include <linux/delay.h>
#include <linux/mutex.h>
#include <linux/sched.h>
#include <linux/wait.h>
#include <linux/io.h>

#include "device_request.h"
#include "driver_private.h"
#include "ring_device.h"
#include "engine_irq.h"

/* BAR2 上引擎窗口的起始偏移 */
#define ENGINE_BAR2_BASE   0x100000UL

/* 旧路径（engine_core）寄存器偏移（相对 ENGINE_BAR2_BASE） */
#define ENGINE_REG_ID       0x000
#define ENGINE_REG_VERSION  0x004
#define ENGINE_REG_CTRL     0x010
#define ENGINE_REG_STATUS   0x014
#define ENGINE_REG_OPCODE   0x018
#define ENGINE_REG_IN_LEN   0x01C
#define ENGINE_REG_OUT_LEN  0x020
#define ENGINE_REG_CYCLES   0x024
#define ENGINE_REG_CAPABILITY 0x040
#define ENGINE_REG_IN_BUF   0x10000
#define ENGINE_REG_OUT_BUF  0x20000
#define ENGINE_BUF_MAX      (8192U)

/* 轮询超时：FPGA 125MHz 时桥硬件超时约 16µs，软件加够余量 */
#define ENGINE_POLL_MAX_US  200000   /* 200ms */
#define ENGINE_POLL_STEP_US     10
/*
 * S4-1：轮询先忙等一段再看一眼，而不是一上来就 udelay(10)。
 * 一次 BAR2 读本身约 0.8µs（PCIe + 桥握手），连续读天然有节奏，忙等期间
 * 完成能被立即看到；超过这段预算（引擎运算要几十 µs 到 ms）再退回
 * udelay 步进，不长期占着 CPU。128 次约 100µs，覆盖 ML-KEM 全部三个操作。
 */
#define ENGINE_POLL_SPIN_READS  128

/* 旧路径 CTRL / STATUS 位 */
#define ENGINE_CTRL_START   BIT(0)
#define ENGINE_CTRL_RESET   BIT(1)
#define ENGINE_ST_BUSY      BIT(0)
#define ENGINE_ST_DONE      BIT(1)
#define ENGINE_ST_ERR       BIT(2)
#define ENGINE_ST_DONE_CLR  BIT(1)   /* 写 1 清 done */

#define YPQC_CLASS_NAME  "yuanpqcClass"
#define YPQC_DEV_NAME    "yuanpqc"

/* 设备私有状态（全模块一个） */
struct ypqc_dev {
	struct cdev       cdev;
	struct class     *cls;
	struct device    *dev;
	dev_t             devno;

	void __iomem     *bar;          /* BAR2 映射，第一个 open 建立、最后一个 close 释放 */
	struct rw_semaphore map_lock;   /* 写：建 / 销毁映射；读：整个一次 ioctl 期间借用 bar */
	int               open_count;
	struct pci_dev   *pdev;         /* bar 对应的 pci_dev，换了卡要重新映射 */

	struct mutex      legacy_lock;  /* 旧 engine_core 路径：全局串行 */
	struct mutex      lane_lock[YPQC_MAX_LANES];   /* lane 路径：每 lane 一把 */
	atomic_t          next_lane;    /* 新 open 轮转分 lane，让并发线程尽量落在不同 lane */

	struct mutex      present_lock; /* 探测 / 等待：只保护 present / lanes / 等待队列 */
	int               present;      /* 1 = 引擎在，0 = 不在，-1 = 还没探测 */
	unsigned int      lanes;        /* 镜像里实际译码的 lane 数（探测得出，见 ypqc_lane_detect） */
	unsigned int      lane_buf;     /* 镜像里每块 lane 缓冲的字节数（同上，4KB / 8KB 自动适配） */
	wait_queue_head_t present_wait;
};

static struct ypqc_dev ypqc;
static bool ypqc_ready;

/* 由 control_device.c 提供，拿到当前选中的网卡 pci_dev（声明在 driver_private.h） */

/* ---------------------------------------------------------------- 寄存器访问 */

/* 引擎窗口里 index 处的 32 位寄存器（index = 字节偏移 / 4，超过 ADDR_W 的忽略） */
static u32 eng_rd(void __iomem *bar, u32 off)
{
	return ioread32(bar + ENGINE_BAR2_BASE + off);
}

static void eng_wr(void __iomem *bar, u32 off, u32 val)
{
	iowrite32(val, bar + ENGINE_BAR2_BASE + off);
}

/* ---------------------------------------------------------------- BAR2 映射 */

/**
 * ypqc_bar_get - 取 BAR2 映射，没有就建一个
 * @ppdev: 回填映射对应的 pci_dev（映射重建时调用者据此判断表项是否过期）
 *
 * 每个 open 期间映射常驻（open 时就建好），不在 ioctl 热路径上反复 ioremap 4MB。
 */
static void __iomem *ypqc_bar_get(struct pci_dev **ppdev)
{
	struct pci_dev *pdev = ynic_get_pci_dev();
	void __iomem *bar = NULL;

	if (!pdev)
		return NULL;

	down_write(&ypqc.map_lock);
	if (ypqc.bar && ypqc.pdev == pdev) {
		bar = ypqc.bar;             /* 常驻映射，直接复用 */
	} else {
		/* 第一次 open，或换了卡（选卡 ioctl 换了 net_pci_dev）：重建映射 */
		if (ypqc.bar) {
			void __iomem *old = ypqc.bar;

			ypqc.bar = NULL;
			ypqc.pdev = NULL;
			iounmap(old);
		}
		bar = pci_ioremap_bar(pdev, 2);
		if (bar) {
			ypqc.bar = bar;
			ypqc.pdev = pdev;
		}
		/* 换了卡：present / lanes 是上一张卡的探测结果，必须作废，否则
		 * 新卡的引擎状态和 lane 数会沿用旧卡的缓存（可能分到不存在的 lane）。
		 * 这三个字段由 present_lock 保护，这里按 map_lock → present_lock 的顺序
		 * 取一次（ypqc_engine_present 不会反向拿 map_lock，顺序一致，不会死锁）。 */
		mutex_lock(&ypqc.present_lock);
		ypqc.present = -1;
		ypqc.lanes = 0;
		wake_up_all(&ypqc.present_wait);
		mutex_unlock(&ypqc.present_lock);
	}
	*ppdev = pdev;
	up_write(&ypqc.map_lock);
	return bar;
}

/**
 * ypqc_bar_put - 最后一个 open 关闭时释放映射
 */
static void ypqc_bar_put(void)
{
	void __iomem *old;

	down_write(&ypqc.map_lock);
	old = ypqc.bar;
	ypqc.bar = NULL;
	ypqc.pdev = NULL;
	up_write(&ypqc.map_lock);
	if (old)
		iounmap(old);
}

/* ---------------------------------------------------------------- 引擎在位 */

/**
 * ypqc_engine_probe - 读 engine_core 的 ID 寄存器判断引擎在不在
 *
 * ID 在 0x000（engine_core），lane 寄存器组里没有 ID 寄存器，所以探测固定读这里。
 * 返回值：1 在、0 不在。只探一次（present_lock 下），之后的调用直接返回缓存值。
 * 引擎时钟由 clk_wiz 产生，上电后可能比 BAR2 晚一点就绪，所以不在时等一会儿再判一次。
 */
static int ypqc_engine_probe(void __iomem *bar)
{
	u32 id;
	int i;

	for (i = 0; i < 50; i++) {
		id = eng_rd(bar, ENGINE_REG_ID);
		if (id == YPQC_ENGINE_ID)
			return 1;
		if (i == 0)
			continue;
		msleep(20);                 /* 最多等 1s，给 clk_wiz 锁定时间 */
	}
	return 0;
}

/**
 * ypqc_lane_detect - 探测镜像里实际译码出来的 lane 数和每块缓冲大小
 * @bar:       BAR2 映射
 * @p_buf:     回填每块缓冲字节数（探测失败时填编译常量）
 *
 * 每 lane 的 IN_SIZE（0x24）由 RTL 返回 `BUF_WORDS * 4`；未译码的 lane 号落到
 * engine_core，那里 0x24 不是 IN_SIZE，读回 0。所以以 lane 0 的 IN_SIZE 为基准，
 * 往上数到第一个不相等的就是 lane 数。
 *
 * 缓冲大小也从 lane 0 读，而不是用编译常量：镜像把 `BUF_WORDS` 从 1024（4KB）改成
 * 2048（8KB）时驱动不用重编。读回值不像话（0、过小、非 2 的幂）时退回编译常量，
 * 保持老镜像 / 读回异常时的原有行为。
 */
static unsigned int ypqc_lane_detect(void __iomem *bar, unsigned int *p_buf)
{
	u32 buf;
	unsigned int lane;

	buf = eng_rd(bar, YPQC_LANE_REG_BASE + YPQC_LREG_IN_SIZE);
	if (buf < 1024 || buf > 65536 || (buf & (buf - 1)) != 0)
		buf = YPQC_LANE_BUF_BYTES;      /* 异常值：用编译常量 */
	*p_buf = buf;

	for (lane = 0; lane < YPQC_MAX_LANES; lane++) {
		u32 reg = YPQC_LANE_REG_BASE + lane * YPQC_LANE_REG_STRIDE;

		if (eng_rd(bar, reg + YPQC_LREG_IN_SIZE) != buf)
			break;
	}
	return lane ? lane : YPQC_MAX_LANES;
}

/**
 * ypqc_engine_present - 引擎是否可用（缓存，可等待）
 * @bar:    BAR2 映射
 * @wait:   引擎还没探测过且调用者愿意等时置位
 *
 * 返回 1 可用、0 不可用。没探测过时先探测；探测过"不在"就直接返回 0（不重复等 1s）。
 */
static int ypqc_engine_present(void __iomem *bar, bool wait)
{
	int present;

	mutex_lock(&ypqc.present_lock);
	present = ypqc.present;
	if (present < 0) {
		if (!wait) {
			mutex_unlock(&ypqc.present_lock);
			return 0;
		}
		ypqc.present = ypqc_engine_probe(bar);
		ypqc.lanes = ypqc.present ? ypqc_lane_detect(bar, &ypqc.lane_buf) : 0;
		present = ypqc.present;
		wake_up_all(&ypqc.present_wait);
	}
	mutex_unlock(&ypqc.present_lock);
	return present == 1;
}

/* ---------------------------------------------------------------- 等完成 */

/*
 * 两条"等完成"路径（S1-6 ②，2026-12-12）：
 *   - 轮询（默认）：udelay 一小步看一眼 STATUS，和原来完全一样，是 YPQC_IOCTL_EXECUTE 的行为；
 *   - 中断等待：睡在 engine_irq.c 的完成等待队列上，由引擎完成中断唤醒，醒来重新读 STATUS。
 *     引擎的完成中断只做 wake_up_all，不碰寄存器（见 engine_irq.c 文件头），所以这里每次被唤醒
 *     都要自己再看一遍 STATUS——共享向量、多 lane 并发时被唤醒的可能是别人，也可能是伪中断。
 * 两者超时都是 ENGINE_POLL_MAX_US（200ms，中断等待的超时时间由模块参数 engine_irq_timeout_ms 给）。
 */

/* 读一次 STATUS，返回"完成或出错"（wait_event 的条件） */
static int ypqc_lane_done(void __iomem *bar, u32 reg, u32 *pst)
{
	*pst = eng_rd(bar, reg + YPQC_LREG_STATUS);
	return !!(*pst & (YPQC_LST_DONE | YPQC_LST_ERROR));
}

/* 旧 engine_core 路径的同一个条件（ctx 不用，保持和 lane 路径一样的函数类型） */
static int ypqc_legacy_done(void __iomem *bar, u32 ctx, u32 *pst)
{
	(void)ctx;
	*pst = eng_rd(bar, ENGINE_REG_STATUS);
	return !(*pst & ENGINE_ST_BUSY);
}

/**
 * ypqc_wait_done - 等一次运算完成（轮询或中断等待）
 * @bar:      BAR2 映射
 * @irq_wait: 1 = 中断等待，0 = udelay 轮询
 * @done:     条件函数，读 STATUS 并返回"好了没有"
 * @ctx:      传给 done 的上下文（lane 路径是寄存器偏移，旧路径不用）
 * @pst:      回填最后读到的 STATUS
 *
 * 返回 0 = 条件已经满足（是不是 done 由调用者看 *pst）；-EOPNOTSUPP = 没有完成向量；
 * -EINTR = 等待被信号打断（引擎可能还在算）；超时也返回 0，*pst 里没有 done / error。
 */
static int ypqc_wait_done(void __iomem *bar, bool irq_wait,
			  int (*done)(void __iomem *, u32, u32 *), u32 ctx, u32 *pst)
{
	wait_queue_head_t *wq;
	long left;
	int elapsed = 0;

	if (!irq_wait) {
		unsigned int i;

		/* 先立即看一次，再忙等一小段（每次读 STATUS 本身就是一次 PCIe 往返，
		 * 约 0.8µs，不会把核锁死）；还没好再按 udelay 步进直到超时。 */
		for (i = 0; i <= ENGINE_POLL_SPIN_READS; i++) {
			if (done(bar, ctx, pst))
				return 0;
		}
		do {
			udelay(ENGINE_POLL_STEP_US);
			elapsed += ENGINE_POLL_STEP_US;
		} while (!done(bar, ctx, pst) && elapsed < ENGINE_POLL_MAX_US);
		return 0;
	}

	wq = ypqc_engine_irq_waitqueue();
	if (!wq)
		return -EOPNOTSUPP;

	ypqc_engine_irq_note_wait();
	left = wait_event_interruptible_timeout(*wq, done(bar, ctx, pst),
						msecs_to_jiffies(ypqc_engine_irq_timeout_ms()));
	if (left > 0)
		return 0;                       /* 被唤醒且真的好了（或已出错） */
	if (left == 0) {
		ypqc_engine_irq_note_timeout(); /* 超时：*pst 里没有 done / error */
		return 0;
	}
	/* 被信号打断：不自动重发（重发会让引擎收到两遍），交回用户态 */
	return -EINTR;
}

/* ---------------------------------------------------------------- lane 路径 */

/**
 * ypqc_execute_lane - 在指定 lane 上完成一次请求（调用者持有该 lane 的锁）
 * @bar:  BAR2 映射
 * @lane: lane 号 0..YPQC_MAX_LANES-1
 * @req:  请求；结果回填 status / cycles / out_len
 * @ibuf: 输入数据（in_len 字节）
 * @obuf: 输出缓冲（out_len 调用时是容量，返回时是实际字节数，最多 buf_max）
 * @buf_max: 本镜像每块 lane 缓冲的字节数（ypqc.lane_buf，4KB 或 8KB）
 *
 * lane 的地址跨度由 RTL 定死为「每块缓冲 × 2」（IN ‖ OUT），所以这里用探测出来的
 * buf_max 推步长和 OUT 偏移，而不是编译常量——镜像切回 4KB（BUF_WORDS=1024）时
 * 驱动不用重编也不会踩到相邻 lane。
 *
 * 返回 0 = ioctl 成功（算法错误在 req->status 里）；负数 = 驱动错误。
 */
static int ypqc_execute_lane(void __iomem *bar, unsigned int lane,
			     struct ypqc_request *req, const u8 *ibuf, u8 *obuf,
			     u32 buf_max, bool irq_wait)
{
	u32 reg = YPQC_LANE_REG_BASE + lane * YPQC_LANE_REG_STRIDE;
	u32 base = YPQC_LANE_BUF_BASE + lane * (buf_max * 2);
	u32 i, nwords, out_cap, st;
	int elapsed = 0;
	int ret;

	/* 超出本镜像的缓冲：按长度错返回，provider 据此回退软件 */
	if (req->in_len > buf_max || req->out_len > buf_max)
		return -EMSGSIZE;

	/* 上次留下的 done / error 先清掉；万一还在忙（同一 lane 被别的 fd 用过又异常退出），
	 * 软复位一次再继续，不要在这把锁里死等 */
	st = eng_rd(bar, reg + YPQC_LREG_STATUS);
	if (st & YPQC_LST_BUSY) {
		eng_wr(bar, reg + YPQC_LREG_CONTROL, YPQC_LCTRL_RESET);
		do {
			udelay(5);
			elapsed += 5;
			st = eng_rd(bar, reg + YPQC_LREG_STATUS);
		} while ((st & YPQC_LST_BUSY) && elapsed < 100000);
		if (st & YPQC_LST_BUSY)
			return -EBUSY;
	}
	if (st & (YPQC_LST_DONE | YPQC_LST_ERROR))
		eng_wr(bar, reg + YPQC_LREG_STATUS, YPQC_LST_DONE_CLR);

	/* 写 IN_BUF（按 32 位字，小端） */
	nwords = (req->in_len + 3) / 4;
	for (i = 0; i < nwords; i++) {
		u32 w = 0;

		memcpy(&w, ibuf + i * 4,
		       (i + 1) * 4 <= req->in_len ? 4 : req->in_len % 4);
		eng_wr(bar, base + i * 4, le32_to_cpu(w));
	}

	/* 提交：TAG（0）→ OPCODE → IN_LEN → CONTROL.start */
	eng_wr(bar, reg + YPQC_LREG_TAG, 0);
	eng_wr(bar, reg + YPQC_LREG_OPCODE, req->opcode);
	eng_wr(bar, reg + YPQC_LREG_IN_LEN, req->in_len);
	eng_wr(bar, reg + YPQC_LREG_CONTROL, YPQC_LCTRL_START);

	/* 等本 lane 的 done / error：轮询（默认）或睡在完成等待队列上 */
	st = 0;
	ret = ypqc_wait_done(bar, irq_wait, ypqc_lane_done, reg, &st);
	if (ret) {
		/* 被信号打断：引擎可能还在算，不软复位，让下一次提交前自己清 / 复位 */
		if (ret == -EINTR)
			return -EINTR;
		eng_wr(bar, reg + YPQC_LREG_CONTROL, YPQC_LCTRL_RESET);
		return ret;
	}

	if (!(st & (YPQC_LST_DONE | YPQC_LST_ERROR))) {
		/* 超时：软复位，不返回任何结果 */
		eng_wr(bar, reg + YPQC_LREG_CONTROL, YPQC_LCTRL_RESET);
		return -ETIMEDOUT;
	}

	req->status = st;
	req->cycles = eng_rd(bar, reg + YPQC_LREG_CYCLES);
	out_cap = req->out_len;
	req->out_len = eng_rd(bar, reg + YPQC_LREG_OUT_LEN);

	/* 清 done / error，给下一次 */
	eng_wr(bar, reg + YPQC_LREG_STATUS, YPQC_LST_DONE_CLR);

	if (st & YPQC_LST_ERROR) {
		/* FPGA 保证出错时 out_len = 0 且缓冲已清零 */
		req->out_len = 0;
		return 0;   /* ioctl 成功，错误码在 status 里 */
	}

	/* 读 OUT_BUF（不越过调用者给的容量，也不越过 lane 缓冲） */
	if (req->out_len > out_cap)
		req->out_len = out_cap;
	if (req->out_len > buf_max)
		req->out_len = buf_max;
	nwords = (req->out_len + 3) / 4;
	for (i = 0; i < nwords; i++) {
		u32 w = cpu_to_le32(eng_rd(bar, base + buf_max + i * 4));

		memcpy(obuf + i * 4, &w,
		       (i + 1) * 4 <= req->out_len ? 4 : req->out_len % 4);
	}

	return 0;
}

/* ---------------------------------------------------------------- 旧路径 */

/**
 * ypqc_execute_legacy - 走 engine_core 单实例（调用者持有 legacy_lock）
 */
static int ypqc_execute_legacy(void __iomem *bar, struct ypqc_request *req,
			       const u8 *ibuf, u8 *obuf, bool irq_wait)
{
	u32 i, nwords, val, out_cap;
	int ret;

	if (eng_rd(bar, ENGINE_REG_ID) != YPQC_ENGINE_ID)
		return -ENODEV;

	if (eng_rd(bar, ENGINE_REG_STATUS) & ENGINE_ST_BUSY)
		return -EBUSY;

	nwords = (req->in_len + 3) / 4;
	for (i = 0; i < nwords; i++) {
		u32 w = 0;

		memcpy(&w, ibuf + i * 4,
		       (i + 1) * 4 <= req->in_len ? 4 : req->in_len % 4);
		eng_wr(bar, ENGINE_REG_IN_BUF + i * 4, le32_to_cpu(w));
	}

	eng_wr(bar, ENGINE_REG_OPCODE, req->opcode);
	eng_wr(bar, ENGINE_REG_IN_LEN, req->in_len);
	eng_wr(bar, ENGINE_REG_CTRL, ENGINE_CTRL_START);

	val = 0;
	ret = ypqc_wait_done(bar, irq_wait, ypqc_legacy_done, 0, &val);
	if (ret) {
		if (ret == -EINTR)
			return -EINTR;
		eng_wr(bar, ENGINE_REG_CTRL, ENGINE_CTRL_RESET);
		return ret;
	}

	if (val & ENGINE_ST_BUSY) {
		eng_wr(bar, ENGINE_REG_CTRL, ENGINE_CTRL_RESET);
		return -ETIMEDOUT;
	}

	req->status = val;
	req->cycles = eng_rd(bar, ENGINE_REG_CYCLES);
	out_cap = req->out_len;
	req->out_len = eng_rd(bar, ENGINE_REG_OUT_LEN);

	eng_wr(bar, ENGINE_REG_STATUS, ENGINE_ST_DONE_CLR);

	if (val & ENGINE_ST_ERR) {
		req->out_len = 0;
		return 0;
	}

	if (req->out_len > out_cap)
		req->out_len = out_cap;
	if (req->out_len > ENGINE_BUF_MAX)
		req->out_len = ENGINE_BUF_MAX;
	nwords = (req->out_len + 3) / 4;
	for (i = 0; i < nwords; i++) {
		u32 w = cpu_to_le32(eng_rd(bar, ENGINE_REG_OUT_BUF + i * 4));

		memcpy(obuf + i * 4, &w,
		       (i + 1) * 4 <= req->out_len ? 4 : req->out_len % 4);
	}

	return 0;
}

/* ---------------------------------------------------------------- file_operations */

/* 每次 open 分配一个 lane：轮转挑一个没人用的，都有人用就按轮转号排队（lane 锁兜底） */
struct ypqc_file {
	unsigned int lane;
	struct ypqc_ring *ring;     /* 本 fd 的 DMA 环（S1-4 ②），一个 fd 最多一个 */
};

static int ypqc_open(struct inode *inode, struct file *file)
{
	struct ypqc_file *pf = kzalloc(sizeof(*pf), GFP_KERNEL);
	bool first;

	if (!pf)
		return -ENOMEM;

	/* open 时就把 BAR2 映射建好，ioctl 热路径不再 ioremap */
	down_write(&ypqc.map_lock);
	first = (ypqc.open_count == 0);
	up_write(&ypqc.map_lock);

	if (first) {
		struct pci_dev *pdev = NULL;

		if (!ypqc_bar_get(&pdev)) {
			kfree(pf);
			return -ENODEV;
		}
	}

	down_write(&ypqc.map_lock);
	ypqc.open_count++;
	up_write(&ypqc.map_lock);

	/* lane 数按镜像探测值轮转：N_LANES 改小后不会分到不存在 lane 上。
	 * 探测要等 BAR2 映射之后才有意义（可能在第一次 ioctl 时才做），
	 * 这时先给 0，第一次 ioctl 里会被夹到有效范围内。 */
	pf->lane = (unsigned int)atomic_inc_return(&ypqc.next_lane) %
		   (ypqc.lanes ? ypqc.lanes : 1u);
	file->private_data = pf;
	return 0;
}

static int ypqc_release(struct inode *inode, struct file *file)
{
	struct ypqc_file *pf = file->private_data;
	bool last = false;

	if (!pf)
		return 0;

	/*
	 * 进程退出 / kill -9 也会走到这里（内核先拆 mm 再 fput，映射先消失）：
	 * 先停环、等在途 DMA 排空、把共享内存清零，再释放。内存真正还给系统是在最后一个
	 * vma 关闭之后（ring_device.c 的引用计数），所以映射和 close 的先后顺序都安全。
	 * 换过卡时不拿新卡的 bar 去停旧环。
	 */
	if (pf->ring) {
		void __iomem *bar = NULL;

		down_read(&ypqc.map_lock);
		if (ypqc.bar && ypqc_ring_matches(pf->ring, ypqc.pdev))
			bar = ypqc.bar;
		ypqc_ring_detach(pf->ring, bar);
		up_read(&ypqc.map_lock);
		pf->ring = NULL;
	}

	kfree(pf);
	file->private_data = NULL;

	down_write(&ypqc.map_lock);
	if (--ypqc.open_count <= 0) {
		ypqc.open_count = 0;
		last = true;
	}
	up_write(&ypqc.map_lock);
	if (last)
		ypqc_bar_put();
	return 0;
}

/* 环内存 / doorbell 页的 mmap；没有建环的 fd 一律 -ENXIO */
static int ypqc_mmap(struct file *file, struct vm_area_struct *vma)
{
	struct ypqc_file *pf = file->private_data;

	if (!pf)
		return -ENXIO;
	return ypqc_ring_mmap(pf->ring, vma);
}

static long ypqc_ioctl(struct file *file, unsigned int cmd, unsigned long arg)
{
	struct ypqc_file *pf = file->private_data;
	struct ypqc_request req;
	void __iomem *bar;
	u8 *ibuf = NULL, *obuf = NULL;
	u32 cap;
	bool irq_wait;
	int ret = 0;

	if (!pf)
		return -EBADF;

	/* 中断 / 向量状态（S1-6 ②）：不要求引擎在，也不动映射，先处理掉 */
	if (cmd == YPQC_IOCTL_GET_IRQ) {
		struct ypqc_irq_info info;

		ypqc_engine_irq_stats(&info);
		return copy_to_user((void __user *)arg, &info, sizeof(info)) ? -EFAULT : 0;
	}

	/*
	 * 读锁一直持有到本次 ioctl 结束：切卡时 ypqc_bar_get 拿写锁 iounmap 旧映射，
	 * 这里持读锁就能保证它不会在请求执行期间把 bar 拆掉（原来的做法是拿到指针就
	 * 放锁，然后跑最长 200ms 的轮询，中间切卡就是 use-after-unmap）。
	 * 每 lane 的锁在更内层，顺序固定（map_lock 读 → lane_lock），不会反向。
	 */
	down_read(&ypqc.map_lock);
	bar = ypqc.bar;
	if (!bar) {
		up_read(&ypqc.map_lock);
		return -ENODEV;
	}
	if (!ypqc_engine_present(bar, true)) {
		up_read(&ypqc.map_lock);
		return -ENODEV;
	}

	if (cmd == YPQC_IOCTL_GET_INFO) {
		struct ypqc_info info;
		int i;

		memset(&info, 0, sizeof(info));
		info.id = eng_rd(bar, ENGINE_REG_ID);
		info.version = eng_rd(bar, ENGINE_REG_VERSION);
		for (i = 0; i < YPQC_CAPABILITY_WORDS; i++)
			info.capability[i] = eng_rd(bar, ENGINE_REG_CAPABILITY + i * 4);
		info.lanes = ypqc.lanes;
		info.lane_buf_bytes = ypqc.lane_buf ? ypqc.lane_buf : YPQC_LANE_BUF_BYTES;
		ret = copy_to_user((void __user *)arg, &info, sizeof(info)) ? -EFAULT : 0;
		goto out_free;
	}

	/* 建环 / 销环（S1-4 ②）：PIO 的路径完全不经过这里 */
	if (cmd == YPQC_IOCTL_RING_CREATE || cmd == YPQC_IOCTL_RING_DESTROY) {
		ret = ypqc_ring_ioctl(&pf->ring, ypqc.pdev, bar, cmd,
				      (void __user *)arg);
		goto out_free;
	}

	if (cmd != YPQC_IOCTL_EXECUTE && cmd != YPQC_IOCTL_EXECUTE_WAIT) {
		ret = -EINVAL;
		goto out_free;
	}

	/* 中断等待模式要求真有完成向量；没有就明确说不支持，别让调用方以为运算失败 */
	irq_wait = (cmd == YPQC_IOCTL_EXECUTE_WAIT);
	if (irq_wait && !ypqc_engine_irq_waitqueue()) {
		ret = -EOPNOTSUPP;
		goto out_free;
	}

	if (copy_from_user(&req, (void __user *)arg, sizeof(req))) {
		ret = -EFAULT;
		goto out_free;
	}

	/* 按路径定上限：lane 路径取镜像探测出的缓冲大小（4KB / 8KB），旧路径固定 8KB。
	 * 这两个值在 map_lock 读锁内不会被换卡作废（作废只发生在拿写锁的 ypqc_bar_get），
	 * 所以整个 ioctl 里读到的是同一个镜像的配置。 */
	cap = (req.lane == YPQC_LANE_LEGACY) ? ENGINE_BUF_MAX :
	      (ypqc.lane_buf ? ypqc.lane_buf : YPQC_LANE_BUF_BYTES);
	if (req.in_len > cap || req.out_len > cap) {
		ret = -EINVAL;
		goto out_free;
	}

	if (req.in_len && !access_ok((void __user *)(uintptr_t)req.in_ptr, req.in_len)) {
		ret = -EFAULT;
		goto out_free;
	}
	if (req.out_len && !access_ok((void __user *)(uintptr_t)req.out_ptr, req.out_len)) {
		ret = -EFAULT;
		goto out_free;
	}

	ibuf = kzalloc(cap, GFP_KERNEL);
	obuf = kzalloc(cap, GFP_KERNEL);
	if (!ibuf || !obuf) {
		ret = -ENOMEM;
		goto out_free;
	}

	if (req.in_len &&
	    copy_from_user(ibuf, (void __user *)(uintptr_t)req.in_ptr, req.in_len)) {
		ret = -EFAULT;
		goto out_free;
	}

	if (req.lane == YPQC_LANE_LEGACY) {
		mutex_lock(&ypqc.legacy_lock);
		ret = ypqc_execute_legacy(bar, &req, ibuf, obuf, irq_wait);
		mutex_unlock(&ypqc.legacy_lock);
	} else {
		/* 0..lanes-1 用指定 lane；YPQC_LANE_AUTO 或越界值用本 fd 分到的 lane，
		 * 再用探测到的 lane 数夹一次（fd 可能在探测之前就 open 了） */
		unsigned int lane = (req.lane < ypqc.lanes) ? req.lane : pf->lane;

		if (ypqc.lanes)
			lane %= ypqc.lanes;

		mutex_lock(&ypqc.lane_lock[lane]);
		ret = ypqc_execute_lane(bar, lane, &req, ibuf, obuf,
					ypqc.lane_buf ? ypqc.lane_buf : YPQC_LANE_BUF_BYTES,
					irq_wait);
		mutex_unlock(&ypqc.lane_lock[lane]);
		if (ret == -EMSGSIZE) {
			/* 超过 4KB：告诉用户态是长度问题，provider 会回退软件 */
			ret = -EINVAL;
		} else if (ret == 0) {
			req.lane = lane;    /* 回写实际用的 lane，AUTO 时用户态据此知道落在哪条 */
		}
	}

	if (ret)
		goto out_free;

	/* 回写结果：先 out_ptr 再更新 req（out_len/status/cycles/lane） */
	if (req.out_len &&
	    copy_to_user((void __user *)(uintptr_t)req.out_ptr, obuf, req.out_len)) {
		ret = -EFAULT;
		goto out_free;
	}
	if (copy_to_user((void __user *)arg, &req, sizeof(req)))
		ret = -EFAULT;

out_free:
	kfree(ibuf);
	kfree(obuf);
	up_read(&ypqc.map_lock);
	return ret;
}

#ifdef CONFIG_COMPAT
static long ypqc_compat_ioctl(struct file *file, unsigned int cmd,
			       unsigned long arg)
{
	return ypqc_ioctl(file, cmd, arg);
}
#endif

static const struct file_operations ypqc_fops = {
	.owner          = THIS_MODULE,
	.open           = ypqc_open,
	.release        = ypqc_release,
	.unlocked_ioctl = ypqc_ioctl,
	.mmap           = ypqc_mmap,
#ifdef CONFIG_COMPAT
	.compat_ioctl   = ypqc_compat_ioctl,
#endif
};

/* ---------------------------------------------------------------- init / exit */

/**
 * ypqc_device_init - 由 driver_main.c 的 onic_init_module() 在 ynic_control_init() 之后调用
 */
int __init ypqc_device_init(void)
{
	dev_t devno;
	int ret, i;

	init_rwsem(&ypqc.map_lock);
	mutex_init(&ypqc.legacy_lock);
	mutex_init(&ypqc.present_lock);
	ypqc_ring_init();
	for (i = 0; i < YPQC_MAX_LANES; i++)
		mutex_init(&ypqc.lane_lock[i]);
	atomic_set(&ypqc.next_lane, -1);
	init_waitqueue_head(&ypqc.present_wait);
	ypqc.present = -1;
	ypqc.open_count = 0;
	ypqc.bar = NULL;
	ypqc.pdev = NULL;

	ret = alloc_chrdev_region(&devno, 0, 1, YPQC_DEV_NAME);
	if (ret) {
		pr_err("yuanpqc: 分配字符设备号失败 (%d)\n", ret);
		return ret;
	}
	ypqc.devno = devno;

	cdev_init(&ypqc.cdev, &ypqc_fops);
	ret = cdev_add(&ypqc.cdev, devno, 1);
	if (ret) {
		unregister_chrdev_region(devno, 1);
		return ret;
	}

#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 4, 0)
	ypqc.cls = class_create(YPQC_CLASS_NAME);
#else
	ypqc.cls = class_create(THIS_MODULE, YPQC_CLASS_NAME);
#endif
	if (IS_ERR(ypqc.cls)) {
		ret = PTR_ERR(ypqc.cls);
		cdev_del(&ypqc.cdev);
		unregister_chrdev_region(devno, 1);
		return ret;
	}

	ypqc.dev = device_create(ypqc.cls, NULL, devno, NULL, YPQC_DEV_NAME);
	if (IS_ERR(ypqc.dev)) {
		ret = PTR_ERR(ypqc.dev);
		class_destroy(ypqc.cls);
		cdev_del(&ypqc.cdev);
		unregister_chrdev_region(devno, 1);
		return ret;
	}

	pr_info("yuanpqc: /dev/%s 已创建（%u 个 lane，BAR2 0x100000）\n",
		YPQC_DEV_NAME, YPQC_MAX_LANES);
	ypqc_ready = true;
	return 0;
}

/**
 * ypqc_device_exit - 由 driver_main.c 的 onic_exit_module() 调用（仅在 init 成功后）
 */
void ypqc_device_exit(void)
{
	if (!ypqc_ready)
		return;
	device_destroy(ypqc.cls, ypqc.devno);
	class_destroy(ypqc.cls);
	cdev_del(&ypqc.cdev);
	unregister_chrdev_region(ypqc.devno, 1);
	ypqc_ring_exit();
	if (ypqc.bar)
		ypqc_bar_put();
	pr_info("yuanpqc: 设备已销毁\n");
	ypqc_ready = false;
}
