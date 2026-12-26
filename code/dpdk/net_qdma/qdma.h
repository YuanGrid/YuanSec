/*-
 * BSD LICENSE
 *
 * Copyright (c) 2017-2022 Xilinx, Inc. All rights reserved.
 * Copyright (c) 2022-2023, Advanced Micro Devices, Inc. All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions
 * are met:
 *
 *   * Redistributions of source code must retain the above copyright
 *     notice, this list of conditions and the following disclaimer.
 *   * Redistributions in binary form must reproduce the above copyright
 *     notice, this list of conditions and the following disclaimer in
 *     the documentation and/or other materials provided with the
 *     distribution.
 *   * Neither the name of the copyright holder nor the names of its
 *     contributors may be used to endorse or promote products derived
 *     from this software without specific prior written permission.
 *
 * THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
 * "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
 * LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
 * A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
 * OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
 * SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
 * LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
 * DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
 * THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
 * (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
 * OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 */

#ifndef __QDMA_H__
#define __QDMA_H__

#include <stdbool.h>
#include <rte_dev.h>
#include <rte_ethdev.h>
#include <rte_spinlock.h>
#include <rte_log.h>
#include <rte_cycles.h>
#include <rte_byteorder.h>
#include <rte_memzone.h>
#include <linux/pci.h>
#include "qdma_user.h"
#include "qdma_resource_mgmt.h"
#include "qdma_mbox.h"
#include "rte_pmd_qdma.h"
#include "qdma_log.h"
#include "qdma_dpdk_compat.h"

#ifdef RTE_LIBRTE_QDMA_YUAN 
/* 
  * use for PF 1ton 
  */
#define PCIE_GEN3_WIDTHX16_DEV_ID0    (0x943f)
#define PCIE_GEN3_WIDTHX16_DEV_ID1    (0x953f)
#define PF_PORT_NUM (4)
#define PF_PORT_MASK_ALL (0xf)
#define QDMA_PCIE_QUEUE_MAX    (512)
#endif

#define QDMA_NUM_BARS          (6)
#define DEFAULT_PF_CONFIG_BAR  (0)
#define DEFAULT_VF_CONFIG_BAR  (0)
#define BAR_ID_INVALID         (-1)

#define QDMA_FUNC_ID_INVALID    0xFFFF

#define DEFAULT_QUEUE_BASE	(0)

#define QDMA_MAX_BURST_SIZE (128)
#define QDMA_MIN_RXBUFF_SIZE	(256)
/* RTL 里 CMAC 与 receive_adapter 的 MAX_PKT_LEN 是 1518（不含 FCS），
 * 对应 MTU 1500；超过的帧硬件直接截断/丢弃，不支持 jumbo。 */
#define QDMA_MAX_FRAME_LEN	(1518)
#define QDMA_MAX_MTU		(1500)

/* Descriptor Rings aligned to 4KB boundaries - only supported value */
#define QDMA_ALIGN	(4096)

#define DEFAULT_TIMER_CNT_TRIG_MODE_TIMER	(5)
#define DEFAULT_TIMER_CNT_TRIG_MODE_COUNT_TIMER	(30)

#define MIN_RX_PIDX_UPDATE_THRESHOLD (1)
#define MIN_TX_PIDX_UPDATE_THRESHOLD (1)
#define DEFAULT_MM_CMPT_CNT_THRESHOLD	(2)
#define QDMA_TXQ_PIDX_UPDATE_INTERVAL	(1000) //100 uSec

/** Delays **/
#define MAILBOX_PF_MSG_DELAY		(20)
#define MAILBOX_VF_MSG_DELAY		(10)
#define MAILBOX_PROG_POLL_COUNT		(1250)

#define WB_TIMEOUT			(100000)
#define RESET_TIMEOUT		(60000)
#define SHUTDOWN_TIMEOUT	(60000)

#define QDMA_MAX_BUFLEN     (2048 * 10)

#ifdef RTE_LIBRTE_QDMA_YUAN
#define QDMA_SHELL_RESET_REG		(0x000c)
#define QDMA_QDMA_DE_RESET			(RTE_BIT32(0))
#endif

#define QDMA_MAX_ADAPTER_NUM	8
#define QDMA_MAX_PORT_NUM		8
#define QDMA_MAC_SIZE			16
#define QDMA_MAC_ADDR0		(0xb000)
#define QDMA_MAC_ADDR1		(0xb000 + 16)
#define QDMA_ERR_VERSION	(0xffffffff)
#define QDMA_CLEAR_STATIS_REG		0x0030

/*
 * YuanNIC 本卡（active / boot 镜像）的 BAR2 用法
 *
 * BAR2 是 shell 的 4 MB AXI-Lite 寄存器空间（user BAR），PMD 只碰两段：
 *   0x001000 + PF×0x1000  QDMA function 寄存器（QCONF 0x000 / RETA 0x400 / HKEY 0x600）
 *   0x000000 - 0x000FFF   system_config 全局寄存器（只读：计数器、链路状态）
 * 0x00B000（MAC 表，flash_subsystem 的 BRAM）和 0x00F000（flash / HWICAP）归 yuannic.ko
 * 与 ynictrl 管；PMD **只读** 0xB000 取一次 MAC，绝不写这两段（写 0xF000 会动 flash）。
 */
#define QDMA_SHELL_MAC_TABLE_OFFSET		(0x00B000)
#define QDMA_SHELL_MAC_ENTRY_SIZE		(16)
#define QDMA_SHELL_LINK_STATUS_REG		(0x01BC)
#define QDMA_SHELL_REG_UNIMPLEMENTED		(0xDEADBEEF)

/* function 级硬件计数器的探测状态（见 qdma_dev_stats_get） */
#define QDMA_HW_STATS_UNKNOWN			(0)	/* 还没探测过 */
#define QDMA_HW_STATS_VALID			(1)	/* 读回的是真实计数 */
#define QDMA_HW_STATS_ABSENT			(2)	/* 读回 0xDEADBEEF，当作未实现 */

/*
 * function 级 64 位计数器（BAR2，只读，低字在前）
 *
 * 与 active 的 system_config 寄存器表一致（src/system_config/system_registers.v）：
 *   0x118 + 8×N  qdmaN H2C tlast 计数（包数）     0x11C 高字
 *   0x138 + 8×N  qdmaN C2H tlast 计数（包数）     0x13C 高字
 *   0x218 + 8×N  qdmaN H2C 字节数（按 tuser_size）0x21C 高字
 *   0x238 + 8×N  qdmaN C2H 字节数                 0x23C 高字
 * 高低字没有锁存，读的过程中低字可能进位，所以要“低-高-低”重读；
 * 未实现的偏移读回 0xDEADBEEF（例如 QDMA 子系统 0x800 段的那组计数），不能当真实值。
 */
#define STATS_OFFSET_PF(pf_idx)				(0x8 * (pf_idx))
#define QDMA_PF_TX_CNT_BASE					(0x0118)
#define QDMA_PF_TX_CNT_L(pf_idx)			(0x0118 + STATS_OFFSET_PF(pf_idx))
#define QDMA_PF_TX_CNT_H(pf_idx)			(0x011c + STATS_OFFSET_PF(pf_idx))
#define QDMA_PF_RX_CNT_BASE					(0x0138)
#define QDMA_PF_RX_CNT_L(pf_idx)			(0x0138 + STATS_OFFSET_PF(pf_idx))
#define QDMA_PF_RX_CNT_H(pf_idx)			(0x013c + STATS_OFFSET_PF(pf_idx))
#define QDMA_PF_TX_BYTES_BASE				(0x0218)
#define QDMA_PF_TX_BYTES_L(pf_idx)			(0x0218 + STATS_OFFSET_PF(pf_idx))
#define QDMA_PF_TX_BYTES_H(pf_idx)			(0x021c + STATS_OFFSET_PF(pf_idx))
#define QDMA_PF_RX_BYTES_BASE				(0x0238)
#define QDMA_PF_RX_BYTES_L(pf_idx)			(0x0238 + STATS_OFFSET_PF(pf_idx))
#define QDMA_PF_RX_BYTES_H(pf_idx)			(0x023c + STATS_OFFSET_PF(pf_idx))

#ifdef RTE_LIBRTE_QDMA_YUAN
/** Qdma stats register **/
#define QDMA_STATS_CLEAR_REG				(0x0030)
#define QDMA_STATS_CLEAR_ENABLE				(0x1)
#define QDMA_STATS_CLEAR_DISABLE			(0x0)

#define QDMA_RX_DROP_PKT_CNT_L				(0x00f8)
#define QDMA_RX_DROP_PKT_CNT_H				(0x00fc)
#define QDMA_TX_TREADY_SUM_CNT_L			(0x0100)
#define QDMA_TX_TREADY_SUM_CNT_H			(0x0104)
#define QDMA_RX_TREADY_SUM_CNT_L			(0x0108)
#define QDMA_RX_TREADY_SUM_CNT_H			(0x010c)
#define QDMA_TX_TREADY_SEC_CNT				(0x0110)
#define QDMA_RX_TREADY_SEC_CNT				(0x0114)

#define MAC_PF_TX_CNT_BASE					(0x0158)
#define MAC_PF_TX_CNT_L(pf_idx)				(0x0158 + STATS_OFFSET_PF(pf_idx))
#define MAC_PF_TX_CNT_H(pf_idx)				(0x015c + STATS_OFFSET_PF(pf_idx))
#define MAC_PF_RX_CNT_BASE					(0x0178)
#define MAC_PF_RX_CNT_L(pf_idx)				(0x0178 + STATS_OFFSET_PF(pf_idx))
#define MAC_PF_RX_CNT_H(pf_idx)				(0x017c + STATS_OFFSET_PF(pf_idx))

#define ADAPTER_PF_RX_CNT_BASE				(0x0198)
#define ADAPTER_PF_RX_CNT_L(pf_idx)			(0x0198 + STATS_OFFSET_PF(pf_idx))
#define ADAPTER_PF_RX_CNT_H(pf_idx)			(0x019c + STATS_OFFSET_PF(pf_idx))
#endif

/***** QDMA subsystem registers *****/
#define QDMA_SUBSYSTEM_OFFSET				0x1000
#define QDMA_FUNC_OFFSET(i)					(QDMA_SUBSYSTEM_OFFSET + (0x1000 * i))
#define QDMA_SUBSYS_OFFSET					(QDMA_SUBSYSTEM_OFFSET + 0x4000)

#define QDMA_FUNC_OFFSET_QCONF(i)			((QDMA_FUNC_OFFSET(i)) + 0x0)
#define QDMA_FUNC_QCONF_QBASE_MASK			GENMASK(31, 16)
#define QDMA_FUNC_QCONF_NUMQ_MASK			GENMASK(15, 0)

#define QDMA_FUNC_OFFSET_VF_QUEUE_CFG(i)	((QDMA_FUNC_OFFSET(i)) + 0x100)
#define QDMA_FUNC_VF_QCONF_NUMQ_MASK		GENMASK(15, 0)

#define QDMA_SUBSYSTEM_RSSTABLE(i)		((QDMA_FUNC_OFFSET(i)) + 0x400)
#define QDMA_SUBSYSTEM_RSSHASHKEY(i)		((QDMA_FUNC_OFFSET(i)) + 0x600)


#ifdef spin_lock_init
#undef spin_lock_init
#endif
#define spin_lock_init(sl) rte_spinlock_init(sl)

/** Completion Context config */
#define CMPT_DEFAULT_COLOR_BIT           (1)
#define CMPT_CNTXT_DESC_SIZE_8B          (0)
#define CMPT_CNTXT_DESC_SIZE_16B         (1)
#define CMPT_CNTXT_DESC_SIZE_32B         (2)
#define CMPT_CNTXT_DESC_SIZE_64B         (3)

/** SOFTWARE DESC CONTEXT */
#define SW_DESC_CNTXT_8B_BYPASS_DMA	    (0)
#define SW_DESC_CNTXT_16B_BYPASS_DMA	    (1)
#define SW_DESC_CNTXT_32B_BYPASS_DMA	    (2)
#define SW_DESC_CNTXT_64B_BYPASS_DMA	    (3)

#define SW_DESC_CNTXT_C2H_STREAM_DMA        (0)
#define SW_DESC_CNTXT_H2C_STREAM_DMA        (1)
#define SW_DESC_CNTXT_MEMORY_MAP_DMA        (2)

#define DEFAULT_QDMA_CMPT_DESC_LEN (RTE_PMD_QDMA_CMPT_DESC_LEN_8B)

#define LATENCY_MAX_QUEUES 4
#define LATENCY_CNT 20

#ifdef LATENCY_MEASUREMENT
extern const struct rte_memzone *txq_lat_buf_mz;
extern const struct rte_memzone *rxq_lat_buf_mz;
extern double (*h2c_pidx_to_hw_cidx_lat)[LATENCY_CNT];
extern double (*c2h_pidx_to_cmpt_pidx_lat)[LATENCY_CNT];
#endif

enum dma_data_direction {
	DMA_BIDIRECTIONAL = 0,
	DMA_TO_DEVICE = 1,
	DMA_FROM_DEVICE = 2,
	DMA_NONE = 3,
};

enum reset_state_t {
	RESET_STATE_IDLE,
	RESET_STATE_RECV_PF_RESET_REQ,
	RESET_STATE_RECV_PF_RESET_DONE,
	RESET_STATE_INVALID
};

/** MM Write-back status structure **/
struct __attribute__ ((packed)) wb_status
{
	volatile uint16_t	pidx; /** in C2H WB **/
	volatile uint16_t	cidx; /** Consumer-index **/
	uint32_t	rsvd2; /** Reserved. **/
};

struct qdma_pkt_stats {
	uint64_t pkts;
	uint64_t bytes;
};

struct qdma_pkt_lat {
	double prev;
	double curr;
};

struct qdma_txq_stats {
	uint16_t pidx;
	uint16_t wrb_cidx;
	uint16_t txq_tail;
	uint16_t in_use_desc;
	uint16_t nb_pkts;
	uint16_t lat_cnt;
	uint32_t ring_wrap_cnt;
	uint32_t txq_full_cnt;
#ifdef LATENCY_MEASUREMENT
	uint32_t wrb_cidx_cnt_no_change;
	uint32_t wrb_cidx_cnt_lt_8;
	uint32_t wrb_cidx_cnt_8_to_32;
	uint32_t wrb_cidx_cnt_32_to_64;
	uint32_t wrb_cidx_cnt_gt_64;
	struct qdma_pkt_lat pkt_lat;
#endif
};

struct qdma_rxq_stats {
	uint16_t pidx;
	uint16_t wrb_pidx;
	uint16_t wrb_cidx;
	uint16_t rxq_cmpt_tail;
	uint16_t pending_desc;
	uint16_t lat_cnt;
	uint32_t ring_wrap_cnt;
	uint32_t mbuf_avail_cnt;
	uint32_t mbuf_in_use_cnt;
#ifdef LATENCY_MEASUREMENT
	struct qdma_pkt_lat pkt_lat;
#endif
};

/*
 * Structure associated with each CMPT queue.
 */
struct qdma_cmpt_queue {
	struct qdma_ul_cmpt_ring *cmpt_ring;
	struct wb_status    *wb_status;
	struct qdma_q_cmpt_cidx_reg_info cmpt_cidx_info;
	struct rte_eth_dev	*dev;

	uint16_t	cmpt_desc_len;
	uint16_t	nb_cmpt_desc;
	uint32_t	queue_id; /**< CMPT queue index. */

	uint8_t		status:1;
	uint8_t		st_mode:1; /**< dma-mode: MM or ST */
	uint8_t		dis_overflow_check:1;
	uint8_t		func_id;
	uint16_t	port_id; /**< Device port identifier. */
	int8_t		ringszidx;
	int8_t		threshidx;
	int8_t		timeridx;
	int8_t		triggermode;
	/* completion descriptor memzone */
	const struct rte_memzone *cmpt_mz;
};

/**
 * Structure associated with each RX queue.
 */
struct qdma_rx_queue {
	/* Move more accessed elementes into first cacheline */
	struct rte_mempool	*mb_pool; /**< mbuf pool to populate RX ring. */
	void			*rx_ring; /**< RX ring virtual address */
	union qdma_ul_st_cmpt_ring	*cmpt_ring;
	struct wb_status	*wb_status;
	struct rte_mbuf		**sw_ring; /**< address of RX software ring. */
	enum rte_pmd_qdma_bypass_desc_len	bypass_desc_sz:7;

	uint16_t		rx_tail;
	uint16_t		cmpt_desc_len;
	uint16_t		rx_buff_size;
	uint16_t		nb_rx_desc; /**< number of RX descriptors. */
	uint16_t		nb_rx_cmpt_desc;
	uint32_t		queue_id; /**< RX queue index. */
#ifdef RTE_LIBRTE_QDMA_YUAN
	uint32_t		offset_pf_qindex; /**< Qdma queue offset of PF queue. */
#endif
	uint64_t		mbuf_initializer; /**< value to init mbufs */

	struct qdma_q_pidx_reg_info	q_pidx_info;
	struct qdma_q_cmpt_cidx_reg_info cmpt_cidx_info;
	struct qdma_pkt_stats	stats;
	struct qdma_rxq_stats   qstats;

	struct rte_eth_dev	*dev;

	uint16_t		port_id; /**< Device port identifier. */
	uint8_t			status:1;
	uint8_t			err:1;
	uint8_t			st_mode:1; /**< dma-mode: MM or ST */
	uint8_t			dump_immediate_data:1;
	uint8_t			rx_deferred_start:1;
	uint8_t			en_prefetch:1;
	uint8_t			en_bypass:1;
	uint8_t			en_bypass_prefetch:1;
	uint8_t			dis_overflow_check:1;

	union qdma_ul_st_cmpt_ring cmpt_data[QDMA_MAX_BURST_SIZE];

	uint8_t			func_id; /**< RX queue index. */
	uint64_t		ep_addr;

	int8_t			ringszidx;
	int8_t			cmpt_ringszidx;
	int8_t			buffszidx;
	int8_t			threshidx;
	int8_t			timeridx;
	int8_t			triggermode;

	const struct rte_memzone *rx_mz;
	/* C2H stream mode, completion descriptor result */
	const struct rte_memzone *rx_cmpt_mz;

#ifdef QDMA_LATENCY_OPTIMIZED
	/**< pend_pkt_moving_avg: average rate of packets received */
	unsigned int pend_pkt_moving_avg;
	/**< pend_pkt_avg_thr_hi: higher average threshold */
	unsigned int pend_pkt_avg_thr_hi;
	/**< pend_pkt_avg_thr_lo: lower average threshold */
	unsigned int pend_pkt_avg_thr_lo;
	/**< sorted_c2h_cntr_idx: sorted c2h counter index */
	int8_t sorted_c2h_cntr_idx;
	/**< c2h_cntr_monitor_cnt: c2h counter stagnant monitor count */
	unsigned char c2h_cntr_monitor_cnt;
#endif //QDMA_LATENCY_OPTIMIZED
};

#ifdef RTE_LIBRTE_QDMA_YUAN
/** QDMA发送暂停的控制器，必须是64位，对应struct rte_eth_txconf中的uint64_t reserved_64s[0] */
typedef struct qdma_tx_pause_ctrl {
	uint8_t tx_pause_en;		/**< 1 发送启用暂停机制；0 表示禁用暂停机制 */	
	uint8_t qdma_tx_pause;		/**< 1: 表示暂停DPDK下发数据给QDMA，避免导致发送过快导致QDMA->FPGA拥塞，以及FPGA频繁反压；0：DPDK可以发送mbuf给QDMA */
	uint16_t low_inuse_txd;		/**< 最少的待发数量，小于此值，立即增加让DPDK继续发送数据 */
	uint16_t def_inuse_txd;		/**< 默认的发送队列中容纳的待发txd数量，避免发送过快导致FPGA反压，PCIE停止工作影响接收 */
	uint16_t now_inuse_txd;		/**< 发送队列中最多有多少个待发的txd，此值动态变化，初始值为DEF_INUSE_TXD_COUNT，待发数量每次超过此值，此值动态加一，一旦待发数量小于INIT_INUSE_TXD_COUNT，还原成LOW_INUSE_TXD_COUNT */			
} __attribute__((packed)) qdma_tx_pause_ctrl_t;
#endif
	
/**
 * Structure associated with each TX queue.
 */
struct qdma_tx_queue {
	/* Move more accessed elementes into first cacheline */
	enum rte_pmd_qdma_bypass_desc_len		bypass_desc_sz:7;
	uint16_t			tx_fl_tail;
	void				*tx_ring; /* TX ring virtual address*/
	struct qdma_q_pidx_reg_info	q_pidx_info;

	struct wb_status		*wb_status;
	struct rte_mbuf			**sw_ring;/* SW ring virtual address*/
	uint16_t			tx_desc_pend;
	uint16_t			nb_tx_desc; /* No of TX descriptors.*/
	rte_spinlock_t			pidx_update_lock;
	uint64_t			offloads; /* Tx offloads */

	struct rte_eth_dev		*dev;

	uint8_t				st_mode:1;/* dma-mode: MM or ST */
	uint8_t				tx_deferred_start:1;
	uint8_t				en_bypass:1;
	uint8_t				status:1;
	uint16_t			port_id; /* Device port identifier. */
	uint8_t				func_id; /* RX queue index. */
	int8_t				ringszidx;

	struct qdma_pkt_stats stats;
	struct qdma_txq_stats qstats;

	uint64_t			ep_addr;
	uint32_t			queue_id; /* TX queue index. */
	uint32_t			num_queues; /* TX queue index. */
	const struct rte_memzone	*tx_mz;   
	
#ifdef RTE_LIBRTE_QDMA_YUAN  	
	uint32_t			offset_pf_qindex; /**< queue offset of PF. */
	uint16_t tx_free_thresh;					/**< Start freeing Tx buffers if there are less free descriptors than this value. */
	struct qdma_tx_pause_ctrl pause_ctrl;		/**< 发送暂停控制器，避免发送太快导致FPGA逻辑对QDMA频繁反压，由此带来的接收速率很慢 */	
#endif
};

struct qdma_vf_info {
	uint16_t	func_id;
};

struct queue_info {
	uint32_t	queue_mode:1;
	uint32_t	rx_bypass_mode:2;
	uint32_t	tx_bypass_mode:1;
	uint32_t	cmpt_desc_sz:7;
	uint8_t		immediate_data_state:1;
	uint8_t		dis_cmpt_ovf_chk:1;
	uint8_t		en_prefetch:1;
	enum rte_pmd_qdma_bypass_desc_len rx_bypass_desc_sz:7;
	enum rte_pmd_qdma_bypass_desc_len tx_bypass_desc_sz:7;
	uint8_t		timer_count;
	int8_t		trigger_mode;
};

/* 
  * use for PF 1ton 
  */
#ifdef RTE_LIBRTE_QDMA_YUAN
struct qdma_shared_mem_s {
	rte_spinlock_t lock;
	uint8_t qsets_en_per_port;
	int keyset[8][12];
	int key_id;
};

struct qdma_eth_adapter {
	//struct qdma_pci_dev *dma_priv[PF_PORT_NUM];
	uint16_t max_support_port;
	/** @num_qs - Num of Queues */
	uint16_t num_qs;

	struct rte_pci_device *pdev;
	//struct rte_eth_dev *eth_dev;

	uint8_t num_ports;
	uint8_t inuse_ports;

	int shmid;
	key_t key;
	struct qdma_shared_mem_s *shm;
};
#endif

struct qdma_pci_dev {
	void *bar_addr[QDMA_NUM_BARS]; /* memory mapped I/O addr for BARs */
	int config_bar_idx;
	int user_bar_idx;
	int bypass_bar_idx;

	/* Driver Attributes */
	uint32_t qsets_en;  /* no. of queue pairs enabled */
	uint32_t queue_base;
	uint16_t func_id;  /* Function id */

	/* DMA identifier used by the resource manager
	 * for the DMA instances used by this driver
	 */
	uint32_t dma_device_index;

	/* Device capabilities */
	struct qdma_dev_attributes dev_cap;

	uint8_t cmpt_desc_len;
	uint8_t c2h_bypass_mode;
	uint8_t h2c_bypass_mode;
#ifdef TANDEM_BOOT_SUPPORTED
	uint8_t en_st_mode;
#endif
	uint8_t trigger_mode;
	uint8_t timer_count;

	uint8_t dev_configured:1;
	uint8_t is_vf:1;
	uint8_t is_master:1;
	uint8_t en_desc_prefetch:1;

	/* 本卡 function 级硬件计数器状态：QDMA_HW_STATS_{UNKNOWN,VALID,ABSENT} */
	uint8_t hw_stats_state;
	/* 硬件计数基线：stats_reset（以及 dev_configure）时记下寄存器当时的
	 * 值，stats_get 返回差值。不写 BAR2 0x030 清计数，因为那是全局的，
	 * 会把同一块卡上其他 PF 的计数一起清掉。
	 */
	uint64_t hw_stats_base_tx_pkts;
	uint64_t hw_stats_base_rx_pkts;
	uint64_t hw_stats_base_tx_bytes;
	uint64_t hw_stats_base_rx_bytes;

	/* Reset state */
	uint8_t reset_in_progress;
	enum reset_state_t reset_state;

	/* Hardware version info*/
	uint32_t vivado_rel:4;
	uint32_t rtl_version:4;
	uint32_t device_type:4;
	uint32_t ip_type:4;

	struct queue_info *q_info;
	struct qdma_dev_mbox mbox;
	uint8_t init_q_range;

	uint32_t g_ring_sz[QDMA_NUM_RING_SIZES];
	uint32_t g_c2h_cnt_th[QDMA_NUM_C2H_COUNTERS];
	uint32_t g_c2h_buf_sz[QDMA_NUM_C2H_BUFFER_SIZES];
	uint32_t g_c2h_timer_cnt[QDMA_NUM_C2H_TIMERS];
#ifdef QDMA_LATENCY_OPTIMIZED
	uint32_t sorted_idx_c2h_cnt_th[QDMA_NUM_C2H_COUNTERS];
#endif //QDMA_LATENCY_OPTIMIZED
	void	**cmpt_queues;
	/*Pointer to QDMA access layer function pointers*/
	struct qdma_hw_access *hw_access;

	struct qdma_vf_info *vfinfo;
	uint8_t vf_online_count;

	int16_t tx_qid_statid_map[RTE_ETHDEV_QUEUE_STAT_CNTRS];
	int16_t rx_qid_statid_map[RTE_ETHDEV_QUEUE_STAT_CNTRS];

	uint8_t rx_vec_allowed:1;
	uint8_t tx_vec_allowed:1;
#ifdef RTE_LIBRTE_QDMA_YUAN
	struct qdma_eth_adapter *adapter;
	struct rte_eth_dev *eth_dev; /* Back Resource Record */
	uint8_t nr_port;          /* Phycisal Port Num Of This PF */
	uint8_t pf_is_1ton;
	bool is_pf_1st_initport;
	bool is_tester_1st_initport;    /* This --file-prefix Process first init Port of this PF */
	uint16_t pf_offset_queue_base;
#endif
};

#ifdef RTE_LIBRTE_QDMA_YUAN
struct rte_qdma_xstats_name_off {
	char name[RTE_ETH_XSTATS_NAME_SIZE];
	uint32_t offset;
	uint32_t reg_base;
	bool hi_addr_en;
};

struct qdma_hw_stats {
	uint64_t c2h_drop_sum_cnt;
	uint64_t h2c_tready_sum_cnt;
	uint64_t c2h_tready_sum_cnt;
	uint64_t h2c_tready_sec_cnt;
	uint64_t c2h_tready_sec_cnt;
	uint64_t qdma_rx_pkts;
	uint64_t qdma_rx_bytes;
	uint64_t mac_rx_pkts;
	uint64_t adapter_rx_pkts;
	uint64_t qdma_tx_pkts;
	uint64_t qdma_tx_bytes;
	uint64_t mac_tx_pkts;
};
#endif

void qdma_dev_ops_init(struct rte_eth_dev *dev);
uint32_t qdma_read_reg(uint64_t reg_addr);
void qdma_write_reg(uint64_t reg_addr, uint32_t val);
void qdma_txq_pidx_update(void *arg);
int qdma_pf_csr_read(struct rte_eth_dev *dev);
int qdma_vf_csr_read(struct rte_eth_dev *dev);

uint8_t qmda_get_desc_sz_idx(enum rte_pmd_qdma_bypass_desc_len);
int qdma_vf_dev_rx_queue_start(struct rte_eth_dev *dev, uint16_t qid);
int qdma_vf_dev_rx_queue_stop(struct rte_eth_dev *dev, uint16_t qid);
int qdma_vf_dev_tx_queue_start(struct rte_eth_dev *dev, uint16_t qid);
int qdma_vf_dev_tx_queue_stop(struct rte_eth_dev *dev, uint16_t qid);

int qdma_init_rx_queue(struct qdma_rx_queue *rxq);
void qdma_reset_tx_queue(struct qdma_tx_queue *txq);
void qdma_reset_rx_queue(struct qdma_rx_queue *rxq);

void qdma_clr_rx_queue_ctxts(struct rte_eth_dev *dev, uint32_t qid,
				uint32_t mode);
void qdma_inv_rx_queue_ctxts(struct rte_eth_dev *dev, uint32_t qid,
				uint32_t mode);
void qdma_clr_tx_queue_ctxts(struct rte_eth_dev *dev, uint32_t qid,
				uint32_t mode);
void qdma_inv_tx_queue_ctxts(struct rte_eth_dev *dev, uint32_t qid,
				uint32_t mode);
int qdma_identify_bars(struct rte_eth_dev *dev);
int qdma_get_hw_version(struct rte_eth_dev *dev);

/* implemented in rxtx.c */
uint16_t qdma_recv_pkts_st(struct qdma_rx_queue *rxq, struct rte_mbuf **rx_pkts,
				uint16_t nb_pkts);
uint16_t qdma_recv_pkts_mm(struct qdma_rx_queue *rxq, struct rte_mbuf **rx_pkts,
				uint16_t nb_pkts);
uint16_t qdma_xmit_pkts_st(struct qdma_tx_queue *txq, struct rte_mbuf **tx_pkts,
				uint16_t nb_pkts);
uint16_t qdma_xmit_pkts_mm(struct qdma_tx_queue *txq, struct rte_mbuf **tx_pkts,
				uint16_t nb_pkts);

#ifdef TEST_64B_DESC_BYPASS
uint16_t qdma_xmit_64B_desc_bypass(struct qdma_tx_queue *txq,
				struct rte_mbuf **tx_pkts, uint16_t nb_pkts);
#endif

uint32_t qdma_pci_read_reg(struct rte_eth_dev *dev, uint32_t bar, uint32_t reg);
void qdma_pci_write_reg(struct rte_eth_dev *dev, uint32_t bar,
				uint32_t reg, uint32_t val);

int index_of_array(uint32_t *arr, uint32_t n, uint32_t element);

#ifdef RTE_LIBRTE_QDMA_YUAN
int qdma_portmask_parse_kvargs(struct rte_devargs *devargs, uint32_t *mask);
#endif
int qdma_check_kvargs(struct rte_devargs *devargs,
			struct qdma_pci_dev *qdma_dev);

static inline const
struct rte_memzone *qdma_zone_reserve(struct rte_eth_dev *dev,
					const char *ring_name,
					uint32_t queue_id,
					uint32_t ring_size,
					int socket_id)
{
	char z_name[RTE_MEMZONE_NAMESIZE];
	snprintf(z_name, sizeof(z_name), "%s%s%d_%u",
			dev->device->driver->name, ring_name,
			dev->data->port_id, queue_id);
	return rte_memzone_reserve_aligned(z_name, (uint64_t)ring_size,
						socket_id, 0, QDMA_ALIGN);
}

bool is_qdma_supported(struct rte_eth_dev *dev);
bool is_vf_device_supported(struct rte_eth_dev *dev);
bool is_pf_device_supported(struct rte_eth_dev *dev);

void qdma_check_errors(void *arg);

struct rte_mbuf *prepare_segmented_packet(struct qdma_rx_queue *rxq,
		uint16_t pkt_length, uint16_t *tail);
int reclaim_tx_mbuf(struct qdma_tx_queue *txq,
		uint16_t cidx, uint16_t free_cnt);
int qdma_ul_extract_st_cmpt_info(void *ul_cmpt_entry, void *cmpt_info);

/* Transmit API for Streaming mode */
uint16_t qdma_xmit_pkts_vec(void *tx_queue,
		struct rte_mbuf **tx_pkts, uint16_t nb_pkts);
uint16_t qdma_xmit_pkts_st_vec(struct qdma_tx_queue *txq,
		struct rte_mbuf **tx_pkts, uint16_t nb_pkts);

/* Receive API for Streaming mode */
uint16_t qdma_recv_pkts_vec(void *rx_queue,
		struct rte_mbuf **rx_pkts, uint16_t nb_pkts);
uint16_t qdma_recv_pkts_st_vec(struct qdma_rx_queue *rxq,
		struct rte_mbuf **rx_pkts, uint16_t nb_pkts);

void __rte_cold qdma_set_tx_function(struct rte_eth_dev *dev);
void __rte_cold qdma_set_rx_function(struct rte_eth_dev *dev);

int qdma_tx_qstats_clear(struct rte_eth_dev *dev, uint16_t queue);
int qdma_rx_qstats_clear(struct rte_eth_dev *dev, uint16_t queue);

#endif /* ifndef __QDMA_H__ */
