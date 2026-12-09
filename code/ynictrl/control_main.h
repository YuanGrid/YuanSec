// SPDX-License-Identifier: GPL-2.0
/*
 * Copyright (c) 2026 苏州垣易科技有限公司 (YuanGrid)
 *
 * control_main.h - ynictrl 公共定义
 */
#ifndef _CONTROL_MAIN_H_
#define _CONTROL_MAIN_H_

#ifdef __cplusplus
extern "C" {
#endif

#include <net/if.h>
#include "control_interface.h"

#define IMG_DEV             "/dev/" YNIC_SYS_NET_NAME   /* /dev/yuannic，由 yuannic.ko 创建 */
#define VERSION             "2.0"

#define YNIC_HW_IMAGE_NUM					4
#define YNIC_ADAPTER_NUM      8
#define YNIC_PORT_SIZE        16
#define YNIC_PROGRAM_NAME     "ynictrl"
#define YNIC_FIRMWARE_NUM     3
#define YNIC_BOOT_FW_ADDR     8
#define YNIC_WRITE_SIZE       ((YNIC_ADAPTER_NUM * YNIC_PORT_SIZE) + YNIC_SERNUM_LEN_RU + (YNIC_FIRMWARE_LEN * YNIC_HW_IMAGE_NUM))
#define YNIC_SERNUM_ADDR      (YNIC_ADAPTER_NUM * YNIC_PORT_SIZE)
#define YNIC_FIRMWARE_ADDR    (YNIC_ADAPTER_NUM * YNIC_PORT_SIZE + YNIC_SERNUM_LEN_RU)
#define YNIC_SERNUM_VALUE     YN010G250217001
//#define YNIC_SERNUM_LEN       strlen(YNIC_SERNUM_VALUE)


enum {
	BASE = 0,
	FIRMWARE_1,
	FIRMWARE_2,
	FIRMWARE_3,
};

#ifndef O_BINARY
#define O_BINARY 0
#endif

#define MAC_ADDR_LENGTH     6

/* 一个网口的接口名和 MAC 地址（-r 读 MAC 时使用） */
struct ynic_card {
    char name[IFNAMSIZ];
    char mac[18];
};


#ifdef __cplusplus
}
#endif


#endif

