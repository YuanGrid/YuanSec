# code/kernel — 编译内核驱动 yuannic.ko
#   make                    用当前运行内核的头文件编译
#   make KDIR=/path/linux   指定内核源码树（交叉编译时再加 ARCH= CROSS_COMPILE=）
#   make install / make clean
SUBDIRS := yuan_nic

all clean install uninstall:
	@set -e; for d in $(SUBDIRS); do $(MAKE) -C $$d $@; done

.PHONY: all clean install uninstall
