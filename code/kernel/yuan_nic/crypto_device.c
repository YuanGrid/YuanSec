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
 *   数据面 DMA（S1-2 / S1-5）在此文件里预留空位后续填充。
 *
 * 寄存器偏移（相对 BAR2 0x100000，定义见 device_request.h）：
 *   ENGINE_ID       0x000  ENGINE_VERSION  0x004  ENGINE_CAP      0x008
 *   ENGINE_CTRL     0x010  ENGINE_STATUS   0x014  ENGINE_OPCODE   0x018
 *   ENGINE_IN_LEN   0x01C  ENGINE_OUT_LEN  0x020  ENGINE_CYCLES   0x024
 *   ENGINE_IN_BUF   0x10000 (8 KB)         ENGINE_OUT_BUF  0x20000 (8 KB)
 *
 * 安全：
 *   - 只在 ioctl 锁内访问引擎（1 次 1 个请求）。
 *   - OUT_BUF 内容在返回用户空间之前通过 out_len 截断，不会越界读。
 *   - 出错时 FPGA 保证两块缓冲整块清零，驱动不再单独清。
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
#include <linux/io.h>

#include "device_request.h"

/* BAR2 上引擎窗口的起始偏移 */
#define ENGINE_BAR2_BASE   0x100000UL

/* 引擎寄存器偏移（相对 ENGINE_BAR2_BASE） */
#define ENGINE_REG_ID       0x000
#define ENGINE_REG_VERSION  0x004
#define ENGINE_REG_CTRL     0x010
#define ENGINE_REG_STATUS   0x014
#define ENGINE_REG_OPCODE   0x018
#define ENGINE_REG_IN_LEN   0x01C
#define ENGINE_REG_OUT_LEN  0x020
#define ENGINE_REG_CYCLES   0x024
#define ENGINE_REG_IN_BUF   0x10000
#define ENGINE_REG_OUT_BUF  0x20000
#define ENGINE_BUF_MAX      (8192U)

/* 轮询超时：FPGA 125MHz 时桥硬件超时约 16µs，软件加够余量 */
#define ENGINE_POLL_MAX_US  200000   /* 200ms */
#define ENGINE_POLL_STEP_US     10

/* CTRL 寄存器位 */
#define ENGINE_CTRL_START   BIT(0)
#define ENGINE_CTRL_RESET   BIT(1)

/* STATUS 寄存器位 */
#define ENGINE_ST_BUSY      BIT(0)
#define ENGINE_ST_DONE      BIT(1)
#define ENGINE_ST_ERR       BIT(2)
#define ENGINE_ST_DONE_CLR  BIT(1)   /* 写 1 清 done */

#define YPQC_CLASS_NAME  "yuanpqcClass"
#define YPQC_DEV_NAME    "yuanpqc"

/* 设备私有状态（每个字符设备一个） */
struct ypqc_dev {
	struct cdev       cdev;
	struct class     *cls;
	struct device    *dev;
	dev_t             devno;
	/* 保护引擎：同一时刻只有一个请求 */
	struct mutex      lock;
};

static struct ypqc_dev ypqc;
static bool ypqc_ready;

/* 由 control_device.c 提供，拿到当前选中的网卡 pci_dev（见 driver_private.h） */
extern struct pci_dev *ynic_get_pci_dev(void);

/* ---------------------------------------------------------------- 寄存器访问 */

static void __iomem *ypqc_bar2(void)
{
	struct pci_dev *pdev = ynic_get_pci_dev();

	if (!pdev)
		return NULL;
	return pci_ioremap_bar(pdev, 2);
}

static u32 eng_rd(void __iomem *bar, u32 off)
{
	return ioread32(bar + ENGINE_BAR2_BASE + off);
}

static void eng_wr(void __iomem *bar, u32 off, u32 val)
{
	iowrite32(val, bar + ENGINE_BAR2_BASE + off);
}

/* ---------------------------------------------------------------- 引擎探测 */

/**
 * ypqc_engine_present - 检查当前网卡上是否有引擎
 * 读 ID 寄存器，0xE0E0DEAD 表示引擎时钟不在，0x59505143("YPQC") 表示在
 */
static bool ypqc_engine_present(void __iomem *bar)
{
	u32 id = eng_rd(bar, ENGINE_REG_ID);
	return id == YPQC_ENGINE_ID;
}

/* ---------------------------------------------------------------- ioctl 核心 */

/**
 * ypqc_execute - 通过 PIO 完成一次加速请求（持有 ypqc.lock）
 * @bar:    BAR2 映射基址（已 ioremap）
 * @req:    来自用户空间的请求（已 copy_from_user）；结果回填 out_len/status/cycles
 * @ibuf:   已从用户空间拷贝的输入数据（in_len 字节）
 * @obuf:   输出缓冲（至少 ENGINE_BUF_MAX 字节），结果写在这里，调用者负责 copy_to_user
 *
 * 返回 0 表示 ioctl 本身成功（FPGA 的算法错误在 req->status 里）；负数表示驱动错误。
 */
static int ypqc_execute(void __iomem *bar, struct ypqc_request *req,
			const u8 *ibuf, u8 *obuf)
{
	u32 i, nwords, val;
	int elapsed = 0;

	if (!ypqc_engine_present(bar))
		return -ENODEV;

	/* 确认引擎空闲 */
	if (eng_rd(bar, ENGINE_REG_STATUS) & ENGINE_ST_BUSY)
		return -EBUSY;

	/* 写 IN_BUF（按 32 位字，小端） */
	nwords = (req->in_len + 3) / 4;
	for (i = 0; i < nwords; i++) {
		u32 w = 0;
		memcpy(&w, ibuf + i * 4,
		       (i + 1) * 4 <= req->in_len ? 4 : req->in_len % 4);
		eng_wr(bar, ENGINE_REG_IN_BUF + i * 4, le32_to_cpu(w));
	}

	/* 配置并启动 */
	eng_wr(bar, ENGINE_REG_OPCODE, req->opcode);
	eng_wr(bar, ENGINE_REG_IN_LEN, req->in_len);
	eng_wr(bar, ENGINE_REG_CTRL,   ENGINE_CTRL_START);

	/* 轮询完成 */
	do {
		udelay(ENGINE_POLL_STEP_US);
		elapsed += ENGINE_POLL_STEP_US;
		val = eng_rd(bar, ENGINE_REG_STATUS);
		if (!(val & ENGINE_ST_BUSY))
			break;
	} while (elapsed < ENGINE_POLL_MAX_US);

	if (val & ENGINE_ST_BUSY) {
		/* 超时：软复位引擎，不返回任何结果 */
		eng_wr(bar, ENGINE_REG_CTRL, ENGINE_CTRL_RESET);
		return -ETIMEDOUT;
	}

	req->status = val;
	req->cycles = eng_rd(bar, ENGINE_REG_CYCLES);
	req->out_len = eng_rd(bar, ENGINE_REG_OUT_LEN);

	/* 清 done 位 */
	eng_wr(bar, ENGINE_REG_STATUS, ENGINE_ST_DONE_CLR);

	if (val & ENGINE_ST_ERR) {
		/* FPGA 保证出错时 out_len = 0 且缓冲已清零 */
		req->out_len = 0;
		return 0;   /* ioctl 成功，错误码在 status 里 */
	}

	/* 读 OUT_BUF */
	if (req->out_len > ENGINE_BUF_MAX)
		req->out_len = ENGINE_BUF_MAX;   /* 防御 */
	nwords = (req->out_len + 3) / 4;
	for (i = 0; i < nwords; i++) {
		u32 w = cpu_to_le32(eng_rd(bar, ENGINE_REG_OUT_BUF + i * 4));
		memcpy(obuf + i * 4, &w,
		       (i + 1) * 4 <= req->out_len ? 4 : req->out_len % 4);
	}

	return 0;
}

/* ---------------------------------------------------------------- file_operations */

static int ypqc_open(struct inode *inode, struct file *file)
{
	return 0;
}

static int ypqc_release(struct inode *inode, struct file *file)
{
	return 0;
}

static long ypqc_ioctl(struct file *file, unsigned int cmd, unsigned long arg)
{
	struct ypqc_request req;
	void __iomem *bar;
	u8 *ibuf = NULL, *obuf = NULL;
	int ret = 0;

	if (cmd != YPQC_IOCTL_EXECUTE)
		return -EINVAL;

	if (copy_from_user(&req, (void __user *)arg, sizeof(req)))
		return -EFAULT;

	/* 基本校验 */
	if (req.in_len > ENGINE_BUF_MAX || req.out_len > ENGINE_BUF_MAX)
		return -EINVAL;

	/* 验证用户空间指针可访问（不实际拷贝，只检查） */
	if (req.in_len && !access_ok((void __user *)(uintptr_t)req.in_ptr, req.in_len))
		return -EFAULT;
	if (req.out_len && !access_ok((void __user *)(uintptr_t)req.out_ptr, req.out_len))
		return -EFAULT;

	ibuf = kzalloc(ENGINE_BUF_MAX, GFP_KERNEL);
	obuf = kzalloc(ENGINE_BUF_MAX, GFP_KERNEL);
	if (!ibuf || !obuf) {
		ret = -ENOMEM;
		goto out_free;
	}

	if (req.in_len &&
	    copy_from_user(ibuf, (void __user *)(uintptr_t)req.in_ptr, req.in_len)) {
		ret = -EFAULT;
		goto out_free;
	}

	bar = ypqc_bar2();
	if (!bar) {
		ret = -ENODEV;
		goto out_free;
	}

	mutex_lock(&ypqc.lock);
	ret = ypqc_execute(bar, &req, ibuf, obuf);
	mutex_unlock(&ypqc.lock);

	iounmap(bar);

	if (ret)
		goto out_free;

	/* 回写结果：先 out_ptr 再更新 req（out_len/status/cycles） */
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
	int ret;

	mutex_init(&ypqc.lock);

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

	pr_info("yuanpqc: /dev/%s 已创建（PIO 引擎通道，BAR2 0x100000）\n",
		YPQC_DEV_NAME);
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
	pr_info("yuanpqc: 设备已销毁\n");
	ypqc_ready = false;
}
