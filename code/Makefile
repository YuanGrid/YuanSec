# code/ — 编译主机侧全部代码
#   make                 内核驱动(kernel) + flash 烧写工具(ynictrl)
#   make kernel          只编内核驱动；可加 KDIR=/path/linux
#   make ynictrl         只编 ynictrl；交叉编译加 CC=...
#   make pqc             yuanpqc provider（先在 code/github 编好铜锁；不在默认目标里），make -C pqc check 跑测试
#   make clean
# FPGA 工程不在这里编译，见 build/yuansec_build.sh

SUBDIRS := kernel ynictrl

all: $(SUBDIRS)

$(SUBDIRS):
	$(MAKE) -C $@

pqc:
	$(MAKE) -C pqc

clean:
	@set -e; for d in $(SUBDIRS); do $(MAKE) -C $$d clean; done
	$(MAKE) -C pqc clean

.PHONY: all clean pqc $(SUBDIRS)
