/*
 * Copyright (c) 2020 Xilinx, Inc.
 * All rights reserved.
 *
 * This source code is free software; you can redistribute it and/or modify it
 * under the terms and conditions of the GNU General Public License,
 * version 2, as published by the Free Software Foundation.
 *
 * This program is distributed in the hope that it will be useful, but WITHOUT
 * ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
 * FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General Public License for
 * more details.
 *
 * The full GNU General Public License is included in this distribution in
 * the file called "COPYING".
 */
#include <linux/pci.h>
#include <linux/vmalloc.h>

#include "helper_library.h"
#include "driver_private.h"
#include "engine_irq.h"

#define ONIC_MAX_IRQ_NAME 32

extern int onic_poll(struct napi_struct *napi, int budget);

static irqreturn_t onic_q_handler(int irq, void *dev_id)
{
	struct onic_q_vector *vec = dev_id;
	struct onic_private *priv = vec->priv;
	u16 qid = vec->vid;
	struct onic_rx_queue *rxq = priv->rx_queue[qid];
	bool debug = 0;
	if (debug) dev_info(&priv->pdev->dev, "queue irq");

	/** 
	 * hfli@yuangrid.com
	 * 解决 /ynic/cmd/dpdk_nic_bind.py -b yuannic 17:00.0  
	 * 内核 NULL pointer 错误，导致系统重启的问题
	 */
	if (rxq) {
		//napi_schedule(&rxq->napi);
		napi_schedule_irqoff(&rxq->napi);
	} else {
		dev_err(&priv->pdev->dev, "rx_queue is NULL, qid %d", qid);
	}

	return IRQ_HANDLED;
}

static irqreturn_t onic_user_handler(int irq, void *dev_id)
{
	struct onic_private *priv = dev_id;
	dev_info(&priv->pdev->dev, "user irq");
	return IRQ_WAKE_THREAD;
}

static irqreturn_t onic_user_thread_fn(int irq, void *dev_id)
{
	struct onic_private *priv = dev_id;

	dev_info(&priv->pdev->dev,
		"User IRQ (BH) fired on Funtion#%05x: vector=%d\n",
		PCI_FUNC(priv->pdev->devfn), irq);

	return IRQ_HANDLED;
}

static irqreturn_t onic_error_handler(int irq, void *dev_id)
{
	return IRQ_WAKE_THREAD;
}

static irqreturn_t onic_error_thread_fn(int irq, void *dev_id)
{
	struct onic_private *priv = dev_id;

	dev_info(&priv->pdev->dev,
		"Error IRQ (BH) fired on Funtion#%05x: vector=%d\n",
		PCI_FUNC(priv->pdev->devfn), irq);

	return IRQ_HANDLED;
}

/**
 * onic_init_q_vector - clear a queue vector
 * @priv: pointer to driver private data
 * @vid: vector ID
 **/
static void onic_clear_q_vector(struct onic_private *priv, u16 vid)
{
	struct onic_q_vector *vec = priv->q_vector[vid];

	if (!vec)
		return;
	free_irq(pci_irq_vector(priv->pdev, vid), vec);
	kfree(vec);
}

/**
 * onic_init_q_vector - initialize a queue vector
 * @priv: pointer to driver private data
 * @vid: vector ID
 *
 * This function does the following: allocate coherent DMA region for interrupt
 * aggregation ring, register NAPI instances, and initialize relevant QDMA
 * interrupt registers.  Return 0 on success, negative on failure
 **/
static int onic_init_q_vector(struct onic_private *priv, u16 vid)
{
	struct pci_dev *pdev = priv->pdev;
	struct onic_q_vector *vec;
	char* name = (char*)vmalloc(sizeof(char)*ONIC_MAX_IRQ_NAME);
	int rv;
	int func_id = PCI_FUNC(pdev->devfn);	
	
	vec = kzalloc(sizeof(struct onic_q_vector), GFP_KERNEL);
	if (!vec)
		return -ENOMEM;
	vec->priv = priv;
	vec->vid = vid;

	snprintf(name, ONIC_MAX_IRQ_NAME, "%s-%d", priv->netdev->name, vid);
	//dev_info(&pdev->dev, "PF-%d, netdev name %s", func_id, priv->netdev->name);

	if (!priv->netdev->name) {
		dev_err(&pdev->dev, "PF-%d, vid %d, netdev name is null", func_id, vid);
		return -EINVAL;
	}
	
	/* IRQF_SHARED：最后一条队列的向量要和引擎完成中断共用（engine_irq.c），
	 * 同一条线上的处理函数必须都带 IRQF_SHARED，这里统一加上。 */
	rv = request_irq(pci_irq_vector(pdev, vid), onic_q_handler,
			 IRQF_SHARED, name, vec);
	if (rv < 0) {
		dev_err(&pdev->dev, "Failed to setup queue vector %s", name);
		return rv;
	}

	/* setup affinity mask and node */
	/* cpu = vid % num_online_cpus(); */
	/* cpumask_set_cpu(cpu, &vec->affinity_mask); */
	/* vec->numa_node = node; */

	//dev_info(&pdev->dev, "Setup IRQ vector %d with name %s",
	//	 pci_irq_vector(pdev, vid), name);
	priv->q_vector[vid] = vec;

	return 0;
}

/**
 * onic_acquire_msix_vectors - acquire MSI-X vectors
 * @priv: pointer to driver private data
 *
 * Attempt to acquire a suitable range of MSI-X vector interrupts.  Return 0 on
 * success, and negative on error.
 *
 * For every PF, a minimum of 2 vectors are required for proper operation, one
 * for queue interrupt and one for user interreupt.  The master PF requires one
 * additional vector for global error interrupt.
 *
 * 加速引擎的完成中断（engine_irq.c）只由 master PF 申请，**和最后一条队列共用**
 * 队列向量 num_q_vectors-1（PF0 上是 7），不占用额外向量、也不减少队列数
 * （把 PF0 队列减到 7 条实测 HTTPS PQC 掉 60%，2026-12-22）。
 * 不能用 user 向量（编号 8）：QDMA 每个 function 只认 8 个中断向量，向量号按 8 取模
 * 去查 MSI-X 表，8 会落到表项 0 上（2026-12-23 上板实测，见 private/docs/S4性能优化设计.md）。
 * 不想要就设模块参数 engine_irq_enable=0，这条线上只剩队列处理函数。
 **/
static int onic_acquire_msix_vectors(struct onic_private *priv)
{
	int vectors, non_q_vectors, want_engine;

	priv->pqc_vector = -1;

	vectors = ONIC_MAX_QUEUES;
	non_q_vectors = 1;
	if (test_bit(ONIC_FLAG_MASTER_PF, priv->flags))
		non_q_vectors++;

	want_engine = test_bit(ONIC_FLAG_MASTER_PF, priv->flags) &&
		      ypqc_engine_irq_wanted();

	vectors += non_q_vectors;

	vectors = pci_alloc_irq_vectors(priv->pdev, non_q_vectors + 1, vectors,
					PCI_IRQ_MSIX);
	if (vectors < 0) {
		dev_err(&priv->pdev->dev,
			"Failed to allocate vectors in the range [%d, %d]",
			non_q_vectors + 1, vectors);
		return vectors;
	}

	vectors -= non_q_vectors;
	priv->num_q_vectors = vectors;

	/*
	 * 引擎完成中断的向量：**必须落在 0..num_q_vectors-1 里**，和最后一条队列共用。
	 * QDMA 每个 function 只认 8 个中断向量（PG302 "Maximum eight vectors are allowed
	 * per function"），送中断时向量号按 8 取模去查 MSI-X 表——MSI-X 表配了 10 项也没用。
	 * 2026-12-23 上板实测：把一条 C2H 队列的完成向量改成 8，中断落在表项 0 上，表项 8
	 * 一次都收不到；改成 7 就正确落在表项 7。原来用 user 向量 8 的做法永远收不到中断。
	 * 共用的代价只是多余唤醒：引擎等待者被队列中断唤醒时重读自己的 STATUS 就接着等，
	 * 队列 NAPI 被引擎中断调度一次也只是空跑一轮；比把队列减到 7 条（实测 HTTPS PQC
	 * 掉 60%）划算得多。RTL 侧对应 shell_top.sv 的 ENG_USR_IRQ_VEC。
	 */
	if (want_engine && vectors >= 1)
		priv->pqc_vector = vectors - 1;

	dev_info(&priv->pdev->dev, "Allocated %d queue vectors\n",
		 priv->num_q_vectors);
	if (priv->pqc_vector >= 0)
		dev_info(&priv->pdev->dev,
			 "引擎完成中断共用队列向量 %d（PF%d）\n",
			 priv->pqc_vector, PCI_FUNC(priv->pdev->devfn));
	return 0;
}

/**
 * onic_set_num_queues - calculate the number of active queues
 * @priv: pointer to driver private data
 *
 * The number of active queues equals to either the number of queue vectors, or
 * the real number of queues in the associated net device, whichever is smaller.
 **/
static void onic_set_num_queues(struct onic_private *priv)
{
	struct net_device *dev = priv->netdev;

	priv->num_tx_queues =
		min_t(u16, priv->num_q_vectors, dev->real_num_tx_queues);
	priv->num_rx_queues =
		min_t(u16, priv->num_q_vectors, dev->real_num_rx_queues);
}

int onic_init_capacity(struct onic_private *priv)
{
	int rv;

	rv = onic_acquire_msix_vectors(priv);
	if (rv < 0)
		return rv;
	onic_set_num_queues(priv);
	return 0;
}

void onic_clear_capacity(struct onic_private *priv)
{
	priv->num_tx_queues = 0;
	priv->num_rx_queues = 0;
	priv->num_q_vectors = 0;
	pci_free_irq_vectors(priv->pdev);
}

int onic_init_interrupt(struct onic_private *priv)
{
	struct pci_dev *pdev = priv->pdev;
	int vid, rv;

	//int func_id = PCI_FUNC(pdev->devfn);

	//dev_info(&pdev->dev, "PF-%d, num_q_vectors %d", func_id, priv->num_q_vectors);

	for (vid = 0; vid < priv->num_q_vectors; ++vid) {
		rv = onic_init_q_vector(priv, vid);
		if (rv < 0)
			goto clear_interrupt;
	}

	/*
	 * 引擎完成中断（engine_irq.c）挂在最后一条**队列向量**上（pqc_vector =
	 * num_q_vectors - 1），和那条队列共用一条 MSI-X 线：QDMA 每个 function 只认 8 个
	 * 向量，user 向量（编号 num_q_vectors = 8）送不到（详见 onic_acquire_msix_vectors
	 * 的注释和 2026-12-23 的上板实测）。两边都带 IRQF_SHARED。
	 * 申请失败只告警、不影响网卡：/dev/yuanpqc 的中断等待模式返回 -EOPNOTSUPP。
	 */
	if (priv->pqc_vector >= 0) {
		rv = ypqc_engine_irq_setup(pdev, priv->pqc_vector);
		if (rv != 0) {
			dev_warn(&pdev->dev,
				 "引擎完成中断申请失败（%d），/dev/yuanpqc 的中断等待模式不可用",
				 rv);
			priv->pqc_vector = -1;
		}
	}

	/* user 向量照旧挂 onic-user：引擎已经改用队列向量，不再占它 */
	rv = request_threaded_irq(pci_irq_vector(pdev, vid),
				  onic_user_handler, onic_user_thread_fn,
				  0, "onic-user", priv);
	if (rv < 0) {
		dev_err(&pdev->dev, "Failed to setup user interrupt");
		goto clear_interrupt;
	}
	set_bit(ONIC_USER_INTR, priv->state);

	if (!test_bit(ONIC_FLAG_MASTER_PF, priv->flags))
		return 0;

	vid++;
	rv = request_threaded_irq(pci_irq_vector(pdev, vid),
				  onic_error_handler, onic_error_thread_fn,
				  0, "onic-error", priv);
	if (rv < 0) {
		dev_err(&pdev->dev, "Failed to setup error interrupt");
		goto clear_interrupt;
	}
	onic_qdma_init_error_interrupt(priv->hw.qdma, vid);
	set_bit(ONIC_ERROR_INTR, priv->state);

	return 0;

clear_interrupt:
	onic_clear_interrupt(priv);
	return rv;
}

void onic_clear_interrupt(struct onic_private *priv)
{
	u8 master_pf = test_bit(ONIC_FLAG_MASTER_PF, priv->flags);
	int vid = (master_pf) ?
		priv->num_q_vectors + 1 :
		priv->num_q_vectors;

	/*
	 * 引擎完成向量在最高位、不在下面的循环范围里，单独先释放：必须在
	 * onic_clear_capacity() → pci_free_irq_vectors() 之前，否则 pci_irq_vector 已经查不到它。
	 */
	ypqc_engine_irq_teardown(priv->pdev);

	if (master_pf) {
		if (test_bit(ONIC_ERROR_INTR, priv->state)) {
			free_irq(pci_irq_vector(priv->pdev, vid), priv);
			onic_qdma_clear_error_interrupt(priv->hw.qdma);
		}
		vid--;
	}

	if (test_bit(ONIC_USER_INTR, priv->state))
		free_irq(pci_irq_vector(priv->pdev, vid), priv);

	while (vid--)
		onic_clear_q_vector(priv, vid);
}
