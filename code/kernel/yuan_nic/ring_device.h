// SPDX-License-Identifier: GPL-2.0
/*
 * Copyright (c) 2026 苏州垣易科技有限公司 (YuanGrid)
 *
 * ring_device.h - ring_device.c 对 crypto_device.c 的接口（/dev/yuanpqc 的 DMA 环部分）
 */
#ifndef YUAN_NIC_RING_DEVICE_H
#define YUAN_NIC_RING_DEVICE_H

#include <linux/pci.h>
#include <linux/types.h>

#include "ring_interface.h"

struct ypqc_ring;

/* 建一个环（由 ypqc_ring_ioctl 调用；持有 map_lock 读锁，bar / pdev 有效） */
int ypqc_ring_create(struct pci_dev *pdev, void __iomem *bar,
		     struct ypqc_ring_config *cfg, struct ypqc_ring **out);

/* 建环 / 销环：由 ypqc_ioctl 分发（调用者持有 map_lock 读锁，bar / pdev 有效） */
int ypqc_ring_ioctl(struct ypqc_ring **slot, struct pci_dev *pdev, void __iomem *bar,
		    unsigned int cmd, void __user *arg);

/* mmap 分发：环内存 / doorbell 页 */
int ypqc_ring_mmap(struct ypqc_ring *ring, struct vm_area_struct *vma);

/* close(fd) / 进程退出：先停环、等在途 DMA 排空，再清内存；bar 可以不传（卡已换 / 已拔） */
void ypqc_ring_detach(struct ypqc_ring *ring, void __iomem *bar);

/* 环是不是建在当前这张卡上（换卡之后旧环不能再用新的 bar 去停） */
bool ypqc_ring_matches(const struct ypqc_ring *ring, struct pci_dev *pdev);

void ypqc_ring_init(void);
void ypqc_ring_exit(void);

#endif /* YUAN_NIC_RING_DEVICE_H */
