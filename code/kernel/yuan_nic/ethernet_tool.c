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
#include <linux/netdevice.h>
#include <linux/ethtool.h>
#include <linux/version.h>

#include "driver_private.h"
#include "register_map.h"

#ifdef __BIG_ENDIAN
#define __BYTE_ORDER __BIG_ENDIAN
#else
#define __BYTE_ORDER __LITTLE_ENDIAN
#endif
#include "control_interface.h"

extern const char onic_drv_name[];
extern const char onic_drv_ver[];

enum {NETDEV_STATS, ONIC_STATS};

struct onic_stats {
    char stat_string[ETH_GSTRING_LEN];
    int type;
    int sizeof_stat;
    int stat0_offset;
    int stat1_offset;
};

#define _STAT(_name, _stat0, _stat1) { \
	.stat_string = _name, \
	.type = ONIC_STATS, \
	.sizeof_stat = sizeof(u32), \
	.stat0_offset = _stat0, \
	.stat1_offset = _stat1, \
}

static const struct onic_stats onic_gstrings_stats[] = {
    _STAT("stat_tx_total_pkts",
          CMAC_OFFSET_STAT_TX_TOTAL_PKTS(0),
          CMAC_OFFSET_STAT_TX_TOTAL_PKTS(1)),
    _STAT("stat_tx_total_good_pkts",
          CMAC_OFFSET_STAT_TX_TOTAL_GOOD_PKTS(0),
          CMAC_OFFSET_STAT_TX_TOTAL_GOOD_PKTS(1)),
    _STAT("stat_tx_total_bytes",
          CMAC_OFFSET_STAT_TX_TOTAL_BYTES(0),
          CMAC_OFFSET_STAT_TX_TOTAL_BYTES(1)),
    _STAT("stat_tx_total_good_bytes",
          CMAC_OFFSET_STAT_TX_TOTAL_GOOD_BYTES(0),
          CMAC_OFFSET_STAT_TX_TOTAL_GOOD_BYTES(1)),
    _STAT("stat_tx_pkt_64_bytes",
          CMAC_OFFSET_STAT_TX_PKT_64_BYTES(0),
          CMAC_OFFSET_STAT_TX_PKT_64_BYTES(1)),
    _STAT("stat_tx_pkt_65_127_bytes",
          CMAC_OFFSET_STAT_TX_PKT_65_127_BYTES(0),
          CMAC_OFFSET_STAT_TX_PKT_65_127_BYTES(1)),
    _STAT("stat_tx_pkt_128_255_bytes",
          CMAC_OFFSET_STAT_TX_PKT_128_255_BYTES(0),
          CMAC_OFFSET_STAT_TX_PKT_128_255_BYTES(1)),
    _STAT("stat_tx_pkt_256_511_bytes",
          CMAC_OFFSET_STAT_TX_PKT_256_511_BYTES(0),
          CMAC_OFFSET_STAT_TX_PKT_256_511_BYTES(1)),
    _STAT("stat_tx_pkt_512_1023_bytes",
          CMAC_OFFSET_STAT_TX_PKT_512_1023_BYTES(0),
          CMAC_OFFSET_STAT_TX_PKT_512_1023_BYTES(1)),
    _STAT("stat_tx_pkt_1024_1518_bytes",
          CMAC_OFFSET_STAT_TX_PKT_1024_1518_BYTES(0),
          CMAC_OFFSET_STAT_TX_PKT_1024_1518_BYTES(1)),
    _STAT("stat_tx_pkt_1519_1522_bytes",
          CMAC_OFFSET_STAT_TX_PKT_1519_1522_BYTES(0),
          CMAC_OFFSET_STAT_TX_PKT_1519_1522_BYTES(1)),
    _STAT("stat_tx_pkt_1523_1548_bytes",
          CMAC_OFFSET_STAT_TX_PKT_1523_1548_BYTES(0),
          CMAC_OFFSET_STAT_TX_PKT_1523_1548_BYTES(1)),
    _STAT("stat_tx_pkt_1549_2047_bytes",
          CMAC_OFFSET_STAT_TX_PKT_1549_2047_BYTES(0),
          CMAC_OFFSET_STAT_TX_PKT_1549_2047_BYTES(1)),
    _STAT("stat_tx_pkt_2048_4095_bytes",
          CMAC_OFFSET_STAT_TX_PKT_2048_4095_BYTES(0),
          CMAC_OFFSET_STAT_TX_PKT_2048_4095_BYTES(1)),
    _STAT("stat_tx_pkt_4096_8191_bytes",
          CMAC_OFFSET_STAT_TX_PKT_4096_8191_BYTES(0),
          CMAC_OFFSET_STAT_TX_PKT_4096_8191_BYTES(1)),
    _STAT("stat_tx_pkt_8192_9215_bytes",
          CMAC_OFFSET_STAT_TX_PKT_8192_9215_BYTES(0),
          CMAC_OFFSET_STAT_TX_PKT_8192_9215_BYTES(1)),
    _STAT("stat_tx_pkt_large",
          CMAC_OFFSET_STAT_TX_PKT_LARGE(0),
          CMAC_OFFSET_STAT_TX_PKT_LARGE(1)),
    _STAT("stat_tx_pkt_small",
          CMAC_OFFSET_STAT_TX_PKT_SMALL(0),
          CMAC_OFFSET_STAT_TX_PKT_SMALL(1)),
    _STAT("stat_tx_bad_fcs",
          CMAC_OFFSET_STAT_TX_BAD_FCS(0),
          CMAC_OFFSET_STAT_TX_BAD_FCS(1)),
    _STAT("stat_tx_unicast",
          CMAC_OFFSET_STAT_TX_UNICAST(0),
          CMAC_OFFSET_STAT_TX_UNICAST(1)),
    _STAT("stat_tx_multicast",
          CMAC_OFFSET_STAT_TX_MULTICAST(0),
          CMAC_OFFSET_STAT_TX_MULTICAST(1)),
    _STAT("stat_tx_broadcast",
          CMAC_OFFSET_STAT_TX_BROADCAST(0),
          CMAC_OFFSET_STAT_TX_BROADCAST(1)),
    _STAT("stat_tx_vlan",
          CMAC_OFFSET_STAT_TX_VLAN(0),
          CMAC_OFFSET_STAT_TX_VLAN(1)),
    _STAT("stat_tx_pause",
          CMAC_OFFSET_STAT_TX_PAUSE(0),
          CMAC_OFFSET_STAT_TX_PAUSE(1)),
    _STAT("stat_tx_user_pause",
          CMAC_OFFSET_STAT_TX_USER_PAUSE(0),
          CMAC_OFFSET_STAT_TX_USER_PAUSE(1)),
    _STAT("stat_rx_total_pkts",
          CMAC_OFFSET_STAT_RX_TOTAL_PKTS(0),
          CMAC_OFFSET_STAT_RX_TOTAL_PKTS(1)),
    _STAT("stat_rx_total_good_pkts",
          CMAC_OFFSET_STAT_RX_TOTAL_GOOD_PKTS(0),
          CMAC_OFFSET_STAT_RX_TOTAL_GOOD_PKTS(1)),
    _STAT("stat_rx_total_bytes",
          CMAC_OFFSET_STAT_RX_TOTAL_BYTES(0),
          CMAC_OFFSET_STAT_RX_TOTAL_BYTES(1)),
    _STAT("stat_rx_total_good_bytes",
          CMAC_OFFSET_STAT_RX_TOTAL_GOOD_BYTES(0),
          CMAC_OFFSET_STAT_RX_TOTAL_GOOD_BYTES(1)),
    _STAT("stat_rx_pkt_64_bytes",
          CMAC_OFFSET_STAT_RX_PKT_64_BYTES(0),
          CMAC_OFFSET_STAT_RX_PKT_64_BYTES(1)),
    _STAT("stat_rx_pkt_65_127_bytes",
          CMAC_OFFSET_STAT_RX_PKT_65_127_BYTES(0),
          CMAC_OFFSET_STAT_RX_PKT_65_127_BYTES(1)),
    _STAT("stat_rx_pkt_128_255_bytes",
          CMAC_OFFSET_STAT_RX_PKT_128_255_BYTES(0),
          CMAC_OFFSET_STAT_RX_PKT_128_255_BYTES(1)),
    _STAT("stat_rx_pkt_256_511_bytes",
          CMAC_OFFSET_STAT_RX_PKT_256_511_BYTES(0),
          CMAC_OFFSET_STAT_RX_PKT_256_511_BYTES(1)),
    _STAT("stat_rx_pkt_512_1023_bytes",
          CMAC_OFFSET_STAT_RX_PKT_512_1023_BYTES(0),
          CMAC_OFFSET_STAT_RX_PKT_512_1023_BYTES(1)),
    _STAT("stat_rx_pkt_1024_1518_bytes",
          CMAC_OFFSET_STAT_RX_PKT_1024_1518_BYTES(0),
          CMAC_OFFSET_STAT_RX_PKT_1024_1518_BYTES(1)),
    _STAT("stat_rx_pkt_1519_1522_bytes",
          CMAC_OFFSET_STAT_RX_PKT_1519_1522_BYTES(0),
          CMAC_OFFSET_STAT_RX_PKT_1519_1522_BYTES(1)),
    _STAT("stat_rx_pkt_1523_1548_bytes",
          CMAC_OFFSET_STAT_RX_PKT_1523_1548_BYTES(0),
          CMAC_OFFSET_STAT_RX_PKT_1523_1548_BYTES(1)),
    _STAT("stat_rx_pkt_1549_2047_bytes",
          CMAC_OFFSET_STAT_RX_PKT_1549_2047_BYTES(0),
          CMAC_OFFSET_STAT_RX_PKT_1549_2047_BYTES(1)),
    _STAT("stat_rx_pkt_2048_4095_bytes",
          CMAC_OFFSET_STAT_RX_PKT_2048_4095_BYTES(0),
          CMAC_OFFSET_STAT_RX_PKT_2048_4095_BYTES(1)),
    _STAT("stat_rx_pkt_4096_8191_bytes",
           CMAC_OFFSET_STAT_RX_PKT_4096_8191_BYTES(0),
           CMAC_OFFSET_STAT_RX_PKT_4096_8191_BYTES(1)),
    _STAT("stat_rx_pkt_8192_9215_bytes",
           CMAC_OFFSET_STAT_RX_PKT_8192_9215_BYTES(0),
           CMAC_OFFSET_STAT_RX_PKT_8192_9215_BYTES(1)),
    _STAT("stat_rx_pkt_large",
           CMAC_OFFSET_STAT_RX_PKT_LARGE(0),
           CMAC_OFFSET_STAT_RX_PKT_LARGE(1)),
    _STAT("stat_rx_pkt_small",
           CMAC_OFFSET_STAT_RX_PKT_SMALL(0),
           CMAC_OFFSET_STAT_RX_PKT_SMALL(1)),
    _STAT("stat_rx_undersize",
           CMAC_OFFSET_STAT_RX_UNDERSIZE(0),
           CMAC_OFFSET_STAT_RX_UNDERSIZE(1)),
    _STAT("stat_rx_fragment",
           CMAC_OFFSET_STAT_RX_FRAGMENT(0),
           CMAC_OFFSET_STAT_RX_FRAGMENT(1)),
    _STAT("stat_rx_oversize",
           CMAC_OFFSET_STAT_RX_OVERSIZE(0),
           CMAC_OFFSET_STAT_RX_OVERSIZE(1)),
    _STAT("stat_rx_toolong",
          CMAC_OFFSET_STAT_RX_TOOLONG(0),
          CMAC_OFFSET_STAT_RX_TOOLONG(1)),
    _STAT("stat_rx_jabber",
          CMAC_OFFSET_STAT_RX_JABBER(0),
          CMAC_OFFSET_STAT_RX_JABBER(1)),
    _STAT("stat_rx_bad_fcs",
           CMAC_OFFSET_STAT_RX_BAD_FCS(0),
           CMAC_OFFSET_STAT_RX_BAD_FCS(1)),
    _STAT("stat_rx_pkt_bad_fcs",
          CMAC_OFFSET_STAT_RX_PKT_BAD_FCS(0),
          CMAC_OFFSET_STAT_RX_PKT_BAD_FCS(1)),
    _STAT("stat_rx_stomped_fcs",
           CMAC_OFFSET_STAT_RX_STOMPED_FCS(0),
           CMAC_OFFSET_STAT_RX_STOMPED_FCS(1)),
    _STAT("stat_rx_unicast",
          CMAC_OFFSET_STAT_RX_UNICAST(0),
          CMAC_OFFSET_STAT_RX_UNICAST(1)),
    _STAT("stat_rx_multicast",
          CMAC_OFFSET_STAT_RX_MULTICAST(0),
          CMAC_OFFSET_STAT_RX_MULTICAST(1)),
    _STAT("stat_rx_broadcast",
          CMAC_OFFSET_STAT_RX_BROADCAST(0),
          CMAC_OFFSET_STAT_RX_BROADCAST(1)),
    _STAT("stat_rx_vlan",
          CMAC_OFFSET_STAT_RX_VLAN(0),
          CMAC_OFFSET_STAT_RX_VLAN(1)),
    _STAT("stat_rx_pause",
          CMAC_OFFSET_STAT_RX_PAUSE(0),
          CMAC_OFFSET_STAT_RX_PAUSE(1)),
    _STAT("stat_rx_user_pause",
          CMAC_OFFSET_STAT_RX_USER_PAUSE(0),
          CMAC_OFFSET_STAT_RX_USER_PAUSE(1)),
    _STAT("stat_rx_inrangeerr",
          CMAC_OFFSET_STAT_RX_INRANGEERR(0),
          CMAC_OFFSET_STAT_RX_INRANGEERR(1)),
    _STAT("stat_rx_truncated",
          CMAC_OFFSET_STAT_RX_TRUNCATED(0),
          CMAC_OFFSET_STAT_RX_TRUNCATED(1)),
};

#define ONIC_QUEUE_STATS_LEN 0
#define ONIC_GLOBAL_STATS_LEN ARRAY_SIZE(onic_gstrings_stats)
#define ONIC_STATS_LEN        (ONIC_GLOBAL_STATS_LEN + ONIC_QUEUE_STATS_LEN)

void onic_set_ethtool_ops(struct net_device *netdev);

static void onic_get_drvinfo(struct net_device *netdev,
			     struct ethtool_drvinfo *drvinfo)
{
	struct onic_private *priv = netdev_priv(netdev);

	snprintf(drvinfo->driver, sizeof(drvinfo->driver) - 1, "%s", onic_drv_name);
	snprintf(drvinfo->version, sizeof(drvinfo->version) - 1, "%s", onic_drv_ver);
	snprintf(drvinfo->bus_info, sizeof(drvinfo->bus_info) - 1, "%s", pci_name(priv->pdev));
}

static u32 onic_get_link(struct net_device *netdev)
{
	u32 val, carrier_ok;
	u8 cmac_idx;
	u16 link = 0;
	int func_id = 0;
	struct onic_private *priv = netdev_priv(netdev);
	struct onic_hardware *hw = &priv->hw;

	if((0x908f == priv->device) || (0x918f == priv->device) || \
        (0x928f == priv->device) || (0x938f == priv->device) || \
        (0x902f == priv->device) || (0x943f == priv->device) || \
        (0x953f == priv->device)) {
		//printk("port %d 10g card link\n", PCI_FUNC(priv->devfn));
		func_id = PCI_FUNC(priv->devfn);
		val = onic_read_reg(hw, ONIC_LINK_REG);
		link = (val >> func_id) & 0x1;

		//netdev_info(netdev, "ethtool: onic_get_link port: %d   link: %u\r\n", func_id, link);
		return link;
	} else {
		cmac_idx = test_bit(ONIC_FLAG_MASTER_PF, priv->flags) ? 0 : 1;

		/* read twice to flush any previously latched value */
		val = onic_read_reg(hw, CMAC_OFFSET_STAT_RX_STATUS(cmac_idx));
		val = onic_read_reg(hw, CMAC_OFFSET_STAT_RX_STATUS(cmac_idx));

		carrier_ok = netif_carrier_ok(netdev);
		/* verify RX status reg bits are 0x3*/
		val = (val == 0x3);

		//netdev_info(netdev, "ethtool: onic_get_link port: %d   carrier ok: %u -- "
		//		"rx status ok: %u\r\n", cmac_idx, carrier_ok, val);

		return (carrier_ok && val);
	}
}

static void onic_get_ethtool_stats(struct net_device *netdev,
            struct ethtool_stats /*__always_unused*/ *stats,
            u64 *data)
{
    struct onic_private *priv = netdev_priv(netdev);
    struct onic_hardware *hw = &priv->hw;
    struct pci_dev *pdev = priv->pdev;
    int i;
    u16 func_id;
    u32 off;

	if((0x903f != priv->device) && (0x913f != priv->device)) {
		dev_info(&pdev->dev, "ethtool: not support 'ethtool -S portX' command.");
		return;
	}
    func_id = PCI_FUNC(pdev->devfn);

    // Note :
    //   write 1 into REG_TICK (offset 0x2B0).
    //   this is WriteOnce/SelfClear (WO/SC).
    //   with this, the cmac system updates all STAT_* registers.
    if (func_id == 0)
         onic_write_reg(hw, CMAC_OFFSET_TICK(0), 1);
    else onic_write_reg(hw, CMAC_OFFSET_TICK(1), 1);

    for (i = 0; i < ONIC_GLOBAL_STATS_LEN; i++) {
        if (func_id == 0)
          off = onic_gstrings_stats[i].stat0_offset;
        else off = onic_gstrings_stats[i].stat1_offset;
        data[i] = onic_read_reg(hw,off);
    }

    return;
}

static void onic_get_strings(struct net_device *netdev, u32 stringset,
			      u8 *data)
{
	struct onic_private *priv = netdev_priv(netdev);
	u8 *p = data;
	int i;

	if((0x903f != priv->device) && (0x913f != priv->device)) {
		return;
	}
    for (i = 0; i < ONIC_GLOBAL_STATS_LEN; i++) {
        memcpy(p, onic_gstrings_stats[i].stat_string,
            ETH_GSTRING_LEN);
        p += ETH_GSTRING_LEN;
    }
}

static int onic_get_sset_count(struct net_device *netdev, int sset)
{
	struct onic_private *priv = netdev_priv(netdev);

	if((0x903f != priv->device) && (0x913f != priv->device)) {
		return -1;
	}
    return ONIC_STATS_LEN;
}

static int onic_get_link_ksettings(struct net_device *netdev,
                struct ethtool_link_ksettings *cmd)
{
	struct onic_private *priv = netdev_priv(netdev);
	struct onic_hardware *hw = &priv->hw;
	uint32_t model = 0,speed = 0;
	uint8_t type = 0;
	uint32_t asta = 0;
	uint8_t autoneg = 0;
	int func_id = 0;

	memset(&cmd->link_modes, 0, sizeof(cmd->link_modes));

	ethtool_link_ksettings_zero_link_mode(cmd, supported);
	ethtool_link_ksettings_zero_link_mode(cmd, advertising);


	ethtool_link_ksettings_add_link_mode(cmd, supported, FIBRE);
	ethtool_link_ksettings_add_link_mode(cmd, advertising, FIBRE);
	cmd->base.port = PORT_FIBRE;

	model = onic_read_reg(hw, ONIC_MODEL_REG);
	speed = onic_read_reg(hw, ONIC_PORT_SPEED_REG);
	type = (model >> 12) & 0xf;
	if(type == CARD_10G) {
		ethtool_link_ksettings_add_link_mode(cmd, supported, 10000baseT_Full);
		ethtool_link_ksettings_add_link_mode(cmd, advertising, 10000baseT_Full);
	} else if(type == CARD_25G) {
		ethtool_link_ksettings_add_link_mode(cmd, supported, 25000baseCR_Full);
		ethtool_link_ksettings_add_link_mode(cmd, advertising, 25000baseCR_Full);
		ethtool_link_ksettings_add_link_mode(cmd, supported, 10000baseT_Full);
		ethtool_link_ksettings_add_link_mode(cmd, advertising, 10000baseT_Full);
	} else if(type == CARD_100G) {
		ethtool_link_ksettings_add_link_mode(cmd, supported, 100000baseCR4_Full);
		ethtool_link_ksettings_add_link_mode(cmd, advertising, 100000baseCR4_Full);
		ethtool_link_ksettings_add_link_mode(cmd, supported, 50000baseCR_Full);
		ethtool_link_ksettings_add_link_mode(cmd, advertising, 50000baseCR_Full);
		//ethtool_link_ksettings_add_link_mode(cmd, supported, 40000baseCR_Full);
		//ethtool_link_ksettings_add_link_mode(cmd, supported, 40000baseCR_Full);
		ethtool_link_ksettings_add_link_mode(cmd, supported, 10000baseT_Full);
		ethtool_link_ksettings_add_link_mode(cmd, advertising, 10000baseT_Full);
	} else {
		ethtool_link_ksettings_add_link_mode(cmd, supported, 10000baseT_Full);
		ethtool_link_ksettings_add_link_mode(cmd, advertising, 10000baseT_Full);
	}


	//ethtool_link_ksettings_add_link_mode(cmd, supported, Pause);
	//ethtool_link_ksettings_add_link_mode(cmd, advertising, Pause);

	/* Set supported FEC modes based on PHY capability */
	//ethtool_link_ksettings_add_link_mode(cmd, supported, FEC_NONE);

	//ethtool_link_ksettings_add_link_mode(cmd, supported, FEC_BASER);
	//ethtool_link_ksettings_add_link_mode(cmd, supported, FEC_RS);

	/* Set supported and advertised autoneg */
	//ethtool_link_ksettings_add_link_mode(cmd, supported, Autoneg);
	//ethtool_link_ksettings_add_link_mode(cmd, advertising, Autoneg);
	//Auto-negotiation
	func_id = PCI_FUNC(priv->devfn);
	asta = onic_read_reg(hw, ONIC_AUNE_REG);
	autoneg = (asta >> func_id) & 0xff;
	if(autoneg)
		cmd->base.autoneg = AUTONEG_ENABLE;
	else
		cmd->base.autoneg = AUTONEG_DISABLE;

	ethtool_link_ksettings_del_link_mode(cmd, supported, Pause);
	ethtool_link_ksettings_del_link_mode(cmd, supported, Asym_Pause);

	ethtool_link_ksettings_del_link_mode(cmd, supported, FEC_NONE);
	ethtool_link_ksettings_del_link_mode(cmd, supported, FEC_RS);
	ethtool_link_ksettings_del_link_mode(cmd, supported, FEC_BASER);

	// 设置其他参数，例如速度、双工模式等
	if(speed == YNIC_LINK_SPEED_10G) {
		cmd->base.speed = SPEED_10000;
	} else if(speed == YNIC_LINK_SPEED_25G) {
		cmd->base.speed = SPEED_25000;
	} else if(speed == YNIC_LINK_SPEED_40G) {
		cmd->base.speed = SPEED_40000;
	} else if(speed == YNIC_LINK_SPEED_50G) {
		cmd->base.speed = SPEED_50000;
	} else if(speed == YNIC_LINK_SPEED_100G) {
		cmd->base.speed = SPEED_100000;
	} else if(speed == YNIC_LINK_SPEED_1G) {
		cmd->base.speed = SPEED_1000;
	} else {
		cmd->base.speed = SPEED_UNKNOWN;
	}
	cmd->base.duplex = DUPLEX_FULL; // 假设为全双工

	//cmd->base.phy_address = 0;         // PHYAD: 0
	//cmd->base.transceiver = XCVR_INTERNAL;

	return 0;
}

static int onic_get_fecparam(struct net_device *netdev,
                                  struct ethtool_fecparam *fec)
{
	int func_id = 0;
	struct onic_private *priv = netdev_priv(netdev);
	struct onic_hardware *hw = &priv->hw;
	u32 val = 0;
	u32 speed = 0;

	speed = onic_read_reg(hw, ONIC_PORT_SPEED_REG);
	if((speed != YNIC_LINK_SPEED_100G) && (speed != YNIC_LINK_SPEED_200G) && \
		(speed != YNIC_LINK_SPEED_400G)) {
		//dev_err(&(priv->pdev->dev), "Network Card mode not support fec.");
		return -1;
	}
	func_id = PCI_FUNC(priv->devfn);
	if((func_id != 0) && (func_id != 1)) {
		dev_err(&(priv->pdev->dev), "port func id err = %d", func_id);
		return  -1;
	}
	val = onic_read_reg(hw, CMAC_OFFSET_RSFEC_CONF_ENABLE(func_id));
	if((val&0x3) == 0x3) {
		fec->fec = ETHTOOL_FEC_RS;
		fec->active_fec = ETHTOOL_FEC_RS;
	} else {
		fec->fec = ETHTOOL_FEC_RS;
		fec->active_fec = ETHTOOL_FEC_OFF;
	}

	return 0;
}

static int onic_set_fecparam(struct net_device *netdev,
                        struct ethtool_fecparam *fecparam)
{
	int func_id = 0;
	struct onic_private *priv = netdev_priv(netdev);
	struct onic_hardware *hw = &priv->hw;
	u32 val = 0;
	u32 fec_mode = 0;
	u32 speed = 0;

	speed = onic_read_reg(hw, ONIC_PORT_SPEED_REG);
	if((speed != YNIC_LINK_SPEED_100G) && (speed != YNIC_LINK_SPEED_200G) && \
		(speed != YNIC_LINK_SPEED_400G)) {
		//dev_err(&(priv->pdev->dev), "Network Card mode not support fec.");
		return -1;
	}

	func_id = PCI_FUNC(priv->devfn);
	if((func_id != 0) && (func_id != 1)) {
		dev_err(&(priv->pdev->dev), "port func id err = %d", func_id);
		return  -1;
	}
	val = onic_read_reg(hw, CMAC_OFFSET_RSFEC_CONF_ENABLE(func_id));
	fec_mode = fecparam->fec;
	if(fec_mode == ETHTOOL_FEC_OFF) {
	    val &= 0xc;
	} else if(fec_mode == ETHTOOL_FEC_RS) {
	    val |= 0x03;
	} else {
		dev_err(&(priv->pdev->dev), "Network card not supported mode = %d", fec_mode);
		return  -1;
	}
	onic_write_reg(hw, CMAC_OFFSET_RSFEC_CONF_ENABLE(func_id), val);

	return 0;
}

static int onic_get_ts_info(struct net_device *dev,
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 11, 0)
			     struct kernel_ethtool_ts_info *info)
#else
			     struct ethtool_ts_info *info)
#endif
{
	struct onic_private *adapter = netdev_priv(dev);

	/* we always support timestamping disabled */
	info->rx_filters = BIT(HWTSTAMP_FILTER_NONE);

	info->rx_filters |=
		BIT(HWTSTAMP_FILTER_PTP_V2_EVENT);

	info->so_timestamping =
		SOF_TIMESTAMPING_TX_SOFTWARE |
		SOF_TIMESTAMPING_RX_SOFTWARE |
		SOF_TIMESTAMPING_SOFTWARE |
		SOF_TIMESTAMPING_TX_HARDWARE |
		SOF_TIMESTAMPING_RX_HARDWARE |
		SOF_TIMESTAMPING_RAW_HARDWARE;

	if (adapter->ptp_clock)
		info->phc_index = ptp_clock_index(adapter->ptp_clock);
	else
		info->phc_index = -1;

	info->tx_types =
		BIT(HWTSTAMP_TX_OFF) |
		//BIT(HWTSTAMP_TX_ON)  |
		//BIT(HWTSTAMP_TX_ONESTEP_SYNC);
		BIT(HWTSTAMP_TX_ON);

	return 0;
}


static const struct ethtool_ops onic_ethtool_ops = {
    .get_drvinfo       = onic_get_drvinfo,
    .get_link          = onic_get_link,
    .get_ethtool_stats = onic_get_ethtool_stats,
    .get_strings       = onic_get_strings,
    .get_sset_count    = onic_get_sset_count,
    .get_link_ksettings = onic_get_link_ksettings,
    /* FEC 相关操作 */
    .get_fecparam       = onic_get_fecparam,
    .set_fecparam       = onic_set_fecparam,
    .get_ts_info        = onic_get_ts_info,
};

void onic_set_ethtool_ops(struct net_device *netdev)
{
    netdev->ethtool_ops = &onic_ethtool_ops;
}
