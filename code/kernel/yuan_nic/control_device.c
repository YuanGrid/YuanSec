// SPDX-License-Identifier: GPL-2.0
/*
 * Copyright (c) 2026 苏州垣易科技有限公司 (YuanGrid)
 *
 * control_device.c - 控制字符设备 /dev/yuannic（与网卡驱动合并在 yuannic.ko 中，由 driver_main.c 初始化）
 *   - mmap：把选中网卡的 BAR2 映射给用户态（ynictrl 用来读写 flash 升级接口）
 *   - ioctl：IOCTL_SET_NET_ID / IOCTL_SET_NET_INFO / IOCTL_SET_CLOCK / IOCTL_SET_FEC / IOCTL_SET_UP
 * 2026-12-06 FPGA 删除测试仪后，原来的发包流配置、收包统计、过滤规则、RoCE/PFC 统计等 ioctl 子命令一并删除。
 */
#include <linux/version.h>
#include <linux/module.h>
#include <linux/compat.h>
#include <asm/tlbflush.h>
#include <linux/fs.h>
#include <linux/uaccess.h>
#include <linux/miscdevice.h>
#include <linux/cdev.h>
#include <linux/syscalls.h>
#include <linux/pci.h>
#include <linux/pci_regs.h>
#include <linux/kernel.h>
#include <linux/mod_devicetable.h>
#include <linux/netdevice.h>
#include <linux/etherdevice.h>
#include <linux/rtnetlink.h>
#include <linux/spinlock.h>
#include <linux/bitmap.h>
#include <linux/slab.h>
#include <linux/string.h>
#include <linux/ktime.h>
#include <linux/time64.h>
#include <linux/bitfield.h>
#include <linux/delay.h>
#include <asm/uaccess.h>
#if LINUX_VERSION_CODE >= KERNEL_VERSION(2, 6, 26)
#include <linux/nsproxy.h>
#endif

#include <linux/in.h>
#include <linux/poll.h>
#include <linux/inet.h>

#include <asm/byteorder.h>
#include "driver_private.h"
#include "register_map.h"


#ifdef __BIG_ENDIAN
#define __BYTE_ORDER __BIG_ENDIAN
#else
#define __BYTE_ORDER __LITTLE_ENDIAN
#endif

#include "control_interface.h"

//#define DEBUG_ON

#ifdef DEBUG_ON
#define KDBG printk
#else
#define KDBG(string, args...)
#endif


#define YNIC_TOTAL_PORT_NUM                  (MAX_PORT_PER_ADP * MAX_FPGA_ADAPTER)


#define NET_VENDOR_ID                       0x10EE  /* Xilinx Corporation */
#define ALTERA_VENDOR_ID                    0x1172


/*************************system*******************************/
#define FPGA_SYS_BASE_ALTERA                0x1200000
#define FPGA_SECTOR_REG_ALTERA              0x1600000
#define FPGA_VERSION_REG                    0x0
#define FPGA_SECTOR_REG                     0xB000
#define FPGA_MAC_SIZE                       (16)
#define FPGA_SERNUM_REG                     (FPGA_SECTOR_REG + 0x80)
#define FPGA_FIRMWARE_REG                   (FPGA_SERNUM_REG + 0x10)
#define FPGA_SERNUM_REG_ALTERA              (FPGA_SECTOR_REG_ALTERA + 0x80)
#define FPGA_FIRMWARE_REG_ALTERA            (FPGA_SERNUM_REG_ALTERA + 0x10)
/*
 * flash 信息区（BAR2 0xB000 是它的镜像）里每个 release 槽位一条 YNIC_FIRMWARE_LEN 字节的版本字符串，
 * 槽位 n 在 FPGA_FIRMWARE_REG + YNIC_FIRMWARE_LEN*(n-1)，与 ynictrl 的 YNIC_FIRMWARE_ADDR 布局一致；
 * 0xB008 的低字节是 ynictrl -j 选的启动槽位（1~4，其它值按槽位 1）。
 * 2026-12-08 修：原来写成 FPGA_FIRMWARE_REG * (count-1)，槽位 2 读成槽位 1、槽位 3 读到 0x16120，槽位 4 没处理。
 */
#define YNIC_FW_SLOT_NUM                    4
#define FPGA_MODEL_REG                      0x002C
#define FPGA_LINK_REG                       0x01BC
#define FPGA_AUNE_REG                       0x003C
#define FPGA_IMAGE_REG                      0x8

#define FPGA_TIME_LOW_REG                   0x001C
#define FPGA_TIME_HIGH_REG                  0x0020
#define FPGA_TIME_SYN_ENABLE                0x0028
//one to multiple
#define FPGA_CLEAR_STATIS_REG               0x0030
#define FPGA_TEMPERATURE_REG                0x0038
#define FPGA_PORT_PF0_NUM_REG               0x0040
#define FPGA_PORT_PF1_NUM_REG               0x0044
#define FPGA_PORT_PF2_NUM_REG               0x0048
#define FPGA_PORT_PF3_NUM_REG               0x004C
#define FPGA_PORT_SPEED_REG                 0x0050
#define FPGA_RSFEC_REG                      0x107C
#define ALTERA_FPGA_LINK_REG                0x110014
/*************************system*******************************/


enum card_type {
    XILINX_10G = 0,
    XILINX_25G,
    XILINX_100G,
    ALTERA_400G,
};

enum ynic_pcie_mode {
    YNIC_PCIE4_MODE = 0,
    YNIC_PCIE5_MODE,
};

#define YNIC_PCIE5_BAR2_MAGIC               0x4e540000U

typedef struct port_name {
    u8 port_id;
    u8 adapter_id; //fpga 1分4使用id.
    u8 pf_num;     //fpga 1个pf port数量.
    u8 pcie_mode;  //pcie4/pcie5寄存器访问模式
    //u8 func_id;
    char port_bdf[16]; //0000:01:00.0; port对应的bdf.
    char port_net[20]; //网口的名字.
    void __iomem *bar; //每个网卡的bar空间地址.
    u32 speed;
    uint8_t hw_ver;    //硬件版本，取kmodel的bit3~bit0.
    enum card_type type;

} port_info;

static const struct pci_device_id ynic_card_id_table[] = {
    {PCI_DEVICE(NET_VENDOR_ID, PCI_ANY_ID) },
    {PCI_DEVICE(ALTERA_VENDOR_ID, PCI_ANY_ID) },
    {0, }
};
//MODULE_DEVICE_TABLE(pci, ynic_card_id_table);


static struct cdev cdev;
static uint16_t majorNumber;
static struct class* myClass = NULL;
static struct device* myDevice = NULL;
static struct pci_dev *net_pci_dev = NULL;
static struct port_name *kptnm = NULL;

static inline bool ynic_is_pcie5_mode(u8 pcie_mode)
{
    return pcie_mode == YNIC_PCIE5_MODE;
}

static inline u64 ynic_adjust_reg_offset(u8 pcie_mode, u64 offset)
{
    return ynic_is_pcie5_mode(pcie_mode) ? (offset << 1) : offset;
}

static inline u32 ynic_hw_read32_mode(void __iomem *bar, u8 pcie_mode, u64 offset)
{
    void __iomem *addr = bar + ynic_adjust_reg_offset(pcie_mode, offset);

    if (ynic_is_pcie5_mode(pcie_mode)) {
        /* pcie5 currently keeps 32-bit MMIO accesses; preserve the branch for future 64-bit access enablement. */
        return ioread32(addr);
    }

    return ioread32(addr);
}

static inline void ynic_hw_write32_mode(void __iomem *bar, u8 pcie_mode, u32 val, u64 offset)
{
    void __iomem *addr = bar + ynic_adjust_reg_offset(pcie_mode, offset);

    if (ynic_is_pcie5_mode(pcie_mode)) {
        /* pcie5 currently keeps 32-bit MMIO accesses; preserve the branch for future 64-bit access enablement. */
        iowrite32(val, addr);
        return;
    }

    iowrite32(val, addr);
}

static inline u8 ynic_detect_pcie_mode(void __iomem *bar)
{
    return ioread32(bar) == YNIC_PCIE5_BAR2_MAGIC ? YNIC_PCIE5_MODE : YNIC_PCIE4_MODE;
}


static int ynic_open(struct inode *inode, struct file *file)
{
    //KDBG("ntnetdrv device has been opened\n");
    file->private_data = NULL;
    return 0;
}

static int ynic_close(struct inode *inode, struct file *file)
{
    return 0;
}

/*
 * 根据网卡名称获取当前pci设备的pci_dev
 */
static int ynic_get_sys_pcidev(uint32_t count)
{
    struct pci_dev *dev;
    uint32_t domain;
    uint32_t bus;
    uint32_t devfn;

    domain = (count >> 24) & 0xff;
    bus  = (count >> 16) & 0xff;
    devfn = PCI_DEVFN(((count >> 8) & 0xff),(count & 0xff));

    dev = pci_get_domain_bus_and_slot(domain, bus, devfn);
    if(!dev) {
        printk(KERN_ERR "pci device %08x not found.\n", count);
        return -EINVAL;
    } else {
        net_pci_dev = pci_dev_get(dev);
        pci_dev_put(dev);
    }

    KDBG(KERN_INFO "found pci device :%02x:%02x:%01x\n", net_pci_dev->bus->number,  PCI_SLOT(net_pci_dev->devfn), PCI_FUNC(net_pci_dev->devfn));

    return 0;

}

/*
 * 获取adapter信息，包括fpga固件等信息
 */
static int ynic_get_sys_hw_info(uint32_t vendor_id, void __user *argp)
{
    int ret = YNIC_SUC;
    ynic_adapters *kadapt = NULL;
    ynic_sys_info *knfsys[MAX_PORT_PER_ADP] = {NULL};
    struct pci_dev *dev = NULL;
    int domain = 0;
    int num = 0;
    int prev_domain = -1;
    int prev_num = -1;
    int nic = -1;   //第n个网卡的网卡号，从0开始
    int prev_nic = -1;
    int i,j;
    int port = 0;   //每个网卡的网口号
    void __iomem *bar = NULL;
    u8 pcie_mode = YNIC_PCIE4_MODE;
    uint32_t val,val1;
    int func_id;
    uint8_t count = 0;
    const struct pci_device_id *id;


    kadapt = kmalloc(sizeof(ynic_adapters), GFP_KERNEL);
    if (!kadapt) {
        ret = YNIC_ERR;
        goto kfree_ret;
    }
    memset(kadapt, 0, sizeof(ynic_adapters));

    for(i=0;i<MAX_PORT_PER_ADP;i++) {
        knfsys[i] = kmalloc(sizeof(ynic_sys_info) * MAX_FPGA_ADAPTER, GFP_KERNEL);
        if (!knfsys[i]) {
            ret = YNIC_ERR;
            goto kfree_ret;
        }
        memset(knfsys[i], 0, sizeof(ynic_sys_info) * MAX_FPGA_ADAPTER);
        //kadapt->info[i] = knfsys;
    }

    if(copy_from_user(kadapt, argp, sizeof(ynic_adapters))) {
        ret = YNIC_ERR;
        goto kfree_ret;
    }

    for(id = ynic_card_id_table; id->vendor != 0; id++) {
        // 使用 pci_get_device 遍历所有设备
        dev = pci_get_device(id->vendor, PCI_ANY_ID, NULL);
        while (dev) {
            domain = pci_domain_nr(dev->bus);
            num = dev->bus->number; //设备总线号
            if(prev_domain != domain || prev_num != num) {
                prev_domain = domain;
                prev_num = num;
                nic++; //bus号改变，网卡数量+1
                if (nic >= MAX_FPGA_ADAPTER) {
                    pr_err("Adapter index overflow: nic=%d max=%d for %04x:%02x:%02x.%01x\n",
                           nic, MAX_FPGA_ADAPTER, pci_domain_nr(dev->bus), dev->bus->number,
                           PCI_SLOT(dev->devfn), PCI_FUNC(dev->devfn));
                    if (bar != NULL)
                        iounmap(bar);
                    ret = YNIC_ERR;
                    goto kfree_ret;
                }
                (kadapt->num)++; //bus号改变，网卡数量+1
                port = 0;

                if(bar != NULL) {
                    iounmap(bar);
                }
                bar = pci_ioremap_bar(dev, 2);
                if (!bar) {
                    pr_err("Failed to map BAR\n");
                    return -ENOMEM;
                }
                pcie_mode = ynic_detect_pcie_mode(bar);
            }
            if(WARN_ON(nic < 0)) {
                printk(KERN_ERR "Network Card bus number %d Invalid.\n", num);
                ret = YNIC_ERR;
                goto kfree_ret;
            }

            func_id = PCI_FUNC(dev->devfn);
            if (port >= MAX_PORT_PER_ADP) {
                pr_err("Port index overflow in ynic_get_sys_hw_info: nic=%d port=%d max_port=%d for %04x:%02x:%02x.%01x\n",
                       nic, port, MAX_PORT_PER_ADP, pci_domain_nr(dev->bus), dev->bus->number,
                       PCI_SLOT(dev->devfn), PCI_FUNC(dev->devfn));
                if (bar != NULL)
                    iounmap(bar);
                ret = YNIC_ERR;
                goto kfree_ret;
            }
            if(id->vendor == ALTERA_VENDOR_ID) {
                knfsys[nic][port].status = ynic_hw_read32_mode(bar, pcie_mode, ALTERA_FPGA_LINK_REG) & 0x1;
                knfsys[nic][port].mulport = ynic_hw_read32_mode(bar, pcie_mode, FPGA_PORT_PF0_NUM_REG + (func_id * 4) + FPGA_SYS_BASE_ALTERA);
                val = ynic_hw_read32_mode(bar, pcie_mode, FPGA_SECTOR_REG_ALTERA + (func_id * FPGA_MAC_SIZE));
                val1 = ynic_hw_read32_mode(bar, pcie_mode, FPGA_SECTOR_REG_ALTERA + (func_id * FPGA_MAC_SIZE) + 4);
            } else {
                knfsys[nic][port].status = ynic_hw_read32_mode(bar, pcie_mode, FPGA_LINK_REG);
                knfsys[nic][port].mulport = ynic_hw_read32_mode(bar, pcie_mode, FPGA_PORT_PF0_NUM_REG + (func_id * 4));
                val = ynic_hw_read32_mode(bar, pcie_mode, FPGA_SECTOR_REG + (func_id * FPGA_MAC_SIZE));
                val1 = ynic_hw_read32_mode(bar, pcie_mode, FPGA_SECTOR_REG + (func_id * FPGA_MAC_SIZE) + 4);
            }

            //解析所有网卡的所有网口
            snprintf(knfsys[nic][port].slot, sizeof(knfsys[nic][port].slot), "%04x:%02x:%02x.%01x", pci_domain_nr(dev->bus), dev->bus->number, PCI_SLOT(dev->devfn), PCI_FUNC(dev->devfn));
            snprintf(knfsys[nic][port].id, sizeof(knfsys[nic][port].id), "%04x", dev->device);
            snprintf(knfsys[nic][port].mac, sizeof(knfsys[nic][port].mac), "%02x:%02x:%02x:%02x:%02x:%02x",
                    (val & 0xff), ((val >> 8) & 0xff), ((val >> 16) & 0xff), ((val >> 24) & 0xff),
                    (val1 & 0xff), ((val1 >> 8) & 0xff));
            kadapt->totalport[nic] += knfsys[nic][port].mulport;

            if(prev_nic != nic) {
                prev_nic = nic;

                if(id->vendor == ALTERA_VENDOR_ID) {
                    kadapt->model[nic] = ynic_hw_read32_mode(bar, pcie_mode, FPGA_MODEL_REG + FPGA_SYS_BASE_ALTERA);
                    kadapt->version[nic] = ynic_hw_read32_mode(bar, pcie_mode, FPGA_VERSION_REG + FPGA_SYS_BASE_ALTERA);
                    kadapt->speed[nic] = ynic_hw_read32_mode(bar, pcie_mode, FPGA_PORT_SPEED_REG + FPGA_SYS_BASE_ALTERA);
                    count = ynic_hw_read32_mode(bar, pcie_mode, FPGA_SECTOR_REG_ALTERA + FPGA_IMAGE_REG);
                    for(j=0;j<YNIC_SERNUM_LEN_RU;j+=4) {

                        val = ynic_hw_read32_mode(bar, pcie_mode, FPGA_SERNUM_REG_ALTERA + j);
                        kadapt->sernum[nic][j] = val & 0xff;
                        kadapt->sernum[nic][j+1] = (val >> 8) & 0xff;
                        kadapt->sernum[nic][j+2] = (val >> 16) & 0xff;
                        kadapt->sernum[nic][j+3] = (val >> 24) & 0xff;
                    }
                    for(j=0;j<YNIC_FIRMWARE_LEN;j+=4) {

                        if(count >= 2 && count <= YNIC_FW_SLOT_NUM) {
                            val = ynic_hw_read32_mode(bar, pcie_mode, FPGA_FIRMWARE_REG_ALTERA + YNIC_FIRMWARE_LEN * (count-1) + j);
                        } else {
                            val = ynic_hw_read32_mode(bar, pcie_mode, FPGA_FIRMWARE_REG_ALTERA + j);
                        }
                        kadapt->firmware[nic][j] = val & 0xff;
                        kadapt->firmware[nic][j+1] = (val >> 8) & 0xff;
                        kadapt->firmware[nic][j+2] = (val >> 16) & 0xff;
                        kadapt->firmware[nic][j+3] = (val >> 24) & 0xff;
                    }
                } else {
                    kadapt->model[nic] = ynic_hw_read32_mode(bar, pcie_mode, FPGA_MODEL_REG);
                    kadapt->version[nic] = ynic_hw_read32_mode(bar, pcie_mode, FPGA_VERSION_REG);
                    kadapt->speed[nic] = ynic_hw_read32_mode(bar, pcie_mode, FPGA_PORT_SPEED_REG);
                    count = ynic_hw_read32_mode(bar, pcie_mode, FPGA_SECTOR_REG + FPGA_IMAGE_REG);
                    for(j=0;j<YNIC_SERNUM_LEN_RU;j+=4) {

                        val = ynic_hw_read32_mode(bar, pcie_mode, FPGA_SERNUM_REG + j);
                        kadapt->sernum[nic][j] = val & 0xff;
                        kadapt->sernum[nic][j+1] = (val >> 8) & 0xff;
                        kadapt->sernum[nic][j+2] = (val >> 16) & 0xff;
                        kadapt->sernum[nic][j+3] = (val >> 24) & 0xff;
                    }
                    for(j=0;j<YNIC_FIRMWARE_LEN;j+=4) {

                        if(count >= 2 && count <= YNIC_FW_SLOT_NUM) {
                            val = ynic_hw_read32_mode(bar, pcie_mode, FPGA_FIRMWARE_REG + YNIC_FIRMWARE_LEN * (count-1) + j);
                        } else {
                            val = ynic_hw_read32_mode(bar, pcie_mode, FPGA_FIRMWARE_REG + j);
                        }
                        kadapt->firmware[nic][j] = val & 0xff;
                        kadapt->firmware[nic][j+1] = (val >> 8) & 0xff;
                        kadapt->firmware[nic][j+2] = (val >> 16) & 0xff;
                        kadapt->firmware[nic][j+3] = (val >> 24) & 0xff;
                    }
                }
                //for(j=0;j<16;j++)
                //    pr_cont("0x%02x ",kadapt->sernum[nic][j]);
                //printk("\n");
                //printk("model=0x%08x,version=0x%08x,speed=0x%08x,totalport=%d\n",
                //        kadapt->model[nic],kadapt->version[nic],kadapt->speed[nic],kadapt->totalport[nic]);

            }
            port++;
            kadapt->pnum[nic] = port;
            //printk(KERN_INFO "ynictrl found device: %04x:%02x/%02x:%02x.%d\n",
            //       dev->vendor, dev->device, dev->bus->number, PCI_SLOT(dev->devfn), PCI_FUNC(dev->devfn));
            dev = pci_get_device(id->vendor, PCI_ANY_ID, dev); // 获取下一个同厂商的设备
        }
        dev = NULL;
    }
    if(bar != NULL)
        iounmap(bar);
    //printk("zc-hw-num=%d,slot=%s,id=%s,nic=%d,port=%d", kadapt->num, knfsys[0]->slot, knfsys[0]->id, nic, port);

    for(i=0;i<kadapt->num;i++) {

        if(!access_ok(kadapt->info[i], sizeof(ynic_sys_info) * MAX_PORT_PER_ADP)) {
            printk(KERN_ERR "Invalid addr\n");
            ret = YNIC_ERR;
            goto kfree_ret;
        }

        if (copy_to_user(kadapt->info[i], knfsys[i], sizeof(ynic_sys_info) * MAX_PORT_PER_ADP )) {
            ret = YNIC_ERR;
            goto kfree_ret;
        }
    }

    if (copy_to_user(argp, kadapt, sizeof(ynic_adapters))) {
        ret = YNIC_ERR;
        goto kfree_ret;
    }

kfree_ret:
    if (kadapt) {
        kfree(kadapt);
    }
    for(i=0;i<MAX_PORT_PER_ADP;i++) {
        if (knfsys[i]) {
            kfree(knfsys[i]);
        }
    }

    return ret;
}

/*
 * 时钟同步
 */
static inline int ynic_card_sync_clocks(void)
{
    int ret = YNIC_SUC;
    struct pci_dev *dev = NULL;
    int domain = 0;
    int num = 0;
    int prev_domain = -1;
    int prev_num = -1;
    int nic = -1;
    int nic_num = 0;
    int i;
    void __iomem **bar_array;
    u8 pcie_mode_array[MAX_FPGA_ADAPTER] = {0};
    u64 sys_base_array[MAX_FPGA_ADAPTER] = {0};
    void __iomem *bar = NULL;
    uint64_t time_ns;
    ktime_t start, end;
    s64 execution_time_ns;
    const struct pci_device_id *id;
    uint32_t val = 0;

    bar_array = kmalloc(sizeof(*bar_array) * MAX_FPGA_ADAPTER, GFP_KERNEL);
    if (!bar_array) {
        ret = YNIC_ERR;
        goto kfree_ret;
    }

    for(id = ynic_card_id_table; id->vendor != 0; id++) {
        // 使用 pci_get_device 遍历所有设备
        dev = pci_get_device(id->vendor, PCI_ANY_ID, NULL);
        while (dev) {
            domain = pci_domain_nr(dev->bus);
            num = dev->bus->number; //设备总线号
            if(prev_domain != domain || prev_num != num) {
                prev_domain = domain;
                prev_num = num;
                nic++; //bus号改变，网卡数量+1

                bar = pci_ioremap_bar(dev, 2);
                if (!bar) {
                    pr_err("Failed to map BAR\n");
                    return -ENOMEM;
                }

                bar_array[nic] = bar;
                pcie_mode_array[nic] = ynic_detect_pcie_mode(bar);
                if(id->vendor == ALTERA_VENDOR_ID)
                    sys_base_array[nic] = FPGA_SYS_BASE_ALTERA;
                else
                    sys_base_array[nic] = 0;
            }

            //printk(KERN_INFO "ynictrl found device: %04x:%02x/%02x:%02x.%d\n",
            //       dev->vendor, dev->device, dev->bus->number, PCI_SLOT(dev->devfn), PCI_FUNC(dev->devfn));
            dev = pci_get_device(id->vendor, PCI_ANY_ID, dev); // 获取下一个同厂商的设备
        }
    }

    nic_num = nic + 1;
    time_ns = ktime_get_real_ns();
    for(i=0;i<nic_num;i++) {
        ynic_hw_write32_mode(bar_array[i], pcie_mode_array[i], (time_ns & 0xffffffff), sys_base_array[i] + FPGA_TIME_LOW_REG);
        ynic_hw_write32_mode(bar_array[i], pcie_mode_array[i], ((time_ns >> 32) & 0xffffffff), sys_base_array[i] + FPGA_TIME_HIGH_REG);
        //iowrite32(1, (bar_array[i] + FPGA_TIME_SYN_ENABLE));
    }

    start = ktime_get(); // 获取当前内核时间
    for(i=0;i<nic_num;i++) {
        ynic_hw_write32_mode(bar_array[i], pcie_mode_array[i], (i << 8) | 0x1, sys_base_array[i] + FPGA_TIME_SYN_ENABLE);
        //ioread32((bar_array[i] + FPGA_TIME_SYN_ENABLE));
    }
    //2card:2.5us
    end = ktime_get(); // 获取命令执行后的内核时间
    execution_time_ns = ktime_to_ns(ktime_sub(end, start)); // 计算执行时间（纳秒）
    printk(KERN_INFO "sync clock: %lld nsecs\n", execution_time_ns);

    for(i=0;i<nic_num;i++) {
        val = ynic_hw_read32_mode(bar_array[i], pcie_mode_array[i], sys_base_array[i] + FPGA_TIME_SYN_ENABLE);
        val &= ~BIT(0);
        ynic_hw_write32_mode(bar_array[i], pcie_mode_array[i], val, sys_base_array[i] + FPGA_TIME_SYN_ENABLE);
    }

    for(i=0;i<nic_num;i++) {
        iounmap(bar_array[i]);
    }
    //__flush_tlb_all();


kfree_ret:
    if (bar_array) {
        kfree(bar_array);
    }

    return ret;
}

static int ynic_card_set_fec(uint32_t port_flag)
{
    int ret = YNIC_SUC;
    struct pci_dev *dev;
    void __iomem *bar;
    u8 pcie_mode;
    uint32_t val;
    uint8_t port,flag;
    uint32_t kspd = 0;

    if(net_pci_dev) {
        dev = net_pci_dev;
    } else {
        printk(KERN_ERR "Network Card not exist!!!\n");
        return -ENODEV;
    }

    bar = pci_ioremap_bar(dev, 2);
    if (!bar) {
        pci_dev_put(dev);
        pr_err("Failed to map BAR\n");
        return -ENOMEM;
    }
    pcie_mode = ynic_detect_pcie_mode(bar);

    if(net_pci_dev->vendor == ALTERA_VENDOR_ID) {
        printk(KERN_ERR "ALTERA Card mode not support fec!!!\n");
        return YNIC_ERR;
    } else {
        kspd = ynic_hw_read32_mode(bar, pcie_mode, FPGA_PORT_SPEED_REG);
    }
    if((kspd != YNIC_LINK_SPEED_100G) && (kspd != YNIC_LINK_SPEED_200G)) {
        printk(KERN_ERR "Network Card mode not support fec!!!\n");
        return YNIC_ERR;
    }
    port = (port_flag >> 8) & 0xff;
    flag = port_flag & 0xff;
    if(flag) {
        val = ynic_hw_read32_mode(bar, pcie_mode, CMAC_SUBSYSTEM_OFFSET(port) + FPGA_RSFEC_REG);
        val |= 0x3;
        ynic_hw_write32_mode(bar, pcie_mode, val, CMAC_SUBSYSTEM_OFFSET(port) + FPGA_RSFEC_REG);
    } else {
        val = ynic_hw_read32_mode(bar, pcie_mode, CMAC_SUBSYSTEM_OFFSET(port) + FPGA_RSFEC_REG);
        val &= 0xc;
        ynic_hw_write32_mode(bar, pcie_mode, val, CMAC_SUBSYSTEM_OFFSET(port) + FPGA_RSFEC_REG);
    }
    KDBG("port %d set fec flag=%d\n",port, flag);

    iounmap(bar);

    return ret;

}

static int ynic_card_set_up(uint32_t port_flag)
{
    int ret = YNIC_SUC;
    struct pci_dev *dev;
    void __iomem *bar;
    u8 pcie_mode;
    uint8_t port,flag;
    uint32_t asta;

    if(net_pci_dev) {
        dev = net_pci_dev;
    } else {
        printk(KERN_ERR "Network Card not exist!!!\n");
        return -ENODEV;
    }

    bar = pci_ioremap_bar(dev, 2);
    if (!bar) {
        pci_dev_put(dev);
        pr_err("Failed to map BAR\n");
        return -ENOMEM;
    }
    pcie_mode = ynic_detect_pcie_mode(bar);

    port = (port_flag >> 8) & 0xff;
    flag = port_flag & 0xff;
    if(net_pci_dev->vendor == ALTERA_VENDOR_ID) {
        pr_warn_once("ALTERA Card: Auto-negotiation not supported, ignoring\n");
        iounmap(bar);
        return YNIC_SUC;
    } else {

        asta = ynic_hw_read32_mode(bar, pcie_mode, FPGA_AUNE_REG);
    }
    if(flag) {
        asta |= (1 << port);
    } else {
        asta &= ~(1 << port);
    }
    ynic_hw_write32_mode(bar, pcie_mode, asta, FPGA_AUNE_REG);

    KDBG("port %d Auto-negotiation=%d\n", port, flag);

    iounmap(bar);

    return ret;

}

static int ynic_ioctl_handler(struct file *file, unsigned int cmd, void __user *argp)
{
    int ret = 0;
    uint32_t kpdf;
    uint32_t kfec;
    uint32_t kflag;

    if (cmd == IOCTL_SET_NET_ID) {
        if (copy_from_user(&kpdf, argp, sizeof(uint32_t))) {
            printk("Copy net by ioctl from user space failed\n");
            return -EFAULT;
        }
        KDBG("net pdf=%x\n",kpdf);
        ret = ynic_get_sys_pcidev(kpdf);
        if(ret) {
            return -EFAULT;
        }
        goto suc_exit;
    } else if(cmd == IOCTL_SET_NET_INFO) {

        ret = ynic_get_sys_hw_info(NET_VENDOR_ID, argp);
        if(ret) {
            return -EFAULT;
        }
        goto suc_exit;
    } else if(cmd == IOCTL_SET_CLOCK) {

        ret = ynic_card_sync_clocks();
        if(ret) {
            return -EFAULT;
        }
        goto suc_exit;
    } else if(cmd == IOCTL_SET_FEC) {

        if (copy_from_user(&kfec, argp, sizeof(uint32_t))) {
            printk("Copy net by ioctl from user space failed\n");
            return -EFAULT;
        }
        ret = ynic_card_set_fec(kfec);
        if(ret) {
            return -EFAULT;
        }
        goto suc_exit;
    } else if(cmd == IOCTL_SET_UP) {

        if (copy_from_user(&kflag, argp, sizeof(uint32_t))) {
            printk("Copy net by ioctl from user space failed\n");
            return -EFAULT;
        }
        ret = ynic_card_set_up(kflag);
        if(ret) {
            return -EFAULT;
        }
        goto suc_exit;
    } else {
        printk("%s: invalid ioctl command 0x%x\n", YNIC_SYS_NET_NAME, cmd);
        return -EINVAL;
    }
suc_exit:

    return ret;
}

#if LINUX_VERSION_CODE >= KERNEL_VERSION(2, 6, 36)
static long ynic_ioctl(struct file *file, unsigned int cmd, unsigned long arg)
#else
static int ynic_ioctl(struct inode *inode, struct file *file, unsigned int cmd, unsigned long arg)
#endif
{
    return ynic_ioctl_handler(file, cmd, (void __user *)arg);
}

#ifdef CONFIG_COMPAT
#if (LINUX_VERSION_CODE < KERNEL_VERSION(2, 6, 11))
static int ynic_compat_ioctl(unsigned int fd, unsigned int cmd,
                                                     unsigned long arg, struct file *file)
#else
static long ynic_compat_ioctl(struct file *file,
                                                        unsigned int cmd, unsigned long arg)
#endif
{
    return ynic_ioctl_handler(file, cmd, compat_ptr(arg));
}
#endif

/* maps the PCIe BAR into user space for memory-like access using mmap() */
static int ynic_bridge_mmap(struct file *file, struct vm_area_struct *vma)
{
    struct pci_dev *dev = NULL;
    unsigned long off;
    unsigned long phys;
    unsigned long vsize;
    unsigned long psize;
    int rv;


    //dev = pci_get_device(0x1172, 0x0000, NULL);
    if(net_pci_dev) {
        dev = net_pci_dev;
    } else {
        printk(KERN_ERR "Network Card not exist!!!\n");
        return -ENODEV;
    }

    off = vma->vm_pgoff << PAGE_SHIFT;
    /* BAR physical address */
    phys = pci_resource_start(dev, 2) + off;
    vsize = vma->vm_end - vma->vm_start;
    /* complete resource */
    psize = pci_resource_end(dev, 2) - pci_resource_start(dev, 2) + 1 - off;

    // printk("mmap(): priv = 0x%08lx\n", (unsigned long)priv);
    // printk("mmap(): cdev->bar = %d\n", 2);
    // printk("mmap(): pci_dev = 0x%08lx\n", (unsigned long)dev);

    // printk("off = 0x%lx\n", off);
    // printk("start = 0x%llx\n", (unsigned long long)pci_resource_start(dev, 2));
    // printk("phys = 0x%lx\n", phys);

    if (vsize > psize)
        return -EINVAL;
    /*
     * pages must not be cached as this would result in cache line sized
     * accesses to the end point
     */
    vma->vm_page_prot = pgprot_noncached(vma->vm_page_prot);
    /*
     * prevent touching the pages (byte access) for swap-in,
     * and prevent the pages from being swapped out
     */
    //vma->vm_flags |= VMEM_FLAGS;
    /* make MMIO accessible to user space */
    rv = io_remap_pfn_range(vma, vma->vm_start, phys >> PAGE_SHIFT,
            vsize, vma->vm_page_prot);
    // printk("vma=0x%p, vma->vm_start=0x%lx, phys=0x%lx, size=%lu = %d\n", vma, vma->vm_start, phys >> PAGE_SHIFT, vsize, rv);

    if (rv)
        return -EAGAIN;
    return 0;
}

static struct file_operations nt_fops =
{
    .owner = THIS_MODULE,
    .open = ynic_open,
    .release = ynic_close,
#if LINUX_VERSION_CODE >= KERNEL_VERSION(2, 6, 36)
    .unlocked_ioctl = ynic_ioctl,
#else
    .ioctl = ynic_ioctl,
#endif
#ifdef CONFIG_COMPAT
    .compat_ioctl = ynic_compat_ioctl,
#endif
    .mmap = ynic_bridge_mmap,
};

static int ynic_init_hardware(void)
{
    int ret = YNIC_SUC;
    struct pci_dev *dev = NULL;
    int domain = 0;
    int num = 0;
    int prev_domain = -1;
    int prev_num = -1;
    int port = 0;   //每个网卡的网口号
    int sysid = 0; //系统id号,不重复
    void __iomem *bar = NULL;
    u8 pcie_mode = YNIC_PCIE4_MODE;
    int func_id;
    uint16_t kmulpt = 0;
    uint32_t kspd = 0;
    uint32_t kmodel = 0;
    uint32_t mspeed = 0;
    uint32_t mhwver = 0;
    const struct pci_device_id *id;

    for(id = ynic_card_id_table; id->vendor != 0; id++) {
        // 使用 pci_get_device 遍历所有设备
        dev = pci_get_device(id->vendor, PCI_ANY_ID, NULL);
        while (dev) {
            domain = pci_domain_nr(dev->bus);
            num = dev->bus->number; //设备总线号
            if(prev_domain != domain || prev_num != num) {
                prev_domain = domain;
                prev_num = num;
                port = 0; //每个网卡port从0开始
            }

            bar = pci_ioremap_bar(dev, 2);
            if (!bar) {
                pr_err("Failed to map BAR\n");
                return -ENOMEM;
            }
            pcie_mode = ynic_detect_pcie_mode(bar);

            //网卡的网口处理
            func_id = PCI_FUNC(dev->devfn);
            if(id->vendor == ALTERA_VENDOR_ID) {
                kmulpt = ynic_hw_read32_mode(bar, pcie_mode, FPGA_PORT_PF0_NUM_REG + (func_id * 4) + FPGA_SYS_BASE_ALTERA); //每个pf分出几个port
                kspd = ynic_hw_read32_mode(bar, pcie_mode, FPGA_PORT_SPEED_REG + FPGA_SYS_BASE_ALTERA);
                kmodel = ynic_hw_read32_mode(bar, pcie_mode, FPGA_MODEL_REG + FPGA_SYS_BASE_ALTERA);
            } else {
                kmulpt = ynic_hw_read32_mode(bar, pcie_mode, FPGA_PORT_PF0_NUM_REG + (func_id * 4)); //每个pf分出几个port
                kspd = ynic_hw_read32_mode(bar, pcie_mode, FPGA_PORT_SPEED_REG);
                kmodel = ynic_hw_read32_mode(bar, pcie_mode, FPGA_MODEL_REG);
            }

            if (kmulpt == 0 || kmulpt > MAX_PORT_PER_ADP) {
                pr_err("Invalid kmulpt=%u for %04x:%02x:%02x.%01x\n",
                       kmulpt, pci_domain_nr(dev->bus), dev->bus->number,
                       PCI_SLOT(dev->devfn), PCI_FUNC(dev->devfn));
                iounmap(bar);
                return -EINVAL;
            }

            if (sysid >= YNIC_TOTAL_PORT_NUM) {
                pr_err("System port index overflow before PF init: sysid=%d max=%d for %04x:%02x:%02x.%01x\n",
                       sysid, YNIC_TOTAL_PORT_NUM, pci_domain_nr(dev->bus), dev->bus->number,
                       PCI_SLOT(dev->devfn), PCI_FUNC(dev->devfn));
                iounmap(bar);
                return -EINVAL;
            }

            mspeed = (kmodel >> 12) & 0xf;
            mhwver = kmodel & 0xf;
            snprintf(kptnm[sysid].port_bdf, sizeof(kptnm[sysid].port_bdf),
                    "%04x:%02x:%02x.%01x", pci_domain_nr(dev->bus), dev->bus->number, PCI_SLOT(dev->devfn), PCI_FUNC(dev->devfn));
            kptnm[sysid].adapter_id = port;
            kptnm[sysid].pf_num = kmulpt;
            kptnm[sysid].pcie_mode = pcie_mode;
            kptnm[sysid].port_id = sysid;
            kptnm[sysid].bar = bar;
            kptnm[sysid].speed = kspd;
            kptnm[sysid].hw_ver = mhwver;
            if(mspeed == 0) {
                kptnm[sysid].type = XILINX_10G;
            } else if(mspeed == 1) {
                kptnm[sysid].type = XILINX_25G;
            } else if(mspeed == 3) {
                kptnm[sysid].type = XILINX_100G;
            } else if(mspeed == 4) {
                kptnm[sysid].type = ALTERA_400G;
            }

            port++;
            sysid++;

            if(kmulpt > 1) {
                for(int i=1;i<kmulpt;i++) {
                    if (sysid >= YNIC_TOTAL_PORT_NUM) {
                        pr_err("System port index overflow during PF expansion: sysid=%d max=%d for %04x:%02x:%02x.%01x\n",
                               sysid, YNIC_TOTAL_PORT_NUM, pci_domain_nr(dev->bus), dev->bus->number,
                               PCI_SLOT(dev->devfn), PCI_FUNC(dev->devfn));
                        iounmap(bar);
                        return -EINVAL;
                    }
                    snprintf(kptnm[sysid].port_bdf, sizeof(kptnm[sysid].port_bdf),
                            "%04x:%02x:%02x.%01x", pci_domain_nr(dev->bus), dev->bus->number, PCI_SLOT(dev->devfn), PCI_FUNC(dev->devfn));
                    kptnm[sysid].adapter_id = port;
                    kptnm[sysid].pf_num = kmulpt;
                    kptnm[sysid].port_id = sysid;
                    kptnm[sysid].bar = bar;
                    kptnm[sysid].speed = kspd;
                    kptnm[sysid].hw_ver = mhwver;
                    if(mspeed == 0) {
                        kptnm[sysid].type = XILINX_10G;
                    } else if(mspeed == 1) {
                        kptnm[sysid].type = XILINX_25G;
                    } else if(mspeed == 3) {
                        kptnm[sysid].type = XILINX_100G;
                    } else if(mspeed == 4) {
                        kptnm[sysid].type = ALTERA_400G;
                    }

                    port++;
                    sysid++;
                }
            }
            dev = pci_get_device(id->vendor, PCI_ANY_ID, dev); // 获取下一个同厂商的设备
        }

        dev = NULL;
    }

    return ret;
}

static void ynic_clear_hardware(void)
{
    int i;
    void __iomem *bar = NULL;

    for(i=0;i<YNIC_TOTAL_PORT_NUM;i++) {
        if(kptnm[i].bar) {
            if(kptnm[i].bar != bar) {
                iounmap(kptnm[i].bar);
                bar = kptnm[i].bar;
                kptnm[i].bar = NULL;
            }
        }
    }

    if(kptnm) {
        kfree(kptnm);
    }
}

/* 由 driver_main.c 的模块初始化函数调用 */
/* crypto_device.c /dev/yuanpqc 用：拿到当前选中的网卡 pci_dev（net_pci_dev 已做 pci_dev_get，引用计数安全） */
struct pci_dev *ynic_get_pci_dev(void)
{
    return net_pci_dev;
}

int __init ynic_control_init(void)
{
    dev_t dev;
    int ret = YNIC_SUC;
    printk("ynic_netdev init\n");

    if (alloc_chrdev_region(&dev, 0, 1, YNIC_SYS_NET_NAME))
    {
        return -EFAULT;
    }
    cdev_init(&cdev, &nt_fops);
    if (cdev_add(&cdev, dev, 1))
    {
        unregister_chrdev_region(dev, 1);
        return -EFAULT;
    }

    majorNumber = MAJOR(dev);
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 4, 0)
     myClass = class_create(YNIC_CLASS_NAME);
#else
    myClass = class_create(THIS_MODULE, YNIC_CLASS_NAME);
#endif
    if (IS_ERR(myClass)) {
        unregister_chrdev(majorNumber, YNIC_SYS_NET_NAME);
        KDBG("Failed to register ynic_netdev class\n");
        return PTR_ERR(myClass);
    }
    //KDBG("The ynic_netdev class registered correctly\n");

    myDevice = device_create(myClass, NULL, MKDEV(MAJOR(dev), MINOR(dev)), NULL, YNIC_SYS_NET_NAME);
    if (IS_ERR(myDevice)) {
         class_destroy(myClass);
         unregister_chrdev(majorNumber, YNIC_SYS_NET_NAME);
         KDBG("Failed to create the ynic_netdev device\n");
         return PTR_ERR(myDevice);
    }

    // write_fpga_data();
    //KDBG("The ynic_netdev class created correctly\n");


    kptnm = kcalloc(YNIC_TOTAL_PORT_NUM, sizeof(struct port_name), GFP_KERNEL);
    if(!kptnm) {
        printk("Failed to allocate memory for kptnm\n");
        return -ENOMEM;
    }

    ret = ynic_init_hardware();
    if(ret) {
        printk(KERN_ERR "hardware init failed\n");
        return -EFAULT;
    }


    return 0;
}

/* 由 driver_main.c 的模块退出函数调用（仅在 ynic_control_init 成功后） */
void ynic_control_exit(void)
{
    printk("ynic_netdev exit\n");
    device_destroy(myClass, MKDEV(majorNumber, 0));
    class_destroy(myClass);

    cdev_del(&cdev);
    unregister_chrdev_region(cdev.dev, 1);

    pci_dev_put(net_pci_dev);
    net_pci_dev =  NULL;
    ynic_clear_hardware();
    //return;
}

