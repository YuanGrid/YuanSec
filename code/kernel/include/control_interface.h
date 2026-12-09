// SPDX-License-Identifier: GPL-2.0
/*
 * Copyright (c) 2026 苏州垣易科技有限公司 (YuanGrid)
 *
 * control_interface.h - yuannic 驱动的控制字符设备 /dev/yuannic 和用户态工具 ynictrl 共用的 ioctl 命令、数据结构和常量
 *
 * 2026-12-06 FPGA 删除测试仪后，测试仪的 ukcmd 子命令（YNIC_DEV_IOCTL_REQ）、发包流 / 收包流配置结构、
 * 报文头定义等全部删除，只保留 ynictrl 用到的 5 个 ioctl 及其数据结构（结构体布局未改）。
 */
#ifndef __CONTROL_INTERFACE_H__
#define __CONTROL_INTERFACE_H__

#define YNIC_SUC 0
#define YNIC_ERR -1

/** 系统中最多有多少块FPGA网卡 */
#define MAX_PORT_PER_ADP 8

/** 每块网卡上最多有多少个网口 */
#define MAX_FPGA_ADAPTER 8

#define YNIC_CLASS_NAME "ynicNetDevClass"
#define YNIC_SYS_NET_NAME "yuannic"       /* 字符设备 /dev/yuannic */

enum YnicLinkSpeed_e {
  YNIC_LINK_SPEED_UNKNOWN = 0,
  YNIC_LINK_SPEED_10M     = 0x01,  //!< 10 Mbps
  YNIC_LINK_SPEED_100M    = 0x02,  //!< 100 Mbps
  YNIC_LINK_SPEED_1G      = 0x04,  //!< 1 Gbps
  YNIC_LINK_SPEED_10G     = 0x08,  //!< 10 Gbps
  YNIC_LINK_SPEED_40G     = 0x10,  //!< 40 Gbps
  YNIC_LINK_SPEED_100G    = 0x20,  //!< 100 Gbps
  YNIC_LINK_SPEED_50G     = 0x40,  //!< 50 Gbps
  YNIC_LINK_SPEED_25G     = 0x80,  //!< 25 Gbps
  YNIC_LINK_SPEED_200G    = 0x100, //!< 200 Gbps
  YNIC_LINK_SPEED_400G    = 0x200, //!< 400 Gbps
  YNIC_LINK_SPEED_2D5G    = 0x400, //!< 2.5 Gbps
  YNIC_LINK_SPEED_END              //!< alwaysep this entry as the last in enum
};

/*****ynictrl use*******/
#define YNIC_SERNUM_LEN       15
#define YNIC_SERNUM_LEN_RU    (YNIC_SERNUM_LEN+1)
#define YNIC_FIRMWARE_LEN     64
/*网卡的每个port信息*/
typedef struct {
    uint8_t if_id;                      /*网卡的port号*/
    char slot[16];
    char id[8];
    char lane[8];
    char adapter_type[256];
    char mac[20];
    uint8_t status;
    uint8_t mulport;

} ynic_sys_info;

/*网卡的信息*/
typedef struct {
    int num;                                /*网卡数量*/
    int pnum[MAX_PORT_PER_ADP];             /*每个网卡网口的数量*/
    uint32_t adp_id[MAX_PORT_PER_ADP];      /*每个网卡的编号*/
    uint32_t model[MAX_PORT_PER_ADP];
    uint32_t version[MAX_PORT_PER_ADP];
    uint32_t speed[MAX_PORT_PER_ADP];
    uint32_t totalport[MAX_PORT_PER_ADP];
    uint8_t sernum[MAX_PORT_PER_ADP][YNIC_SERNUM_LEN_RU];
    uint8_t firmware[MAX_PORT_PER_ADP][YNIC_FIRMWARE_LEN];
    ynic_sys_info *info[MAX_PORT_PER_ADP];    /*每个网卡网口的信息*/
} ynic_adapters;

#define IOCTL_SET_NET_ID   _IOW('P', 1, uint32_t)
#define IOCTL_SET_NET_INFO _IOWR('P', 2, ynic_adapters)
#define IOCTL_SET_CLOCK    _IO('P', 3)
#define IOCTL_SET_FEC      _IOW('P', 4, uint32_t)
#define IOCTL_SET_UP       _IOW('P', 5, uint32_t)

#endif
