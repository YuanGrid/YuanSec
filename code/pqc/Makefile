# code/pqc — yuanpqc provider（ML-KEM，后端：FPGA 引擎 /dev/yuanpqc 或软件设备模拟器）
#   make             编译 yuanpqc.so 和测试程序（先在 code/github 编好铜锁）
#   make check       模拟器 ACVP 向量 + provider 测试 + TLS 握手测试
#   make install     装到 $(PREFIX)/yuanpqc/lib/ossl-modules/yuanpqc.so（test/pqc_baseline 的 fpga 场景用这个路径）
#   make clean
# 变量：PREFIX（默认 output/github/install）、TONGSUO（默认 $(PREFIX)/tongsuo）、BUILDDIR（默认 output/pqc）、
#       ACVP（NIST ACVP JSON 目录，默认 code/github/ACVP-Server/gen-val/json-files）

TOP      := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/../..)
SRC      := $(TOP)/code/pqc
PREFIX   ?= $(TOP)/output/github/install
TONGSUO  ?= $(PREFIX)/tongsuo
BUILDDIR ?= $(TOP)/output/pqc
ACVP     ?= $(TOP)/code/github/ACVP-Server/gen-val/json-files

CC       ?= gcc
CFLAGS   ?= -O2 -g
WARNINGS := -Wall -Wextra -Wshadow -Wformat=2 -Wstrict-prototypes -Wmissing-prototypes -Wno-unused-parameter
HARDEN   := -fstack-protector-strong -D_FORTIFY_SOURCE=2 -fPIC
INCLUDES := -I$(SRC)/include -I$(SRC)/simulator -I$(SRC)/provider -I$(TONGSUO)/include
LIBCRYPTO := -L$(TONGSUO)/lib -Wl,-rpath,$(TONGSUO)/lib -lcrypto

SIMULATOR := sponge_function polynomial_ring lattice_encapsulation device_simulator
PROVIDER  := provider_entry key_management key_encapsulation device_backend
SIM_OBJS  := $(SIMULATOR:%=$(BUILDDIR)/obj/%.o)
PROV_OBJS := $(PROVIDER:%=$(BUILDDIR)/obj/%.o)
HEADERS   := $(wildcard $(SRC)/include/*.h $(SRC)/simulator/*.h $(SRC)/provider/*.h)

MODULE    := $(BUILDDIR)/yuanpqc.so
VECTORS   := $(BUILDDIR)/ml_kem_vectors.txt
TESTS     := $(BUILDDIR)/vector_check $(BUILDDIR)/provider_check $(BUILDDIR)/engine_check

all: $(MODULE) $(TESTS)

$(TONGSUO)/include/openssl/core.h:
	@echo "找不到铜锁：$(TONGSUO)。先在 code/github 运行 make（或指定 TONGSUO=...）" >&2; exit 1

$(BUILDDIR)/obj/%.o: $(SRC)/simulator/%.c $(HEADERS)
	@mkdir -p $(@D)
	$(CC) $(CFLAGS) $(WARNINGS) $(HARDEN) $(INCLUDES) -c -o $@ $<

$(BUILDDIR)/obj/%.o: $(SRC)/provider/%.c $(HEADERS) $(TONGSUO)/include/openssl/core.h
	@mkdir -p $(@D)
	$(CC) $(CFLAGS) $(WARNINGS) $(HARDEN) $(INCLUDES) -c -o $@ $<

$(MODULE): $(PROV_OBJS) $(SIM_OBJS) $(SRC)/provider/symbol_export.map
	$(CC) $(CFLAGS) -shared -o $@ $(PROV_OBJS) $(SIM_OBJS) -Wl,--version-script=$(SRC)/provider/symbol_export.map \
	    -Wl,-z,defs -Wl,-z,relro -Wl,-z,now $(LIBCRYPTO)

$(BUILDDIR)/vector_check: $(SRC)/tests/vector_check.c $(SIM_OBJS) $(HEADERS)
	$(CC) $(CFLAGS) $(WARNINGS) $(INCLUDES) -o $@ $< $(SIM_OBJS)

$(BUILDDIR)/provider_check: $(SRC)/tests/provider_check.c $(HEADERS) $(TONGSUO)/include/openssl/core.h
	@mkdir -p $(@D)
	$(CC) $(CFLAGS) $(WARNINGS) $(INCLUDES) -o $@ $< $(LIBCRYPTO) -lpthread

$(BUILDDIR)/engine_check: $(SRC)/tests/engine_check.c $(HEADERS)
	@mkdir -p $(@D)
	$(CC) $(CFLAGS) $(WARNINGS) $(INCLUDES) -o $@ $<

$(VECTORS): $(SRC)/tests/vector_convert.py
	@mkdir -p $(@D)
	python3 -I $< $(ACVP) > $@.tmp && mv $@.tmp $@

check: $(MODULE) $(TESTS) $(VECTORS)
	$(BUILDDIR)/vector_check $(VECTORS)
	$(BUILDDIR)/provider_check $(VECTORS) $(BUILDDIR)
	TONGSUO=$(TONGSUO) PREFIX=$(PREFIX) BUILDDIR=$(BUILDDIR) $(SRC)/tests/handshake_check.sh

install: $(MODULE)
	install -D -m 0755 $(MODULE) $(PREFIX)/yuanpqc/lib/ossl-modules/yuanpqc.so

clean:
	rm -rf $(BUILDDIR)

.PHONY: all check install clean
