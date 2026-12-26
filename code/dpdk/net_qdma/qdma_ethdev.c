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

#include <stdint.h>
#include <stdbool.h>
#include <sys/mman.h>
#ifdef RTE_LIBRTE_QDMA_YUAN
#include <sys/ipc.h>
#include <sys/shm.h>
#endif
#include <sys/fcntl.h>
#include <rte_memzone.h>
#include <rte_string_fns.h>
#include <rte_malloc.h>
#include <rte_dev.h>
#include <rte_pci.h>
#include <rte_ether.h>
#include <rte_ethdev.h>
#include <rte_alarm.h>
#include <rte_cycles.h>
#include <dirent.h>
#include <unistd.h>
#include <string.h>

#include "qdma.h"
#include "version.h"
#include "qdma_access_common.h"
#include "qdma_access_export.h"
#include "qdma_mbox.h"
#include "qdma_devops.h"

/* Poll for QDMA errors every 1 second */
#define QDMA_ERROR_POLL_FRQ (1000000)

#define PCI_CONFIG_BRIDGE_DEVICE              (6)
#define PCI_CONFIG_CLASS_CODE_SHIFT        (16)

#define MAX_PCIE_CAPABILITY    (48)

#ifdef LATENCY_MEASUREMENT
const struct rte_memzone *txq_lat_buf_mz;
const struct rte_memzone *rxq_lat_buf_mz;
double (*h2c_pidx_to_hw_cidx_lat)[LATENCY_CNT] = NULL;
double (*c2h_pidx_to_cmpt_pidx_lat)[LATENCY_CNT] = NULL;
#endif

static const unsigned char onic_default_dev_addr[] = {
	0xb0, 0x47, 0x5e, 0xd0, 0x00, 0x00
};

#ifdef RTE_LIBRTE_QDMA_YUAN
/* Track which PCIe buses have been initialized for qdma_hw_init */
#define MAX_QDMA_BUSES 256
static uint8_t qdma_hw_init_bus_bitmap[MAX_QDMA_BUSES / 8] = {0};
static rte_spinlock_t qdma_hw_init_lock = RTE_SPINLOCK_INITIALIZER;

static inline bool qdma_is_bus_hw_initialized(uint8_t bus)
{
	return (qdma_hw_init_bus_bitmap[bus / 8] & (1 << (bus % 8))) != 0;
}

static inline void qdma_mark_bus_hw_initialized(uint8_t bus)
{
	qdma_hw_init_bus_bitmap[bus / 8] |= (1 << (bus % 8));
}
#endif

static void qdma_device_attributes_get(struct rte_eth_dev *dev);

/* Poll for any QDMA errors */
void qdma_check_errors(void *arg)
{
	struct qdma_pci_dev *qdma_dev;
	qdma_dev = ((struct rte_eth_dev *)arg)->data->dev_private;
	qdma_dev->hw_access->qdma_hw_error_process(arg);
	rte_eal_alarm_set(QDMA_ERROR_POLL_FRQ, qdma_check_errors, arg);
}

/*
 * The set of PCI devices this driver supports
 */
static struct rte_pci_id qdma_pci_id_tbl[] = {
#define RTE_PCI_DEV_ID_DECL(vend, dev) {RTE_PCI_DEVICE(vend, dev)},
#ifndef PCI_VENDOR_ID_XILINX
#define PCI_VENDOR_ID_XILINX 0x10ee
#endif

	/** Gen 1 PF */
	/** PCIe lane width x1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9011)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9111)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9211)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9311)	/** PF 3 */
	/** PCIe lane width x4 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9014)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9114)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9214)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9314)	/** PF 3 */
	/** PCIe lane width x8 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9018)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9118)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9218)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9318)	/** PF 3 */
	/** PCIe lane width x16 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x901f)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x911f)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x921f)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x931f)	/** PF 3 */

	/** Gen 2 PF */
	/** PCIe lane width x1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9021)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9121)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9221)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9321)	/** PF 3 */
	/** PCIe lane width x4 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9024)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9124)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9224)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9324)	/** PF 3 */
	/** PCIe lane width x8 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9028)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9128)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9228)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9328)	/** PF 3 */
	/** PCIe lane width x16 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x902f)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x912f)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x922f)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x932f)	/** PF 3 */

	/** Gen 3 PF */
	/** PCIe lane width x1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9031)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9131)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9231)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9331)	/** PF 3 */
	/** PCIe lane width x4 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9034)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9134)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9234)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9334)	/** PF 3 */
	/** PCIe lane width x8 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9038)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9138)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9238)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9338)	/** PF 3 */
	/** PCIe lane width x8 for 4X10G KU5P */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x908f)   /** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x918f)   /** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x928f)   /** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x938f)   /** PF 3 */
	/** PCIe lane width x16 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x903f)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x913f)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x923f)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x933f)	/** PF 3 */
	/** PCIe lane width x16 for 8X10G */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x943f)   /** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x953f)   /** PF 1 */
	/** PCIe lane width x16 for 2X50G/2X40G/4X25G/4X10G VU3P */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x904f)   /** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x914f)   /** PF 1 */

	/** Gen 4 PF */
	/** PCIe lane width x1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9041)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9141)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9241)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9341)	/** PF 3 */
	/** PCIe lane width x4 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9044)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9144)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9244)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9344)	/** PF 3 */
	/** PCIe lane width x8 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9048)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9148)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9248)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0x9348)	/** PF 3 */

	/** Versal */
	/** Gen 1 PF */
	/** PCIe lane width x1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb011)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb111)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb211)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb311)	/** PF 3 */
	/** PCIe lane width x4 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb014)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb114)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb214)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb314)	/** PF 3 */
	/** PCIe lane width x8 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb018)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb118)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb218)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb318)	/** PF 3 */
	/** PCIe lane width x16 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb01f)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb11f)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb21f)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb31f)	/** PF 3 */

	/** Gen 2 PF */
	/** PCIe lane width x1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb021)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb121)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb221)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb321)	/** PF 3 */
	/** PCIe lane width x4 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb024)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb124)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb224)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb324)	/** PF 3 */
	/** PCIe lane width x8 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb028)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb128)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb228)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb328)	/** PF 3 */
	/** PCIe lane width x16 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb02f)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb12f)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb22f)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb32f)	/** PF 3 */

	/** Gen 3 PF */
	/** PCIe lane width x1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb031)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb131)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb231)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb331)	/** PF 3 */
	/** PCIe lane width x4 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb034)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb134)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb234)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb334)	/** PF 3 */
	/** PCIe lane width x8 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb038)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb138)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb238)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb338)	/** PF 3 */
	/** PCIe lane width x16 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb03f)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb13f)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb23f)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb33f)	/** PF 3 */

	/** Gen 4 PF */
	/** PCIe lane width x1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb041)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb141)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb241)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb341)	/** PF 3 */
	/** PCIe lane width x4 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb044)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb144)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb244)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb344)	/** PF 3 */
	/** PCIe lane width x8 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb048)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb148)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb248)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb348)	/** PF 3 */

	/** Gen 5 PF */
	/** PCIe lane width x8 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb058)	/** PF 0 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb158)	/** PF 1 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb258)	/** PF 2 */
	RTE_PCI_DEV_ID_DECL(PCI_VENDOR_ID_XILINX, 0xb358)	/** PF 3 */

	{ .vendor_id = 0, /* sentinel */ },
};

static void qdma_device_attributes_get(struct rte_eth_dev *dev)
{
	struct qdma_pci_dev *qdma_dev;

	qdma_dev = (struct qdma_pci_dev *)dev->data->dev_private;
	qdma_dev->hw_access->qdma_get_device_attributes(dev,
			&qdma_dev->dev_cap);

	/* Check DPDK configured queues per port */
	if (qdma_dev->dev_cap.num_qs > RTE_MAX_QUEUES_PER_PORT)
		qdma_dev->dev_cap.num_qs = RTE_MAX_QUEUES_PER_PORT;

	PMD_DRV_LOG(INFO, "num_pfs %d, qmax %d, mm_en %d, st_en %d.",
	    qdma_dev->dev_cap.num_pfs, qdma_dev->dev_cap.num_qs, 
	    qdma_dev->dev_cap.mm_en, qdma_dev->dev_cap.st_en);
}

static inline uint8_t pcie_find_cap(const struct rte_pci_device *pci_dev,
					uint8_t cap)
{
	uint8_t pcie_cap_pos = 0;
	uint8_t pcie_cap_id = 0;
	int ttl = MAX_PCIE_CAPABILITY;
	int ret;

	ret = rte_pci_read_config(pci_dev, &pcie_cap_pos, sizeof(uint8_t),
		PCI_CAPABILITY_LIST);
	if (ret < 0) {
		PMD_DRV_LOG(ERR, "PCIe config space read failed..\n");
		return 0;
	}

	while (ttl-- && pcie_cap_pos >= PCI_STD_HEADER_SIZEOF) {
		pcie_cap_pos &= ~3;

		ret = rte_pci_read_config(pci_dev,
			&pcie_cap_id, sizeof(uint8_t),
			(pcie_cap_pos + PCI_CAP_LIST_ID));
		if (ret < 0) {
			PMD_DRV_LOG(ERR, "PCIe config space read failed..\n");
			return 0;
		}

		if (pcie_cap_id == 0xff)
			break;

		if (pcie_cap_id == cap)
			return pcie_cap_pos;

		ret = rte_pci_read_config(pci_dev,
			&pcie_cap_pos, sizeof(uint8_t),
			(pcie_cap_pos + PCI_CAP_LIST_NEXT));
		if (ret < 0) {
			PMD_DRV_LOG(ERR, "PCIe config space read failed..\n");
			return 0;
		}
	}

	return 0;
}

static void pcie_perf_enable(const struct rte_pci_device *pci_dev)
{
	uint16_t value;
	uint8_t pcie_cap_pos = pcie_find_cap(pci_dev, PCI_CAP_ID_EXP);

	if (!pcie_cap_pos)
		return;

	if (pcie_cap_pos > 0) {
		if (rte_pci_read_config(pci_dev, &value, sizeof(uint16_t),
					 pcie_cap_pos + PCI_EXP_DEVCTL) < 0) {
			PMD_DRV_LOG(ERR, "PCIe config space read failed..\n");
			return;
		}

		value |= (PCI_EXP_DEVCTL_EXT_TAG | PCI_EXP_DEVCTL_RELAX_EN);

		if (rte_pci_write_config(pci_dev, &value, sizeof(uint16_t),
					   pcie_cap_pos + PCI_EXP_DEVCTL) < 0) {
			PMD_DRV_LOG(ERR, "PCIe config space write failed..\n");
			return;
		}
	}
}

/* parse a sysfs file containing one integer value */
static int parse_sysfs_value(const char *filename, uint32_t *val)
{
	FILE *f;
	char buf[BUFSIZ];
	char *end = NULL;

	f = fopen(filename, "r");
	if (f == NULL) {
		PMD_DRV_LOG(ERR, "%s(): Failed to open sysfs file %s\n",
				__func__, filename);
		return -1;
	}

	if (fgets(buf, sizeof(buf), f) == NULL) {
		PMD_DRV_LOG(ERR, "%s(): Failed to read sysfs value %s\n",
			__func__, filename);
		fclose(f);
		return -1;
	}
	*val = (uint32_t)strtoul(buf, &end, 0);
	if ((buf[0] == '\0') || (end == NULL) || (*end != '\n')) {
		PMD_DRV_LOG(ERR, "%s(): Failed to parse sysfs value %s\n",
				__func__, filename);
		fclose(f);
		return -1;
	}
	fclose(f);
	return 0;
}

/* Split up a pci address into its constituent parts. */
static int parse_pci_addr_format(const char *buf,
		int bufsize, struct rte_pci_addr *addr)
{
	/* first split on ':' */
	union splitaddr {
		struct {
			char *domain;
			char *bus;
			char *devid;
			char *function;
		};
		/* last element-separator is "." not ":" */
		char *str[PCI_FMT_NVAL];
	} splitaddr;

	char *buf_copy = strndup(buf, bufsize);
	if (buf_copy == NULL) {
		PMD_DRV_LOG(ERR, "Failed to get pci address duplicate copy\n");
		return -1;
	}

	if (rte_strsplit(buf_copy, bufsize, splitaddr.str, PCI_FMT_NVAL, ':')
			!= PCI_FMT_NVAL - 1) {
		PMD_DRV_LOG(ERR, "Failed to split pci address string\n");
		goto error;
	}

	/* final split is on '.' between devid and function */
	splitaddr.function = strchr(splitaddr.devid, '.');
	if (splitaddr.function == NULL) {
		PMD_DRV_LOG(ERR, "Failed to split pci devid and function\n");
		goto error;
	}
	*splitaddr.function++ = '\0';

	/* now convert to int values */
	addr->domain = strtoul(splitaddr.domain, NULL, 16);
	addr->bus = strtoul(splitaddr.bus, NULL, 16);
	addr->devid = strtoul(splitaddr.devid, NULL, 16);
	addr->function = strtoul(splitaddr.function, NULL, 10);

	free(buf_copy); /* free the copy made with strdup */
	return 0;

error:
	free(buf_copy);
	return -1;
}

/* Get max pci bus number from the corresponding pci bridge device */
static int get_max_pci_bus_num(uint8_t start_bus, uint8_t *end_bus)
{
	char dirname[PATH_MAX];
	char filename[PATH_MAX];
	char cfgname[PATH_MAX];
	struct rte_pci_addr addr;
	struct dirent *dp;
	uint32_t pci_class_code;
	uint8_t sec_bus_num, sub_bus_num;
	DIR *dir;
	int ret, fd;

	/* Initialize end bus number to zero */
	*end_bus = 0;

	/* Open pci devices directory */
	dir = opendir(rte_pci_get_sysfs_path());
	if (dir == NULL) {
		PMD_DRV_LOG(ERR, "%s(): opendir failed\n",
			__func__);
		return -1;
	}

	while ((dp = readdir(dir)) != NULL) {
		if (dp->d_name[0] == '.')
			continue;

		/* Split pci address to get bus, devid and function numbers */
		if (parse_pci_addr_format(dp->d_name,
				sizeof(dp->d_name), &addr) != 0)
			continue;

		snprintf(dirname, sizeof(dirname), "%s/%s",
				rte_pci_get_sysfs_path(), dp->d_name);

		/* get class code */
		snprintf(filename, sizeof(filename), "%s/class", dirname);
		if (parse_sysfs_value(filename, &pci_class_code) < 0) {
			PMD_DRV_LOG(ERR, "Failed to get pci class code\n");
			goto error;
		}

		/* Get max pci number from pci bridge device */
		if ((((pci_class_code >> PCI_CONFIG_CLASS_CODE_SHIFT) & 0xFF) ==
				PCI_CONFIG_BRIDGE_DEVICE)) {
			snprintf(cfgname, sizeof(cfgname),
					"%s/config", dirname);
			fd = open(cfgname, O_RDWR);
			if (fd < 0) {
				PMD_DRV_LOG(ERR, "Failed to open %s\n",
					cfgname);
				goto error;
			}

			/* get secondary bus number */
			ret = pread(fd, &sec_bus_num, sizeof(uint8_t),
						PCI_SECONDARY_BUS);
			if (ret == -1) {
				PMD_DRV_LOG(ERR, "Failed to read secondary bus number\n");
				close(fd);
				goto error;
			}

			/* get subordinate bus number */
			ret = pread(fd, &sub_bus_num, sizeof(uint8_t),
						PCI_SUBORDINATE_BUS);
			if (ret == -1) {
				PMD_DRV_LOG(ERR, "Failed to read subordinate bus number\n");
				close(fd);
				goto error;
			}

			/* Get max bus number by checking if given bus number
			 * falls in between secondary and subordinate bus
			 * numbers of this pci bridge device.
			 */
			if ((start_bus >= sec_bus_num) &&
					(start_bus <= sub_bus_num)) {
				*end_bus = sub_bus_num;
				close(fd);
				closedir(dir);
				return 0;
			}

			close(fd);
		}
	}

error:
	closedir(dir);
	return -1;
}

#ifdef RTE_LIBRTE_QDMA_YUAN
static inline void
qdma_hw_init(struct rte_eth_dev *dev)
{
       uint32_t val = 0;
       struct rte_pci_device *pci_dev = RTE_ETH_DEV_TO_PCI(dev);
       struct rte_pci_addr *loc = &pci_dev->addr;

       val = qdma_pci_read_reg(dev, 2, QDMA_SHELL_RESET_REG);
       val &= ~QDMA_QDMA_DE_RESET;
       qdma_pci_write_reg(dev, 2, QDMA_SHELL_RESET_REG, val);
       rte_delay_ms(1000);

       val = qdma_pci_read_reg(dev, 2, QDMA_SHELL_RESET_REG);
       val |= QDMA_QDMA_DE_RESET;
       qdma_pci_write_reg(dev, 2, QDMA_SHELL_RESET_REG, val);

       PMD_DRV_LOG(INFO, "QDMA hardware init finished for bus 0x%02x, function %d",
                   loc->bus, loc->function);

       return;
}
#endif

/**
 * 从 BAR2 0xB000 的 MAC 表读本 PF 的 MAC 地址（**只读**，不写）
 *
 * 布局与 yuannic.ko（code/kernel/yuan_nic/driver_main.c）一致：每个 PF 16 字节，
 * +0 是低 4 字节、+4 是高 2 字节。MAC 表由 flash 里的生产数据加载，表内格式还要
 * 对照生产写入工具确认，所以这里做一次合法性检查：首字节必须是 0xB0（和内核驱动
 * 的判据相同），且不能全 0 / 全 FF / 组播。不合法时用 onic_default_dev_addr 的 OUI
 * 加 PCI BDF 生成一个确定的本地地址，保证同一台机器上每个 PF 的 MAC 不同
 * ——本卡 RX 没有硬件过滤，MAC 只是软件身份，不参与任何硬件匹配。
 */
static void qdma_shell_read_mac(struct rte_eth_dev *dev)
{
	struct qdma_pci_dev *dma_priv = dev->data->dev_private;
	struct rte_pci_device *pci_dev = RTE_ETH_DEV_TO_PCI(dev);
	struct rte_ether_addr *mac = &dev->data->mac_addrs[0];
	uint32_t val, hi;
	uint8_t raw[6];
	int bar = dma_priv->user_bar_idx;

	if (bar < 0 || dma_priv->bar_addr[bar] == NULL)
		goto fallback;

	val = qdma_pci_read_reg(dev, bar,
			QDMA_SHELL_MAC_TABLE_OFFSET +
			dma_priv->func_id * QDMA_SHELL_MAC_ENTRY_SIZE);
	hi = qdma_pci_read_reg(dev, bar,
			QDMA_SHELL_MAC_TABLE_OFFSET +
			dma_priv->func_id * QDMA_SHELL_MAC_ENTRY_SIZE + 4);

	raw[0] = val & 0xff;
	raw[1] = (val >> 8) & 0xff;
	raw[2] = (val >> 16) & 0xff;
	raw[3] = (val >> 24) & 0xff;
	raw[4] = hi & 0xff;
	raw[5] = (hi >> 8) & 0xff;

	if (raw[0] == 0xb0 && !rte_is_multicast_ether_addr((struct rte_ether_addr *)raw)) {
		memcpy(mac->addr_bytes, raw, RTE_ETHER_ADDR_LEN);
		PMD_DRV_LOG(INFO, "PF-%d MAC (from BAR2 0x%05x): %02x:%02x:%02x:%02x:%02x:%02x",
			dma_priv->func_id, QDMA_SHELL_MAC_TABLE_OFFSET,
			mac->addr_bytes[0], mac->addr_bytes[1], mac->addr_bytes[2],
			mac->addr_bytes[3], mac->addr_bytes[4], mac->addr_bytes[5]);
		return;
	}

	PMD_DRV_LOG(WARNING,
		"PF-%d: MAC table at BAR2 0x%05x not programmed (%02x:...:%02x), "
		"use BDF-derived address",
		dma_priv->func_id, QDMA_SHELL_MAC_TABLE_OFFSET, raw[0], raw[5]);

fallback:
	memcpy(mac->addr_bytes, onic_default_dev_addr, 3);
	mac->addr_bytes[3] = pci_dev->addr.bus;
	mac->addr_bytes[4] = pci_dev->addr.devid;
	mac->addr_bytes[5] = pci_dev->addr.function;
}

/**
 * This function creates an Ethernet device for each port of a given
 * PCI device.
 *
 * @param[in] dev
 *   Pointer to Ethernet device structure.
 *
 * @return
 *   0 on success, negative errno value on failure.
 */
int qdma_eth_dev_init(struct rte_eth_dev *dev)
{
	struct qdma_pci_dev *dma_priv;
	uint8_t *baseaddr;
	int i, idx, ret, qbase;
	struct rte_pci_device *pci_dev;
	uint16_t num_vfs;
	uint8_t max_pci_bus = 0;
	struct rte_pci_addr *loc = NULL;

	/* sanity checks */
	if (dev == NULL)
		return -EINVAL;
	if (dev->data == NULL)
		return -EINVAL;
	if (dev->data->dev_private == NULL)
		return -EINVAL;

	pci_dev = RTE_ETH_DEV_TO_PCI(dev);
	if (pci_dev == NULL)
		return -EINVAL;

	loc = &pci_dev->addr;    
	if (loc == NULL) 
		return -EINVAL;    
    
	/* for secondary processes, we don't initialise any further as primary
	 * has already done this work.
	 */
	if (rte_eal_process_type() != RTE_PROC_PRIMARY) {
		qdma_dev_ops_init(dev);
		return 0;
	}

	/* allocate space for a single Ethernet MAC address */
	dev->data->mac_addrs = rte_zmalloc("qdma", RTE_ETHER_ADDR_LEN * 1, 0);
	if (dev->data->mac_addrs == NULL)
		return -ENOMEM;

	/* Copy some dummy Ethernet MAC address for QDMA device
	 * This will change in real NIC device...
	 */

	/* Init system & device */
	dma_priv = (struct qdma_pci_dev *)dev->data->dev_private;
	dma_priv->is_vf = 0;
	dma_priv->is_master = 0;
	dma_priv->vf_online_count = 0;
	dma_priv->timer_count = DEFAULT_TIMER_CNT_TRIG_MODE_TIMER;

	dma_priv->en_desc_prefetch = 0; //Keep prefetch default to 0
	dma_priv->cmpt_desc_len = DEFAULT_QDMA_CMPT_DESC_LEN;
	dma_priv->c2h_bypass_mode = RTE_PMD_QDMA_RX_BYPASS_NONE;
	dma_priv->h2c_bypass_mode = 0;

	dma_priv->config_bar_idx = DEFAULT_PF_CONFIG_BAR;
	dma_priv->bypass_bar_idx = BAR_ID_INVALID;
	dma_priv->user_bar_idx = BAR_ID_INVALID;

	/* Check and handle device devargs*/
	if (qdma_check_kvargs(dev->device->devargs, dma_priv)) {
		PMD_DRV_LOG(INFO, "devargs failed\n");
		rte_free(dev->data->mac_addrs);
		return -EINVAL;
	}

	/* Store BAR address and length of Config BAR */
	baseaddr = (uint8_t *)
			pci_dev->mem_resource[dma_priv->config_bar_idx].addr;
	dma_priv->bar_addr[dma_priv->config_bar_idx] = baseaddr;

	/*Assigning QDMA access layer function pointers based on the HW design*/
	dma_priv->hw_access = rte_zmalloc("hwaccess",
					sizeof(struct qdma_hw_access), 0);
	if (dma_priv->hw_access == NULL) {
		rte_free(dev->data->mac_addrs);
		return -ENOMEM;
	}
	idx = qdma_hw_access_init(dev, dma_priv->is_vf, dma_priv->hw_access);
	if (idx < 0) {
		rte_free(dma_priv->hw_access);
		rte_free(dev->data->mac_addrs);
		return -EINVAL;
	}

	idx = qdma_get_hw_version(dev);
	if (idx < 0) {
		rte_free(dma_priv->hw_access);
		rte_free(dev->data->mac_addrs);
		return -EINVAL;
	}

	idx = qdma_identify_bars(dev);
	if (idx < 0) {
		rte_free(dma_priv->hw_access);
		rte_free(dev->data->mac_addrs);
		return -EINVAL;
	}

	/* Store BAR address and length of AXI Master Lite BAR(user bar) */
	if (dma_priv->user_bar_idx >= 0) {
		baseaddr = (uint8_t *)
			    pci_dev->mem_resource[dma_priv->user_bar_idx].addr;
		dma_priv->bar_addr[dma_priv->user_bar_idx] = baseaddr;
	}
    
    RTE_LOG(INFO, PMD, "Probe QDMA driver: (%x:%04x)"
        " device: "PCI_PRI_FMT" (NUMA %i), bar_idx %d\n",
        pci_dev->id.vendor_id, pci_dev->id.device_id, 
        loc->domain, loc->bus, loc->devid, loc->function, 
        dev->device->numa_node, dma_priv->user_bar_idx);

#ifdef RTE_LIBRTE_QDMA_YUAN
	/*
	  * Initialize hardware on first function of each card (per bus)
	  * Each card (identified by bus number) should only be initialized once,
	  * regardless of which function (PF0/PF1/PF2/PF3) is probed first.
	  */
	bool hw_init = false;
	rte_spinlock_lock(&qdma_hw_init_lock);

	if (!qdma_is_bus_hw_initialized(loc->bus)) {
		/* This is the first function on this bus to be initialized */
		if (dma_priv->pf_is_1ton) {
			/* For 1-to-N mode, only initialize on first port of the PF */
			if (dma_priv->is_pf_1st_initport) {
				hw_init = true;
				qdma_mark_bus_hw_initialized(loc->bus);
			}
		} else {
			/* For normal mode, initialize on first function */
			hw_init = true;
			qdma_mark_bus_hw_initialized(loc->bus);
		}
	}

	rte_spinlock_unlock(&qdma_hw_init_lock);

	if (hw_init) {
		PMD_DRV_LOG(INFO, "Initializing QDMA hardware for bus 0x%02x, function %d",
			    loc->bus, loc->function);
		qdma_hw_init(dev);
	} else {
		PMD_DRV_LOG(INFO, "QDMA hardware already initialized for bus 0x%02x, skipping for function %d",
			    loc->bus, loc->function);
	}
#endif

	qdma_dev_ops_init(dev);

	/* Getting the device attributes from the Hardware */
	qdma_device_attributes_get(dev);

	/* Setting default Mode to RTE_PMD_QDMA_TRIG_MODE_USER_TIMER */
	dma_priv->trigger_mode = RTE_PMD_QDMA_TRIG_MODE_USER_TIMER;

	/* Create master resource node for queue management on the given
	 * bus number. Node will be created only once per bus number.
	 */
#ifdef RTE_LIBRTE_QDMA_YUAN	 
	qbase = loc->function * dma_priv->dev_cap.num_qs;
#else
	qbase = DEFAULT_QUEUE_BASE;
#endif

	ret = get_max_pci_bus_num(pci_dev->addr.bus, &max_pci_bus);
	if ((ret != QDMA_SUCCESS) && !max_pci_bus) {
		PMD_DRV_LOG(ERR, "Failed to get max pci bus number\n");
		rte_free(dma_priv->hw_access);
		rte_free(dev->data->mac_addrs);
		return -EINVAL;
	}
	PMD_DRV_LOG(INFO, "PCI max bus number : 0x%x, num_pfs %d, num_qs %d", 
		max_pci_bus, dma_priv->dev_cap.num_pfs, dma_priv->dev_cap.num_qs);

#ifdef RTE_LIBRTE_QDMA_YUAN	     
	ret = qdma_master_resource_create(pci_dev->addr.bus, max_pci_bus,
				qbase, dma_priv->dev_cap.num_qs,
				&dma_priv->dma_device_index, dma_priv->dev_cap.num_pfs);
#else 
	ret = qdma_master_resource_create(pci_dev->addr.bus, max_pci_bus,
				qbase, dma_priv->dev_cap.num_qs,
				&dma_priv->dma_device_index);	
#endif

	if (ret == -QDMA_ERR_NO_MEM) {
		rte_free(dma_priv->hw_access);
		rte_free(dev->data->mac_addrs);
		return -ENOMEM;
	}

	dma_priv->hw_access->qdma_get_function_number(dev,
			&dma_priv->func_id);
	PMD_DRV_LOG(INFO, "PF function ID: %d", dma_priv->func_id);

#ifdef RTE_LIBRTE_QDMA_YUAN
	/* 
	  * dev is PF 1ton special process 
	  */
	if ( dma_priv->pf_is_1ton ) {
		if ( !dma_priv->is_pf_1st_initport ) {
			ret = QDMA_ERR_INV_PARAM;
		}
	}
#endif
	/* CSR programming is done once per given board or bus number,
	 * done by the master PF
	 */
	if (ret == QDMA_SUCCESS) {
		RTE_LOG(INFO, PMD, "QDMA PMD VERSION: %s\n", QDMA_PMD_VERSION);
		dma_priv->hw_access->qdma_set_default_global_csr(dev);
		for (i = 0; i < dma_priv->dev_cap.mm_channel_max; i++) {
			if (dma_priv->dev_cap.mm_en) {
				/* Enable MM C2H Channel */
				dma_priv->hw_access->qdma_mm_channel_conf(dev,
							i, 1, 1);
				/* Enable MM H2C Channel */
				dma_priv->hw_access->qdma_mm_channel_conf(dev,
							i, 0, 1);
			} else {
				/* Disable MM C2H Channel */
				dma_priv->hw_access->qdma_mm_channel_conf(dev,
							i, 1, 0);
				/* Disable MM H2C Channel */
				dma_priv->hw_access->qdma_mm_channel_conf(dev,
							i, 0, 0);
			}
		}

		ret = dma_priv->hw_access->qdma_init_ctxt_memory(dev);
		if (ret < 0) {
			PMD_DRV_LOG(ERR,
				"%s: Failed to initialize ctxt memory, err = %d\n",
				__func__, ret);
			return -EINVAL;
		}

#ifdef TANDEM_BOOT_SUPPORTED
		if (dma_priv->en_st_mode) {
			ret = dma_priv->hw_access->qdma_init_st_ctxt(dev);
			if (ret < 0) {
				PMD_DRV_LOG(ERR,
					"%s: Failed to initialize st ctxt memory, err = %d\n",
					__func__, ret);
				return -EINVAL;
			}
		}
#endif
		dma_priv->hw_access->qdma_hw_error_enable(dev,
				dma_priv->hw_access->qdma_max_errors);
		if (ret < 0) {
			PMD_DRV_LOG(ERR,
				"%s: Failed to enable hw errors, err = %d\n",
				__func__, ret);
			return -EINVAL;
		}

		rte_eal_alarm_set(QDMA_ERROR_POLL_FRQ, qdma_check_errors,
							(void *)dev);
		dma_priv->is_master = 1;
	}
	
	/*
	 * Create an entry for the device in board list if not already
	 * created
	 */
	ret = qdma_dev_entry_create(dma_priv->dma_device_index,
				dma_priv->func_id);
	if ((ret != QDMA_SUCCESS) &&
		(ret != -QDMA_ERR_RM_DEV_EXISTS)) {
		PMD_DRV_LOG(ERR, "PF-%d(DEVFN) qdma_dev_entry_create failed: %d\n",
			    dma_priv->func_id, ret);
		rte_free(dma_priv->hw_access);
		rte_free(dev->data->mac_addrs);
		return -ENOMEM;
	}

#ifdef RTE_LIBRTE_QDMA_YUAN
	/* 
	  * dev is PF 1ton special process 
	  */
	if ( dma_priv->pf_is_1ton ) {
		if ( !dma_priv->is_pf_1st_initport ) {
			dma_priv->reset_in_progress = 0;	
			return 0;
		}
	}
#endif

	pcie_perf_enable(pci_dev);
	if (dma_priv->dev_cap.mailbox_en && pci_dev->max_vfs)
		qdma_mbox_init(dev);

	if (!dma_priv->reset_in_progress) {
		num_vfs = pci_dev->max_vfs;
		if (num_vfs) {
			dma_priv->vfinfo = rte_zmalloc("vfinfo",
				sizeof(struct qdma_vf_info) * num_vfs, 0);
			if (dma_priv->vfinfo == NULL)
				rte_panic("Cannot allocate memory for private VF info\n");

			/* Mark all VFs with invalid function id mapping*/
			for (i = 0; i < num_vfs; i++)
				dma_priv->vfinfo[i].func_id =
					QDMA_FUNC_ID_INVALID;
		}
	}

#ifdef LATENCY_MEASUREMENT
	/* Create txq and rxq latency measurement shared memory
	 * if not already created by the VF
	 */
	if (!h2c_pidx_to_hw_cidx_lat) {
		/* Create a shared memory zone for the txq latency buffer */
		txq_lat_buf_mz = rte_memzone_reserve("TXQ_LAT_BUFFER_ZONE",
			LATENCY_MAX_QUEUES * LATENCY_CNT * sizeof(double),
			rte_socket_id(), 0);
		if (txq_lat_buf_mz == NULL) {
			PMD_DRV_LOG(ERR,
				"Failed to allocate txq latency buffer memzone\n");
			return -1;
		}

		/* Get the virtual address of the txq latency buffer */
		h2c_pidx_to_hw_cidx_lat =
			(double(*)[LATENCY_CNT])txq_lat_buf_mz->addr;
	}

	if (!c2h_pidx_to_cmpt_pidx_lat) {
		/* Create a shared memory zone for the rxq latency buffer */
		rxq_lat_buf_mz = rte_memzone_reserve("RXQ_LAT_BUFFER_ZONE",
			LATENCY_MAX_QUEUES * LATENCY_CNT * sizeof(double),
			rte_socket_id(), 0);
		if (rxq_lat_buf_mz == NULL) {
			PMD_DRV_LOG(ERR,
				"Failed to allocate rxq latency buffer memzone\n");
			return -1;
		}

		/* Get the virtual address of the rxq latency buffer */
		c2h_pidx_to_cmpt_pidx_lat =
			(double(*)[LATENCY_CNT])rxq_lat_buf_mz->addr;
	}
#endif

	/*
	 * 本卡（YuanNIC-NM100-A / NM40-B）的 shell 侧初始化。
	 *
	 * QCONF / RETA / HKEY 不在这里写：QCONF 要用 dev_configure 里资源管理器分配到的
	 * qbase，写在前面会和 QDMA FMAP 对不上（qid 不属于任何 PF 时 H2C 整体卡死）。
	 *
	 * MAC 地址从 BAR2 0xB000 的 MAC 表**只读**取，布局和 yuannic.ko 一致：
	 * 每个 PF 16 字节，+0 是低 4 字节、+4 是高 2 字节。表内格式还要对照生产写入
	 * 工具确认，所以只接受“合法单播、且首字节等于表里默认值 0xB0 前缀”的项；
	 * 读不到（全 FF / 0xDEADBEEF / 全 0 / 组播）就退回到按 BDF 生成的本地管理地址。
	 * 0xB000 只读这一次，0xF000（flash / HWICAP）PMD 完全不碰。
	 */
	qdma_shell_read_mac(dev);

	dma_priv->reset_in_progress = 0;

	return 0;
}

/**
 * DPDK callback to deregister PCI device.
 *
 * @param[in] dev
 *   Pointer to Ethernet device structure.
 *
 * @return
 *   0 on success, negative errno value on failure.
 */
int qdma_eth_dev_uninit(struct rte_eth_dev *dev)
{
	struct qdma_pci_dev *qdma_dev = dev->data->dev_private;
	struct rte_pci_device *pci_dev = RTE_ETH_DEV_TO_PCI(dev);
	struct qdma_mbox_msg *m = NULL;
	int i, rv;

	/* only uninitialize in the primary process */
	if (rte_eal_process_type() != RTE_PROC_PRIMARY)
		return -EPERM;

	if (qdma_dev->vf_online_count) {
		for (i = 0; i < pci_dev->max_vfs; i++) {
			if (qdma_dev->vfinfo[i].func_id == QDMA_FUNC_ID_INVALID)
				continue;

			m = qdma_mbox_msg_alloc();
			if (!m)
				return -ENOMEM;

			if (!qdma_dev->reset_in_progress)
				qdma_mbox_compose_pf_offline(m->raw_data,
						qdma_dev->func_id,
						qdma_dev->vfinfo[i].func_id);
			else
				qdma_mbox_compose_vf_reset_message(m->raw_data,
						qdma_dev->func_id,
						qdma_dev->vfinfo[i].func_id);
			rv = qdma_mbox_msg_send(dev, m, 0);
			if (rv < 0)
				PMD_DRV_LOG(ERR, "Send bye failed from PF:%d to VF:%d\n",
					qdma_dev->func_id,
					qdma_dev->vfinfo[i].func_id);
		}

		PMD_DRV_LOG(INFO,
			"%s: Wait till all VFs shutdown for PF-%d(DEVFN)\n",
			__func__, qdma_dev->func_id);

		i = 0;
		while (i < SHUTDOWN_TIMEOUT) {
			if (!qdma_dev->vf_online_count) {
				PMD_DRV_LOG(INFO,
					"%s: VFs shutdown completed for PF-%d(DEVFN)\n",
					__func__, qdma_dev->func_id);
				break;
			}
			rte_delay_ms(1);
			i++;
		}

		if (i >= SHUTDOWN_TIMEOUT) {
			PMD_DRV_LOG(ERR, "%s: Failed VFs shutdown for PF-%d(DEVFN)\n",
				__func__, qdma_dev->func_id);
		}
	}

	if (qdma_dev->dev_configured)
		qdma_dev_close(dev);

	if (qdma_dev->dev_cap.mailbox_en && pci_dev->max_vfs)
		qdma_mbox_uninit(dev);

	/* cancel pending polls*/
	if (qdma_dev->is_master)
		rte_eal_alarm_cancel(qdma_check_errors, (void *)dev);

	/* Remove the device node from the board list */
	qdma_dev_entry_destroy(qdma_dev->dma_device_index,
			qdma_dev->func_id);
	qdma_master_resource_destroy(qdma_dev->dma_device_index);

	dev->dev_ops = NULL;
	dev->rx_pkt_burst = NULL;
	dev->tx_pkt_burst = NULL;
	dev->data->nb_rx_queues = 0;
	dev->data->nb_tx_queues = 0;

	if (!qdma_dev->reset_in_progress &&
			qdma_dev->vfinfo != NULL) {
		rte_free(qdma_dev->vfinfo);
		qdma_dev->vfinfo = NULL;
	}

	if (dev->data->mac_addrs != NULL) {
		rte_free(dev->data->mac_addrs);
		dev->data->mac_addrs = NULL;
	}

	if (qdma_dev->q_info != NULL) {
		rte_free(qdma_dev->q_info);
		qdma_dev->q_info = NULL;
	}

	if (qdma_dev->hw_access != NULL) {
		rte_free(qdma_dev->hw_access);
		qdma_dev->hw_access = NULL;
	}

#ifdef LATENCY_MEASUREMENT
	rte_memzone_free(txq_lat_buf_mz);
	rte_memzone_free(rxq_lat_buf_mz);
#endif

	return 0;
}

#ifdef RTE_LIBRTE_QDMA_YUAN
/* 
  * dev is PF 1ton special process 
  */

static struct rte_eth_dev *
qdma_alloc_eth_port(struct rte_pci_device *master_pci, char *name)
{
	struct qdma_pci_dev *dma_priv;
	struct rte_eth_dev *eth_dev;

	if (rte_eal_process_type() == RTE_PROC_PRIMARY) {
		eth_dev = rte_eth_dev_allocate(name);
		if (!eth_dev) {
			PMD_DRV_LOG(ERR, "Could not allocate "
							"eth_dev for %s\n", name);
			return NULL;
		}

		dma_priv = rte_zmalloc_socket(name,
			sizeof(struct qdma_pci_dev), RTE_CACHE_LINE_SIZE,
			master_pci->device.numa_node);

		if (!dma_priv) {
			PMD_DRV_LOG(ERR, "Could not allocate "
				"qdma_eth_port for %s\n", name);
			rte_eth_dev_release_port(eth_dev);
			return NULL;
		}
		eth_dev->data->dev_private = (void *)dma_priv;
	} else {
		eth_dev = rte_eth_dev_attach_secondary(name);
		if (!eth_dev)
			return NULL;
	}

	return eth_dev;
}

static int
qdma_init_port_resource(struct qdma_eth_adapter *adapter,
		       struct rte_eth_dev *dev,
		       char *name,
		       uint8_t p_id)
{
	struct qdma_pci_dev *dma_priv = (struct qdma_pci_dev *)dev->data->dev_private;
	struct rte_pci_device *pci_dev = adapter->pdev;
	char print_mac[18] = {0};
	int idx;

	if (rte_eal_process_type() != RTE_PROC_PRIMARY) {
		rte_eth_dev_probing_finish(dev);
		return 0;
	}

	dma_priv->adapter = adapter;
	dma_priv->eth_dev = dev;
	dma_priv->nr_port = p_id;

	PMD_DRV_LOG(INFO, "PF-%d, fpga_portid:%u, num_qs: %d\n", pci_dev->addr.function, p_id, dma_priv->dev_cap.num_qs);

	if (dma_priv->is_pf_1st_initport == false) {
		qdma_dev_ops_init(dev);

		/*Assigning QDMA access layer function pointers based on the HW design*/
		dma_priv->hw_access = rte_zmalloc("hwaccess",
						sizeof(struct qdma_hw_access), 0);
		if (dma_priv->hw_access == NULL) {
			return -ENOMEM;
		}
		idx = qdma_hw_access_init(dev, dma_priv->is_vf, dma_priv->hw_access);
		if (idx < 0) {
			rte_free(dma_priv->hw_access);
			return -EINVAL;
		}

		/* initialize hardware MAC  */
		uint64_t randoms = rte_rand();
		dev->data->mac_addrs = rte_zmalloc(name, sizeof(struct rte_ether_addr) * 1, 0);
		if (!dev->data->mac_addrs) {
			PMD_DRV_LOG(ERR, "Memory allocation "
							"for MAC failed! Exiting.\n");
			rte_free(dma_priv->hw_access);
			return -ENOMEM;
		}

		memcpy(dev->data->mac_addrs[0].addr_bytes, onic_default_dev_addr, 6);
		dev->data->mac_addrs[0].addr_bytes[4] = randoms & 0xff;
		dev->data->mac_addrs[0].addr_bytes[5] = (randoms >> 8) & 0xff;

		snprintf(print_mac, sizeof(print_mac),"%02x:%02x:%02x:%02x:%02x:%02x" ,
				dev->data->mac_addrs[0].addr_bytes[0],dev->data->mac_addrs[0].addr_bytes[1],
				dev->data->mac_addrs[0].addr_bytes[2],dev->data->mac_addrs[0].addr_bytes[3],
				dev->data->mac_addrs[0].addr_bytes[4],dev->data->mac_addrs[0].addr_bytes[5]);
	}
	PMD_DRV_LOG(INFO, "PF-%d, fpga_portid:%u, MAC: %s\n", pci_dev->addr.function, p_id, print_mac);

        /* MTU */
	dev->data->mtu = RTE_ETHER_MAX_LEN -
		RTE_ETHER_HDR_LEN - RTE_ETHER_CRC_LEN;

	rte_eth_dev_probing_finish(dev);

	return 0;
}

/**
 * @internal
 * Wrapper for use by pci drivers in a .probe function to attach ethdev of this pf
 * interface.
 */
static int eth_qdma_pci_1ton_probe(struct rte_pci_device *pci_dev)
{
	struct rte_eth_dev *eth_dev;
	struct qdma_pci_dev *dma_priv;
	struct qdma_pci_dev *first_dma_priv = NULL;
	struct qdma_eth_adapter *adapter;
	char *shm;
	char name[RTE_ETH_NAME_MAX_LEN] = " ";
	uint32_t mask = PF_PORT_MASK_ALL;
	bool first_testcase = false;
	uint8_t use_portnb = 0;
	uint8_t p_id;
	int ret;

	/* Parse port mask devargs*/
	if (qdma_portmask_parse_kvargs(pci_dev->device.devargs, &mask)) {
		PMD_DRV_LOG(INFO, "devargs failed\n");
		return -EINVAL;
	}

	adapter = rte_zmalloc_socket(pci_dev->device.name,
			sizeof(*adapter),
			RTE_CACHE_LINE_SIZE,
			pci_dev->device.numa_node);
	if (!adapter) {
		PMD_DRV_LOG(ERR, "Unable to allocate structure qdma_eth_adapter of "
				"size %d\n",
				(int)(sizeof(struct qdma_eth_adapter)));
		return -ENOMEM;
	}
	adapter->max_support_port = PF_PORT_NUM;
	adapter->num_ports = PF_PORT_NUM;
	adapter->pdev = pci_dev;

	/* Open or create shared memory */
	adapter->key = ( (pci_dev->addr.domain & 0xff) << 24 | pci_dev->addr.bus << 16 | pci_dev->addr.devid << 8 | pci_dev->addr.function );
	PMD_DRV_LOG(INFO, "Pci Device %s Parse Param mask 0x%x, Lookup Share memory key 0x%x\n", pci_dev->device.name, mask, adapter->key);

	if ((adapter->shmid = shmget(adapter->key, sizeof(struct qdma_shared_mem_s), 0666)) < 0) {
		PMD_DRV_LOG(INFO, "Get shared memory with key %d failed, will create new one\n", adapter->key);
		if ((adapter->shmid = shmget(adapter->key, sizeof(struct qdma_shared_mem_s), IPC_CREAT | 0666)) < 0) {
			PMD_DRV_LOG(ERR, "Unable to create shared mem size %u in eth_dev_start. Error = %d \"%s\"\n", (unsigned int)sizeof(struct qdma_shared_mem_s), errno, strerror(errno));
			goto probe_1ton_err;
		}
		PMD_DRV_LOG(INFO, "Create shared memory with key %d success\n", adapter->key);

		if ((shm = shmat(adapter->shmid, NULL, 0)) == (char *) -1) {
			PMD_DRV_LOG(ERR, "Unable to attach to shared mem in eth_dev_start. Error = %d \"%s\"\n", errno, strerror(errno));
			goto probe_1ton_err;
		}
		memset(shm, 0, sizeof(struct qdma_shared_mem_s));
		adapter->shm = (struct qdma_shared_mem_s *)shm;

		rte_spinlock_init(&adapter->shm->lock);
		first_testcase = true;
	} else {
		PMD_DRV_LOG(INFO, "Get shared memory with key %d success\n", adapter->key);

		bool clearMem = false;
		struct shmid_ds shmid_ds;
		if(shmctl(adapter->shmid, IPC_STAT, &shmid_ds) != -1) {
			if(shmid_ds.shm_nattch == 0) {
				clearMem = true;
			}
		}
		if ((shm = shmat(adapter->shmid, NULL, 0)) == (char *) -1) {
			PMD_DRV_LOG(ERR, "Unable to attach to shared mem in eth_dev_start. Error = %d\n", errno);
			goto probe_1ton_err;
		}
		adapter->shm = (struct qdma_shared_mem_s *)shm;
		if (clearMem) {
			memset(shm, 0, sizeof(struct qdma_shared_mem_s));
			rte_spinlock_init(&adapter->shm->lock);
		}
	}

	for ( p_id = 0; p_id < adapter->num_ports; p_id++) {
		if (!((1<<p_id) & mask)) {
			continue;
		}

		snprintf(name, sizeof(name), "%s Port %u", pci_dev->device.name, p_id);
		PMD_DRV_LOG(INFO, "PF-%d, port:%d, name: %s\n", pci_dev->addr.function, 0, name);
		eth_dev = qdma_alloc_eth_port(pci_dev, name);
		if (!eth_dev) {
			/* Detach shared memory */
			shmdt(adapter->shm);
			shmctl(adapter->shmid, IPC_RMID, NULL);
			rte_free(adapter);
			return -ENOMEM;
		}

		dma_priv = (struct qdma_pci_dev *)eth_dev->data->dev_private;
		dma_priv->pf_is_1ton = true;

		eth_dev->device = &pci_dev->device;
		rte_eth_copy_pci_info(eth_dev, pci_dev);
		if (first_testcase == true && use_portnb == 0) {
			dma_priv->is_pf_1st_initport = true;
			dma_priv->is_tester_1st_initport = true;
			first_dma_priv = dma_priv;
		} else {
			if ( use_portnb == 0 ) {
				dma_priv->is_tester_1st_initport = true;
				first_dma_priv = dma_priv;
			} else {
				rte_memcpy(dma_priv, first_dma_priv, sizeof(struct qdma_pci_dev));
				dma_priv->is_tester_1st_initport = false;
			}
			dma_priv->is_pf_1st_initport = false;
		}

		if ( use_portnb == 0 ) {
			ret = qdma_eth_dev_init(eth_dev);	
			if (ret < 0) {
				shmdt(adapter->shm);
				shmctl(adapter->shmid, IPC_RMID, NULL);
				rte_free(adapter);
				rte_eth_dev_release_port(eth_dev);
				return ret;
			}
			adapter->num_qs = dma_priv->dev_cap.num_qs;
			//adapter->num_qs = QDMA_PCIE_QUEUE_MAX/dma_priv->dev_cap.num_pfs;
		}

		ret = qdma_init_port_resource(adapter, eth_dev, name, p_id);
		if (ret < 0) {
			shmdt(adapter->shm);
			shmctl(adapter->shmid, IPC_RMID, NULL);
			rte_free(adapter);
			rte_eth_dev_release_port(eth_dev);
			return ret;
		}
		use_portnb++;
	}
	adapter->inuse_ports = use_portnb;

	return ret;

probe_1ton_err:
	rte_free(adapter);
	return -EINVAL;
}

/**
 * @internal
 * Wrapper for use by pci drivers in a .remove function to detach all ethdev of this pf
 * interface.
 */
static inline int
eth_qdma_dev_pci_generic_remove(struct rte_pci_device *pci_dev,
	eth_dev_pci_callback_t dev_uninit)
{
	struct rte_eth_dev *eth_dev;
	char name[RTE_ETH_NAME_MAX_LEN] = " ";
	uint8_t p_id;
	int ret;

	for ( p_id = 0; p_id < PF_PORT_NUM; p_id++ ) {
		snprintf(name, sizeof(name), "%s Port %u", pci_dev->device.name, p_id);

		eth_dev = rte_eth_dev_allocated(name);
		if (!eth_dev)
			continue;

		/*
		 * In secondary process, a released eth device can be found by its name
		 * in shared memory.
		 * If the state of the eth device is RTE_ETH_DEV_UNUSED, it means the
		 * eth device has been released.
		 */
		if (rte_eal_process_type() == RTE_PROC_SECONDARY &&
		    eth_dev->state == RTE_ETH_DEV_UNUSED)
			return 0;

		if (dev_uninit) {
			ret = dev_uninit(eth_dev);
			if (ret)
				return ret;
		}

		rte_eth_dev_release_port(eth_dev);
	}

	return 0;
}

static inline bool eth_qdma_pci_is_1ton_pf(struct rte_pci_device *pci_dev)
{
	if (pci_dev->id.device_id == PCIE_GEN3_WIDTHX16_DEV_ID0 || pci_dev->id.device_id == PCIE_GEN3_WIDTHX16_DEV_ID1)
		return true;

	return false;
}
#endif

static int eth_qdma_pci_probe(struct rte_pci_driver *pci_drv __rte_unused,
				struct rte_pci_device *pci_dev)
{
#ifdef RTE_LIBRTE_QDMA_YUAN
	/* 
	  * initialize hardware before dev init pci is 1ton PF probe process 
	  */
	if ( eth_qdma_pci_is_1ton_pf(pci_dev) ) {
		return eth_qdma_pci_1ton_probe(pci_dev);
	} else {
#endif
		return rte_eth_dev_pci_generic_probe(pci_dev,
							sizeof(struct qdma_pci_dev),
							qdma_eth_dev_init);
#ifdef RTE_LIBRTE_QDMA_YUAN
	}
#endif

}

/* Detach a ethdev interface */
static int eth_qdma_pci_remove(struct rte_pci_device *pci_dev)
{
#ifdef RTE_LIBRTE_QDMA_YUAN
	/* 
	  * Hardware dev Remove pci is 1ton PF probe process 
	  */
	if ( eth_qdma_pci_is_1ton_pf(pci_dev) ) {
		return eth_qdma_dev_pci_generic_remove(pci_dev, qdma_eth_dev_uninit);
	} else {
#endif
		return rte_eth_dev_pci_generic_remove(pci_dev, qdma_eth_dev_uninit);
#ifdef RTE_LIBRTE_QDMA_YUAN
	}
#endif
}

static struct rte_pci_driver rte_qdma_pmd = {
	.id_table = qdma_pci_id_tbl,
	.drv_flags = RTE_PCI_DRV_NEED_MAPPING,
	.probe = eth_qdma_pci_probe,
	.remove = eth_qdma_pci_remove,
};

bool
is_pf_device_supported(struct rte_eth_dev *dev)
{
	if (strcmp(dev->device->driver->name, rte_qdma_pmd.driver.name))
		return false;

	return true;
}

bool is_qdma_supported(struct rte_eth_dev *dev)
{
	bool is_pf, is_vf;

	is_pf = is_pf_device_supported(dev);
	is_vf = is_vf_device_supported(dev);

	if (!is_pf && !is_vf)
		return false;

	return true;
}

RTE_PMD_REGISTER_PCI(net_qdma, rte_qdma_pmd);
RTE_PMD_REGISTER_PCI_TABLE(net_qdma, qdma_pci_id_tbl);

RTE_LOG_REGISTER_DEFAULT(qdma_logtype_pmd, NOTICE);
