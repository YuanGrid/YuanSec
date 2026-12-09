# SPDX-License-Identifier: GPL-2.0
#
# yuannic.ko — YuanNIC-NM100-A（YN2X100GVU3PA）网卡驱动 + 控制字符设备 /dev/yuannic
# 苏州垣易科技有限公司（YuanGrid）
#
# 网卡部分基于 AMD OpenNIC driver（GPL-2.0，见 license_text.txt）。
#
# 独立编译：make [KDIR=<内核源码或头文件目录>]，默认用当前运行内核的头文件

KOBJ := yuannic

ifneq ($(KERNELRELEASE),)
# ---- kbuild ----
obj-m += $(KOBJ).o
$(KOBJ)-objs := $(patsubst $(src)/%.c,%.o,$(wildcard $(src)/*.c $(src)/queue_access/*.c))
ccflags-y := -O3 -Wall -I$(src) -I$(src)/queue_access -I$(src)/../include -I$(src)/../../pqc/include
# control_device.c 原来按 gnu99 编译
CFLAGS_control_device.o := -g -std=gnu99
else
# ---- 直接调用 ----
KVERSION ?= $(shell uname -r)
KDIR     ?= /lib/modules/$(KVERSION)/build
PWD      := $(CURDIR)

all:
	$(MAKE) -C $(KDIR) M=$(PWD) modules

with-clang:
	$(MAKE) CC=clang -C $(KDIR) M=$(PWD) modules

clean:
	$(MAKE) -C $(KDIR) M=$(PWD) clean

install:
	install -D -m 644 $(KOBJ).ko /lib/modules/$(KVERSION)/extra/$(KOBJ).ko
	depmod -a $(KVERSION)

uninstall:
	rm -f /lib/modules/$(KVERSION)/extra/$(KOBJ).ko
	depmod -a $(KVERSION)

.PHONY: all with-clang clean install uninstall
endif
