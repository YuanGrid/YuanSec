// SPDX-License-Identifier: GPL-2.0
/*
 * Copyright (c) 2026 苏州垣易科技有限公司 (YuanGrid)
 *
 * ring_device.c - /dev/yuanpqc 的 DMA 环接口（S1-4 ②）
 *
 * 一次建环做四件事（执行计划 §2.1、S1-4 ②）：
 *   1. 分配一段连续、锁定、已做 DMA/IOMMU 映射的内存（请求环 + 完成环 + 数据区，布局见
 *      include/ring_interface.h），mmap 给进程；
 *   2. 分配一页 doorbell（BAR2 的 MMIO，每环一页），mmap 给进程；
 *   3. 把环 IOVA / 槽数 / 数据区偏移 / 预留 qid 写进引擎窗口的特权寄存器（只驱动能写），
 *      再写 CONTROL.start；
 *   4. 进程退出、close(fd) 或 kill -9：先停环、等 STATUS.busy 清零（在途 DMA 排空），
 *      清掉特权寄存器，把共享内存清零后再释放。
 *
 * 为什么用 dma_alloc_coherent（不是 hugetlbfs、也不是自己 pin 用户页）：
 *   - 它一次给出「物理连续 + 设备可见 + 已映射」的缓冲，IOMMU 开 / 关走同一套 DMA API
 *     （iommu=pt 时就是物理地址），不需要每次 pin / unpin，也不用引入 uacce 之类的框架；
 *   - 缓存在 x86 上是 WB 且和设备一致，用户态直接读写没有 cache 刷新开销；ARM 上 DMA API
 *     会自己把映射设成 dmacoherent；
 *   - 大页（hugetlbfs）要求预先保留 hugepage、还要自己保证物理连续和 IOMMU 映射，收益是
 *     少一层页表，而这里的内存本来就已经锁在内存里；CMA 正是 dma_alloc_coherent 的常见后备，
 *     所以"CMA 够不够"就是它能不能分配成功的条件（失败返回 -ENOMEM，日志里提示）。
 *   代价：分配大小要按页对齐，且受 CMA / 内存碎片影响（本机 CMA 见 /proc/meminfo）。
 *
 * 线程模型：一个 fd 一个环（不是一进程一环）。provider 每个线程各开一个 fd，热路径上
 * 提交 / 轮询全在用户态自己的内存里，没有锁、没有系统调用。
 *
 * 生命周期细节：
 *   - 环内存在用户态还映射着的时候不能直接 dma_free_coherent（用户态会踩到已释放的页），
 *     所以环对象带引用计数：环本身 1 个 + 每个 vma 1 个（fork 复制 vma 时 vm_ops->open 再加），
 *     最后一个引用消失才清零并释放；
 *   - kill -9 时内核先拆 mm（munmap）再 fput(release)，两条路的顺序都能对上；
 *   - 停环之后把控制寄存器清空、doorbell 写 0，残留的 doorbell 不会再去启动一段已经释放的内存。
 *
 * 还没做的（依赖 S1-2 RTL，见 code/pqc/AGENTS.md 遗留项）：
 *   - 预留 qid 的 QDMA 队列上下文设成 descriptor bypass 模式：qid 范围还没定，且要按 PG302
 *     核对 CMPT 的配法，驱动只做范围校验并把 qid 登记进环寄存器；
 *   - 环控制器的 RTL：当前镜像读 0x32000 不是 "YRNG"，驱动按"环控制器不在"处理（hw_ready=0），
 *     只分配内存和 doorbell 页，不碰寄存器。
 */

#include <linux/version.h>
#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/fs.h>
#include <linux/mm.h>
#include <linux/pci.h>
#include <linux/dma-mapping.h>
#include <linux/delay.h>
#include <linux/io.h>
#include <linux/log2.h>
#include <linux/mutex.h>
#include <linux/refcount.h>
#include <linux/slab.h>
#include <linux/uaccess.h>
#include <linux/vmalloc.h>

#include "ring_interface.h"
#include "ring_device.h"

/*
 * vm_flags 在 6.3 起改成只读，必须用 vm_flags_set()（6.12 起直接编译不过）。
 * 5.15 没有这个函数，统一在这里包一层。
 */
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 3, 0)
static inline void ypqc_vma_flags_set(struct vm_area_struct *vma, unsigned long flags)
{
	vm_flags_set(vma, flags);
}
#else
static inline void ypqc_vma_flags_set(struct vm_area_struct *vma, unsigned long flags)
{
	vma->vm_flags |= flags;
}
#endif

/* 引擎窗口相对 BAR2 的起点（和 crypto_device.c 的 ENGINE_BAR2_BASE 一致） */
#define YPQC_RING_ENGINE_BASE   0x100000UL

/* 停环后等排空：最多 500ms（每次 100µs 查一次 STATUS.busy） */
#define YPQC_RING_DRAIN_STEP_US 100
#define YPQC_RING_DRAIN_STEPS   5000

/* 桥超时 / 占位从设备的读回值（engine_axil_bridge 的 TIMEOUT、dummy_slave 的回显） */
#define YPQC_RING_POISON_TIMEOUT 0xE0E0DEADu

/* 默认几何：128 个描述符 × 32 块 × 8KB 数据 = 8KB 描述符 + 4KB 完成 + 256KB 数据 */
#define YPQC_RING_DEF_ENTRIES   128u
#define YPQC_RING_DEF_BUF_BYTES 8192u
#define YPQC_RING_DEF_BUF_COUNT 32u

/*
 * 预留 qid：环要走 QDMA descriptor bypass，qid 必须落在网卡队之外的那段保留范围里。
 * 由模块参数给出，不配（默认 -1）时环只分配内存和 doorbell，不参与 DMA。
 * 环 i 用 ring_qid_base + i。
 */
static int ring_qid_base = -1;
module_param(ring_qid_base, int, 0444);
MODULE_PARM_DESC(ring_qid_base, "DMA 环使用的预留 qid 起始号（-1 = 未配置）");

static int ring_qid_count;
module_param(ring_qid_count, int, 0444);
MODULE_PARM_DESC(ring_qid_count, "预留 qid 的个数（环 i 用 base + i）");

/* 一个环 */
struct ypqc_ring {
	struct mutex      lock;           /* 保护 zombie（不和 ring_slots_lock 嵌套） */
	refcount_t        refs;           /* 环本身 1 + 每个 vma 1 */
	u32               id;
	u32               entries;
	u32               buf_bytes;
	u32               buf_count;
	u32               cmpl_off;
	u32               data_off;
	u64               logical_bytes;   /* 布局实际用到的字节数 */
	u64               total_bytes;     /* 页对齐后的分配 / 映射大小 */
	u32               qid;
	void             *vaddr;           /* 内核侧虚拟地址（dma_alloc_coherent） */
	dma_addr_t        dma;             /* 环 IOVA（IOMMU 关时就是物理地址） */
	struct pci_dev   *pdev;            /* 持有 pci_dev_get 引用，防止拔卡后指针失效 */
	bool              hw_ready;        /* 环控制器在位（寄存器可读写） */
	bool              zombie;          /* 已从文件摘除，等最后一个 vma 关闭 */
};

/* 环号表：id 就是下标，NULL = 空闲 */
static struct ypqc_ring *ring_slots[YPQC_RING_MAX];
static DEFINE_MUTEX(ring_slots_lock);

/* ---------------------------------------------------------------- 寄存器访问 */

static inline u32 ypqc_ring_reg_rd(void __iomem *bar, u32 off)
{
	return ioread32(bar + YPQC_RING_ENGINE_BASE + off);
}

static inline void ypqc_ring_reg_wr(void __iomem *bar, u32 off, u32 val)
{
	iowrite32(val, bar + YPQC_RING_ENGINE_BASE + off);
}

/* 环 id + 字段 → 该环寄存器在引擎窗口里的偏移 */
static inline u32 ypqc_ring_reg(u32 id, u32 field)
{
	return YPQC_RING_REG_BASE + YPQC_RING_REG_TABLE +
	       id * YPQC_RING_REG_STRIDE + field;
}

/* 读回的是桥超时值或占位从设备的回显：说明这段地址没有真实从设备 */
static inline bool ypqc_ring_poison(u32 val)
{
	return val == YPQC_RING_POISON_TIMEOUT || (val & 0xFFFF0000u) == 0xE0000000u;
}

static bool ypqc_ring_hw_present(void __iomem *bar)
{
	if (!bar)
		return false;
	return ypqc_ring_reg_rd(bar, YPQC_RING_REG_BASE + YPQC_RING_REG_ID) ==
	       YPQC_RING_ID_VALUE;
}

/* ---------------------------------------------------------------- 生命周期 */

static void ypqc_ring_free(struct ypqc_ring *ring);

/* 环是不是建在 pdev 上（crypto_device 换卡后不拿新 bar 去停旧环） */
bool ypqc_ring_matches(const struct ypqc_ring *ring, struct pci_dev *pdev)
{
	return ring && pdev && ring->pdev == pdev;
}

/* 放一个引用；最后一个引用负责清零并释放 */
static void ypqc_ring_put(struct ypqc_ring *ring)
{
	if (ring && refcount_dec_and_test(&ring->refs))
		ypqc_ring_free(ring);
}

/**
 * ypqc_ring_free - 最后一个引用消失：共享内存清零 → 释放 → 归还槽位
 *
 * 清零在 dma_free_coherent 之前做：私钥、随机数和中间结果不留在宿主内存里
 * （执行计划 §2.1 的"共享缓冲在释放前清零"）。
 */
static void ypqc_ring_free(struct ypqc_ring *ring)
{
	if (ring->vaddr)
		memset(ring->vaddr, 0, ring->total_bytes);

	mutex_lock(&ring_slots_lock);
	if (ring->id < YPQC_RING_MAX && ring_slots[ring->id] == ring)
		ring_slots[ring->id] = NULL;
	mutex_unlock(&ring_slots_lock);

	if (ring->vaddr)
		dma_free_coherent(&ring->pdev->dev, ring->total_bytes,
				  ring->vaddr, ring->dma);
	pci_dev_put(ring->pdev);
	mutex_destroy(&ring->lock);
	kfree(ring);
}

/**
 * ypqc_ring_stop - 停环、等在途 DMA 排空、清掉特权寄存器
 * @ring: 环
 * @bar:  BAR2 映射（可为 NULL：卡不在时只做软件清理）
 *
 * 顺序：写 CONTROL.stop → 轮询 STATUS.busy 直到 0 → 清 BASE / ENTRIES / QID →
 * 写 CONTROL.reset。busy 超时说明硬件卡住，软复位一次再走；之后无论结果都必须清寄存器，
 * 保证释放内存之后不会有残留配置指向它。
 */
static void ypqc_ring_stop(struct ypqc_ring *ring, void __iomem *bar)
{
	u32 reg = ypqc_ring_reg(ring->id, 0);
	u32 st = 0;
	int i;

	if (!bar || !ring->hw_ready)
		return;

	ypqc_ring_reg_wr(bar, reg + YPQC_RREG_CONTROL, YPQC_RCTL_STOP);
	for (i = 0; i < YPQC_RING_DRAIN_STEPS; i++) {
		st = ypqc_ring_reg_rd(bar, reg + YPQC_RREG_STATUS);
		if (ypqc_ring_poison(st) || !(st & YPQC_RST_BUSY))
			break;
		usleep_range(YPQC_RING_DRAIN_STEP_US, YPQC_RING_DRAIN_STEP_US * 2);
	}
	if (!ypqc_ring_poison(st) && (st & YPQC_RST_BUSY)) {
		pr_warn("yuanpqc: 环 %u 停环后 500ms 仍在忙，软复位后释放\n",
			ring->id);
		ypqc_ring_reg_wr(bar, reg + YPQC_RREG_CONTROL, YPQC_RCTL_RESET);
		usleep_range(1000, 2000);
	}

	ypqc_ring_reg_wr(bar, reg + YPQC_RREG_BASE_LO, 0);
	ypqc_ring_reg_wr(bar, reg + YPQC_RREG_BASE_HI, 0);
	ypqc_ring_reg_wr(bar, reg + YPQC_RREG_ENTRIES, 0);
	ypqc_ring_reg_wr(bar, reg + YPQC_RREG_QID, YPQC_RING_QID_NONE);
	ypqc_ring_reg_wr(bar, reg + YPQC_RREG_CONTROL, YPQC_RCTL_RESET);
}

/**
 * ypqc_ring_detach - 把环从文件摘下来（销环 ioctl 和 close(fd) 共用）
 * @ring: 环
 * @bar:  BAR2 映射（当前选中的卡；和创建时的卡不是同一张时传 NULL）
 *
 * 幂等：重复调用只有第一次有效。最后一个 vma 关闭时才真正释放内存。
 */
void ypqc_ring_detach(struct ypqc_ring *ring, void __iomem *bar)
{
	if (!ring)
		return;

	mutex_lock(&ring->lock);
	if (ring->zombie) {
		mutex_unlock(&ring->lock);
		return;
	}
	ring->zombie = true;
	mutex_unlock(&ring->lock);

	ypqc_ring_stop(ring, bar);

	/* doorbell 页用户态可能还映射着：清掉，残留值不能再触发这个环 */
	if (bar)
		iowrite32(0, bar + YPQC_RING_DOORBELL_BASE +
			     ring->id * YPQC_RING_DOORBELL_STRIDE +
			     YPQC_RING_DOORBELL_PROD);

	ypqc_ring_put(ring);
}

/* ---------------------------------------------------------------- 建环 */

/**
 * ypqc_ring_geometry - 校验并补全环的几何参数
 * @cfg: 调用方给的 entries / buf_bytes / buf_count（0 = 用默认值），回填实际值和布局
 *
 * 全部要求 2 的幂：环上定位靠取模（index & mask），完成环的相位位也依赖"绕回"是精确的
 * 2 的幂。总字节数超过 YPQC_RING_MAX_TOTAL 直接拒绝，避免一次 dma_alloc_coherent 吃掉
 * 大段 CMA。
 */
static int ypqc_ring_geometry(struct ypqc_ring_config *cfg)
{
	u32 entries = cfg->entries ? cfg->entries : YPQC_RING_DEF_ENTRIES;
	u32 buf_bytes = cfg->buf_bytes ? cfg->buf_bytes : YPQC_RING_DEF_BUF_BYTES;
	u32 buf_count = cfg->buf_count ? cfg->buf_count : YPQC_RING_DEF_BUF_COUNT;
	u64 total;

	if (!is_power_of_2(entries) || entries < 2 || entries > YPQC_RING_MAX_ENTRIES)
		return -EINVAL;
	if (!is_power_of_2(buf_bytes) || buf_bytes < YPQC_RING_DESC_BYTES ||
	    buf_bytes > YPQC_RING_MAX_BUF_BYTES)
		return -EINVAL;
	if (!is_power_of_2(buf_count) || buf_count < 1 ||
	    buf_count > YPQC_RING_MAX_BUF_COUNT)
		return -EINVAL;

	yring_layout(entries, buf_bytes, buf_count, &cfg->cmpl_off, &cfg->data_off,
		     &total);
	if (total > YPQC_RING_MAX_TOTAL)
		return -EINVAL;

	cfg->entries = entries;
	cfg->buf_bytes = buf_bytes;
	cfg->buf_count = buf_count;
	return 0;
}

/**
 * ypqc_ring_create - 建一个环（调用者持有 map_lock 读锁，bar 有效）
 * @pdev: 当前选中的网卡（DMA 从这里申请，BAR2 物理地址也取自它）
 * @bar:  BAR2 映射
 * @cfg: 入参 + 出参（见 ring_interface.h）
 * @out: 回填环对象
 *
 * 环控制器不在（当前镜像）时不写寄存器，只把内存和 doorbell 页准备好：用户态环库能建环、
 * 能 mmap、能填描述符，只是没有硬件去消费——这样 S1-5 的软件部分可以先跑通，上板时
 * 换镜像即可。
 */
int ypqc_ring_create(struct pci_dev *pdev, void __iomem *bar,
		     struct ypqc_ring_config *cfg, struct ypqc_ring **out)
{
	unsigned int id;
	struct ypqc_ring *ring;
	dma_addr_t dma = 0;
	void *vaddr;
	u64 total, logical;
	bool hw;
	int ret;

	if (!pdev || !bar)
		return -ENODEV;

	ret = ypqc_ring_geometry(cfg);
	if (ret)
		return ret;

	yring_layout(cfg->entries, cfg->buf_bytes, cfg->buf_count, NULL, NULL, &logical);
	total = PAGE_ALIGN(logical);

	ring = kzalloc(sizeof(*ring), GFP_KERNEL);
	if (!ring)
		return -ENOMEM;

	mutex_init(&ring->lock);
	refcount_set(&ring->refs, 1);
	ring->entries = cfg->entries;
	ring->buf_bytes = cfg->buf_bytes;
	ring->buf_count = cfg->buf_count;
	ring->cmpl_off = cfg->cmpl_off;
	ring->data_off = cfg->data_off;
	ring->logical_bytes = logical;
	ring->total_bytes = total;
	ring->qid = YPQC_RING_QID_NONE;
	ring->pdev = pci_dev_get(pdev);   /* 拔卡后 pci_dev 结构要等我们放掉才回收 */
	if (!ring->pdev) {
		ret = -ENODEV;
		goto err_free;
	}

	mutex_lock(&ring_slots_lock);
	for (id = 0; id < YPQC_RING_MAX; id++) {
		if (!ring_slots[id])
			break;
	}
	if (id == YPQC_RING_MAX) {
		mutex_unlock(&ring_slots_lock);
		pr_warn_once("yuanpqc: 环已用满（%u），建环失败\n", YPQC_RING_MAX);
		ret = -EOPNOTSUPP;
		goto err_put;
	}
	ring_slots[id] = ring;
	mutex_unlock(&ring_slots_lock);
	ring->id = id;

	/* 连续、已锁定的 DMA 内存；__GFP_ZERO 保证不会把上一任的残留映射给用户态 */
	vaddr = dma_alloc_coherent(&pdev->dev, total, &dma, GFP_KERNEL | __GFP_ZERO);
	if (!vaddr) {
		pr_err("yuanpqc: 环 %u 申请 %llu 字节 DMA 内存失败（CMA 不够？见 /proc/meminfo 的 CmaTotal）\n",
		       id, (unsigned long long)total);
		ret = -ENOMEM;
		goto err_slot;
	}
	ring->vaddr = vaddr;
	ring->dma = dma;

	/* 预留 qid：范围没配或不够就不分配（环只做内存和 doorbell） */
	if (ring_qid_base >= 0 && (int)id < ring_qid_count)
		ring->qid = (u32)ring_qid_base + id;

	hw = ypqc_ring_hw_present(bar);
	ring->hw_ready = hw;
	if (hw) {
		u32 reg = ypqc_ring_reg(id, 0);

		ypqc_ring_reg_wr(bar, reg + YPQC_RREG_BASE_LO, lower_32_bits(dma));
		ypqc_ring_reg_wr(bar, reg + YPQC_RREG_BASE_HI, upper_32_bits(dma));
		ypqc_ring_reg_wr(bar, reg + YPQC_RREG_ENTRIES, cfg->entries);
		ypqc_ring_reg_wr(bar, reg + YPQC_RREG_DATA_OFF, cfg->data_off);
		ypqc_ring_reg_wr(bar, reg + YPQC_RREG_DATA_BYTES,
				 cfg->buf_bytes * cfg->buf_count);
		ypqc_ring_reg_wr(bar, reg + YPQC_RREG_QID, ring->qid);
		/* 先登记完再 start，中间不能有 doorbell 能看到的半成品状态 */
		wmb();
		ypqc_ring_reg_wr(bar, reg + YPQC_RREG_CONTROL, YPQC_RCTL_START);
	} else {
		pr_info_once("yuanpqc: 镜像没有环控制器（0x32000 != YRNG），环 %u 只分配内存，不参与 DMA\n",
			     id);
	}
	/*
	 * 预留 qid 的 QDMA 队列上下文（descriptor bypass 模式）还没编程：qid 范围和 CMPT 配法
	 * 要等 S1-2 的 RTL 定下来（见文件头和 code/pqc/AGENTS.md 遗留项）。这里只把 qid 登记
	 * 进环寄存器，让引擎知道该用哪个队列；不编程队列上下文时 QDMA 不会为它取描述符。
	 */
	if (ring->qid != YPQC_RING_QID_NONE)
		pr_info("yuanpqc: 环 %u 登记预留 qid %u（队列上下文未编程）\n",
			id, ring->qid);

	cfg->ring_id = id;
	cfg->qid = ring->qid;
	cfg->desc_off = 0;
	cfg->ring_bytes = total;
	cfg->ring_iova = dma;
	cfg->ring_mmap_off = YPQC_RING_MMAP_RING_BASE +
			     (u64)id * YPQC_RING_MMAP_RING_STRIDE;
	cfg->doorbell_mmap_off = YPQC_RING_MMAP_DOORBELL_BASE +
				 (u64)id * YPQC_RING_MMAP_DOORBELL_STRIDE;
	*out = ring;
	return 0;

err_slot:
	mutex_lock(&ring_slots_lock);
	if (ring_slots[id] == ring)
		ring_slots[id] = NULL;
	mutex_unlock(&ring_slots_lock);
err_put:
	pci_dev_put(ring->pdev);
err_free:
	mutex_destroy(&ring->lock);
	kfree(ring);
	return ret;
}

/* ---------------------------------------------------------------- mmap */

static void ypqc_ring_vma_open(struct vm_area_struct *vma)
{
	struct ypqc_ring *ring = vma->vm_private_data;

	/* fork 复制 vma 时也走这里：子进程的那份映射同样算一个引用 */
	refcount_inc(&ring->refs);
}

static void ypqc_ring_vma_close(struct vm_area_struct *vma)
{
	ypqc_ring_put(vma->vm_private_data);
}

static const struct vm_operations_struct ypqc_ring_vm_ops = {
	.open  = ypqc_ring_vma_open,
	.close = ypqc_ring_vma_close,
};

/**
 * ypqc_ring_mmap - 环内存 / doorbell 页的 mmap
 * @ring: 该 fd 的环（没有环返回 -ENXIO）
 * @vma:  长度和偏移决定映射哪一块
 *
 * 偏移由 create ioctl 回填（ring_mmap_off / doorbell_mmap_off），长度必须正好：
 * 环内存 = ring_bytes，doorbell = 一页。这样用户态不可能借 mmap 拿到别人的环或别的 BAR2 段。
 */
int ypqc_ring_mmap(struct ypqc_ring *ring, struct vm_area_struct *vma)
{
	unsigned long off = vma->vm_pgoff << PAGE_SHIFT;
	unsigned long vsize = vma->vm_end - vma->vm_start;
	int ret;

	if (!ring)
		return -ENXIO;

	mutex_lock(&ring->lock);
	if (ring->zombie) {
		mutex_unlock(&ring->lock);
		return -ENODEV;
	}

	if (off == YPQC_RING_MMAP_RING_BASE + (u64)ring->id * YPQC_RING_MMAP_RING_STRIDE) {
		if (vsize != ring->total_bytes) {
			mutex_unlock(&ring->lock);
			return -EINVAL;
		}
		refcount_inc(&ring->refs);     /* 失败时 put 回来 */
		vma->vm_ops = &ypqc_ring_vm_ops;
		vma->vm_private_data = ring;
		ypqc_vma_flags_set(vma, VM_DONTEXPAND | VM_DONTDUMP);
		/*
		 * dma_mmap_coherent 只接受 vm_pgoff == 0（它按整块缓冲映射），
		 * 我们的偏移只是"选哪一块"的键，先清掉。
		 */
		vma->vm_pgoff = 0;
		ret = dma_mmap_coherent(&ring->pdev->dev, vma, ring->vaddr, ring->dma,
					ring->total_bytes);
		if (ret)
			ypqc_ring_put(ring);
		mutex_unlock(&ring->lock);
		return ret;
	}

	if (off == YPQC_RING_MMAP_DOORBELL_BASE + (u64)ring->id * YPQC_RING_MMAP_DOORBELL_STRIDE) {
		unsigned long phys;

		if (vsize != PAGE_SIZE || !ring->pdev) {
			mutex_unlock(&ring->lock);
			return -EINVAL;
		}
		phys = pci_resource_start(ring->pdev, 2) +
		       YPQC_RING_DOORBELL_BASE +
		       ring->id * YPQC_RING_DOORBELL_STRIDE;
		refcount_inc(&ring->refs);
		vma->vm_ops = &ypqc_ring_vm_ops;
		vma->vm_private_data = ring;
		ypqc_vma_flags_set(vma, VM_IO | VM_DONTEXPAND | VM_DONTDUMP);
		vma->vm_page_prot = pgprot_noncached(vma->vm_page_prot);
		ret = io_remap_pfn_range(vma, vma->vm_start, phys >> PAGE_SHIFT,
					 vsize, vma->vm_page_prot);
		if (ret)
			ypqc_ring_put(ring);
		mutex_unlock(&ring->lock);
		return ret ? -EAGAIN : 0;
	}

	mutex_unlock(&ring->lock);
	return -EINVAL;
}

/* ---------------------------------------------------------------- ioctl */

/**
 * ypqc_ring_ioctl - 建环 / 销环（由 /dev/yuanpqc 的 ioctl 分发过来）
 * @slot: 本 fd 的环指针（create 填、destroy 清）
 * @pdev: 当前选中的网卡
 * @bar:  BAR2 映射
 * @cmd:  YPQC_IOCTL_RING_CREATE / YPQC_IOCTL_RING_DESTROY
 * @arg:  指向 struct ypqc_ring_config / uint32_t ring_id 的用户态指针
 *
 * PIO 的 ioctl 完全不经过这里，两条路径互不影响。
 */
int ypqc_ring_ioctl(struct ypqc_ring **slot, struct pci_dev *pdev, void __iomem *bar,
		    unsigned int cmd, void __user *arg)
{
	struct ypqc_ring_config cfg;
	struct ypqc_ring *ring;
	int ret;

	if (cmd == YPQC_IOCTL_RING_CREATE) {
		if (*slot)
			return -EBUSY;
		if (copy_from_user(&cfg, arg, sizeof(cfg)))
			return -EFAULT;
		if (cfg.flags)
			return -EINVAL;

		ring = NULL;
		ret = ypqc_ring_create(pdev, bar, &cfg, &ring);
		if (ret)
			return ret;
		if (copy_to_user(arg, &cfg, sizeof(cfg))) {
			ypqc_ring_detach(ring, bar);
			return -EFAULT;
		}
		*slot = ring;
		return 0;
	}

	if (cmd == YPQC_IOCTL_RING_DESTROY) {
		u32 id;

		if (copy_from_user(&id, arg, sizeof(id)))
			return -EFAULT;
		ring = *slot;
		if (!ring || ring->id != id)
			return -EINVAL;
		*slot = NULL;
		ypqc_ring_detach(ring, bar);
		return 0;
	}

	return -EINVAL;
}

/* ---------------------------------------------------------------- init / exit */

void ypqc_ring_init(void)
{
	/* 布局是三方共用的硬约定，大小对不上宁可编译期就报错 */
	BUILD_BUG_ON(sizeof(struct yring_descriptor) != YPQC_RING_DESC_BYTES);
	BUILD_BUG_ON(sizeof(struct yring_completion) != YPQC_RING_CMPL_BYTES);

	mutex_lock(&ring_slots_lock);
	memset(ring_slots, 0, sizeof(ring_slots));
	mutex_unlock(&ring_slots_lock);
}

/**
 * ypqc_ring_exit - 模块卸载时的兜底检查
 *
 * 正常情况下字符设备的 owner 引用保证还有 fd 打开时卸载不掉，这里应该一个环都没有。
 * 真剩下环（用户态还映射着内存）时只能报错不释放——释放了用户态会踩到已回收的页。
 */
void ypqc_ring_exit(void)
{
	unsigned int id;

	mutex_lock(&ring_slots_lock);
	for (id = 0; id < YPQC_RING_MAX; id++) {
		if (ring_slots[id])
			pr_err("yuanpqc: 卸载时环 %u 仍在（用户态还持有映射），不释放\n",
			       id);
	}
	mutex_unlock(&ring_slots_lock);
}
