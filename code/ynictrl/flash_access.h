// SPDX-License-Identifier: GPL-2.0
/*
 * Copyright (c) 2026 苏州垣易科技有限公司 (YuanGrid)
 *
 * flash_access.h - BPI flash 访问接口、flash 布局和寄存器偏移
 */
#ifndef _FLASH_ACCESS_H_
#define _FLASH_ACCESS_H_

#ifdef __cplusplus
extern "C" {
#endif


/***************************** Include Files *********************************/
#include <stdio.h>
#include <fcntl.h>
#include <ctype.h>
#include <sys/stat.h>
#include <stdlib.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <net/if.h>
#include <stdint.h>
#include <arpa/inet.h>
#include <string.h>
#include "basic_types.h"



/************************** Constant Definitions *****************************/

/*
 * The following constant defines the slave select signal that is used to
 * to select the Flash device on the SPI bus, this signal is typically
 * connected to the chip select of the device.
 */

/**************************** Type Definitions *******************************/


/***************** Macros (Inline Functions) Definitions *********************/

#define YNIC_TEST_LOG_LEN 512

#define YNIC_HW_BASE_ADDR					0x00000000U  //0MB
#define YNIC_HW_JUMPTABLE_ADDR				0x00C70000U
#define YNIC_HW_RELEASE1_ADDR				0x00C80000U  //12.5MB,12.5M*2bytes
#define YNIC_HW_RELEASE2_ADDR				0x01900000U
#define YNIC_HW_RELEASE3_ADDR				0x02580000U
#define YNIC_HW_RELEASE4_ADDR				0x03200000U
#define YNIC_IMG_SECTOR_ADDR				0x03FF0000U  //high 128KB

/*
 * flash size 1024Mb
 */
#define YNIC_FLASH_ADDR_LEN				1
#define YNIC_FLASH_DATA_LEN				2
#define YNIC_FLASH_SECTOR_64K				0x10000
#define YNIC_FLASH_SECTOR_64K_MASK			(~(0x10000 - 1))
#define YNIC_FLASH_SECTOR_NUM				512
#define YNIC_FLASH_SECTOR_SIZE				0x10000
#define YNIC_FLASH_SECTOR_MASK				(0x10000 - 1)
#define YNIC_FLASH_BUFFER_SIZE				256U

#define YNIC_STATUS_BUSY					1
#define YNIC_STATUS_IDLE					0
#define YNIC_BASE_ADDR						0xF000
#define YNIC_BPI_STATUS_REG				0x0100
#define YNIC_BPI_READ_CMD_REG				0x0104
#define YNIC_BPI_READ_DATA_REG				0x0108
#define YNIC_BPI_WRITE_CMD_REG				0x010C
#define YNIC_BPI_WRITE_DATA_REG			0x0110
#define YNIC_BPI_ERASE_CMD_REG				0x0114

#define YNIC_BPI_RDBUF_CMD_REG				0x0124
#define YNIC_BPI_RDBUF_DATA_REG			0x0128
#define YNIC_RDBUF_ALIGN					(8)
#define YNIC_RDBUF_DATA_SIZE				(8 * 4)
#define YNIC_RDBUF_ADDR_SIZE				(YNIC_RDBUF_DATA_SIZE / 2)
#define YNIC_BPI_WRBUF_OFFSET_REG			0x0118
#define YNIC_BPI_WRBUF_CMD_REG				0x0120
#define YNIC_BPI_WRBUF_DATA_REG			0x011C
#define YNIC_WRBUF_ALIGN					(256)
#define YNIC_WRBUF_DATA_SIZE				(256 * 4) //1kbyte
#define YNIC_WRBUF_ADDR_SIZE				(YNIC_WRBUF_DATA_SIZE / 2)

#define YNIC_BPI_UPDATE_REG				0x0300
#define YNIC_BPI_CONTROL_REG				0x030C

/************************** Function Prototypes ******************************/

void ynic_demo(void);
void ynic_demo1(void);
int ynic_flash_erase(u32 address, u32 len);
int ynic_flash_write(u32 address, u32 len, u8 *wbuf);
int ynic_flash_write_high(u32 address, u32 len, u8 *wbuf);
int ynic_flash_read(u32 address, u32 len, u8 *res);
int ynic_flash_read_high(u32 address, u32 len, u8 *res);
int ynic_flash_verify(u32 address, u32 len, u8 *src);
int ynic_flash_verify_high(u32 address, u32 len, u8 *src);
int ynic_flash_update(void);
int test_ynic_highaddr(void);
int Ynic_FlashInit(void);
int ynic_update_act(void);
int ynic_update_mac(void);

/************************** Variable Definitions *****************************/



#ifdef __cplusplus
}
#endif


#endif
