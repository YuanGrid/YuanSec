// SPDX-License-Identifier: GPL-2.0
/*
 * Copyright (c) 2026 苏州垣易科技有限公司 (YuanGrid)
 *
 * engine_irq.h - 加速引擎完成中断（MSI-X 向量 + 等待队列）的接口
 *
 * 由 helper_library.c 在网卡中断框架里申请 / 释放向量，crypto_device.c 用等待队列等完成。
 */
#ifndef YUAN_NIC_ENGINE_IRQ_H
#define YUAN_NIC_ENGINE_IRQ_H

#include <linux/pci.h>
#include <linux/types.h>
#include <linux/wait.h>

#include "device_request.h"

/* 模块参数：1 = 引擎完成事件使用 PF0 user MSI-X 向量（默认），0 = 不使用 */
int ypqc_engine_irq_wanted(void);

/* 模块参数：中断等待模式的单次超时（毫秒） */
unsigned int ypqc_engine_irq_timeout_ms(void);

/* 申请 / 释放引擎完成向量（复用 PF0 的 user 向量；vid 是 MSI-X 向量号） */
int ypqc_engine_irq_setup(struct pci_dev *pdev, int vid);
void ypqc_engine_irq_teardown(struct pci_dev *pdev);

/* 等待队列：没申请向量时返回 NULL */
wait_queue_head_t *ypqc_engine_irq_waitqueue(void);

/* 计数（GET_IRQ ioctl 用）：等待次数 / 超时次数 */
void ypqc_engine_irq_note_wait(void);
void ypqc_engine_irq_note_timeout(void);

/* 填 struct ypqc_irq_info：supported / vector / irq 是当前状态，其余是累计计数 */
void ypqc_engine_irq_stats(struct ypqc_irq_info *out);

#endif /* YUAN_NIC_ENGINE_IRQ_H */
