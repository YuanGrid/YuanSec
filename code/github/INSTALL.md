# code/github 依赖安装与编译（Ubuntu 22.04.5）

本文说明在 Ubuntu 22.04.5 LTS（x86_64）上安装编译依赖，并用本目录的 `Makefile` 一键编译这里的第三方源码：
铜锁 8.5.0、nginx 1.30.8、wrk、Intel IPsec MB 3.0.0、crypto_mb（cryptography-primitives 2.4.0）、QAT_Engine 2.3.0 的 QAT_SW provider。
各组件的来源、版本和校验记录见 `AGENTS.md`。

2026-12-05 在 Xeon Gold 6454S（32 核）、Ubuntu 22.04.5、gcc 11.4 上验证：全新编译约 1 分钟。

## 1. 安装依赖

### 一键安装（推荐）

```sh
sudo deploy/yuansec_install.sh            # 安装全部组（在仓库任意目录都可以调用）
sudo deploy/yuansec_install.sh github     # 只装编译 code/github 需要的
deploy/yuansec_install.sh -n              # 只打印要执行的命令，不安装
```

| 组 | 内容 | 谁需要 |
|---|---|---|
| `base` | build-essential（gcc、g++、make）、perl、patch、git、curl、ca-certificates、xz-utils、unzip、python3、pkg-config | 全部 |
| `github` | autoconf、automake、libtool、cmake、nasm、meson、ninja-build、libnuma-dev、python3-pyelftools（同时装 `base`） | 本目录的 `Makefile`（含 DPDK） |
| `kernel` | 当前内核的头文件 `linux-headers-$(uname -r)`、kmod | 内核驱动 `code/kernel` |
| `test` | 加载 `msr` 内核模块，并写 `/etc/modules-load.d/yuansec_msr.conf` 让它开机自动加载 | 基线测试 `test/pqc_baseline`（读 APERF/MPERF 算 CPU 实际频率） |

脚本只用 Ubuntu 官方源，不改内核参数，不重启；装完会检查各工具的版本是否满足下面的要求。

### 手动安装（与脚本等价）

```sh
sudo apt-get update
sudo apt-get install -y build-essential gcc g++ make perl patch git curl ca-certificates xz-utils unzip python3 pkg-config \
                        autoconf automake libtool cmake nasm
sudo apt-get install -y meson ninja-build libnuma-dev python3-pyelftools         # DPDK
sudo apt-get install -y linux-headers-$(uname -r) kmod                           # 内核驱动
sudo modprobe msr && echo msr | sudo tee /etc/modules-load.d/yuansec_msr.conf     # 基线测试
```

meson 和 ninja 也可以走 pip（apt 源里的 meson 0.61.2 偏旧，pip 版本更新）：

```sh
python3 -m pip install meson ninja
```

`libnuma-dev` 必须走 apt，pip 没有对应包。

### 版本要求

| 软件 | 用途 | 要求 | Ubuntu 22.04.5 的版本 |
|---|---|---|---|
| gcc | 全部 | crypto_mb 要求 ≥ 8.5 | 11.4.0 |
| perl | 铜锁的 `config` | — | 5.34 |
| patch | 给 wrk 打补丁 | — | 2.7.6 |
| unzip | wrk 编译时解压自带的 LuaJIT | — | 6.0 |
| cmake | IPsec MB（≥ 3.16）、crypto_mb（≥ 3.18） | ≥ 3.18 | 3.22.1 |
| nasm | IPsec MB 的汇编 | ≥ 2.14（见第 4 节） | 2.15.05 |
| autoconf / automake / libtool | QAT_Engine 的 `autogen.sh` | — | 2.71 / 1.16.5 / 2.4.6 |
| python3 | crypto_mb 编译时生成代码；基线测试脚本 | — | 3.10 |
| pkg-config | QAT_Engine 的 configure | — | 0.29 |
| meson / ninja | DPDK 25.11 的构建系统 | meson ≥ 0.57.2 | apt：0.61.2 / 1.10.1；pip：1.12 / 1.13 |
| libnuma-dev | DPDK 的 NUMA 支持 | — | 2.0.14 |
| python3-pyelftools | DPDK 解析 ELF（可选，缺了会少几个功能） | — | apt：0.27；pip：0.33 |

nginx 编译时关掉了 rewrite 和 gzip 模块，所以**不需要** PCRE、zlib。

## 2. 编译

```sh
cd code/github
make                 # 编译安装全部组件
make list            # 查看各组件是否已安装、版本
```

| 命令 | 作用 |
|---|---|
| `make` | 编译安装全部：`tongsuo nginx wrk ipsec_mb crypto_mb qat_sw`；已经编过的组件跳过 |
| `make <组件>` | 只编某个组件（会先编它依赖的组件），如 `make nginx` |
| `make verilator` | 编译安装 Verilator 5.046（RTL 仿真用，装到 `output/github/install/verilator`，约 5 分钟）；**不在 `make` 全量目标里**，仿真台 `test/fpga_simulation/run_simulation.py` 会自动找它 |
| `make dpdk` | 编译安装 DPDK 25.11.4 LTS（out-of-tree，装到 `output/github/install/dpdk`，约 3 分钟）；**不在 `make` 全量目标里**。只编 host 库和工具（`libdpdk.a` / `libdpdk.so`、`dpdk-testpmd` 等），不编 examples 和 tests |
| `make redo-<组件>` | 强制重编某个组件；之后再 `make`，依赖它的组件也会跟着重编 |
| `make clean` | 删除编译中间文件（`output/github/build/`），保留安装结果 |
| `make distclean` | 删除全部产物（编译目录和安装目录） |

依赖关系：nginx、wrk、crypto_mb 依赖铜锁；qat_sw 依赖铜锁、ipsec_mb、crypto_mb。

安装结果（默认在 `output/github/install/`，`output/` 已被 git 忽略）：

```
output/github/install/
├── tongsuo/      bin/openssl、lib/libssl.so.3 libcrypto.so.3、include/、ssl/openssl.cnf
├── nginx/        sbin/nginx（链接铜锁，开 ssl、stub_status）
├── wrk/          bin/wrk（链接铜锁，打了握手空转补丁）
├── ipsec_mb/     lib/libIPSec_MB.so、include/intel-ipsec-mb.h
├── crypto_mb/    lib/libcrypto_mb.so、include/crypto_mb/
├── qat_sw/       lib/ossl-modules/qatprovider.so（QAT_SW：ML-KEM、ML-DSA、RSA、ECDSA、ECDH、X25519、SM2、SM3、SM4-GCM、AES-GCM）
├── verilator/    bin/verilator（RTL 仿真，`make verilator` 单独编，不在全量里）
├── dpdk/         lib/libdpdk.a libdpdk.so、pkgconfig/、include/、bin/dpdk-testpmd 等（`make dpdk` 单独编，不在全量里）
└── .stamp/       每个组件一个标记文件，记录装好的版本
```

可以覆盖的变量：

| 变量 | 默认值 | 说明 |
|---|---|---|
| `PREFIX` | `output/github/install` | 安装目录 |
| `BUILDDIR` | `output/github/build` | 编译目录 |
| `JOBS` | `nproc` | 并行数 |
| `TONGSUO_OPTIONS` | `enable-ec_sm2p_64_gcc_128` | 铜锁的 `config` 选项 |
| `QAT_SW_OPTIONS` | `--enable-qat_sw --disable-qat_hw --enable-qat_sw_ml_kem --enable-qat_sw_ml_dsa --enable-qat_sw_sm3 --enable-qat_sw_sm4_gcm` | QAT_Engine 的 configure 选项 |
| `WRK_PATCHES` | `test/pqc_baseline/patches/wrk_*.patch` | 打到 wrk 拷贝上的补丁 |
| `DPDK_OPTIONS` | `-Dplatform=native -Dbuildtype=release -Dexamples= -Dtests=false -Denable_docs=false -Dmax_lcores=64 -Dmax_numa_nodes=2` | DPDK 的 meson 选项 |

基线测试用 `test/pqc_baseline/build_tools.sh`，它调用本 Makefile，并指定 `PREFIX=test/pqc_baseline/work/install`。

编译原则：
- 上游源码原样保存，**不在 `code/github` 里生成任何文件**。铜锁、IPsec MB、crypto_mb 做 out-of-tree 编译；
  nginx、wrk、QAT_Engine 只能在源码目录里编译，先拷到编译目录再编。编完后 `git status code/github` 应该没有新文件。
- 全部装到 `PREFIX` 下各自的子目录，不碰系统目录，**不覆盖系统自带的 OpenSSL 3.0.2**。依赖铜锁的程序都用 rpath 链接 `PREFIX/tongsuo/lib`，运行时不用设 `LD_LIBRARY_PATH`。
- 每一步的输出写进编译目录里的日志（如 `output/github/build/qat_sw/configure.log`），失败时自动打印日志末尾。

## 3. 验证

在仓库根目录执行：

```sh
I=output/github/install
$I/tongsuo/bin/openssl version                                   # Tongsuo 8.5.0 / OpenSSL 3.5.4
ldd $I/nginx/sbin/nginx | grep -E 'lib(ssl|crypto)\.so'           # 两行都应指向 $I/tongsuo/lib

# qatprovider：用基线测试 avx512 场景的配置加载
sed "s#@INSTALL@#$PWD/$I#g" test/pqc_baseline/scenario/avx512.cnf > /tmp/avx512.cnf
OPENSSL_CONF=/tmp/avx512.cnf $I/tongsuo/bin/openssl list -providers 2>/dev/null          # 应有 qatprovider：QAT Provider for QAT_SW
OPENSSL_CONF=/tmp/avx512.cnf $I/tongsuo/bin/openssl list -kem-algorithms 2>/dev/null | grep qatprovider   # ML-KEM-512/768/1024
```

qatprovider 加载时会往标准错误打印一组 `QAT_SW ... for Provider Enabled`（上游的提示信息），不影响标准输出。
运行 QAT_SW 需要 CPU 支持 AVX512F、AVX512_IFMA、VAES、VPCLMULQDQ（Ice Lake 及以后的至强）；编译不需要。

## 4. 注意事项

- **nasm 2.15 够用**：IPsec MB 要求 nasm ≥ 2.14。nasm < 2.16 时不编 AVX-IFMA（VEX 编码，Sierra Forest 等 CPU）的代码，
  < 2.16.02 时不编 SM3 / SM4 / SHA512-NI 的代码；本机 Sapphire Rapids 没有这些指令，不影响。
  crypto_mb 文档写的 “NASM 3.01” 是对整个 cryptography-primitives 而言，单独编 crypto_mb 没有汇编文件，用不到 NASM。
  gcc 11 编 crypto_mb 时 AVX-IFMA、SM4-NI 路径同样关闭（分别要 GCC 13、GCC 15），也不影响本机。
- **crypto_mb 和铜锁的版本检查**：crypto_mb 默认要求 OpenSSL ≥ 3.5.5，铜锁 8.5.0 是 3.5.4。Makefile 加了 `-DTONGSUO=ON`（上游为铜锁提供的选项，只跳过版本检查）。
- **qatprovider 的安装位置**：QAT_Engine 的 configure 默认把 `qatprovider.so` 装进铜锁的 `ossl-modules`，Makefile 改为装到 `qat_sw/`，避免和铜锁混在一起。
- **QAT_Engine 的子模块**：源码包里 `openssl`、`intel-ipsec-mb`、`cryptography-primitives` 子模块目录是空的，而且它固定的 IPsec MB 是 v2.0（不支持 ML-KEM / ML-DSA）。
  Makefile 用本目录单独导入的 IPsec MB 3.0.0 和 cryptography-primitives 2.4.0。
- **QAT 硬件（QAT_HW）还没做**：需要 qatlib（Ubuntu 22.04 软件源里没有，要从源码编译）、内核参数 `intel_iommu=on iommu=pt` 并重启，影响整机，等确认后再加。
- 内核升级后，`kernel` 组要重新执行（头文件要和运行的内核一致），内核驱动也要重新编译。
