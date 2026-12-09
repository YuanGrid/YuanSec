// SPDX-License-Identifier: GPL-2.0
/*
 * Copyright (c) 2026 苏州垣易科技有限公司 (YuanGrid)
 *
 * control_main.c - YuanNIC-NM100-A（YN2X100GVU3PA）flash 烧写 / 管理工具 ynictrl 主程序
 */
#include <stdio.h>
#include <fcntl.h>
#include <ctype.h>
#include <sys/stat.h>
#include <stdlib.h>
#include <unistd.h>
#include <getopt.h>
#include <sys/ioctl.h>
#include <net/if.h>
#include <stdint.h>
#include <arpa/inet.h>
#include <string.h>
#include <errno.h>
#include <regex.h>
#include <math.h>
#include <sys/mman.h>
#include "basic_types.h"
#include "flash_access.h"
#include "control_main.h"
#include "build_version.h"


#define IS_POSITIVE_INTEGER(num) ((num) > 0 && (num) == (int)(num))
#define CARD_FALSE_ID			0xDEED
#define CARD_ADAPTER_FLAG		0xAD00
#define CARD_INTERFACE_ID		-1
#define CARD_SN_PREFIX			"YN"				/* 序列号前缀，如 YN100G261205001 */
#define CARD_VERSION_PREFIX		"ba"
#define FPGA_FWSIZE_LIMIT		(25*1024*1024) //25MB
#define CARD_TYPE_DEFAULT		"YN2X100GVU3PA"	/* 默认卡型号（-c 可改），也是镜像文件名前缀 */
#define CARD_PRODUCT_DEFAULT	"YuanNIC-NM100-A"	/* 默认产品名 */
#define CARD_FEC_ENABLE			"enable"
#define CARD_FEC_DISABLE		"disable"


/*
 * 操作的卡的型号
 */
enum {
	MODEL_MIN = 0,
	MODEL_YN2X100GVU3PA,	//YuanNIC-NM100-A，VU3P 2x100G，BPI flash
	MODEL_YN4X010GVU3PB,	//YuanNIC-NM40-B，VU3P 4x10G，BPI flash
	MODEL_MAX,
};

/*
 * 型号表：下标就是上面的 MODEL_xxx（MODEL_MIN 占位，所以用 flag - MODEL_MIN 取值）。
 * type 既是 -c 的参数，也是镜像文件名前缀；product 是 -h 里显示的产品名。
 * 两款卡的 flash 布局相同（见 flash_access.h），烧写流程一致，只有型号串 / 产品名不同。
 */
static const struct {
	const char *type, *product;
} ynic_card_types[] = {
	{ "YN2X100GVU3PA", "YuanNIC-NM100-A" },	/* MODEL_YN2X100GVU3PA */
	{ "YN4X010GVU3PB", "YuanNIC-NM40-B" },	/* MODEL_YN4X010GVU3PB */
};

int flag = MODEL_YN2X100GVU3PA;   //当前卡的型号（-c 选择，默认 NM100-A）
int card_opt_given = 0;           //-c 是否显式指定过

/* 当前 -c 选中的型号串 */
static const char *ynic_card_type(void)
{
	return ynic_card_types[flag - MODEL_MIN - 1].type;
}

/* -c 的参数换算成 MODEL_xxx；不支持返回 MODEL_MIN */
static int ynic_card_model_of(const char *type)
{
	int i;

	for (i = 0; i < (int)(sizeof(ynic_card_types) / sizeof(ynic_card_types[0])); i++) {
		if (strcmp(type, ynic_card_types[i].type) == 0)
			return MODEL_MIN + 1 + i;
	}
	return MODEL_MIN;
}

/* 文件名属于哪款卡（镜像文件名前缀）；都不匹配返回 NULL */
static const char *ynic_card_type_in_name(const char *name)
{
	int i;

	for (i = 0; i < (int)(sizeof(ynic_card_types) / sizeof(ynic_card_types[0])); i++) {
		if (strstr(name, ynic_card_types[i].type))
			return ynic_card_types[i].type;
	}
	return NULL;
}

const char* ph_speed[] = {
	"unknown",
	"10M",
	"100M",
	"1G",
	"10G",
	"40G",
	"100G",
	"50G",
	"25G",
	"200G",
	"400G",
	"2.5G",
	"end",
};


int fd_user;
uint16_t total_port = 0;
uint16_t adapter = CARD_FALSE_ID;
uint16_t interface = CARD_FALSE_ID;
uint8_t verbose = 0;
uint8_t hw_firmware = 1; //默认为第1个release

int ynic_erase_flash(int model, const char *name);
int ynic_param_valid(char *param);
int ynic_program_update(int model, char cmd, const char *name, u32 addr);
int ynic_write_mac(int model, u32 addr, u32 len, int if_id, char *buf);
int ynic_get_sys_info(int ifport);
int ynic_read_mac(int model, u32 addr, int if_id, struct ynic_card *card);
int ynic_erase_sector(u32 addr, u32 len, char *netname);
int ynic_write_sernum(int model, u32 addr, u32 len, char *buf);
int ynic_read_sernum(int model, u32 addr, char *buf, int len);
int ynic_sernum_convert(u8 *src, int len);
int ynic_write_fwinfo(int model, u32 addr, u32 len, char *buf);
int ynic_write_bootinfo(int model, u32 jump_addr, u32 img_addr, u8 num);
int ynic_read_bootinfo(int model, u32 img_addr, u8 *num);
int ynic_read_fwinfo(int model, u32 img_addr, char *buf, u8 num);
int ynic_sync_clocks(void);

/*
 * -q 用到的板卡型号表：按 BAR2 0x02C（REG_VERSION）的 {速率, 端口数, 硬件版本} 识别。
 * 速率编码见 RTL system_registers.v：0=10G、1=25G、3=100G。
 */
static const struct {
	uint8_t spd, ports, hw;
	const char *type, *product;
} ynic_models[] = {
	{ 3, 2, 0, "YN2X100GVU3PA", "YuanNIC-NM100-A" },
	{ 0, 4, 1, "YN4X010GVU3PB", "YuanNIC-NM40-B" },
};

/* 运行中镜像的寄存器（BAR2 SCFG） */
#define SCFG_REG_DATE		0x000	/* 编译日期 BCD：release 0x20YYMMDD，base 0xBAYYMMDD */
#define SCFG_REG_TIME		0x034	/* 编译时间 BCD：0x00hhmmss（与 REG_DATE 同取自 USR_ACCESS） */

/*
 * 只读访问 BAR2：经 sysfs resource2 映射一页读一个字。
 * 不走 /dev/yuannic 的 IOCTL_SET_NET_ID + mmap，因为那会改掉驱动里全局"选中的网卡"
 * （/dev/yuanpqc 也用它），查询不应该有这种副作用。
 */
static int ynic_bar2_read(const char *slot, u32 off, u32 *val)
{
	char path[96];
	void *p;
	int fd;

	snprintf(path, sizeof(path), "/sys/bus/pci/devices/%s/resource2", slot);
	fd = open(path, O_RDONLY | O_SYNC);
	if (fd < 0)
		return -1;
	p = mmap(NULL, 4096, PROT_READ, MAP_SHARED, fd, off & ~0xfffU);
	close(fd);
	if (p == MAP_FAILED)
		return -1;
	*val = *(volatile u32 *)((char *)p + (off & 0xfffU));
	munmap(p, 4096);
	return 0;
}

/* flash 信息区里的字符串：到第一个不可打印字节（NUL、擦除后的 0xFF）为止 */
static int ynic_printable_len(const u8 *s, int max)
{
	int n = 0;

	while (n < max && s[n] >= 0x20 && s[n] < 0x7f)
		n++;
	return n;
}

void usage(void)
{
	printf("%s %s-%s (%s %s)\n", YNIC_PROGRAM_NAME, VERSION, BUILD_REVISION, __TIME__, __DATE__);
	printf("Flash programming and management tool for %s (%s)\n", ynic_card_types[0].product, ynic_card_types[0].type);
	printf("                                           and %s (%s)\n", ynic_card_types[1].product, ynic_card_types[1].type);
	printf("Usage: %s [-c model] [option]\n", YNIC_PROGRAM_NAME);
	printf("       %s [-h|--help] [-V|--version]\n", YNIC_PROGRAM_NAME);
	printf("\n");
	printf("  -c, --card model                Card model: %s (%s) or %s (%s), default %s\n",
		ynic_card_types[0].type, ynic_card_types[0].product,
		ynic_card_types[1].type, ynic_card_types[1].product,
		ynic_card_types[0].type);
	printf("  -a, --adapter <num>             Select the Adapter to be operated,Use with -p/-s/-r\n");
	printf("  -i, --interface <num>           Select the Interface to be operated,Use with -s/-r\n");
	printf("  -p, --program [1-4] <file>      Upgrade/downgrade the release image (default release 1)\n");
	printf("  -b, --backup <file>             Upgrade/downgrade the base image\n");
	printf("  -s, --set <address>             Set an adapter mac address\n");
	printf("  -r, --read                      Read an adapter mac address\n");
	printf("  -e, --erase <file>              Erase image!\n");
	printf("  -n, --serial <SN>               Set an adapter serial number (prefix %s)\n", CARD_SN_PREFIX);
	printf("  -y, --sync                      Synchronize all card clocks\n");
	printf("  -f, --fec enable/disable        Set Adapter fec enable/disable\n");
	printf("  -u, --auto enable/disable       Set Adapter Auto-negotiation enable/disable\n");
	printf("  -q, --query                     Query adapters information\n");
	printf("  -v, --verbose                   Print execution process information\n");
	printf("  -h, --help                      Show this help message and exit\n");
	printf("  -V, --version                   Display version information and exit\n");
	printf("\n");
	printf("example:\n");
	printf("  update the release image (file name from build/yuansec_build.sh)\n");
	printf("    %s -a 0 -p %s-R<ver>-B<build>-<date>-<speed>-<git8>.bin\n", YNIC_PROGRAM_NAME, CARD_TYPE_DEFAULT);
	printf("  update release slot 2\n");
	printf("    %s -a 0 -p 2 %s-R<ver>-B<build>-<date>-<speed>-<git8>.bin\n", YNIC_PROGRAM_NAME, CARD_TYPE_DEFAULT);
	printf("  update the base image (careful: a bad base image bricks the card)\n");
	printf("    %s -a 0 -b %s-A<ver>-B<build>-<date>-<speed>-<git8>.bin\n", YNIC_PROGRAM_NAME, CARD_TYPE_DEFAULT);
	printf("  write the mac address of a port of the adapter\n");
	printf("    %s -a 0 -i 0 -s b0:47:5e:d0:00:00\n", YNIC_PROGRAM_NAME);
	printf("  read the mac address of all ports of the adapter\n");
	printf("    %s -a 0 -r\n", YNIC_PROGRAM_NAME);
	printf("  read the mac address of a port of the adapter\n");
	printf("    %s -a 0 -i 0 -r\n", YNIC_PROGRAM_NAME);
	printf("  write the serial number of the adapter\n");
	printf("    %s -a 0 -n %s100G261205001\n", YNIC_PROGRAM_NAME, CARD_SN_PREFIX);
	printf("  query all adapters\n");
	printf("    %s -q\n", YNIC_PROGRAM_NAME);
	printf("  fec enable\n");
	printf("    %s -a 0 -i 0 -f enable\n", YNIC_PROGRAM_NAME);
}


int ynic_erase_flash(int model,const char *name)
{
	int Status;
	int file_fd = -1;
	int ret = XST_SUCCESS;
	size_t size;
	struct stat filestat;
	//unsigned char *src;

	/*do nothing*/


	file_fd = open(name, O_RDONLY | O_BINARY);
	if (file_fd < 0)
	{
		printf("Failed to open %s\n", name);
		ret = XST_FAILURE;
		goto ynic_quit;
	}

	if (fstat(file_fd, &filestat) < 0)
	{
		printf("Failed to stat %s\n", name);
		ret = XST_FAILURE;
		goto ynic_quit;
	}

	size = filestat.st_size;
	//printf("size=%ld\n", size);

	Status = Ynic_FlashInit();
	if (Status != XST_SUCCESS)
	{
		printf("Flash Init Failed\r\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}
	ynic_flash_erase(YNIC_HW_RELEASE1_ADDR, size);

	printf("erase success\n");

ynic_quit:

	if (file_fd > 0) {
		close(file_fd);
	}

	return ret;
}

int ynic_proname_valid_new(char cmd, const char *name)
{
	regex_t regex;
	char pattern[512];
	int ret = -1;
	const char *type = ynic_card_type();
	char *newname = NULL;

	newname = strstr(name, type);
	if(!newname) {
		/* 文件名是另一款卡的：直接提示用哪个 -c，比笼统的格式错误有用 */
		const char *other = ynic_card_type_in_name(name);

		if (other)
			printf("Image is for %s, use '-c %s'\n", other, other);
		ret = XST_FAILURE;
		goto ynic_quit;
	}

	if(cmd == 'p') {
		snprintf(pattern, sizeof(pattern),
			"^%s"										// 型号（YN2X100GVU3PA）
			"-R[0-9]{2}\\.[0-9]{2}\\.[0-9]{2}"		   // 版本号（R25.12.01）
			"-B[0-9]{4,}"								// 构建编号（B0012）
			"-[0-9]{8}"								  // 日期（20261205）
			"-[0-9a-zA-Z]+X[0-9D]+G-[0-9a-zA-Z]{8}\\..+$",	// 速率、git 号和扩展名
			type);
	} else if(cmd == 'b') {
		snprintf(pattern, sizeof(pattern),
			"^%s"
			"-[AB][0-9]{2}\\.[0-9]{2}\\.[0-9]{2}"
			"-B[0-9]{4,}"
			"-[0-9]{8}"
			"-[0-9a-zA-Z]+X[0-9D]+G-[0-9a-zA-Z]{8}\\..+$",
			type);
	} else {
		printf("Upgrade cmd is error,it should be 'p' or 'b'!\n");
		return XST_FAILURE;
	}

	if (regcomp(&regex, pattern, REG_EXTENDED)) {
		return XST_FAILURE;
	}

	ret = regexec(&regex, newname, 0, NULL, 0);
	regfree(&regex);

	if(ret != 0) {
		ret = XST_FAILURE;
		goto ynic_quit;
	}

ynic_quit:
	if(ret == XST_FAILURE) {
		printf("File format error,it should be similar to ");
		if(cmd == 'p') {
			printf("<%s-R25.12.01-B0012-20261205-2X100G-1a2b3c4d.bin>\n", type);
		} else if(cmd == 'b') {
			printf("<%s-A25.12.01-B0012-20261205-2X100G-1a2b3c4d.bin>\n", type);
		}
		fflush(stdout);
	}

	return ret;
}

char* ynic_find_second_last_manual(const char* str, int ch)
{
	if(str == NULL)
		return NULL;

	char* last = NULL;
	//char* second_last = NULL;

	for(; *str != '\0'; str++) {
		if (*str == ch) {
			//second_last = last;
			last = (char*)str;
		}
	}

	return last;
}

int ynic_param_valid(char *param)
{
	int ret = XST_SUCCESS;
	char *endptr;

	errno = 0;

	strtol(param, &endptr, 10);

	if (param == endptr) {
		ret = XST_FAILURE;
	} else if (errno == ERANGE) {
		ret = XST_FAILURE;
	} else if (*endptr != '\0') {
		ret = XST_FAILURE;
	} else {
		/*do nothing*/
	}

	return ret;
}

int ynic_get_mac(char *base_mac, char *new_mac, int num) {
	int ret = XST_SUCCESS;
	unsigned char mac_bytes[6];
	uint64_t mac_num;
	int len;

	if (sscanf(base_mac, "%02hhx:%02hhx:%02hhx:%02hhx:%02hhx:%02hhx",
			   &mac_bytes[0], &mac_bytes[1], &mac_bytes[2],
			   &mac_bytes[3], &mac_bytes[4], &mac_bytes[5]) != 6) {
		printf("MAC address Invalid\n");
		ret = XST_FAILURE;
		return ret;
	}

	mac_num = ((uint64_t)mac_bytes[0] << 40) |
			  ((uint64_t)mac_bytes[1] << 32) |
			  ((uint64_t)mac_bytes[2] << 24) |
			  ((uint64_t)mac_bytes[3] << 16) |
			  ((uint64_t)mac_bytes[4] << 8) |
						 mac_bytes[5];

	mac_num += num;

	mac_bytes[0] = (mac_num >> 40) & 0xFF;
	mac_bytes[1] = (mac_num >> 32) & 0xFF;
	mac_bytes[2] = (mac_num >> 24) & 0xFF;
	mac_bytes[3] = (mac_num >> 16) & 0xFF;
	mac_bytes[4] = (mac_num >> 8) & 0xFF;
	mac_bytes[5] = mac_num & 0xFF;


	len = snprintf(NULL, 0, "%02hhx:%02hhx:%02hhx:%02hhx:%02hhx:%02hhx",
			mac_bytes[0], mac_bytes[1], mac_bytes[2], mac_bytes[3], mac_bytes[4], mac_bytes[5]);
	snprintf(new_mac, (len+1), "%02hhx:%02hhx:%02hhx:%02hhx:%02hhx:%02hhx",
			mac_bytes[0], mac_bytes[1], mac_bytes[2], mac_bytes[3], mac_bytes[4], mac_bytes[5]);
	//printf("%s\n",new_mac);

	return ret;
}

int ynic_program_update(int model, char cmd, const char *name, u32 addr)
{
	int Status;
	int file_fd = -1;
	int ret = XST_SUCCESS;
	size_t size;
	struct stat filestat;
	unsigned char *src = NULL;
	//u8 buffer[128];
	u32 fwaddr = 0;

	/*do nothing*/


	ret = ynic_proname_valid_new(cmd, name);
	if(ret == XST_FAILURE) {
		goto ynic_quit;
	}

	file_fd = open(name, O_RDONLY | O_BINARY);
	if (file_fd < 0)
	{
		printf("Failed to open %s\n", name);
		ret = XST_FAILURE;
		goto ynic_quit;
	}

	if (fstat(file_fd, &filestat) < 0)
	{
		printf("Failed to stat %s\n", name);
		ret = XST_FAILURE;
		goto ynic_quit;
	}

	size = filestat.st_size;
	if(cmd == 'p') {
		if(size > FPGA_FWSIZE_LIMIT) {
			printf("The file is too large, it is not an upgrade file.\n");
			//ret = XST_FAILURE; //todo:
			//goto ynic_quit;
		}
	}
	src = malloc(size);
	if (!src)
	{
		printf("Failed to allocated memory\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}
	memset(src, 0, size);

	if (read(file_fd, src, size) < size)
	{
		printf("Read file failed\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}

	if(verbose)
		printf("FPGA update program.\r\n");

	Status = Ynic_FlashInit();
	if (Status != XST_SUCCESS)
	{
		printf("Flash Init Failed\r\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}
	Status = ynic_flash_erase(addr, size);
	if (Status != XST_SUCCESS)
	{
		printf("Flash Erase Failed\r\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}
	Status = ynic_flash_write_high(addr , size, src);
	if (Status != XST_SUCCESS)
	{
		printf("Flash Write Failed\r\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}
	Status = ynic_flash_verify_high(addr , size, src);
	if (Status != XST_SUCCESS)
	{
		printf("Flash verify Failed\r\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}
	fwaddr = YNIC_IMG_SECTOR_ADDR;

	ret = ynic_write_fwinfo(model, fwaddr, strlen(name), (char *)name);
	if(ret != XST_SUCCESS) {
		printf("firmware write error!\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}

	printf("update success,");
	ynic_flash_update();
	Status = ynic_update_act();
	if (Status == XST_SUCCESS) {
		printf("please execute the 'reboot' command.\n");
	} else {
		printf("please turn off the power.\n");
	}

ynic_quit:

	if (file_fd > 0) {
		close(file_fd);
	}
	if(src) {
		free(src);
	}

	return ret;
}

int ynic_write_mac(int model, u32 addr, u32 len,int if_id, char *buf)
{
	int Status;
	int ret = XST_SUCCESS;
	int i,j;
	u8 *buffer = NULL;
	char *token = NULL;
	u8 port = 0;
	u16 offset = 0;
	u8 *fs_buf = NULL;

	/*do nothing*/

	//mac地址有效性检测
	if (strlen(buf) != 17) {
		printf("mac address invalid\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}
	for (i = 0; i < 17; i++) {
		if (i % 3 == 2) {
			if ((buf[i] != ':') && (buf[i] != '-')) {
				printf("invalid mac address separator\n");
				ret = XST_FAILURE;
				goto ynic_quit;
			}
		} else {
			if (!isxdigit(buf[i])) {
				printf("invalid mac address number\n");
				ret = XST_FAILURE;
				goto ynic_quit;
			}
		}
	}


	if(if_id == CARD_FALSE_ID) {
		printf("Missing -i parameters!\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	} else {
		port = if_id & 0xff;
	}

	buffer = malloc(len);
	if(!buffer) {
		printf("Failed to allocate memory\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}
	memset(buffer, 0, len);

	j = 0;
	token = strtok(buf, ":");
	while(token != NULL) {
		if(j >= 6 ) {
			printf("Invalid mac address\n");
			ret = XST_FAILURE;
			goto ynic_quit;
		}
		buffer[j++] = (uint8_t)strtol(token, NULL, 16);
		token = strtok(NULL, ":");
	}
	//for(i = 0;i< len;i++) {
	//	printf("buf=0x%02x,", buffer[i]);
	//}
	//printf("\n");

	Status = Ynic_FlashInit();
	if (Status != XST_SUCCESS)
	{
		printf("Flash Init Failed\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}

	//先读出数据再擦除
	fs_buf = malloc(sizeof(u8) * YNIC_WRITE_SIZE);
	if(!fs_buf) {
		printf("failed to malloc memory read flash\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}
	memset(fs_buf, 0, sizeof(u8) * YNIC_WRITE_SIZE);
	ynic_flash_read_high(addr, YNIC_WRITE_SIZE, fs_buf);
	offset += (port) * YNIC_PORT_SIZE;
	memcpy((fs_buf + offset), buffer, len);

	ynic_flash_erase(addr, YNIC_WRITE_SIZE);
	ynic_flash_write_high(addr , YNIC_WRITE_SIZE, fs_buf);
	ynic_flash_verify_high(addr , YNIC_WRITE_SIZE, fs_buf);
	ynic_update_mac();
	printf("set one mac address success\n");

ynic_quit:
	if(buffer) {
		free(buffer);
	}
	if(fs_buf) {
		free(fs_buf);
	}

	return ret;
}

int ynic_get_sys_info(int ifport)
{
	int ret = XST_SUCCESS;
	ynic_adapters *u_ynicadpt;
	ynic_sys_info *u_ynicsys = NULL;
	int i,j,k;
	char *token = NULL;
	const char *str1 = "ff:ff:ff:ff:ff:ff";
	const char *str2 = "00:00:00:00:00:00";
	int id;
	uint8_t tspd,tport,tif,tbrd,thw;
	uint8_t mulpt;
	char tmpmac[20];
	uint16_t ph_cnt;
	//u8 hw_pos = 0;
	u8 link_pos = 0;


	u_ynicadpt = malloc(sizeof(ynic_adapters));
	if(!u_ynicadpt) {
		printf("Adapter failed to allocate memory\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}
	memset(u_ynicadpt, 0, sizeof(ynic_adapters));
	for(i=0;i<MAX_PORT_PER_ADP;i++) {
		u_ynicsys = malloc(sizeof(ynic_sys_info) * MAX_FPGA_ADAPTER);
		if(!u_ynicsys) {
			printf("Failed to allocate memory,adapter=%d\n",i);
			ret = XST_FAILURE;
			goto ynic_quit;
		}
		memset(u_ynicsys, 0, sizeof(ynic_sys_info) * MAX_FPGA_ADAPTER);
		u_ynicadpt->info[i] = u_ynicsys;
		//u_ynicadpt.info = u_ynicsys;
	}

	ret = ioctl(fd_user, IOCTL_SET_NET_INFO, u_ynicadpt);
	if(ret < 0) {
		printf("%s ioctl failed\n", __func__);
		ret = XST_FAILURE;
		goto ynic_quit;
	} else {
		if(ifport == CARD_FALSE_ID) {

			if(u_ynicadpt->info == NULL) {
				printf("info is NULL\n");
			}
			if (u_ynicadpt->info && u_ynicadpt->num > 0) {
				for(i=0;i<u_ynicadpt->num;i++) {
					link_pos = 0;
					u_ynicadpt->adp_id[i] = i;
					printf("Adapter %d:\n", u_ynicadpt->adp_id[i]);

					/*
					 * 字段来源（2026-12-08 起）：
					 *   BANK / MODE / TYPE / CHIPVERSION —— 正在运行的镜像（FPGA 寄存器）
					 *   VERSION / SERIAL NUMBER          —— flash 信息区（ynictrl -p / -n 写入，FPGA 上电读到 BAR2 0xB000）
					 * 两者不一定一致：升级后还没冷启动、或 JTAG 加载了别的镜像时，VERSION 是 flash 里的那版。
					 * 原来 CHIPVERSION 把运行镜像的日期和 flash 记录的 git 号拼在一起，两个来源混用，这种情况下就是错的；
					 * 而且只有日期，同一天编的两个版本分不出来。现在是运行镜像的 日期-时分秒（USR_ACCESS 时间戳）。
					 */
					{
						const char *type = NULL, *product = NULL;
						char fw_str[YNIC_FIRMWARE_LEN + 1] = {0};
						u32 bdate = u_ynicadpt->version[i], btime = 0;
						int n, m;

						tspd = (u_ynicadpt->model[i] >> 12) & 0xf;
						tport = (u_ynicadpt->model[i] >> 8) & 0xf;
						tif = (u_ynicadpt->model[i] >> 6) & 0x3;
						tbrd = (u_ynicadpt->model[i] >> 4) & 0x3;
						thw = u_ynicadpt->model[i] & 0xf;
						(void)tif; (void)tbrd;
						for (m = 0; m < (int)(sizeof(ynic_models) / sizeof(ynic_models[0])); m++) {
							if (ynic_models[m].spd == tspd && ynic_models[m].ports == tport && ynic_models[m].hw == thw) {
								type = ynic_models[m].type;
								product = ynic_models[m].product;
							}
						}

						printf("  FPGA IMAGE:\n");
						printf("    BANK          : %s\n", ((bdate >> 24) & 0xff) == 0xba ? "Base" : "Release");
						printf("    MODE          : ");
						if((u_ynicadpt->speed[i] > YNIC_LINK_SPEED_UNKNOWN) &&
								(u_ynicadpt->speed[i] < YNIC_LINK_SPEED_END)) {
							ph_cnt = log2(u_ynicadpt->speed[i]);
							if(IS_POSITIVE_INTEGER(ph_cnt) &&
								   (u_ynicadpt->totalport[i] > 0 && u_ynicadpt->totalport[i] <= MAX_PORT_PER_ADP)) {
								printf("%dX%s\n",u_ynicadpt->totalport[i], ph_speed[(ph_cnt+1)]);
							} else {
								printf("unknown\n");
							}
						} else {
							printf("unknown\n");
						}
						if (type)
							printf("    TYPE          : %s (%s)\n", type, product);
						else
							printf("    TYPE          : unknown (REG_VERSION 0x%08x)\n", u_ynicadpt->model[i]);
						/* 运行镜像的编译时间：REG_DATE 来自 ioctl，REG_TIME 读 BAR2（读不到就只显示日期） */
						if (u_ynicadpt->pnum[i] > 0 &&
						    ynic_bar2_read((u_ynicadpt->info)[i][0].slot, SCFG_REG_TIME, &btime) == 0 &&
						    btime != 0xffffffff)
							printf("    CHIPVERSION   : %08x-%06x\n", bdate, btime & 0xffffff);
						else
							printf("    CHIPVERSION   : %08x\n", bdate);
						memcpy(fw_str, u_ynicadpt->firmware[i], YNIC_FIRMWARE_LEN);
						n = ynic_printable_len((const u8 *)fw_str, YNIC_FIRMWARE_LEN);
						if (n > 0)
							printf("    VERSION       : %.*s\n", n, fw_str);
						else
							printf("    VERSION       : (not recorded)\n");

						n = ynic_printable_len(u_ynicadpt->sernum[i], YNIC_SERNUM_LEN);
						if (n == 0)
							printf("  SERIAL NUMBER   : (not set)\n");
						else if (strncmp((const char *)u_ynicadpt->sernum[i], CARD_SN_PREFIX, strlen(CARD_SN_PREFIX)) != 0)
							printf("  SERIAL NUMBER   : %.*s (prefix is not %s)\n", n, u_ynicadpt->sernum[i], CARD_SN_PREFIX);
						else
							printf("  SERIAL NUMBER   : %.*s\n", n, u_ynicadpt->sernum[i]);
					}
					for(j=0;j<u_ynicadpt->pnum[i];j++) {
						((u_ynicadpt->info)[i][j]).if_id = j;
						printf("  Interface %d:\n", ((u_ynicadpt->info)[i][j]).if_id);
						printf("    PCI SLOT      : %s\n", ((u_ynicadpt->info)[i][j]).slot);
						printf("    PCI DEVICE ID : %s\n", ((u_ynicadpt->info)[i][j]).id);

						mulpt = (u_ynicadpt->info)[i][j].mulport;
						if(mulpt == 1) {
							printf("    MAC           : ");
							if((strncmp(((u_ynicadpt->info)[i][j]).mac, str1, strlen(str1)) == 0) ||
							   (strncmp(((u_ynicadpt->info)[i][j]).mac, str2, strlen(str2)) == 0)) {
								 printf("%s\n", "");
							} else {
								printf("%s\n", ((u_ynicadpt->info)[i][j]).mac);
							}
							printf("    SPEED         : ");
							if((u_ynicadpt->speed[i] > YNIC_LINK_SPEED_UNKNOWN) &&
									(u_ynicadpt->speed[i] < YNIC_LINK_SPEED_END)) {
								ph_cnt = log2(u_ynicadpt->speed[i]);
								if(IS_POSITIVE_INTEGER(ph_cnt)) {
									printf("%s\n",ph_speed[ph_cnt+1]);
								} else {
									printf("unknown\n");
								}
							} else {
								printf("\n");
							}
							printf("    STATUS        : ");
							printf("%s\n",((((u_ynicadpt->info)[i][j].status >> j) & 0x1)== 1) ? "up" : "down");
						} else if((mulpt > 1) && (mulpt <= 8)) {
							memcpy(tmpmac, (u_ynicadpt->info)[i][j].mac, 17);
							for(k=0;k<mulpt;k++) {
								printf("      PORT%d:\n", k);
								printf("        MAC             : ");
								if((strncmp(tmpmac, str1, strlen(str1)) == 0) ||
								   (strncmp(tmpmac, str2, strlen(str2)) == 0)) {
									printf("%s\n", "");
								} else {
									ynic_get_mac((u_ynicadpt->info)[i][j].mac, tmpmac, k);
									printf("%s\n", tmpmac);
								}
								printf("        SPEED           : ");
								if((u_ynicadpt->speed[i] > YNIC_LINK_SPEED_UNKNOWN) &&
										(u_ynicadpt->speed[i] < YNIC_LINK_SPEED_END)) {
									ph_cnt = log2(u_ynicadpt->speed[i]);
									if(IS_POSITIVE_INTEGER(ph_cnt)) {
										printf("%s\n",ph_speed[ph_cnt+1]);
									} else {
										printf("unknown\n");
									}
								} else {
									printf("\n");
								}
								printf("        STATUS          : ");
								printf("%s\n",((((u_ynicadpt->info)[i][j].status >> link_pos) & 0x1) == 1) ? "up" : "down");
								link_pos++;
							}
						} else {
							/*do nothing*/
						}
					}
					total_port += j;

				}
			} else {
				printf("network card not exist\n");
			}
		} else {
			if(u_ynicadpt->info == NULL) {
				printf("info is NULL\n");
			}
			if (u_ynicadpt->info && u_ynicadpt->num > 0) {
				for(i=0;i<u_ynicadpt->num;i++) {

					u_ynicadpt->adp_id[i] = i;
					for(j=0;j<u_ynicadpt->pnum[i];j++) {
						((u_ynicadpt->info)[i][j]).if_id = j;
					}
					total_port += j;
				}
			}

			if((ifport & 0xff00) == CARD_ADAPTER_FLAG) {
				id = ifport & 0xff;
				if(id < u_ynicadpt->num) {
					for(i=0;i<u_ynicadpt->num;i++) {
						if(id == u_ynicadpt->adp_id[i]) {
							k = 0;
							token = strtok(((u_ynicadpt->info)[i][0]).slot, ":.");
							while(token != NULL) {
								ret += (uint8_t)strtol(token, NULL, 16) << ((3-k)* 8);
								k++;
								token = strtok(NULL, ":.");
							}
						}
					}
					//printf("adapter ret=0x%08x\n",ret);
				} else {
					printf("input adapter %d error.\n",id);
					ret = -(XST_FAILURE);
					goto ynic_quit;
				}
			} else {
				if(ifport < MAX_FPGA_ADAPTER) {
					for(i=0;i<u_ynicadpt->num;i++) {
						for(j=0;j<u_ynicadpt->pnum[i];j++) {
							if(ifport == ((u_ynicadpt->info)[i][j]).if_id) {
								k = 0;
								token = strtok(((u_ynicadpt->info)[i][j]).slot, ":.");
								while(token != NULL) {
									ret += (uint8_t)strtol(token, NULL, 16) << ((3-k)* 8);
									k++;
									token = strtok(NULL, ":.");
								}
							}
						}
					}
					//printf("interface ret=0x%08x\n",ret);
				} else {
					printf("input interface %d error.\n",ifport);
					ret = -(XST_FAILURE);
					goto ynic_quit;
				}
			}
		}
	}


ynic_quit:
	if(u_ynicadpt) {
		for(i = 0; i < MAX_PORT_PER_ADP; i++) {
			free(u_ynicadpt->info[i]);	//未分配的项memset为NULL,free(NULL)安全
		}
		free(u_ynicadpt);
	}

	return ret;
}

int ynic_read_mac(int model, u32 addr,int if_id, struct ynic_card *card)
{
	int status;
	int ret = XST_SUCCESS;
	int i,j;
	u8 *fs_buf = NULL;
	//u8 readbuf[128];

	/*do nothing*/

	fs_buf = malloc(sizeof(u8) * (YNIC_PORT_SIZE * MAX_FPGA_ADAPTER));
	if(!fs_buf) {
		printf("failed to malloc memory read flash\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}
	memset(fs_buf, 0, sizeof(u8) * (YNIC_PORT_SIZE * MAX_FPGA_ADAPTER));

	status = Ynic_FlashInit();
	if (status != XST_SUCCESS)
	{
		printf("Flash Init Failed\r\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}

	ynic_flash_read_high(addr, (YNIC_PORT_SIZE * MAX_FPGA_ADAPTER), fs_buf);

	if(verbose)
		printf("read mac address success\n");
	if((if_id >= 0) && (if_id < MAX_FPGA_ADAPTER)) {
		j = if_id * 16;
		if((fs_buf[j] != 0xff) && (fs_buf[j+1] != 0xff) && \
		(fs_buf[j+2] != 0xff)) {
			snprintf(card[if_id].name, IFNAMSIZ, "port%d", (if_id+1));
			snprintf(card[if_id].mac, sizeof(card[if_id].mac),"%02x:%02x:%02x:%02x:%02x:%02x" ,fs_buf[j], fs_buf[j+1], fs_buf[j+2], fs_buf[j+3], fs_buf[j+4], fs_buf[j+5]);
			printf("%s:%s\n", card[if_id].name, card[if_id].mac);
		}
		printf("\n");
	} else if(if_id == CARD_FALSE_ID) {
		j = 0;
		for(i = 0; i < MAX_FPGA_ADAPTER; i++) {
			if((fs_buf[j] != 0xff) && (fs_buf[j+1] != 0xff) && \
			(fs_buf[j+2] != 0xff)) {
				snprintf(card[i].name, IFNAMSIZ, "port%d", (i+1));
				snprintf(card[i].mac, sizeof(card[i].mac),"%02x:%02x:%02x:%02x:%02x:%02x" ,fs_buf[j], fs_buf[j+1], fs_buf[j+2], fs_buf[j+3], fs_buf[j+4], fs_buf[j+5]);
				printf("%s:%s\n", card[i].name, card[i].mac);
			}
			j += 16;

		}
		printf("\n");

	} else {
		printf("parameter -i invalid\n");
		return XST_FAILURE;
	}

ynic_quit:
	if(fs_buf) {
		free(fs_buf);
	}

	return ret;
}



int ynic_write_sernum(int model, u32 addr, u32 len, char *buf)
{
	int Status;
	int ret = XST_SUCCESS;
	u8 *buffer = NULL;
	//u8 port = 0;
	u16 offset = 0;
	u8 *fs_buf = NULL;

	/*do nothing*/


	Status = Ynic_FlashInit();
	if (Status != XST_SUCCESS)
	{
		printf("Flash Init Failed\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}

	//先读出数据再擦除
	fs_buf = malloc(sizeof(u8) * YNIC_WRITE_SIZE);
	if(!fs_buf) {
		printf("failed to malloc memory read flash\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}
	memset(fs_buf, 0, sizeof(u8) * YNIC_WRITE_SIZE);
	ynic_flash_read_high(addr, YNIC_WRITE_SIZE, fs_buf);
	offset += YNIC_SERNUM_ADDR;
	memcpy((fs_buf + offset), buf, strlen(buf));

	ynic_flash_erase(addr, YNIC_WRITE_SIZE);
	ynic_flash_write_high(addr , YNIC_WRITE_SIZE, fs_buf);
	ynic_flash_verify_high(addr , YNIC_WRITE_SIZE, fs_buf);

	memset(fs_buf, 0, sizeof(u8) * YNIC_WRITE_SIZE);
	Status = ynic_flash_read_high(addr, YNIC_WRITE_SIZE, fs_buf);
	if (Status != XST_SUCCESS) {
		printf("Flash Read Failed\r\n");
		return XST_FAILURE;
	}
	printf("set success,");
	printf("Serial number : %.*s\n",(int)strlen(buf), (fs_buf + YNIC_SERNUM_ADDR));

ynic_quit:
	if(buffer) {
		free(buffer);
	}
	if(fs_buf) {
		free(fs_buf);
	}

	return ret;
}


/* 本卡的序列号随 -q 查询从驱动读取（ynic_get_sys_info），这里不需要单独读 flash */
int ynic_read_sernum(int model, u32 addr, char *buf, int len)
{
	if(verbose)
		printf("read serial number success\n");

	return XST_SUCCESS;
}


int ynic_sernum_convert(u8 *src, int len)
{
	int ret = XST_SUCCESS;
	int i;
	u8 tmp;

	for(i=0;i< len;i+=4) {

		tmp = src[i];
		src[i] = src[i+3];
		src[i+3] = tmp;

		tmp = src[i+1];
		src[i+1] = src[i+2];
		src[i+2] = tmp;
	}

	return ret;


}

/*
 * 写入软件版本号version
 */
int ynic_write_fwinfo(int model, u32 addr, u32 len, char *buf)
{
	//int Status;
	int ret = XST_SUCCESS;
	u8 *buffer = NULL;
	//u8 port = 0;
	u16 offset = 0;
	u8 *fs_buf = NULL;
	char *newbuf = NULL;
	char *str = "-R";
	char *str1 = "-A";

	/*do nothing*/

	if((!strstr(buf,str)) && (!strstr(buf,str1))) {
		goto ynic_quit;
	}

	newbuf = strstr(buf, str);
	if(!newbuf) {
		newbuf = strstr(buf, str1);
	}
	newbuf += 1;	/* 跳过 "-"，得到 R25.12.01-... */
	newbuf[strlen(newbuf)-4] = '\0';

	//先读出数据再擦除
	fs_buf = malloc(sizeof(u8) * YNIC_WRITE_SIZE);
	if(!fs_buf) {
		printf("failed to malloc memory read flash\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}
	memset(fs_buf, 0, sizeof(u8) * YNIC_WRITE_SIZE);
	ynic_flash_read_high(addr, YNIC_WRITE_SIZE, fs_buf);
	offset += (YNIC_FIRMWARE_ADDR + (YNIC_FIRMWARE_LEN * (hw_firmware - 1)));
	memcpy((fs_buf + offset), newbuf, strlen(newbuf)+1);
	ynic_flash_erase(addr, YNIC_WRITE_SIZE);
	ynic_flash_write_high(addr, YNIC_WRITE_SIZE, fs_buf);
	ynic_flash_verify_high(addr, YNIC_WRITE_SIZE, fs_buf);

ynic_quit:
	if(buffer) {
		free(buffer);
	}
	if(fs_buf) {
		free(fs_buf);
	}

	return ret;
}


/*
 * 选择启动哪个固件
 */
int ynic_write_bootinfo(int model, u32 jump_addr, u32 img_addr, u8 num)
{
	int ret = XST_SUCCESS;
	u16 offset = 0;
	u8 *fs_buf = NULL;

	/*do nothing*/


	//写入启动的固件
	fs_buf = malloc(sizeof(u8) * YNIC_WRITE_SIZE);
	if(!fs_buf) {
		printf("failed to malloc memory read flash\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}
	memset(fs_buf, 0, sizeof(u8) * YNIC_WRITE_SIZE);
	ynic_flash_read_high(img_addr, YNIC_WRITE_SIZE, fs_buf);

	offset += YNIC_BOOT_FW_ADDR;
	memcpy((fs_buf + offset), &num, sizeof(num));
	ynic_flash_erase(img_addr, YNIC_WRITE_SIZE);
	ynic_flash_write_high(img_addr, YNIC_WRITE_SIZE, fs_buf);
	ynic_flash_verify_high(img_addr, YNIC_WRITE_SIZE, fs_buf);
	printf("select boot image success.\n");

ynic_quit:
	if(fs_buf) {
		free(fs_buf);
	}

	return ret;
}

/*
 * 读取启动的固件
 */
int ynic_read_bootinfo(int model, u32 img_addr, u8 *num)
{
	int ret = XST_SUCCESS;
	u8 *fs_buf = NULL;

	/*do nothing*/

	fs_buf = malloc(sizeof(u8) * YNIC_WRITE_SIZE);
	if(!fs_buf) {
		printf("failed to malloc memory read flash\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}
	memset(fs_buf, 0, sizeof(u8) * YNIC_WRITE_SIZE);
	ynic_flash_read_high(img_addr, YNIC_WRITE_SIZE, fs_buf);
	*num = fs_buf[YNIC_BOOT_FW_ADDR];

ynic_quit:
	if(fs_buf) {
		free(fs_buf);
	}

	return ret;
}

/*
 * 读取固件版本
 */
int ynic_read_fwinfo(int model, u32 img_addr, char *buf, u8 num)
{
	int ret = XST_SUCCESS;
	u8 *fs_buf = NULL;
	u16 offset = 0;

	/*do nothing*/

	fs_buf = malloc(sizeof(u8) * YNIC_WRITE_SIZE);
	if(!fs_buf) {
		printf("failed to malloc memory read flash\n");
		ret = XST_FAILURE;
		goto ynic_quit;
	}
	memset(fs_buf, 0, sizeof(u8) * YNIC_WRITE_SIZE);
	ynic_flash_read(img_addr, YNIC_WRITE_SIZE, fs_buf);
	offset += (YNIC_FIRMWARE_ADDR + (YNIC_FIRMWARE_LEN * (num - 1)));
	memcpy(buf, (fs_buf+offset), strlen(buf));
	//memcpy((fs_buf + offset), buf, strlen(buf));

ynic_quit:
	if(fs_buf) {
		free(fs_buf);
	}

	return ret;
}

int ynic_sync_clocks(void)
{
	int ret = XST_SUCCESS;

	ret = ioctl(fd_user, IOCTL_SET_CLOCK, NULL);
	if(ret < 0) {
		printf("%s ioctl failed\n", __func__);
		ret = XST_FAILURE;
		goto ynic_quit;
	}
	printf("clock sync success.\n");

ynic_quit:

	return ret;
}

int ynic_set_fec(int flag)
{
	int ret = XST_SUCCESS;

	ret = ioctl(fd_user, IOCTL_SET_FEC, &flag);
	if(ret < 0) {
		printf("%s ioctl failed\n", __func__);
		ret = XST_FAILURE;
		goto ynic_quit;
	}
	printf("fec %s success.\n", ((flag == 1) ? "enable" : "disable"));

ynic_quit:

	return ret;
}

int ynic_set_up(int flag)
{
	int ret = XST_SUCCESS;

	ret = ioctl(fd_user, IOCTL_SET_UP, &flag);
	if(ret < 0) {
		printf("%s ioctl failed\n", __func__);
		ret = XST_FAILURE;
		goto ynic_quit;
	}
	printf("Auto-negotiation: %s.\n", (((flag & 0xf) == 1) ? "on" : "off"));

ynic_quit:

	return ret;
}



// 主函数
int main(int argc, char *argv[])
{
	int ret = XST_SUCCESS;
	uint8_t has_option = FALSE;
	int opt;
	struct ynic_card card[MAX_FPGA_ADAPTER] = {0};
	u32 addr,addr1;
	struct option long_options[] = {
		{"help",		no_argument,	   0, 'h'},
		{"version",		no_argument,	   0, 'V'},
		{"card",		required_argument, 0, 'c'},
		{"program",		required_argument, 0, 'p'},
		{"backup",		required_argument, 0, 'b'},
		{"erase",		required_argument, 0, 'e'},
		{"set",			required_argument, 0, 's'},
		{"serial",		required_argument, 0, 'n'},
		{"read",		no_argument,	   0, 'r'},
		{"adapter",		required_argument, 0, 'a'},
		{"interface",	required_argument, 0, 'i'},
		{"verbose",		no_argument,	   0, 'v'},
		{"jump",		required_argument, 0, 'j'},
		{"sync",		no_argument,	   0, 'y'},
		{"fec",			required_argument, 0, 'f'},
		{"auto",		required_argument, 0, 'u'},
		{"query",		no_argument,	   0, 'q'},
		{0, 0, 0, 0}  // 结构体结束标志
	};
	int pdf;         //ynic_get_sys_info失败返回-1,用int才能被pdf > 0拦住
	uint32_t fec;
	uint32_t uflag;


	if (argc < 2) {
		usage();
		return XST_FAILURE;
	}
	//for(int i=0; i < argc; i++) {
	//	printf("argv[%d]=%s  ",i, argv[i]);
	//}
	//printf("\n");


	/* 帮助和版本不需要网卡，先处理掉：没装驱动时也能看用法 */
	if (argc == 2 && (!strcmp(argv[1], "-h") || !strcmp(argv[1], "--help"))) {
		usage();
		return XST_SUCCESS;
	}
	if (argc == 2 && (!strcmp(argv[1], "-V") || !strcmp(argv[1], "--version"))) {
		printf("ynictrl %s (%s %s)\n", VERSION, __TIME__, __DATE__);
		return XST_SUCCESS;
	}

	fd_user = open(IMG_DEV, O_RDWR | O_SYNC);
	if (fd_user < 0)
	{
		printf("Can't open %s.\n", IMG_DEV);
		return XST_FAILURE;
	}

	// 设置支持的选项
	while ((opt = getopt_long(argc, argv, "hqVvryp:b:e:s:c:a:i:n:j:f:u:", long_options, NULL)) != -1) {
		has_option = TRUE;
		switch (opt) {
			case 'h':
				usage();
				break;
			case 'q':
				ret = ynic_get_sys_info(CARD_FALSE_ID);
				if(ret < 0) {
					ret = XST_FAILURE;
					goto quit_pro;
				}
				ret = XST_SUCCESS;
				break;
			case 'V':
				printf("ynictrl %s (%s %s)\n", VERSION, __TIME__, __DATE__);
				break;
			case 'v':
				verbose = 1;
				break;
			case 'c': {
				int model = ynic_card_model_of(optarg);

				if(model == MODEL_MIN) {
					printf("card model error: %s, supported models are %s and %s\n",
						optarg, ynic_card_types[0].type, ynic_card_types[1].type);
					ret = XST_FAILURE;
					goto quit_pro;
				}
				flag = model;
				if(verbose)
					printf("-c-flag=%d\n", flag);
				break;
			}
			case 'a':
				ret = ynic_param_valid(optarg);
				if(ret == XST_FAILURE) {
					printf("Parameter -a Invalid!\n");
					goto quit_pro;
				}
				if((atoi(optarg)) < 0 || (atoi(optarg) >= MAX_PORT_PER_ADP)) {
					printf("Parameter -a Invalid!\n");
					ret = XST_FAILURE;
					goto quit_pro;
				}
				adapter = CARD_ADAPTER_FLAG | atoi(optarg);
				pdf = ynic_get_sys_info(adapter);
				if(verbose)
					printf("adapter=0x%08x,pdf=0x%08x\n",adapter,pdf);
				if(pdf > 0) {
					ret = ioctl(fd_user, IOCTL_SET_NET_ID, &pdf);
					if(ret < 0) {
						perror("ioctl failed\n");
						ret = XST_FAILURE;
						goto quit_pro;
					}
					
				} else {
					printf("Parameter -a get bus error!\n");
					ret = XST_FAILURE;
					goto quit_pro;
				}
				
				break;
			case 'i':
				ret = ynic_param_valid(optarg);
				if(ret == XST_FAILURE) {
					printf("Parameter -i Invalid!\n");
					goto quit_pro;
				}
				if((atoi(optarg)) < 0 || (atoi(optarg) >= MAX_FPGA_ADAPTER)) {
					printf("Parameter -i Invalid!\n");
					ret = XST_FAILURE;
					goto quit_pro;
				}
				interface = atoi(optarg);
				if(verbose)
					printf("interface=%d\n",interface);
				break;
			case 'r':

				addr = YNIC_IMG_SECTOR_ADDR;

				ret = ynic_read_mac(flag, addr, interface, card);
				if(ret != XST_SUCCESS) {
					ret = XST_FAILURE;
					goto quit_pro;
				}
				if(verbose) {
					test_ynic_highaddr();

				}
				break;
			case 'p':
				/* 文件名里带哪款卡的型号就按哪款处理；没显式 -c 时顺带选中该型号 */
				if(ynic_card_type_in_name(optarg)) {
					if(!card_opt_given)
						flag = ynic_card_model_of(ynic_card_type_in_name(optarg));
					addr = YNIC_HW_RELEASE1_ADDR;
				} else if(isdigit(optarg[0])) {
					if(argv[optind] != NULL && ynic_card_type_in_name(argv[optind])) {
						if(atoi(optarg) == 1) {
							hw_firmware = 1;
							addr = YNIC_HW_RELEASE1_ADDR;
						} else if(atoi(optarg) == 2) {
							hw_firmware = 2;
							addr = YNIC_HW_RELEASE2_ADDR;
						} else if(atoi(optarg) == 3) {
							hw_firmware = 3;
							addr = YNIC_HW_RELEASE3_ADDR;
						} else if(atoi(optarg) == 4) {
							hw_firmware = 4;
							addr = YNIC_HW_RELEASE4_ADDR;
						} else {
							printf("Parameter -p %s Invalid!\n",optarg);
							ret = XST_FAILURE;
							goto quit_pro;
						}
					} else {
						printf("Parameter -p Invalid,missing upgrade file\n");
						ret = XST_FAILURE;
						goto quit_pro;
					}
				} else {
					printf("Parameter -p %s Invalid!\n",optarg);
					ret = XST_FAILURE;
					goto quit_pro;
				}
			
				if(verbose)
					printf("optarg=%s,optind=%d,argv[optind]=%s\n", optarg, optind, argv[optind]);
				if(ynic_card_type_in_name(optarg)) {
					ret = ynic_program_update(flag, 'p', optarg, addr);
				} else {
					if(!card_opt_given && argv[optind] != NULL)
						flag = ynic_card_model_of(ynic_card_type_in_name(argv[optind]));
					ret = ynic_program_update(flag, 'p', argv[optind], addr);
				}
				if(ret != XST_SUCCESS) {
					ret = XST_FAILURE;
					goto quit_pro;
				}
				break;
			case 'b':

				addr = YNIC_HW_BASE_ADDR;

				ret = ynic_program_update(flag, 'b', optarg, addr);
				if(ret != XST_SUCCESS) {
					ret = XST_FAILURE;
					goto quit_pro;
				}
				break;
			case 'e':
				
				if(argv[optind] != NULL) {
					printf("argv[bind]=%s\n",argv[optind]);
					ret = XST_FAILURE;
					goto quit_pro;
				}
				ret = ynic_erase_flash(flag, optarg);
				if(ret != XST_SUCCESS) {
					ret = XST_FAILURE;
					goto quit_pro;
				}
				break;
			case 's':
				
				addr = YNIC_IMG_SECTOR_ADDR;
			
				ret = ynic_write_mac(flag, addr, MAC_ADDR_LENGTH, interface, optarg);
				if(ret != XST_SUCCESS) {
					ret = XST_FAILURE;
					goto quit_pro;
				}
				break;
			case 'n':
				
				addr = YNIC_IMG_SECTOR_ADDR;
			
				ret = ynic_write_sernum(flag, addr, MAC_ADDR_LENGTH, optarg);
				if(ret != XST_SUCCESS) {
					ret = XST_FAILURE;
					goto quit_pro;
				}
				break;
			case 'j':
				
				ret = ynic_param_valid(optarg);
				if(ret == XST_FAILURE) {
					printf("Parameter -j Invalid!\n");
					goto quit_pro;
				}
				if((atoi(optarg)) <= 0 || (atoi(optarg) > YNIC_HW_IMAGE_NUM)) {
					printf("Parameter -j Invalid!\n");
					ret = XST_FAILURE;
					goto quit_pro;
				}
				addr = YNIC_HW_JUMPTABLE_ADDR;
				addr1 = YNIC_IMG_SECTOR_ADDR;
			
				if(verbose)
					printf("jump=%d\n", atoi(optarg));
				ret = ynic_write_bootinfo(flag, addr, addr1, atoi(optarg));
				if(ret != XST_SUCCESS) {
					ret = XST_FAILURE;
					goto quit_pro;
				}
				break;
			case 'y':
				ret = ynic_sync_clocks();
				if(ret != XST_SUCCESS) {
					ret = XST_FAILURE;
					goto quit_pro;
				}
				break;
			case 'f':
				
				if(adapter == CARD_FALSE_ID) {
					printf("Parameter -a Missing!\n");
					ret = XST_FAILURE;
					goto quit_pro;
				}
				if(interface == CARD_FALSE_ID) {
					printf("Parameter -i Missing!\n");
					ret = XST_FAILURE;
					goto quit_pro;
				}
				if(interface >= 2) {
					printf("Parameter -i out of range!\n");
					ret = XST_FAILURE;
					goto quit_pro;
				}

				addr = YNIC_IMG_SECTOR_ADDR;
			
				if(strncmp(optarg,CARD_FEC_ENABLE,strlen(CARD_FEC_ENABLE)) == 0) {
					fec = 1;
				} else if(strncmp(optarg,CARD_FEC_DISABLE,strlen(CARD_FEC_DISABLE)) == 0) {
					fec = 0;
				} else {
					printf("Parameter -f Invalid!\n");
					ret = XST_FAILURE;
					goto quit_pro;
				}
				fec |= (interface << 8);
				ret = ynic_set_fec(fec);
				if(ret != XST_SUCCESS) {
					ret = XST_FAILURE;
					goto quit_pro;
				}
				break;
			case 'u':
				
				if(adapter == CARD_FALSE_ID) {
					printf("Parameter -a Missing!\n");
					ret = XST_FAILURE;
					goto quit_pro;
				}
				if(interface == CARD_FALSE_ID) {
					printf("Parameter -i Missing!\n");
					ret = XST_FAILURE;
					goto quit_pro;
				}
				if(strncmp(optarg,CARD_FEC_ENABLE,strlen(CARD_FEC_ENABLE)) == 0) {
					uflag = 1;
				} else if(strncmp(optarg,CARD_FEC_DISABLE,strlen(CARD_FEC_DISABLE)) == 0) {
					uflag = 0;
				} else {
					printf("Parameter -u Invalid!\n");
					ret = XST_FAILURE;
					goto quit_pro;
				}
				uflag |= (interface << 8);
				ret = ynic_set_up(uflag);
				if(ret != XST_SUCCESS) {
					ret = XST_FAILURE;
					goto quit_pro;
				}
				break;
			case '?':
			case ':':
			default:
				break;
		}
	}
	if(!has_option) {
		printf("no option input\n");
		ret = XST_FAILURE;
		goto quit_pro;
	}

quit_pro:
	if(fd_user > 0) {
		close(fd_user);
	}

	return ret;
}

