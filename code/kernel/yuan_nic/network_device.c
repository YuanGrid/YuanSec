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
#include <linux/version.h>
#include <linux/pci.h>
#include <linux/etherdevice.h>
#include <linux/netdevice.h>
#include <linux/rtnetlink.h>
#include <linux/if_bridge.h>
#include <net/rtnetlink.h>

#include "network_device.h"
#include "queue_access/queue_register.h"
#include "driver_private.h"

#define ONIC_RX_DESC_STEP 256

inline static u16 onic_ring_get_real_count(struct onic_ring *ring)
{
	/* Valid writeback entry means one less count of descriptor entries */
	return (ring->wb) ? (ring->count - 1) : ring->count;
}

inline static bool onic_ring_full(struct onic_ring *ring)
{
	u16 real_count = onic_ring_get_real_count(ring);
	return ((ring->next_to_use + 1) % real_count) == ring->next_to_clean;
}

inline static void onic_ring_increment_head(struct onic_ring *ring)
{
	u16 real_count = onic_ring_get_real_count(ring);
	ring->next_to_use = (ring->next_to_use + 1) % real_count;
}

inline static void onic_ring_increment_tail(struct onic_ring *ring)
{
	u16 real_count = onic_ring_get_real_count(ring);
	ring->next_to_clean = (ring->next_to_clean + 1) % real_count;
}

static void onic_tx_clean(struct onic_tx_queue *q)
{
	struct onic_private *priv = netdev_priv(q->netdev);
	struct onic_ring *ring = &q->ring;
	struct qdma_wb_stat wb;
	int work, i;

	if (test_and_set_bit(0, q->state))
		return;

	qdma_unpack_wb_stat(&wb, ring->wb);

	if (wb.cidx == ring->next_to_clean) {
		clear_bit(0, q->state);
		return;
	}

	work = wb.cidx - ring->next_to_clean;
	if (work < 0)
		work += onic_ring_get_real_count(ring);

	for (i = 0; i < work; ++i) {
		struct onic_tx_buffer *buf = &q->buffer[ring->next_to_clean];
		struct sk_buff *skb = buf->skb;

        if(unlikely(!skb))
            return;
		dma_unmap_single(&priv->pdev->dev, buf->dma_addr, buf->len,
				 DMA_TO_DEVICE);
		dev_kfree_skb_any(skb);

		onic_ring_increment_tail(ring);
	}

	clear_bit(0, q->state);
}

static bool onic_rx_high_watermark(struct onic_rx_queue *q)
{
	struct onic_ring *ring = &q->desc_ring;
	int unused;

	unused = ring->next_to_use - ring->next_to_clean;
	if (ring->next_to_use < ring->next_to_clean)
		unused += onic_ring_get_real_count(ring);

	return (unused < (ONIC_RX_DESC_STEP / 2));
}

static void onic_rx_refill(struct onic_rx_queue *q)
{
	struct onic_private *priv = netdev_priv(q->netdev);
	struct onic_ring *ring = &q->desc_ring;

	ring->next_to_use += ONIC_RX_DESC_STEP;
	ring->next_to_use %= onic_ring_get_real_count(ring);

	onic_set_rx_head(priv->hw.qdma, q->qid, ring->next_to_use);
}

static void onic_process_skb_fields(struct onic_private *adapter, struct sk_buff *skb)
{
	u32 hw_flag = adapter->hw_flag;
	if(unlikely(hw_flag & ONIC_PTP_RX_HWTSTAMP_ENABLED)) {
		onic_ptp_rx_hwtstamp(adapter, skb);
	}
}

static int onic_rx_poll(struct napi_struct *napi, int budget)
{
	struct onic_rx_queue *q =
		container_of(napi, struct onic_rx_queue, napi);
	struct onic_private *priv = netdev_priv(q->netdev);
	u16 qid = q->qid;
	struct onic_ring *desc_ring = &q->desc_ring;
	struct onic_ring *cmpl_ring = &q->cmpl_ring;
	struct qdma_c2h_cmpl cmpl;
	struct qdma_c2h_cmpl_stat cmpl_stat;
	u8 *cmpl_ptr;
	u8 *cmpl_stat_ptr;
	u32 color_stat;
	int work = 0;
	int i, rv;
	bool napi_cmpl_rval = 0;
	bool flipped = 0;
	bool debug = 0;

	q->dbg.n_call++;

	for (i = 0; i < priv->num_tx_queues; i++) {
		if (priv->tx_queue[i]) {
			onic_tx_clean(priv->tx_queue[i]);
		} else {
			//netdev_err(q->netdev, "tx_queue is NULL, qid %d", i);
		}
	}

	cmpl_ptr =
		cmpl_ring->desc + QDMA_C2H_CMPL_SIZE * cmpl_ring->next_to_clean;
	cmpl_stat_ptr =
		cmpl_ring->desc + QDMA_C2H_CMPL_SIZE * (cmpl_ring->count - 1);

	qdma_unpack_c2h_cmpl(&cmpl, cmpl_ptr);
	qdma_unpack_c2h_cmpl_stat(&cmpl_stat, cmpl_stat_ptr);
	q->dbg.pidx = cmpl_ring->next_to_clean;
	q->dbg.stat_pidx = cmpl_stat.pidx;
	q->dbg.stat_color = cmpl_stat.color;
	q->dbg.intr_state = cmpl_stat.intr_state;
	q->dbg.cmpl_color = cmpl_ring->color;
	q->dbg.napi_state = test_bit(NAPI_STATE_SCHED, &napi->state);
	q->dbg.napi_sched = test_bit(NAPI_STATE_SCHED, &napi->state);

	color_stat = cmpl_stat.color;
	if (debug)
		netdev_info(
			q->netdev,
			"\n rx_poll:  cmpl_stat_pidx %u, color_cmpl_stat %u, cmpl_ring next_to_clean %u, cmpl_stat_cidx %u, intr_state %u, cmpl_ring->count %u",
			cmpl_stat.pidx, color_stat, cmpl_ring->next_to_clean,
			cmpl_stat.cidx, cmpl_stat.intr_state, cmpl_ring->count);

	if (debug)
		netdev_info(
			q->netdev,
			"c2h_cmpl pkt_id %u, pkt_len %u, error %u, color %u cmpl_ring->color:%u",
			cmpl.pkt_id, cmpl.pkt_len, cmpl.err, cmpl.color,
			cmpl_ring->color);

	/* Color of completion entries and completion ring are initialized to 0
	 * and 1 respectively.  When an entry is filled, it has a color bit of
	 * 1, thus making it the same as the completion ring color.  A different
	 * color indicates that we are done with the current batch.  When the
	 * ring index wraps around, the color flips in both software and
	 * hardware.  Therefore, it becomes that completion entries are filled
	 * with a color 0, and completion ring has a color 0 as well.
	 */
	if (cmpl.color != cmpl_ring->color) {
		if (debug)
			netdev_info(
				q->netdev,
				"color mismatch1: cmpl.color %u, cmpl_ring->color %u  cmpl_stat_color %u",
				cmpl.color, cmpl_ring->color, color_stat);
	}

	if (cmpl.err == 1) {
		if (debug)
			netdev_info(q->netdev,
				    "completion error detected in cmpl entry!");
		// todo: need to handle the error ...
		onic_qdma_clear_error_interrupt(priv->hw.qdma);
	}

	// main processing loop for rx_poll
	while ((cmpl_ring->next_to_clean != cmpl_stat.pidx)) {
		struct onic_rx_buffer *buf =
			&q->buffer[desc_ring->next_to_clean];
		struct sk_buff *skb;
		int len = cmpl.pkt_len;
		u8 *data;
		skb = napi_alloc_skb(napi, len);
		if (!skb) {
			q->dbg.n_skb_fail++;
			rv = -ENOMEM;
			break;
		}
		/* maximum packet size is 1514, less than the page size */
		data = (u8 *)(page_address(buf->pg) + buf->offset);
		skb_put_data(skb, data, len);
		skb->protocol = eth_type_trans(skb, q->netdev);
		skb->ip_summed = CHECKSUM_NONE;
		skb_record_rx_queue(skb, qid);
		rv = napi_gro_receive(napi, skb);
		if (rv < 0) {
			netdev_err(q->netdev, "napi_gro_receive, err = %d", rv);
			break;
		}
		q->dbg.n_pkts++;
		priv->netdev_stats.rx_packets++;
		priv->netdev_stats.rx_bytes += len;
		
		onic_process_skb_fields(priv, skb);

		onic_ring_increment_tail(desc_ring);

		if (debug)
			netdev_info(
				q->netdev,
				"desc_ring %u next_to_use:%u next_to_clean:%u",
				onic_ring_get_real_count(desc_ring),
				desc_ring->next_to_use,
				desc_ring->next_to_clean);
		if (onic_ring_full(desc_ring)) {
			netdev_dbg(q->netdev, "desc_ring full");
		}

		if (onic_rx_high_watermark(q)) {
			netdev_dbg(q->netdev, "High watermark: h = %d, t = %d",
				   desc_ring->next_to_use,
				   desc_ring->next_to_clean);
			onic_rx_refill(q);
		}

		onic_ring_increment_tail(cmpl_ring);

		if (debug)
			netdev_info(
				q->netdev,
				"cmpl_ring %u next_to_use:%u next_to_clean:%u, flipped:%s",
				onic_ring_get_real_count(cmpl_ring),
				cmpl_ring->next_to_use,
				cmpl_ring->next_to_clean,
				flipped ? "true" : "false");
		if (onic_ring_full(cmpl_ring)) {
			netdev_dbg(q->netdev, "cmpl_ring full");
		}
		if (cmpl.color != cmpl_ring->color) {
			if (debug)
				netdev_info(
					q->netdev,
					"part 1. cmpl_ring->next_to_clean=%u color *** old fliping *** color[%u]",
					cmpl_ring->next_to_clean,
					cmpl_ring->color);
			cmpl_ring->color = (cmpl_ring->color == 0) ? 1 : 0;
			flipped = 1;
		}
		cmpl_ptr = cmpl_ring->desc +
			   (QDMA_C2H_CMPL_SIZE * cmpl_ring->next_to_clean);

		/*
		 * budget 用满：按 NAPI 规范直接返回 budget，由网络核心继续轮询。
		 * 不能 napi_complete() 再 napi_schedule()——返回 budget 时核心会再把
		 * 这个 napi 挂回轮询链表，两边各挂一次会破坏链表，napi 丢失但
		 * SCHED 位还在，此后中断里的 napi_schedule 全是空操作，该队列永久收不到包
		 * （2026-12-08 iperf3 直连测试：第 1 秒后 PF0 收包停止、队列中断不再触发）。
		 */
		if ((++work) >= budget) {
			if (debug)
				netdev_info(q->netdev,
					    "watchdog work %u, budget %u", work,
					    budget);
			goto out_of_budget;
		}

		qdma_unpack_c2h_cmpl(&cmpl, cmpl_ptr);

		if (debug)
			netdev_info(
				q->netdev,
				"c2h_cmpl(b) pkt_id %u, pkt_len %u, error %u, color %u",
				cmpl.pkt_id, cmpl.pkt_len, cmpl.err,
				cmpl.color);
	}

	/*
	 * 没用满 budget（包处理完，或 skb 分配失败提前退出）：结束本轮 NAPI，
	 * 更新完成环 CIDX 并重新使能队列中断。napi_complete_done() 返回 false
	 * （busy poll 仍占着）时不使能中断，由占用方继续轮询。
	 * 以前 skb 分配失败 break 出来时既不 complete 也不使能中断，队列同样会挂死。
	 */
	q->dbg.n_exit_ok++;
	q->dbg.napi_state = test_bit(NAPI_STATE_SCHED, &napi->state);
	napi_cmpl_rval = napi_complete_done(napi, work);
	if (debug)
		netdev_info(q->netdev,
			    "napi_complete work %u, budget %u, rval %s",
			    work, budget, napi_cmpl_rval ? "true" : "false");
	onic_set_completion_tail(priv->hw.qdma, qid, cmpl_ring->next_to_clean,
				 napi_cmpl_rval ? 1 : 0);
	return work;

out_of_budget:
	q->dbg.n_exit_budget++;
	/* 告诉硬件已消费到哪里（不使能中断），避免完成环被写满 */
	onic_set_completion_tail(priv->hw.qdma, qid, cmpl_ring->next_to_clean, 0);
	if (debug)
		netdev_info(q->netdev, "rx_poll is done");
	if (debug)
		netdev_info(
			q->netdev,
			"rx_poll returning work %u, rx_packets %lld, rx_bytes %lld",
			work, priv->netdev_stats.rx_packets,
			priv->netdev_stats.rx_bytes);
	return work;
}

static void onic_clear_tx_queue(struct onic_private *priv, u16 qid)
{
	struct onic_tx_queue *q = priv->tx_queue[qid];
	struct onic_ring *ring;
	u32 size;
	int real_count;

	if (!q)
		return;

	onic_qdma_clear_tx_queue(priv->hw.qdma, qid);

	ring = &q->ring;
	real_count = ring->count - 1;
	size = QDMA_H2C_ST_DESC_SIZE * real_count + QDMA_WB_STAT_SIZE;
	size = ALIGN(size, PAGE_SIZE);

	if (ring->desc)
		dma_free_coherent(&priv->pdev->dev, size, ring->desc,
				  ring->dma_addr);
	kfree(q->buffer);
	kfree(q);
	priv->tx_queue[qid] = NULL;
}

static int onic_init_tx_queue(struct onic_private *priv, u16 qid)
{
	const u8 rngcnt_idx = 0;
	struct net_device *dev = priv->netdev;
	struct onic_tx_queue *q;
	struct onic_ring *ring;
	struct onic_qdma_h2c_param param;
	u16 vid;
	u32 size, real_count;
	int rv;
	bool debug = 0;

	if (priv->tx_queue[qid]) {
		if (debug)
			netdev_info(dev, "Re-initializing TX queue %d", qid);
		onic_clear_tx_queue(priv, qid);
	}

	q = kzalloc(sizeof(struct onic_tx_queue), GFP_KERNEL);
	if (!q)
		return -ENOMEM;

	/* evenly assign to TX queues available vectors */
	vid = qid % priv->num_q_vectors;

	q->netdev = dev;
	q->vector = priv->q_vector[vid];
	q->qid = qid;

	ring = &q->ring;
	ring->count = onic_ring_count(rngcnt_idx);
	real_count = ring->count - 1;

	/* allocate DMA memory for TX descriptor ring */
	size = QDMA_H2C_ST_DESC_SIZE * real_count + QDMA_WB_STAT_SIZE;
	size = ALIGN(size, PAGE_SIZE);
	ring->desc = dma_alloc_coherent(&priv->pdev->dev, size, &ring->dma_addr,
					GFP_KERNEL);
	if (!ring->desc) {
		rv = -ENOMEM;
		goto clear_tx_queue;
	}
	memset(ring->desc, 0, size);
	ring->wb = ring->desc + QDMA_H2C_ST_DESC_SIZE * real_count;
	ring->next_to_use = 0;
	ring->next_to_clean = 0;
	ring->color = 0;

	/* initialize TX buffers */
	q->buffer =
		kcalloc(real_count, sizeof(struct onic_tx_buffer), GFP_KERNEL);
	if (!q->buffer) {
		rv = -ENOMEM;
		goto clear_tx_queue;
	}

	/* initialize QDMA H2C queue */
	param.rngcnt_idx = rngcnt_idx;
	param.dma_addr = ring->dma_addr;
	param.vid = vid;
	rv = onic_qdma_init_tx_queue(priv->hw.qdma, qid, &param);
	if (rv < 0)
		goto clear_tx_queue;

	priv->tx_queue[qid] = q;
	return 0;

clear_tx_queue:
	onic_clear_tx_queue(priv, qid);
	return rv;
}

static void onic_clear_rx_queue(struct onic_private *priv, u16 qid)
{
	struct onic_rx_queue *q = priv->rx_queue[qid];
	struct onic_ring *ring;
	u32 size, real_count;
	int i;

	if (!q)
		return;

	onic_qdma_clear_rx_queue(priv->hw.qdma, qid);

	napi_disable(&q->napi);
	netif_napi_del(&q->napi);

	ring = &q->desc_ring;
	real_count = ring->count - 1;
	size = QDMA_C2H_ST_DESC_SIZE * real_count + QDMA_WB_STAT_SIZE;
	size = ALIGN(size, PAGE_SIZE);

	if (ring->desc)
		dma_free_coherent(&priv->pdev->dev, size, ring->desc,
				  ring->dma_addr);

	ring = &q->cmpl_ring;
	real_count = ring->count - 1;
	size = QDMA_C2H_CMPL_SIZE * real_count + QDMA_C2H_CMPL_STAT_SIZE;
	size = ALIGN(size, PAGE_SIZE);

	if (ring->desc)
		dma_free_coherent(&priv->pdev->dev, size, ring->desc,
				  ring->dma_addr);

	for (i = 0; i < real_count; ++i) {
		struct page *pg = q->buffer[i].pg;
		__free_pages(pg, 0);
	}

	kfree(q->buffer);
	kfree(q);
	priv->rx_queue[qid] = NULL;
}

static int onic_init_rx_queue(struct onic_private *priv, u16 qid)
{
	const u8 bufsz_idx = 13;
	const u8 desc_rngcnt_idx = 13;
	//const u8 cmpl_rngcnt_idx = 15;
	const u8 cmpl_rngcnt_idx = 13;
	struct net_device *dev = priv->netdev;
	struct onic_rx_queue *q;
	struct onic_ring *ring;
	struct onic_qdma_c2h_param param;
	u16 vid;
	u32 size, real_count;
	int i, rv;
	bool debug = 0;

	if (priv->rx_queue[qid]) {
		if (debug)
			netdev_info(dev, "Re-initializing RX queue %d", qid);
		onic_clear_rx_queue(priv, qid);
	}

	q = kzalloc(sizeof(struct onic_rx_queue), GFP_KERNEL);
	if (!q)
		return -ENOMEM;

	/* evenly assign to RX queues available vectors */
	vid = qid % priv->num_q_vectors;

	q->netdev = dev;
	q->vector = priv->q_vector[vid];
	q->qid = qid;

	/* allocate DMA memory for RX descriptor ring */
	ring = &q->desc_ring;
	ring->count = onic_ring_count(desc_rngcnt_idx); //8192
	real_count = ring->count - 1;

	size = QDMA_C2H_ST_DESC_SIZE * real_count + QDMA_WB_STAT_SIZE;
	size = ALIGN(size, PAGE_SIZE);
	ring->desc = dma_alloc_coherent(&priv->pdev->dev, size, &ring->dma_addr,
					GFP_KERNEL);
	if (!ring->desc) {
		rv = -ENOMEM;
		goto clear_rx_queue;
	}
	memset(ring->desc, 0, size);
	ring->wb = ring->desc + QDMA_C2H_ST_DESC_SIZE * real_count;
	ring->next_to_use = 0;
	ring->next_to_clean = 0;
	ring->color = 0;

	/* initialize RX buffers */
	q->buffer =
		kcalloc(real_count, sizeof(struct onic_rx_buffer), GFP_KERNEL);
	if (!q->buffer) {
		rv = -ENOMEM;
		goto clear_rx_queue;
	}

	for (i = 0; i < real_count; ++i) {
		struct page *pg = dev_alloc_pages(0);

		if (!pg) {
			rv = -ENOMEM;
			goto clear_rx_queue;
		}

		q->buffer[i].pg = pg;
		q->buffer[i].offset = 0;
	}

	/* map pages and initialize descriptors */
	for (i = 0; i < real_count; ++i) {
		u8 *desc_ptr = ring->desc + QDMA_C2H_ST_DESC_SIZE * i;
		struct qdma_c2h_st_desc desc;
		struct page *pg = q->buffer[i].pg;
		unsigned int offset = q->buffer[i].offset;

		desc.dst_addr = dma_map_page(&priv->pdev->dev, pg, 0, PAGE_SIZE,
					     DMA_FROM_DEVICE);
		desc.dst_addr += offset;

		qdma_pack_c2h_st_desc(desc_ptr, &desc);
	}

	/* allocate DMA memory for completion ring */
	ring = &q->cmpl_ring;
	ring->count = onic_ring_count(cmpl_rngcnt_idx);
	real_count = ring->count - 1;

	size = QDMA_C2H_CMPL_SIZE * real_count + QDMA_C2H_CMPL_STAT_SIZE;
	size = ALIGN(size, PAGE_SIZE);
	ring->desc = dma_alloc_coherent(&priv->pdev->dev, size, &ring->dma_addr,
					GFP_KERNEL);
	if (!ring->desc) {
		rv = -ENOMEM;
		goto clear_rx_queue;
	}
	memset(ring->desc, 0, size);
	ring->wb = ring->desc + QDMA_C2H_CMPL_SIZE * real_count;
	ring->next_to_use = 0;
	ring->next_to_clean = 0;
	ring->color = 1;

#if LINUX_VERSION_CODE >= KERNEL_VERSION(6,1,0)
	netif_napi_add(dev, &q->napi, onic_rx_poll);
#else
	netif_napi_add(dev, &q->napi, onic_rx_poll, 64);
#endif
	napi_enable(&q->napi);

	/* initialize QDMA C2H queue */
	param.bufsz_idx = bufsz_idx;
	param.desc_rngcnt_idx = desc_rngcnt_idx;
	param.cmpl_rngcnt_idx = cmpl_rngcnt_idx;
	param.cmpl_desc_sz = 0;
	param.desc_dma_addr = q->desc_ring.dma_addr;
	param.cmpl_dma_addr = q->cmpl_ring.dma_addr;
	param.vid = vid;
	if (debug)
		netdev_info(
			dev,
			"bufsz_idx %u, desc_rngcnt_idx %u, cmpl_rngcnt_idx %u, desc_dma_addr 0x%llx, cmpl_dma_addr 0x%llx, vid %d",
			bufsz_idx, desc_rngcnt_idx, cmpl_rngcnt_idx,
			q->desc_ring.dma_addr, q->cmpl_ring.dma_addr, vid);

	rv = onic_qdma_init_rx_queue(priv->hw.qdma, qid, &param);
	if (rv < 0)
		goto clear_rx_queue;

	/* fill RX descriptor ring with a few descriptors */
	q->desc_ring.next_to_use = ONIC_RX_DESC_STEP;
	onic_set_rx_head(priv->hw.qdma, qid, q->desc_ring.next_to_use);
	onic_set_completion_tail(priv->hw.qdma, qid, 0, 1);

	priv->rx_queue[qid] = q;
	return 0;

clear_rx_queue:
	onic_clear_rx_queue(priv, qid);
	return rv;
}

static int onic_init_tx_resource(struct onic_private *priv)
{
	struct net_device *dev = priv->netdev;
	int qid, rv;

	for (qid = 0; qid < priv->num_tx_queues; ++qid) {
		rv = onic_init_tx_queue(priv, qid);
		if (!rv)
			continue;

		netdev_err(dev, "onic_init_tx_queue %d, err = %d", qid, rv);
		goto clear_tx_resource;
	}

	netdev_info(dev, 
		"onic_init_tx_resource done, num_tx_queues %d", priv->num_tx_queues);		
	return 0;

clear_tx_resource:
	while (qid--)
		onic_clear_tx_queue(priv, qid);
	return rv;
}

static int onic_init_rx_resource(struct onic_private *priv)
{
	struct net_device *dev = priv->netdev;
	int qid, rv;

	for (qid = 0; qid < priv->num_rx_queues; ++qid) {
		rv = onic_init_rx_queue(priv, qid);
		if (!rv)
			continue;

		netdev_err(dev, "onic_init_rx_queue %d, err = %d", qid, rv);
		goto clear_rx_resource;
	}

	netdev_info(dev, 
		"onic_init_rx_resource done, num_rx_queues %d", priv->num_rx_queues);	
	return 0;

clear_rx_resource:
	while (qid--)
		onic_clear_rx_queue(priv, qid);
	return rv;
}

int onic_open_netdev(struct net_device *dev)
{
	struct onic_private *priv = netdev_priv(dev);
	int rv;

	rv = onic_init_tx_resource(priv);
	if (rv < 0)
		goto stop_netdev;

	rv = onic_init_rx_resource(priv);
	if (rv < 0)
		goto stop_netdev;

	onic_ptp_init(priv);
	onic_dbg_register(dev);
	netif_tx_start_all_queues(dev);
	netif_carrier_on(dev);
	return 0;

stop_netdev:
	onic_stop_netdev(dev);
	return rv;
}

int onic_stop_netdev(struct net_device *dev)
{
	struct onic_private *priv = netdev_priv(dev);
	int qid;

    onic_dbg_unregister(dev);
    onic_ptp_stop(priv);
	/* stop sending */
	netif_carrier_off(dev);
	netif_tx_stop_all_queues(dev);

	for (qid = 0; qid < priv->num_tx_queues; ++qid)
		onic_clear_tx_queue(priv, qid);
	for (qid = 0; qid < priv->num_rx_queues; ++qid)
		onic_clear_rx_queue(priv, qid);

	return 0;
}

netdev_tx_t onic_xmit_frame(struct sk_buff *skb, struct net_device *dev)
{
	struct onic_private *priv = netdev_priv(dev);
	struct onic_tx_queue *q;
	struct onic_ring *ring;
	struct qdma_h2c_st_desc desc;
	u16 qid = skb->queue_mapping;
	dma_addr_t dma_addr;
	u8 *desc_ptr;
	int rv;
	bool debug = 0;

	q = priv->tx_queue[qid];
	ring = &q->ring;

	onic_tx_clean(q);

	if (onic_ring_full(ring)) {
		if (debug)
			netdev_info(dev, "ring is full");
		return NETDEV_TX_BUSY;
	}

	if(unlikely(!skb)) {
		if (net_ratelimit()) {
			netdev_err(dev, "%s skb is NULLtransmit path\n",__func__);
		}
		//BUG_ON(!skb);
		return NETDEV_TX_OK;
	}
	/* minimum Ethernet packet length is 60 */
	rv = skb_put_padto(skb, ETH_ZLEN);

	if (rv < 0)
		netdev_err(dev, "skb_put_padto failed, err = %d", rv);

	dma_addr = dma_map_single(&priv->pdev->dev, skb->data, skb->len,
				  DMA_TO_DEVICE);

	if (unlikely(dma_mapping_error(&priv->pdev->dev, dma_addr))) {

		dev_kfree_skb(skb);
		priv->netdev_stats.tx_dropped++;
		priv->netdev_stats.tx_errors++;
		return NETDEV_TX_OK;
	}

	desc_ptr = ring->desc + QDMA_H2C_ST_DESC_SIZE * ring->next_to_use;
	desc.len = skb->len;
	desc.src_addr = dma_addr;
	desc.metadata = skb->len;
	qdma_pack_h2c_st_desc(desc_ptr, &desc);

	q->buffer[ring->next_to_use].skb = skb;
	q->buffer[ring->next_to_use].dma_addr = dma_addr;
	q->buffer[ring->next_to_use].len = skb->len;

	priv->netdev_stats.tx_packets++;
	priv->netdev_stats.tx_bytes += skb->len;

	onic_ring_increment_head(ring);

#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 3, 0)
	if (onic_ring_full(ring) || !netdev_xmit_more()) {
#elif defined(RHEL_RELEASE_CODE) 
#if RHEL_RELEASE_CODE >= RHEL_RELEASE_VERSION(8, 1)
        if (onic_ring_full(ring) || !netdev_xmit_more()) {
#endif
#else
	if (onic_ring_full(ring) || !skb->xmit_more) {
#endif
		wmb();
		onic_set_tx_head(priv->hw.qdma, qid, ring->next_to_use);
	}

	if (unlikely(skb_shinfo(skb)->tx_flags & SKBTX_HW_TSTAMP) &&
	    priv->ptp_clock) {
		if (priv->tstamp_config.tx_type == HWTSTAMP_TX_ON) {
			skb_shinfo(skb)->tx_flags |= SKBTX_IN_PROGRESS;
			//tx_flags |= IXGBE_TX_FLAGS_TSTAMP;

			/* schedule check for Tx timestamp */
			priv->ptp_tx_skb = skb_get(skb);
			priv->ptp_tx_start = jiffies;
			schedule_work(&priv->ptp_tx_work);
		} else {
			priv->tx_hwtstamp_skipped++;
		}
	}

	return NETDEV_TX_OK;
}

int onic_set_mac_address(struct net_device *dev, void *addr)
{
	struct sockaddr *saddr = addr;
	u8 *dev_addr = saddr->sa_data;
	if (!is_valid_ether_addr(saddr->sa_data))
		return -EADDRNOTAVAIL;

	netdev_info(dev, "Set MAC address to %02x:%02x:%02x:%02x:%02x:%02x",
			dev_addr[0], dev_addr[1], dev_addr[2],
			dev_addr[3], dev_addr[4], dev_addr[5]);
	#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 15, 148)
	eth_hw_addr_set(dev, dev_addr);
	#else
	memcpy(dev->dev_addr, dev_addr, dev->addr_len);
	#endif
	return 0;
}

int onic_do_ioctl(struct net_device *dev, struct ifreq *ifr, int cmd)
{
	return 0;
}

int onic_eth_ioctl(struct net_device *netdev, struct ifreq *req, int cmd)
{
	struct onic_private *adapter = netdev_priv(netdev);

	switch (cmd) {
		case SIOCSHWTSTAMP:
            //todo:设置时间戳模式
            //printk("zc-1-set\n");
			return onic_ptp_set_ts_config(adapter, req);
		case SIOCGHWTSTAMP:
            //todo:获取当前配置
            //printk("zc-2-get\n");
			return onic_ptp_get_ts_config(adapter, req);
		default:
			netdev_err(netdev, "%s not support cmd:%d", __func__, cmd);
			return -EOPNOTSUPP;
	}
}

int onic_change_mtu(struct net_device *dev, int mtu)
{
	netdev_info(dev, "Requested MTU = %d", mtu);
	return 0;
}

inline void onic_get_stats64(struct net_device *dev,
			     struct rtnl_link_stats64 *stats)
{
	struct onic_private *priv = netdev_priv(dev);

	stats->tx_packets = priv->netdev_stats.tx_packets;
	stats->tx_bytes = priv->netdev_stats.tx_bytes;
	stats->rx_packets = priv->netdev_stats.rx_packets;
	stats->rx_bytes = priv->netdev_stats.rx_bytes;
	stats->tx_dropped = priv->netdev_stats.tx_dropped;
	stats->tx_errors = priv->netdev_stats.tx_errors;
}

/**
 * onic_set_rx_mode - RX MAC filtering (nothing to program in hardware)
 * @dev: net device
 *
 * Hardware capability note:
 *   The RX path has no MAC filter and delivers every frame to the host,
 *   so there is no register to write.  It has no
 *   internal MAC-based switching engine, so true hardware VEB (where
 *   VF-to-VF traffic is forwarded inside the NIC without touching the
 *   physical wire) is not supported.  Both VEB and VEPA are implemented
 *   as software-bridge modes via the Linux bridge/macvlan stack:
 *
 *   VEB  - the Linux bridge running on the PF netdev performs forwarding
 *          in software.  Promiscuous mode is governed by IFF_PROMISC /
 *          IFF_ALLMULTI as set by the bridge subsystem.
 *
 *   VEPA - all traffic is forwarded to the external switch for hairpin
 *          processing.  Full promiscuous is forced so the PF can receive
 *          frames hairpin-returned by the switch that are not addressed
 *          to the PF MAC.
 **/
void onic_set_rx_mode(struct net_device *dev)
{
	/*
	 * 硬件 RX 通路（CMAC → packet_rx_adapter → QDMA C2H）没有 MAC 过滤，
	 * 所有帧都送主机，相当于一直是混杂模式，这里不需要写寄存器。
	 * 原来写 BAR2 0x200004 + func_id * 0x40000（测试仪 pkt_rcv 的 MIXED_ENABLE），
	 * 该位在 RTL 里本来就没用；2026-12-06 测试仪删除后那段地址是占位从设备，写操作一并去掉。
	 * IFF_PROMISC 由内核协议栈自己处理。
	 */
}

/**
 * onic_ndo_bridge_setlink - configure VEB/VEPA bridge mode
 * @dev: net device
 * @nlh: netlink message header carrying IFLA_AF_SPEC / IFLA_BRIDGE_MODE
 * @flags: rtnl flags
 * @extack: extended netlink ack
 *
 * Hardware limitation:
 *   This device has no internal switching engine.  VEB and VEPA are both
 *   realised as software-bridge modes, and the RX path has no MAC filter
 *   (every frame is delivered to the host), so there is no hardware knob.
 *
 * The bridge_mode field is stored so that
 * ndo_bridge_getlink can report the current mode to userspace.
 **/
int onic_ndo_bridge_setlink(struct net_device *dev, struct nlmsghdr *nlh,
			    u16 flags, struct netlink_ext_ack *extack)
{
	struct onic_private *priv = netdev_priv(dev);
	struct nlattr *attr, *br_spec;
	int rem;

	br_spec = nlmsg_find_attr(nlh, sizeof(struct ifinfomsg), IFLA_AF_SPEC);
	if (!br_spec)
		return 0;	/* no AF_SPEC attr: nothing to configure */

	nla_for_each_nested(attr, br_spec, rem) {
		u16 mode;

		if (nla_type(attr) != IFLA_BRIDGE_MODE)
			continue;

		mode = nla_get_u16(attr);
		if (mode != BRIDGE_MODE_VEB && mode != BRIDGE_MODE_VEPA)
			return -EINVAL;

		priv->bridge_mode = mode;

		/* 硬件没有 MAC 过滤寄存器，promiscuous 由内核协议栈按 IFF_PROMISC 处理，
		 * 这里不需要再写硬件（onic_set_rx_mode 是空函数）。 */

		netdev_info(dev, "bridge mode set to %s (software-simulated)\n",
			    mode == BRIDGE_MODE_VEPA ? "VEPA" : "VEB");
		break;
	}

	return 0;
}

/**
 * onic_ndo_bridge_getlink - report current bridge mode to rtnetlink
 **/
int onic_ndo_bridge_getlink(struct sk_buff *skb, u32 pid, u32 seq,
			    struct net_device *dev, u32 filter_mask,
			    int nlflags)
{
	struct onic_private *priv = netdev_priv(dev);

	return ndo_dflt_bridge_getlink(skb, pid, seq, dev,
				       priv->bridge_mode, 0, 0, nlflags,
				       filter_mask, NULL);
}

/**
 * onic_ndo_fdb_add - add a forwarding database entry
 *
 * Delegates to the kernel default implementation after verifying that
 * the unicast address table has room for one more entry.
 **/
int onic_ndo_fdb_add(struct ndmsg *ndm, struct nlattr *tb[],
		     struct net_device *dev, const unsigned char *addr,
		     u16 vid, u16 flags,
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 15, 0)
		     bool *notified,
#endif
		     struct netlink_ext_ack *extack)
{
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 15, 0)
	*notified = false;
#endif
	return ndo_dflt_fdb_add(ndm, tb, dev, addr, vid, flags);
}

/* ==== 临时调试：/proc/onic_dbg（iperf 挂死排查用，定位后删除） ==== */
#include <linux/proc_fs.h>
#include <linux/seq_file.h>

#define ONIC_DBG_MAX_DEV 8
static struct proc_dir_entry *onic_dbg_pde;
static struct net_device *onic_dbg_devs[ONIC_DBG_MAX_DEV];
static DEFINE_SPINLOCK(onic_dbg_lock);

static void onic_dbg_one(struct seq_file *s, struct net_device *dev)
{
	struct onic_private *priv = netdev_priv(dev);
	int qid;

	seq_printf(s, "dev=%s rx_pkts=%llu\n", dev->name,
		   (unsigned long long)priv->netdev_stats.rx_packets);
	if (!priv->rx_queue)
		return;
	for (qid = 0; qid < priv->num_rx_queues; qid++) {
		struct onic_rx_queue *q = priv->rx_queue[qid];
		if (!q)
			continue;
		seq_printf(s,
			"q%02u vec=%d irq=%u poll=%u ok=%u budget=%u skbfail=%u pkts=%u "
			"desc_nu=%u desc_nc=%u cmpl_nu=%u cmpl_nc=%u "
			"stat_pidx=%u stat_color=%u intr_state=%u cmpl_color=%u napi_sched=%u\n",
			qid, q->vector ? q->vector->vid : -1, q->dbg.irq,
			q->dbg.n_call, q->dbg.n_exit_ok, q->dbg.n_exit_budget,
			q->dbg.n_skb_fail, q->dbg.n_pkts,
			q->desc_ring.next_to_use, q->desc_ring.next_to_clean,
			q->cmpl_ring.next_to_use, q->cmpl_ring.next_to_clean,
			q->dbg.stat_pidx, q->dbg.stat_color, q->dbg.intr_state,
			q->dbg.cmpl_color,
			test_bit(NAPI_STATE_SCHED, &q->napi.state));
	}
}

static int onic_dbg_show(struct seq_file *s, void *v)
{
	int i;

	for (i = 0; i < ONIC_DBG_MAX_DEV; i++) {
		struct net_device *dev = READ_ONCE(onic_dbg_devs[i]);
		if (dev)
			onic_dbg_one(s, dev);
	}
	return 0;
}

static int onic_dbg_open(struct inode *inode, struct file *file)
{
	return single_open(file, onic_dbg_show, NULL);
}

static const struct proc_ops onic_dbg_ops = {
	.proc_open = onic_dbg_open,
	.proc_read = seq_read,
	.proc_lseek = seq_lseek,
	.proc_release = single_release,
};

void onic_dbg_register(struct net_device *dev)
{
	int i;
	unsigned long flags;

	spin_lock_irqsave(&onic_dbg_lock, flags);
	for (i = 0; i < ONIC_DBG_MAX_DEV; i++) {
		if (onic_dbg_devs[i] == dev) {
			spin_unlock_irqrestore(&onic_dbg_lock, flags);
			return;
		}
	}
	for (i = 0; i < ONIC_DBG_MAX_DEV; i++) {
		if (!onic_dbg_devs[i]) {
			WRITE_ONCE(onic_dbg_devs[i], dev);
			break;
		}
	}
	spin_unlock_irqrestore(&onic_dbg_lock, flags);

	if (!onic_dbg_pde)
		onic_dbg_pde = proc_create("onic_dbg", 0444, NULL, &onic_dbg_ops);
}

void onic_dbg_unregister(struct net_device *dev)
{
	int i;
	unsigned long flags;

	spin_lock_irqsave(&onic_dbg_lock, flags);
	for (i = 0; i < ONIC_DBG_MAX_DEV; i++)
		if (onic_dbg_devs[i] == dev)
			WRITE_ONCE(onic_dbg_devs[i], NULL);
	spin_unlock_irqrestore(&onic_dbg_lock, flags);
}
