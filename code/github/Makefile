# code/github/Makefile — 一键编译本目录下的第三方源码
#
# 用法（在 code/github 下）：
#   make                全部编译安装：tongsuo nginx wrk ipsec_mb crypto_mb qat_sw（不含仿真工具）
#   make verilator      编译安装 Verilator（FPGA RTL 仿真用，不在 make 全部里，约 5 分钟）
#   make <组件>          只编某个组件（会先编它依赖的组件），如 make nginx
#   make redo-<组件>     强制重编某个组件，如 make redo-qat_sw
#   make clean          删除编译中间文件（build 目录），保留安装结果
#   make distclean      删除全部产物（build + install）
#   make list           列出各组件的安装状态
# 可覆盖的变量：
#   PREFIX=安装目录（默认 output/github/install）  BUILDDIR=编译目录（默认 output/github/build）  JOBS=并行数
#   test/pqc_baseline/build_tools.sh 用 PREFIX=test/pqc_baseline/work/install 调用本文件。
#
# 原则：
#   - 上游源码原样保存，不在 code/github 里生成任何文件：铜锁、IPsec MB、crypto_mb 用 out-of-tree 编译；
#     nginx、wrk、QAT_Engine 只能在源码目录里编译，先拷到 BUILDDIR 再编。
#   - 全部装到 PREFIX 下各自的子目录，不碰系统目录，不覆盖系统自带的 OpenSSL 3.0.2；
#     依赖铜锁的组件都用 rpath 链接 PREFIX/tongsuo/lib。
#   - 编译工具：gcc、make、patch、perl、autoconf/automake/libtool（QAT_Engine）、cmake ≥ 3.18、nasm ≥ 2.14（IPsec MB）、
#     flex、bison、libfl-dev、help2man（Verilator）。
#
# 各组件说明和导入记录见本目录 AGENTS.md；基线测试场景见 private/docs/基线测试方案.md。
# Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）

TOP      := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/../..)
SRC      := $(TOP)/code/github
OUT      ?= $(TOP)/output/github
BUILDDIR ?= $(OUT)/build
PREFIX   ?= $(OUT)/install
JOBS     ?= $(shell nproc)

# 本文件的变量不传给上游的编译系统（LuaJIT、OpenSSL 等的 Makefile 也用 PREFIX 这类名字）
unexport OUT BUILDDIR PREFIX JOBS
SUBMAKE := env -u MAKEFLAGS -u MFLAGS -u MAKELEVEL make
NO_PYCACHE := env PYTHONDONTWRITEBYTECODE=1

T := $(PREFIX)/tongsuo
STAMP := $(PREFIX)/.stamp

# 铜锁标准编译选项（与研究文档 §4.4 一致）：打开 SM2 64 位优化
TONGSUO_OPTIONS ?= enable-ec_sm2p_64_gcc_128
# nginx：基线测试只需要 ssl 和 stub_status；rewrite 依赖本机没装的 PCRE，gzip 用不到
NGINX_OPTIONS ?= --with-http_ssl_module --with-http_stub_status_module \
                 --without-http_rewrite_module --without-http_gzip_module
# wrk 的补丁（修 TLS 握手等待期间空转），只打在 BUILDDIR 的拷贝上
WRK_PATCHES ?= $(sort $(wildcard $(TOP)/test/pqc_baseline/patches/wrk_*.patch))
WRK_VERSION := a211dd5
# IPsec MB：只编库，不编测试和性能程序
IPSEC_MB_OPTIONS ?= -DBUILD_LIBRARY_ONLY=ON
# QAT_Engine 的 QAT_SW（AVX-512）provider：基线测试 avx512 场景。
#   ML-KEM / ML-DSA 默认关闭，要显式打开；SM3、SM4-GCM 的 QAT_SW 实现只能在铜锁下编译，也默认关闭。
QAT_SW_OPTIONS ?= --enable-qat_sw --disable-qat_hw \
                  --enable-qat_sw_ml_kem --enable-qat_sw_ml_dsa \
                  --enable-qat_sw_sm3 --enable-qat_sw_sm4_gcm

# Verilator：版本号默认用 git describe 取，在本仓库里会取成本仓库的提交号，所以固定传 VERILATOR_SRC_VERSION
VERILATOR_VERSION := v5.046

COMPONENTS := tongsuo nginx wrk ipsec_mb crypto_mb qat_sw
# 不在 make 全部里的组件（要单独 make）：仿真工具和 PQC 基线测试无关，不让 test/pqc_baseline/build_tools.sh 多编
# DPDK 也单独编：它只在做 DPDK PMD / 性能对比时才需要，而且编译时间和体积都远大于其它组件
EXTRA_COMPONENTS := verilator dpdk
ALL_COMPONENTS := $(COMPONENTS) $(EXTRA_COMPONENTS)

# 运行一步编译，输出写进日志；失败时打印日志末尾
#   $(call run,日志文件,命令)
define run
@echo "   -> $(1)"
@( $(2) ) > $(1) 2>&1 || { echo "失败，日志 $(1)："; tail -40 $(1); exit 1; }
endef

.PHONY: all list clean distclean $(ALL_COMPONENTS) $(addprefix redo-,$(ALL_COMPONENTS))
.NOTPARALLEL:

all: $(COMPONENTS)
	@echo "全部完成，安装在 $(PREFIX)"

$(ALL_COMPONENTS): %: $(STAMP)/%

# 静态模式规则：GNU make 不对 .PHONY 目标找普通模式规则，所以不能写成 redo-%:
$(addprefix redo-,$(ALL_COMPONENTS)): redo-%:
	rm -f $(STAMP)/$*
	$(MAKE) $*

list:
	@for c in $(ALL_COMPONENTS); do \
	    if [ -f $(STAMP)/$$c ]; then echo "$$c: 已安装（$$(cat $(STAMP)/$$c)）"; else echo "$$c: 未编译"; fi; \
	done

clean:
	rm -rf $(BUILDDIR)

distclean:
	rm -rf $(BUILDDIR) $(PREFIX)

# ---- 铜锁 8.5.0（out-of-tree）
$(STAMP)/tongsuo:
	@echo "== tongsuo: $(TONGSUO_OPTIONS)"
	rm -rf $(BUILDDIR)/tongsuo $(T) && mkdir -p $(BUILDDIR)/tongsuo
	$(call run,$(BUILDDIR)/tongsuo/configure.log,cd $(BUILDDIR)/tongsuo && $(SRC)/Tongsuo/config $(TONGSUO_OPTIONS) --prefix=$(T) --libdir=lib -Wl$(,)-rpath$(,)$(T)/lib)
	$(call run,$(BUILDDIR)/tongsuo/make.log,cd $(BUILDDIR)/tongsuo && $(SUBMAKE) -j$(JOBS))
	$(call run,$(BUILDDIR)/tongsuo/install.log,cd $(BUILDDIR)/tongsuo && $(SUBMAKE) install_sw)
	@# 测试和工具统一用这份配置文件（不用 /usr/local/ssl/openssl.cnf）
	install -D -m 644 $(SRC)/Tongsuo/apps/openssl.cnf $(T)/ssl/openssl.cnf
	@mkdir -p $(STAMP) && LD_LIBRARY_PATH=$(T)/lib $(T)/bin/openssl version | head -1 > $@ && cat $@

# ---- nginx 1.30.8（拷贝后编译，链接铜锁）
$(STAMP)/nginx: $(STAMP)/tongsuo
	@echo "== nginx"
	rm -rf $(BUILDDIR)/nginx $(PREFIX)/nginx && mkdir -p $(BUILDDIR) && cp -a $(SRC)/nginx $(BUILDDIR)/nginx
	$(call run,$(BUILDDIR)/nginx/configure.log,cd $(BUILDDIR)/nginx && ./configure --prefix=$(PREFIX)/nginx $(NGINX_OPTIONS) --with-cc-opt="-O2 -I$(T)/include" --with-ld-opt="-L$(T)/lib -Wl$(,)-rpath$(,)$(T)/lib")
	$(call run,$(BUILDDIR)/nginx/make.log,cd $(BUILDDIR)/nginx && $(SUBMAKE) -j$(JOBS))
	$(call run,$(BUILDDIR)/nginx/install.log,cd $(BUILDDIR)/nginx && $(SUBMAKE) install)
	@mkdir -p $(STAMP) && $(PREFIX)/nginx/sbin/nginx -v 2>&1 | head -1 > $@ && cat $@

# ---- wrk a211dd5（拷贝、打补丁后编译，链接铜锁）
#   wrk 的 Makefile 会覆盖 LDFLAGS，用 LD_RUN_PATH 写入 rpath；
#   版本号默认用 git describe 取，在本仓库里会取成本仓库的提交号，所以固定传 VER
$(STAMP)/wrk: $(STAMP)/tongsuo $(WRK_PATCHES)
	@echo "== wrk（补丁：$(notdir $(WRK_PATCHES))）"
	rm -rf $(BUILDDIR)/wrk $(PREFIX)/wrk && mkdir -p $(BUILDDIR) && cp -a $(SRC)/wrk $(BUILDDIR)/wrk
	@for p in $(WRK_PATCHES); do patch -d $(BUILDDIR)/wrk -p1 -s < $$p || exit 1; done
	$(call run,$(BUILDDIR)/wrk/make.log,cd $(BUILDDIR)/wrk && LD_RUN_PATH=$(T)/lib $(SUBMAKE) -j$(JOBS) WITH_OPENSSL=$(T) VER=$(WRK_VERSION))
	install -D -m 755 $(BUILDDIR)/wrk/wrk $(PREFIX)/wrk/bin/wrk
	@mkdir -p $(STAMP) && $(PREFIX)/wrk/bin/wrk -v 2>&1 | head -1 > $@ && cat $@

# ---- Intel IPsec MB 3.0.0（out-of-tree，CMake）
$(STAMP)/ipsec_mb:
	@echo "== ipsec_mb: $(IPSEC_MB_OPTIONS)"
	rm -rf $(BUILDDIR)/ipsec_mb $(PREFIX)/ipsec_mb && mkdir -p $(BUILDDIR)/ipsec_mb
	$(call run,$(BUILDDIR)/ipsec_mb/configure.log,cmake -S $(SRC)/intel-ipsec-mb -B $(BUILDDIR)/ipsec_mb/build -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=$(PREFIX)/ipsec_mb -DCMAKE_INSTALL_LIBDIR=lib $(IPSEC_MB_OPTIONS))
	$(call run,$(BUILDDIR)/ipsec_mb/make.log,cmake --build $(BUILDDIR)/ipsec_mb/build --parallel $(JOBS))
	$(call run,$(BUILDDIR)/ipsec_mb/install.log,cmake --install $(BUILDDIR)/ipsec_mb/build)
	@mkdir -p $(STAMP) && grep -h 'define IMB_VERSION_STR' $(PREFIX)/ipsec_mb/include/intel-ipsec-mb.h | awk '{print "IPsec MB " $$3}' | tr -d '"' > $@ && cat $@

# ---- Intel crypto_mb（cryptography-primitives 2.4.0 里的多缓冲库，out-of-tree，CMake，链接铜锁）
#   只编 crypto_mb，不编整个 cryptography-primitives；安装后的 RPATH 指向铜锁。
#   crypto_mb 编译时会在源码树里运行 Python 生成代码，禁止写 __pycache__，保持源码树干净。
#   -DTONGSUO=ON：crypto_mb 默认要求 OpenSSL ≥ 3.5.5，铜锁 8.5.0 是 3.5.4，按上游的铜锁分支编译（跳过版本检查）
$(STAMP)/crypto_mb: $(STAMP)/tongsuo
	@echo "== crypto_mb"
	rm -rf $(BUILDDIR)/crypto_mb $(PREFIX)/crypto_mb && mkdir -p $(BUILDDIR)/crypto_mb
	$(call run,$(BUILDDIR)/crypto_mb/configure.log,$(NO_PYCACHE) cmake -S $(SRC)/cryptography-primitives/sources/ippcp/crypto_mb -B $(BUILDDIR)/crypto_mb/build -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=$(PREFIX)/crypto_mb -DOPENSSL_ROOT_DIR=$(T) -DOPENSSL_INCLUDE_DIR=$(T)/include -DOPENSSL_LIBRARIES=$(T)/lib -DCMAKE_INSTALL_RPATH=$(T)/lib -DTONGSUO=ON)
	$(call run,$(BUILDDIR)/crypto_mb/make.log,$(NO_PYCACHE) cmake --build $(BUILDDIR)/crypto_mb/build --parallel $(JOBS))
	$(call run,$(BUILDDIR)/crypto_mb/install.log,cmake --install $(BUILDDIR)/crypto_mb/build)
	@mkdir -p $(STAMP) && test -f $(PREFIX)/crypto_mb/lib/libcrypto_mb.so && \
	    awk '/define MBX_VER_(MAJOR|MINOR|PATCH)/ {v = v (v == "" ? "" : ".") $$3} END {print "crypto_mb " v}' \
	        $(PREFIX)/crypto_mb/include/crypto_mb/version.h > $@ && cat $@

# ---- Intel QAT_Engine 2.3.0 的 QAT_SW provider（拷贝后 autogen / configure，链接铜锁、IPsec MB、crypto_mb）
#   configure 默认把 qatprovider.so 装进铜锁的 ossl-modules，这里改为装到 PREFIX/qat_sw/lib/ossl-modules/
$(STAMP)/qat_sw: $(STAMP)/tongsuo $(STAMP)/ipsec_mb $(STAMP)/crypto_mb
	@echo "== qat_sw: $(QAT_SW_OPTIONS)"
	rm -rf $(BUILDDIR)/qat_sw $(PREFIX)/qat_sw && mkdir -p $(BUILDDIR) && cp -a $(SRC)/QAT_Engine $(BUILDDIR)/qat_sw
	$(call run,$(BUILDDIR)/qat_sw/autogen.log,cd $(BUILDDIR)/qat_sw && ./autogen.sh)
	$(call run,$(BUILDDIR)/qat_sw/configure.log,cd $(BUILDDIR)/qat_sw && ./configure $(QAT_SW_OPTIONS) --with-openssl_install_dir=$(T) --with-qat_sw_crypto_mb_install_dir=$(PREFIX)/crypto_mb --with-qat_sw_ipsec_mb_install_dir=$(PREFIX)/ipsec_mb)
	$(call run,$(BUILDDIR)/qat_sw/make.log,cd $(BUILDDIR)/qat_sw && $(SUBMAKE) -j$(JOBS))
	install -D -m 755 $(BUILDDIR)/qat_sw/.libs/qatprovider.so $(PREFIX)/qat_sw/lib/ossl-modules/qatprovider.so
	@mkdir -p $(STAMP) && echo "QAT_Engine $$(sed -n 's/^AC_INIT(\[[^]]*\], *\[\([^]]*\)\].*/\1/p' $(SRC)/QAT_Engine/configure.ac) qatprovider（QAT_SW）" > $@ && cat $@

# ---- Verilator 5.046（拷贝后 autoconf / configure，FPGA RTL 仿真用，配合 pip 装的 cocotb 2.1.0）
#   用法：PATH=$(PREFIX)/verilator/bin:$$PATH，仿真台见 test/fpga_simulation/run_simulation.py（自动找这里）
$(STAMP)/verilator:
	@echo "== verilator $(VERILATOR_VERSION)"
	rm -rf $(BUILDDIR)/verilator $(PREFIX)/verilator && mkdir -p $(BUILDDIR) && cp -a $(SRC)/verilator $(BUILDDIR)/verilator
	$(call run,$(BUILDDIR)/verilator/configure.log,cd $(BUILDDIR)/verilator && autoconf && ./configure --prefix=$(PREFIX)/verilator)
	$(call run,$(BUILDDIR)/verilator/make.log,cd $(BUILDDIR)/verilator && VERILATOR_SRC_VERSION=$(VERILATOR_VERSION) $(SUBMAKE) -j$(JOBS))
	$(call run,$(BUILDDIR)/verilator/install.log,cd $(BUILDDIR)/verilator && $(SUBMAKE) install)
	@mkdir -p $(STAMP) && $(PREFIX)/verilator/bin/verilator --version > $@ && cat $@


# ---- DPDK 25.11.4 LTS（out-of-tree：meson 在 BUILDDIR，源码目录不生成任何文件）
#   只编 host 库和工具（libdpdk.a / libdpdk.so + dpdk-testpmd 等），不编 examples，缩短时间和体积。
#   用途：DPDK PMD 开发（code/dpdk/）和性能对照；配 hugepage + vfio-pci 绑定使用。
#   依赖：meson >= 0.57.2、ninja、libnuma-dev（deploy/yuansec_install.sh github 组）
DPDK_OPTIONS ?= -Dplatform=native -Dbuildtype=release -Dexamples= \
                -Dtests=false -Denable_docs=false -Dmax_lcores=64 -Dmax_numa_nodes=2
DPDK_VERSION := 25.11.4

# QDMA PMD：AMD 官方 drivers/net/qdma 的本地维护版（已含 YN2X100GVU3PA 的 PCI ID 0x903f/0x913f
# 以及团队对 4X10G KU5P / VU3P 的适配），源码在 code/dpdk/net_qdma/。
# 上游 dpdk 源码树保持原样（AGENTS.md 的约定），所以把整棵树拷到 BUILDDIR/dpdk-src 再注入 PMD，
# 只在副本里改 drivers/net/meson.build。
QDMA_PMD_SRC := $(TOP)/code/dpdk/net_qdma
DPDK_SRC_COPY := $(BUILDDIR)/dpdk-src

$(STAMP)/dpdk:
	@echo "== dpdk $(DPDK_VERSION): $(DPDK_OPTIONS)"
	rm -rf $(BUILDDIR)/dpdk $(PREFIX)/dpdk $(DPDK_SRC_COPY)
	rsync -a --delete $(SRC)/dpdk/ $(DPDK_SRC_COPY)/
	@test -d $(QDMA_PMD_SRC) || { echo "缺少 $(QDMA_PMD_SRC)（QDMA PMD 源码）"; exit 1; }
	rm -rf $(DPDK_SRC_COPY)/drivers/net/qdma
	cp -a $(QDMA_PMD_SRC) $(DPDK_SRC_COPY)/drivers/net/qdma
	@grep -q "'qdma'" $(DPDK_SRC_COPY)/drivers/net/meson.build || \
		printf "\n# YuanNIC: QDMA PMD（code/dpdk/net_qdma 注入）\nif arch_subdir == 'x86' or arch_subdir == 'arm'\n    drivers += ['qdma']\nendif\n" \
			>> $(DPDK_SRC_COPY)/drivers/net/meson.build
	$(call run,$(BUILDDIR)/dpdk-configure.log,meson setup $(BUILDDIR)/dpdk $(DPDK_SRC_COPY) --prefix=$(PREFIX)/dpdk --libdir=lib $(DPDK_OPTIONS))
	$(call run,$(BUILDDIR)/dpdk-build.log,ninja -C $(BUILDDIR)/dpdk -j $(JOBS))
	$(call run,$(BUILDDIR)/dpdk-install.log,ninja -C $(BUILDDIR)/dpdk install)
	@mkdir -p $(STAMP) && echo "DPDK $$(cat $(SRC)/dpdk/VERSION)" > $@ && cat $@

, := ,
