# code/pqc — yuanpqc provider（ML-KEM，后端：FPGA 引擎 /dev/yuanpqc 或软件设备模拟器）
#   make             编译 yuanpqc.so 和测试程序（先在 code/github 编好铜锁）
#   make check       模拟器 ACVP 向量和国密标准示例 + 国密和铜锁交叉比对（各 1 万条，产出 RTL 向量）+ provider 测试 + TLS 握手测试
#   make 产物里的 lanes_check 需要上板跑（/dev/yuannic + BAR2），不在 check 里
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

SIMULATOR := sponge_function polynomial_ring lattice_encapsulation lattice_arithmetic lattice_signature \
             message_digest block_cipher cipher_modes elliptic_curve device_simulator
PROVIDER  := provider_entry key_management key_encapsulation device_backend provider_async \
             ml_dsa_key_management ml_dsa_signature \
             sm2_key_management sm2_signature sm2_asym_cipher sm4_cipher
RING      := ring_library fake_device
SIM_OBJS  := $(SIMULATOR:%=$(BUILDDIR)/obj/%.o)
PROV_OBJS := $(PROVIDER:%=$(BUILDDIR)/obj/%.o)
RING_OBJS := $(RING:%=$(BUILDDIR)/obj/ring/%.o)
HEADERS   := $(wildcard $(SRC)/include/*.h $(SRC)/simulator/*.h $(SRC)/provider/*.h)
RING_HDRS := $(wildcard $(SRC)/ring/*.h)

MODULE    := $(BUILDDIR)/yuanpqc.so
VECTORS   := $(BUILDDIR)/ml_kem_vectors.txt
TESTS     := $(BUILDDIR)/vector_check $(BUILDDIR)/provider_check $(BUILDDIR)/engine_check \
             $(BUILDDIR)/lanes_check $(BUILDDIR)/cross_check $(BUILDDIR)/ring_check \
             $(BUILDDIR)/async_check

all: $(MODULE) $(TESTS)

$(TONGSUO)/include/openssl/core.h:
	@echo "找不到铜锁：$(TONGSUO)。先在 code/github 运行 make（或指定 TONGSUO=...）" >&2; exit 1

# 用户态环库（S1-5）：不依赖铜锁，单独编 / 单独测
$(BUILDDIR)/obj/ring/%.o: $(SRC)/ring/%.c $(HEADERS) $(RING_HDRS)
	@mkdir -p $(@D)
	$(CC) $(CFLAGS) $(WARNINGS) $(HARDEN) $(INCLUDES) -I$(SRC)/ring -c -o $@ $<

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

# 国密参考模型和铜锁随机交叉比对；make check 时顺带把 RTL 用的请求 / 响应向量写到 $(BUILDDIR)/vectors/
$(BUILDDIR)/cross_check: $(SRC)/tests/cross_check.c $(SIM_OBJS) $(HEADERS) $(TONGSUO)/include/openssl/core.h
	$(CC) $(CFLAGS) $(WARNINGS) $(INCLUDES) -o $@ $< $(SIM_OBJS) $(LIBCRYPTO)

$(BUILDDIR)/provider_check: $(SRC)/tests/provider_check.c $(HEADERS) $(TONGSUO)/include/openssl/core.h
	@mkdir -p $(@D)
	$(CC) $(CFLAGS) $(WARNINGS) $(INCLUDES) -o $@ $< $(LIBCRYPTO) -lpthread

# S2-P6：provider 异步（ASYNC job）测试，经 EVP + ASYNC_start_job，用模拟器后端的人为时延验证
$(BUILDDIR)/async_check: $(SRC)/tests/async_check.c $(HEADERS) $(TONGSUO)/include/openssl/async.h
	@mkdir -p $(@D)
	$(CC) $(CFLAGS) $(WARNINGS) $(INCLUDES) -o $@ $< $(LIBCRYPTO) -lpthread

# S1-6：提交路径基准。无卡时用软件模拟器（device_simulate）跑通并给对照数字，所以要链 SIM_OBJS；
# 环后端要环库 + 假设备（fake_device），-B fake 时在进程内跑，不需要卡
$(BUILDDIR)/engine_check: $(SRC)/tests/engine_check.c $(SIM_OBJS) $(RING_OBJS) $(HEADERS) $(RING_HDRS)
	@mkdir -p $(@D)
	$(CC) $(CFLAGS) $(WARNINGS) $(INCLUDES) -I$(SRC)/ring -o $@ $< $(SIM_OBJS) $(RING_OBJS) -lpthread

# 多 lane 并行测试：不开 /dev/yuanpqc，直接 mmap /dev/yuannic 的 BAR2，多个线程各占一个 lane
$(BUILDDIR)/lanes_check: $(SRC)/tests/lanes_check.c $(HEADERS)
	@mkdir -p $(@D)
	$(CC) $(CFLAGS) $(WARNINGS) $(INCLUDES) -o $@ $< -lpthread

# 环库单元测试：软件假设备，不需要卡、不需要铜锁；-d /dev/yuanpqc 才是真设备冒烟
$(BUILDDIR)/ring_check: $(SRC)/tests/ring_check.c $(RING_OBJS) $(HEADERS) $(RING_HDRS)
	@mkdir -p $(@D)
	$(CC) $(CFLAGS) $(WARNINGS) $(INCLUDES) -I$(SRC)/ring -o $@ $< $(RING_OBJS)

# 只编 engine_check：链模拟器，不依赖铜锁。BUILDDIR 默认是绝对路径，
# 直接 make $(BUILDDIR)/engine_check 要写全路径，所以给个短目标。
engine-check: $(BUILDDIR)/engine_check

$(VECTORS): $(SRC)/tests/vector_convert.py
	@mkdir -p $(@D)
	python3 -I $< $(ACVP) > $@.tmp && mv $@.tmp $@

check: $(MODULE) $(TESTS) $(VECTORS)
	$(BUILDDIR)/ring_check
	$(BUILDDIR)/vector_check $(VECTORS)
	@mkdir -p $(BUILDDIR)/vectors
	$(BUILDDIR)/cross_check -o $(BUILDDIR)/vectors
	$(BUILDDIR)/provider_check $(VECTORS) $(BUILDDIR)
	$(BUILDDIR)/async_check $(BUILDDIR)
	TONGSUO=$(TONGSUO) PREFIX=$(PREFIX) BUILDDIR=$(BUILDDIR) $(SRC)/tests/handshake_check.sh

install: $(MODULE)
	install -D -m 0755 $(MODULE) $(PREFIX)/yuanpqc/lib/ossl-modules/yuanpqc.so

clean:
	rm -rf $(BUILDDIR)

.PHONY: all check install clean engine-check
