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
#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/types.h>
#include <linux/errno.h>
#include <linux/pci.h>
#include <linux/etherdevice.h>
#include <linux/netdevice.h>
#include <linux/moduleparam.h>
#include <linux/version.h>
#include <linux/rtnetlink.h>
#include <linux/if_bridge.h>
#include <net/rtnetlink.h>

#include "driver_private.h"
#include "hardware_setup.h"
#include "helper_library.h"
#include "common_utility.h"
#include "network_device.h"
#include "register_map.h"



#ifndef ONIC_VF
#define DRV_STR "YuanNIC-NM100-A Linux Kernel Driver"
char onic_drv_name[] = "yuannic";
#else
#define DRV_STR "YuanNIC-NM100-A Linux Kernel Driver (VF)"
char onic_drv_name[] = "yuannic_vf";
#endif

#define DRV_VER "25.06.05"
const char onic_drv_str[] = DRV_STR;
const char onic_drv_ver[] = DRV_VER;

MODULE_AUTHOR("YuanGrid");
MODULE_DESCRIPTION(DRV_STR);
MODULE_LICENSE("GPL");	/* 网卡部分为 Dual BSD/GPL；测试仪部分（GPL）已于 2026-12-06 删除，整个模块按 GPL 发布 */
MODULE_VERSION(DRV_VER);

static int RS_FEC_ENABLED=1;
module_param(RS_FEC_ENABLED, int, 0644);


static const struct pci_device_id onic_pci_tbl[] = {
	/* Gen 3 PF */
	/* PCIe lane width x1 */
	{ PCI_DEVICE(0x10ee, 0x9031), },	/* PF 0 */
	{ PCI_DEVICE(0x10ee, 0x9131), },	/* PF 1 */
	{ PCI_DEVICE(0x10ee, 0x9231), },	/* PF 2 */
	{ PCI_DEVICE(0x10ee, 0x9331), },	/* PF 3 */
	/* PCIe lane width x2 */
	{ PCI_DEVICE(0x10ee, 0x9032), },	/* PF 0 */
	{ PCI_DEVICE(0x10ee, 0x9132), },	/* PF 1 */
	{ PCI_DEVICE(0x10ee, 0x9232), },	/* PF 2 */
	{ PCI_DEVICE(0x10ee, 0x9332), },	/* PF 3 */
	/* PCIe lane width x4 */
	{ PCI_DEVICE(0x10ee, 0x9034), },	/* PF 0 */
	{ PCI_DEVICE(0x10ee, 0x9134), },	/* PF 1 */
	{ PCI_DEVICE(0x10ee, 0x9234), },	/* PF 2 */
	{ PCI_DEVICE(0x10ee, 0x9334), },	/* PF 3 */
	/* PCIe lane width x8 */
	{ PCI_DEVICE(0x10ee, 0x9038), },	/* PF 0 */
	{ PCI_DEVICE(0x10ee, 0x9138), },	/* PF 1 */
	{ PCI_DEVICE(0x10ee, 0x9238), },	/* PF 2 */
	{ PCI_DEVICE(0x10ee, 0x9338), },	/* PF 3 */
	{ PCI_DEVICE(0x10ee, 0x908f), },	/* 10G 0 */
	{ PCI_DEVICE(0x10ee, 0x918f), },	/* 10G 1 */
	{ PCI_DEVICE(0x10ee, 0x928f), },	/* 10G 2 */
	{ PCI_DEVICE(0x10ee, 0x938f), },	/* 10G 3 */
	/* PCIe lane width x16 */
	{ PCI_DEVICE(0x10ee, 0x903f), },	/* PF 0 */
	{ PCI_DEVICE(0x10ee, 0x913f), },	/* PF 1 */
	{ PCI_DEVICE(0x10ee, 0x923f), },	/* PF 2 */
	{ PCI_DEVICE(0x10ee, 0x933f), },	/* PF 3 */
	{ PCI_DEVICE(0x10ee, 0x943f), },	/* PF 1to4 */
	{ PCI_DEVICE(0x10ee, 0x953f), },	/* PF 1to4 */
	{ PCI_DEVICE(0x10ee, 0x902f), },	/* PF 1to4 */
	/* { PCI_DEVICE(0x10ee, 0x6a9f), }, */	     /* PF 0 */
	{ PCI_DEVICE(0x10ee, 0x6aa0), },	/* PF 1 */

	/* Gen 4 PF */
	/* PCIe lane width x1 */
	{ PCI_DEVICE(0x10ee, 0x9041), },	/* PF 0 */
	{ PCI_DEVICE(0x10ee, 0x9141), },	/* PF 1 */
	{ PCI_DEVICE(0x10ee, 0x9241), },	/* PF 2 */
	{ PCI_DEVICE(0x10ee, 0x9341), },	/* PF 3 */
	/* PCIe lane width x2 */
	{ PCI_DEVICE(0x10ee, 0x9042), },	/* PF 0 */
	{ PCI_DEVICE(0x10ee, 0x9142), },	/* PF 1 */
	{ PCI_DEVICE(0x10ee, 0x9242), },	/* PF 2 */
	{ PCI_DEVICE(0x10ee, 0x9342), },	/* PF 3 */
	/* PCIe lane width x4 */
	{ PCI_DEVICE(0x10ee, 0x9044), },	/* PF 0 */
	{ PCI_DEVICE(0x10ee, 0x9144), },	/* PF 1 */
	{ PCI_DEVICE(0x10ee, 0x9244), },	/* PF 2 */
	{ PCI_DEVICE(0x10ee, 0x9344), },	/* PF 3 */
	/* PCIe lane width x8 */
	{ PCI_DEVICE(0x10ee, 0x9048), },	/* PF 0 */
	{ PCI_DEVICE(0x10ee, 0x9148), },	/* PF 1 */
	{ PCI_DEVICE(0x10ee, 0x9248), },	/* PF 2 */
	{ PCI_DEVICE(0x10ee, 0x9348), },	/* PF 3 */

	{0,}
};

MODULE_DEVICE_TABLE(pci, onic_pci_tbl);

/**
 * Default MAC address 00:0A:35:00:00:00
 * First three octets indicate OUI (00:0A:35 for Xilinx)
 * Note that LSB of the first octet must be 0 (unicast)
 **/
static const unsigned char onic_default_dev_addr[] = {
	0x00, 0x0A, 0x35, 0x00, 0x00, 0x00
};

static const struct net_device_ops onic_netdev_ops = {
	.ndo_open = onic_open_netdev,
	.ndo_stop = onic_stop_netdev,
	.ndo_start_xmit = onic_xmit_frame,
	.ndo_set_mac_address = onic_set_mac_address,
	.ndo_do_ioctl = onic_do_ioctl,
#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 15, 148)
	.ndo_eth_ioctl = onic_eth_ioctl,
#else
	.ndo_do_ioctl = onic_eth_ioctl,
#endif
	.ndo_change_mtu = onic_change_mtu,
	.ndo_get_stats64 = onic_get_stats64,
	/* bridge support */
	.ndo_set_rx_mode	= onic_set_rx_mode,
	.ndo_fdb_add		= onic_ndo_fdb_add,
	.ndo_bridge_setlink	= onic_ndo_bridge_setlink,
	.ndo_bridge_getlink	= onic_ndo_bridge_getlink,
};

extern void onic_set_ethtool_ops(struct net_device *netdev);

/**
 * onic_probe - Probe and initialize PCI device
 * @pdev: pointer to PCI device
 * @ent: pointer to PCI device ID entries
 *
 * Return 0 on success, negative on failure
 **/
static int onic_probe(struct pci_dev *pdev, const struct pci_device_id *ent)
{
	struct net_device *netdev;
	struct onic_private *priv;
	struct sockaddr saddr;
	int rv;
	u8 fs_mac[ETH_ALEN];
	u32 val;
    int func_id;
	dev_info(&pdev->dev, "YuanNIC-NM100-A probe");

	/* int pci_using_dac; */

	rv = pci_enable_device_mem(pdev);
	if (rv < 0) {
		dev_err(&pdev->dev, "pci_enable_device_mem, err = %d", rv);
		return rv;
	}

	/* QDMA only supports 32-bit consistent DMA for descriptor ring */
	rv = dma_set_mask(&pdev->dev, DMA_BIT_MASK(64));
	if (rv < 0) {
		dev_err(&pdev->dev, "Failed to set DMA masks");
		goto disable_device;
	} else {
		dma_set_coherent_mask(&pdev->dev, DMA_BIT_MASK(32));
	}

	rv = pci_request_mem_regions(pdev, onic_drv_name);
	if (rv < 0) {
		dev_err(&pdev->dev, "pci_request_mem_regions, err = %d", rv);
		goto disable_device;
	}

	/* enable relaxed ordering */
	pcie_capability_set_word(pdev, PCI_EXP_DEVCTL, PCI_EXP_DEVCTL_RELAX_EN);
	/* enable extended tag */
	pcie_capability_set_word(pdev, PCI_EXP_DEVCTL, PCI_EXP_DEVCTL_EXT_TAG);
	pci_set_master(pdev);
	pci_save_state(pdev);
	pcie_set_readrq(pdev, 512);

	netdev = alloc_etherdev_mq(sizeof(struct onic_private),
				   ONIC_MAX_QUEUES);
	if (!netdev) {
		dev_err(&pdev->dev, "alloc_etherdev_mq failed");
		rv = -ENOMEM;
		goto release_pci_mem;
	}

	SET_NETDEV_DEV(netdev, &pdev->dev);
	netdev->netdev_ops = &onic_netdev_ops;
	onic_set_ethtool_ops(netdev);

	memcpy(saddr.sa_data, onic_default_dev_addr, 6);
	get_random_bytes(saddr.sa_data + 3, 3);


	priv = netdev_priv(netdev);

	memset(priv, 0, sizeof(struct onic_private));
	priv->RS_FEC = RS_FEC_ENABLED;
	priv->bridge_mode = BRIDGE_MODE_VEB;

	if (PCI_FUNC(pdev->devfn) == 0) {
		dev_info(&pdev->dev, "device is a master PF");
		set_bit(ONIC_FLAG_MASTER_PF, priv->flags);
	}
	priv->pdev = pdev;
	priv->netdev = netdev;
	priv->vendor = pdev->vendor;
	priv->device = pdev->device;
	priv->devfn = pdev->devfn;
	spin_lock_init(&priv->tx_lock);
	spin_lock_init(&priv->rx_lock);

	rv = onic_init_capacity(priv);
	if (rv < 0) {
		dev_err(&pdev->dev, "onic_init_capacity, err = %d", rv);
		goto free_netdev;
	}

	rv = onic_init_hardware(priv);
	if (rv < 0) {
		dev_err(&pdev->dev, "onic_init_hardware, err = %d", rv);
		goto clear_capacity;
	}

	rv = onic_init_interrupt(priv);
	if (rv < 0) {
		dev_err(&pdev->dev, "onic_init_interrupt, err = %d", rv);
		goto clear_hardware;
	}

	func_id = PCI_FUNC(pdev->devfn);
	val = onic_read_reg(&priv->hw, (ONIC_MAC_OFFSET + (func_id * ONIC_MAC_SIZE)));
	fs_mac[0] = val & 0xff;
	fs_mac[1] = (val >> 8) & 0xff;
	fs_mac[2] = (val >> 16) & 0xff;
	fs_mac[3] = (val >> 24) & 0xff;
	val = onic_read_reg(&priv->hw, (ONIC_MAC_OFFSET + (func_id * ONIC_MAC_SIZE) + 4));
	fs_mac[4] = val & 0xff;
	fs_mac[5] = (val >> 8) & 0xff;

	if (fs_mac[0] == 0xB0) {
		memcpy(saddr.sa_data, fs_mac, ETH_ALEN);
	}

	netif_set_real_num_tx_queues(netdev, priv->num_tx_queues);
	netif_set_real_num_rx_queues(netdev, priv->num_rx_queues);

	rv = register_netdev(netdev);
	if (rv < 0) {
		dev_err(&pdev->dev, "register_netdev, err = %d", rv);
		goto clear_interrupt;
	}

	onic_set_mac_address(netdev, (void *)&saddr);

	if (!is_valid_ether_addr(netdev->dev_addr)) {
	    dev_err(&pdev->dev, "invalid MAC address\n");
		goto clear_interrupt;
	}
	ether_addr_copy(netdev->perm_addr, netdev->dev_addr);


	pci_set_drvdata(pdev, priv);
	netif_carrier_off(netdev);


	return 0;

clear_interrupt:
	onic_clear_interrupt(priv);
clear_hardware:
	onic_clear_hardware(priv);
clear_capacity:
	onic_clear_capacity(priv);
free_netdev:
	free_netdev(priv->netdev);
release_pci_mem:
	pci_release_mem_regions(pdev);
disable_device:
	pci_disable_device(pdev);

	return rv;
}

/**
 * onic_remove - remove PCI device
 * @pdev: pointer to PCI device
 **/
static void onic_remove(struct pci_dev *pdev)
{
	struct onic_private *priv = pci_get_drvdata(pdev);

	dev_info(&pdev->dev, "YuanNIC-NM100-A remove\n");

	unregister_netdev(priv->netdev);

	onic_clear_interrupt(priv);
	onic_clear_hardware(priv);
	onic_clear_capacity(priv);

	free_netdev(priv->netdev);

	pci_set_drvdata(pdev, NULL);
	pci_release_mem_regions(pdev);
	pci_disable_device(pdev);

}

/* static const struct pci_error_handlers qdma_err_handler = { */
/*     .error_detected		    = qdma_error_detected, */
/*     .slot_reset		    = qdma_slot_reset, */
/*     .resume			    = qdma_error_resume, */
/* #if KERNEL_VERSION(4, 13, 0) <= LINUX_VERSION_CODE */
/*     .reset_prepare		    = qdma_reset_prepare, */
/*     .reset_done		    = qdma_reset_done, */
/* #elif KERNEL_VERSION(3, 16, 0) <= LINUX_VERSION_CODE */
/*     .reset_notify		    = qdma_reset_notify, */
/* #endif */
/* }; */

static struct pci_driver pci_driver = {
	.name = onic_drv_name,
	.id_table = onic_pci_tbl,
	.probe = onic_probe,
	.remove = onic_remove,
};

/* 控制字符设备 /dev/yuannic（control_device.c）是否初始化成功 */
static bool control_ready;

static int __init onic_init_module(void)
{
	int rv;

	pr_info("%s %s", onic_drv_str, onic_drv_ver);
	rv = pci_register_driver(&pci_driver);
	if (rv)
		return rv;

	/* 网卡 PCI 驱动先注册，再初始化控制字符设备（ynictrl 用它做固件升级、读板卡信息） */
	rv = ynic_control_init();
	if (rv)
		pr_err("%s: control device init failed (%d), network function still available\n",
		       onic_drv_name, rv);
	else
		control_ready = true;

	/* PQC / 国密加速引擎字符设备 /dev/yuanpqc（依赖 ynic_control_init 完成后 net_pci_dev 才会被设置） */
	rv = ypqc_device_init();
	if (rv)
		pr_err("%s: yuanpqc device init failed (%d), crypto acceleration unavailable\n",
		       onic_drv_name, rv);

	return 0;
}

static void __exit onic_exit_module(void)
{
	ypqc_device_exit();
	if (control_ready)
		ynic_control_exit();
	pci_unregister_driver(&pci_driver);
}

module_init(onic_init_module);
module_exit(onic_exit_module);
