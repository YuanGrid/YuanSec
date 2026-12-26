#include <rte_memzone.h>
#include <rte_string_fns.h>
#include <rte_malloc.h>
#include <rte_dev.h>
#include <rte_pci.h>
#include <rte_ether.h>
#include <rte_ethdev.h>
#include <rte_alarm.h>
#include <rte_cycles.h>
#include <rte_atomic.h>
#include <rte_mbuf.h>
#include <rte_mempool.h>
#include <rte_common.h>
#include <rte_hexdump.h>
#include <rte_spinlock.h>

#include <stdint.h>
#include <unistd.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/fcntl.h>

#include "qdma.h"
#include "qdma_access_common.h"
#include "qdma_mbox_protocol.h"
#include "qdma_mbox.h"
#include "qdma_reg_dump.h"
#include "qdma_platform.h"
#include "qdma_rss.h"

/*
 * YuanNIC 的 RSS 寄存器（BAR2，每个 PF 一份，见 RTL function_registers.sv）
 *
 *   QCONF + 0x000   [31:16] q_base，[15:0] num_q
 *   QCONF + 0x400   RSS 间接表，128 项 × 4 字节，[15:0] = PF 相对队列号；
 *                   硬件用 indir_table[hash_result[6:0]] + q_base 选队列
 *   QCONF + 0x600   RSS hash key，10 个 32 位字（40 字节），0x600..0x627
 *
 * **key 的字节序**：写 key 时把 key[4i..4i+3] 按小端塞进第 i 个字
 * （key[4i] 在 bits 7:0），这是 Toeplitz 标准字节流的顺序。RTL 在
 * function_registers.sv 里对这个字做了字节倒序：
 *
 *   hash_key[32i +: 32] = {reg_hkey[i][7:0], [15:8], [23:16], [31:24]}
 *
 * 结果正好把 key[4i] 放到 hash_key 的 MSB 字节，和 FreeBSD/MSVC 版
 * Toeplitz（key[0] 是 320 位密钥的最高字节）一致。所以这里**不要**预先把
 * key 做字节交换，两个字节序是配套的。软件侧 Toeplitz 实现如果按键的
 * 字节流计算，结果应当和硬件一致；有不一致时先用 reta_query 看表项，
 * 再核对 key 是否按字节流写入（见 code/dpdk/AGENTS.md 的上板清单）。
 *
 * 注意：0x400 的表项是“PF 相对”队列号，不是全局 qid；RTL 会自动加 q_base。
 */

/* RSS 寄存器只在 PF 的 user BAR（BAR2）里，未映射时直接拒绝 */
static int qdma_rss_bar_ready(struct rte_eth_dev *dev,
			      struct qdma_pci_dev **qdma_dev)
{
	struct qdma_pci_dev *qdma = dev->data->dev_private;

	if (qdma->user_bar_idx < 0 ||
	    qdma->bar_addr[qdma->user_bar_idx] == NULL) {
		rte_errno = ENODEV;
		return -rte_errno;
	}
	*qdma_dev = qdma;
	return 0;
}

/**
 * DPDK callback to update the RETA indirection table.
 * Code like mlx5_dev_rss_reta_update
 *
 * @param dev
 *   Pointer to Ethernet device structure.
 * @param reta_conf
 *   Pointer to RETA configuration structure array.
 * @param reta_size
 *   Size of the RETA table.
 *
 * @return
 *   0 on success, a negative errno value otherwise and rte_errno is set.
 */
int
qdma_dev_rss_reta_update(struct rte_eth_dev *dev,
	struct rte_eth_rss_reta_entry64 *reta_conf, uint16_t reta_size)
{
	struct qdma_pci_dev *qdma_dev;
	uint32_t i, idx, pos, val, func_id;
	int ret;

	/* reta_size 超过 128 会越界写到 0x600 的 hash key，必须挡住 */
	if (!reta_conf || !reta_size || reta_size > QDMA_RSS_RETA_SIZE) {
		rte_errno = EINVAL;
		return -rte_errno;
	}

	ret = qdma_rss_bar_ready(dev, &qdma_dev);
	if (ret)
		return ret;

	func_id = qdma_dev->func_id;

	for (i = 0; i < reta_size; i++) {
		idx = i / RTE_ETH_RETA_GROUP_SIZE;
		pos = i % RTE_ETH_RETA_GROUP_SIZE;

		/* 表项是 PF 相对队列号，越界的 qid 会被硬件送到别的 PF 段，
		 * 或根本匹配不上，直接拒绝 */
		if (reta_conf[idx].reta[pos] >= dev->data->nb_rx_queues) {
			rte_errno = EINVAL;
			return -rte_errno;
		}

		val = qdma_pci_read_reg(dev, qdma_dev->user_bar_idx,
				QDMA_SUBSYSTEM_RSSTABLE(func_id) + i * 4);

		val &= 0xFFFF0000;
		val |= reta_conf[idx].reta[pos];

		qdma_pci_write_reg(dev, qdma_dev->user_bar_idx,
				QDMA_SUBSYSTEM_RSSTABLE(func_id) + i * 4, val);
	}

	qdma_log_info("PMD: %s(): func_id %d, reta_size %d\n",
		__func__, func_id, reta_size);

	return 0;
}

/**
 * DPDK callback to get the RETA indirection table.
 *
 * @param dev
 *   Pointer to Ethernet device structure.
 * @param reta_conf
 *   Pointer to RETA configuration structure array.
 * @param reta_size
 *   Size of the RETA table.
 *
 * @return
 *   0 on success, a negative errno value otherwise and rte_errno is set.
 */
int
qdma_dev_rss_reta_query(struct rte_eth_dev *dev,
	struct rte_eth_rss_reta_entry64 *reta_conf, uint16_t reta_size)
{
	struct qdma_pci_dev *qdma_dev;
	uint32_t i, idx, pos, val, func_id;
	int ret;

	if (!reta_conf || !reta_size || reta_size > QDMA_RSS_RETA_SIZE) {
		rte_errno = EINVAL;
		return -rte_errno;
	}

	ret = qdma_rss_bar_ready(dev, &qdma_dev);
	if (ret)
		return ret;

	func_id = qdma_dev->func_id;

	/* Fill each entry of the table even if its bit is not set. */
	for (idx = 0, i = 0; (i != reta_size); ++i) {
		idx = i / RTE_ETH_RETA_GROUP_SIZE;
		pos = i % RTE_ETH_RETA_GROUP_SIZE;

		val = qdma_pci_read_reg(dev, qdma_dev->user_bar_idx,
				QDMA_SUBSYSTEM_RSSTABLE(func_id) + i * 4);

		reta_conf[idx].reta[pos] = (uint16_t)val;
	}

	qdma_log_info("PMD: %s(): func_id %d, reta size %d, QDMA_RSS_RETA_SIZE %d\n",
		__func__, qdma_dev->func_id, reta_size, QDMA_RSS_RETA_SIZE);

	return 0;
}

/**
 * DPDK callback to update the RSS hash configuration.
 * Code like qdma_rss_hash_update
 *
 * @param dev
 *   Pointer to Ethernet device structure.
 * @param[in] rss_conf
 *   RSS configuration data.
 *
 * @return
 *   0 on success, a negative errno value otherwise and rte_errno is set.
 */
int
qdma_dev_rss_hash_update(struct rte_eth_dev *dev, struct rte_eth_rss_conf *rss_conf)
{
	struct qdma_pci_dev *qdma_dev;
	uint32_t i, val, func_id;
	int ret;

	if (!rss_conf ||
	    (rss_conf->rss_key != NULL &&
	     rss_conf->rss_key_len != QDMA_RSS_KEY_SIZE)) {
		/* 本卡 key 固定 40 字节，长度不对就拒绝：多出来的字会被硬件
		 * 忽略，少写又会留下旧值 */
		rte_errno = EINVAL;
		return -rte_errno;
	}

	ret = qdma_rss_bar_ready(dev, &qdma_dev);
	if (ret)
		return ret;

	func_id = qdma_dev->func_id;

	if (rss_conf->rss_key) {
		for (i = 0; i < QDMA_RSS_KEY_SIZE; i += 4) {
			val = rss_conf->rss_key[i];
			val |= ((uint32_t)rss_conf->rss_key[i + 1]) << 8;
			val |= ((uint32_t)rss_conf->rss_key[i + 2]) << 16;
			val |= ((uint32_t)rss_conf->rss_key[i + 3]) << 24;
			qdma_pci_write_reg(dev, qdma_dev->user_bar_idx,
				QDMA_SUBSYSTEM_RSSHASHKEY(func_id) + i, val);
		}
	}

	qdma_log_info("PMD: %s(): func_id %d, rss_key_len %d\n",
		__func__, func_id, rss_conf->rss_key_len);

	return 0;
}

/**
 * DPDK callback to get the RSS hash configuration.
 *
 * @param dev
 *   Pointer to Ethernet device structure.
 * @param[in, out] rss_conf
 *   RSS configuration data.
 *
 * @return
 *   0 on success, a negative errno value otherwise and rte_errno is set.
 */
int
qdma_dev_rss_hash_conf_get(struct rte_eth_dev *dev, struct rte_eth_rss_conf *rss_conf)
{
	struct qdma_pci_dev *qdma_dev;
	uint32_t i, val;
	uint16_t func_id;
	int ret;

	if (!rss_conf) {
		rte_errno = EINVAL;
		return -rte_errno;
	}

	ret = qdma_rss_bar_ready(dev, &qdma_dev);
	if (ret)
		return ret;

	func_id = qdma_dev->func_id;

	/* rss_hf 无论有没有 key 都要报，表示本卡实际 hash 的字段
	 * （源/目的地址 + L4 偏移处 4 字节，见 steering_hash.sv） */
	rss_conf->rss_hf = RTE_ETH_RSS_IPV4 | RTE_ETH_RSS_IPV6 |
			   RTE_ETH_RSS_TCP | RTE_ETH_RSS_UDP;
	rss_conf->rss_key_len = QDMA_RSS_KEY_SIZE;

	if (rss_conf->rss_key) {
		for (i = 0; i < QDMA_RSS_KEY_SIZE; i += 4) {
			val = qdma_pci_read_reg(dev, qdma_dev->user_bar_idx,
				QDMA_SUBSYSTEM_RSSHASHKEY(func_id) + i);
			rss_conf->rss_key[i] = (uint8_t)(val & 0xff);
			rss_conf->rss_key[i + 1] = (uint8_t)((val >> 8) & 0xff);
			rss_conf->rss_key[i + 2] = (uint8_t)((val >> 16) & 0xff);
			rss_conf->rss_key[i + 3] = (uint8_t)((val >> 24) & 0xff);
		}
	}

	qdma_log_info("PMD: %s(): func_id %d, rss_hf 0x%lX, rss_key_len %d\n",
		__func__, qdma_dev->func_id, rss_conf->rss_hf,
		rss_conf->rss_key_len);

	return 0;
}
