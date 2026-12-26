# 垣易科技 YuanGrid / YuanSec

简体中文 | [English](README_en.md)

<p align="center">
  <img src="https://cdn.jsdelivr.net/gh/YuanGrid/YuanSec@ed81694d/docs/logo/YuanSec.png" alt="YuanSec" width="880">
</p>

<p align="center">
  <img src="https://img.shields.io/badge/FPGA-VIRTEX%20ULTRASCALE%2B%20VU3P-612B9B?style=flat-square&labelColor=B48B2E" alt="FPGA Virtex UltraScale+ VU3P">
  <img src="https://img.shields.io/badge/ETHERNET-2%20x%20100G-612B9B?style=flat-square&labelColor=B48B2E" alt="ETHERNET 2 x 100G">
  <img src="https://img.shields.io/badge/PORT-2%20x%20QSFP28-612B9B?style=flat-square&labelColor=B48B2E" alt="PORT 2 x QSFP28">
  <img src="https://img.shields.io/badge/PCIE-GEN3%20X16%20QDMA-612B9B?style=flat-square&labelColor=B48B2E" alt="PCIE GEN3 X16 QDMA">
  <img src="https://img.shields.io/badge/BASE%20DESIGN-OPENNIC%20SHELL-612B9B?style=flat-square&labelColor=B48B2E" alt="BASE DESIGN OpenNIC shell">
</p>

<p align="center">
  <img src="https://img.shields.io/badge/PQC-ML--KEM%20%7C%20ML--DSA-612B9B?style=flat-square&labelColor=B48B2E" alt="PQC ML-KEM | ML-DSA">
  <img src="https://img.shields.io/badge/%E5%9B%BD%E5%AF%86-SM2%20%7C%20SM4-612B9B?style=flat-square&labelColor=B48B2E" alt="国密 SM2 | SM4">
  <img src="https://img.shields.io/badge/OFFLOAD-IPSEC%20%7C%20MACSEC-612B9B?style=flat-square&labelColor=B48B2E" alt="OFFLOAD IPSEC | MACSEC">
  <img src="https://img.shields.io/badge/LICENSE-APACHE--2.0-612B9B?style=flat-square&labelColor=B48B2E" alt="LICENSE APACHE-2.0">
</p>

YuanSec 是[垣易科技](http://www.yuangrid.com)（[YuanGrid](http://www.yuangrid.com)）面向后量子密码（PQC）硬件卸载的开源工程。本仓库是 YuanSec 的源码仓库，包含 FPGA 工程、Linux 内核驱动、管理工具、OpenSSL provider 与部署脚本。

产品目前有两款板卡，均为 AMD Virtex UltraScale+ VU3P，基于 OpenNIC shell；PQC 卸载以 NM100-A 为主要平台。

| 型号 | 名称 | 接口 | 镜像前缀 |
|---|---|---|---|
| **YuanNIC-NM100-A** | `YN2X100GVU3PA` | 2 × 100G QSFP28（CMAC，RS-FEC） | `YN2X100GVU3PA` |
| **YuanNIC-NM40-B** | `YN4X010GVU3PB` | 4 × 10G SFP+ | `YN4X010GVU3PB` |

## 基线性能测试

基线分两类：**软件 / 加速场景对比**回答"软件和硬件差多少"，**固件版本回归**回答"这一版镜像比上一版快还是慢"。每次测试全程绑核、每个测点 30 秒（3 次 × 10 秒取中位数），开始前检查机器空闲。

### 测试环境与方法

测试机：Xeon Gold 6454S（Sapphire Rapids，32 核无超线程，BIOS 固定 2.8 GHz；支持 AES-NI / VAES / VPCLMULQDQ / GFNI / AVX-512，没有 SM4-NI），Linux 5.15.0-208-generic。
软件：铜锁 8.5.0（OpenSSL 3.5.4，`enable-ec_sm2p_64_gcc_128`），服务端 nginx 1.30.8，客户端 wrk（`a211dd5`，带握手空转补丁）。
服务端 nginx worker 全程绑核（1 / 4 / 8 核对应 CPU 2 / 2–5 / 2–9），客户端 20 个单线程 wrk 绑 CPU 12–31，时延客户端绑 CPU 1；测量期间服务端频率稳定在 2800 MHz，错误数为 0，3 次之间波动 ≤ 1.5%。

场景：
- `sw`：铜锁默认 provider，纯软件基线；
- `avx512`：QAT_Engine 2.3.0 的 QAT_SW（ML-KEM / ML-DSA 用 Intel IPsec MB 3.0.0 的 AVX-512 实现，ECDSA / ECDH / SM2 / SM3 / SM4 用 cryptography-primitives 2.4.0 多缓冲实现）；
- `fpga`：服务端 ML-KEM 走 FPGA 引擎，ML-DSA 回退默认 provider；
- `fpga_qat`、QAT 硬件场景：规划中（QAT 场景需修改内核 IOMMU 参数）。

握手组合：K1 X25519 + ECDSA P-256（经典）；K2 X25519MLKEM768 + ECDSA P-256；K3 X25519MLKEM768 + ML-DSA-65（全 PQC）；K4 curveSM2 + SM2；K5 curveSM2MLKEM768 + SM2；K6 curveSM2MLKEM768 + ML-DSA-65；K7 SecP256r1MLKEM768 + ECDSA P-256；K8 X25519 + RSA-2048；K9 ECC-SM2-SM4-GCM-SM3（TLCP 静态）；K10 ECDHE-SM2-SM4-GCM-SM3（TLCP 双向）。

运行方式：

```sh
# 软件场景基线：服务端 1 / 4 / 8 核，约 30 分钟
test/pqc_baseline/run_baseline.sh -s sw
# 固件版本回归（标准项：net,nic,ssl_pqc,ssl_gm,engine,algo,sym）
sudo deploy/yuansec_perf_test.sh -l standard --mode engine
# 只要网口和 HTTPS
sudo deploy/yuansec_perf_test.sh -l standard -t net,nic,ssl_pqc,ssl_gm
# 和上一版比
test/pqc_baseline/compare_results.py results/<旧>/results.csv results/<新>/results.csv
```

### 软件基线（`sw`，2026-12-05）

#### TLS 1.3 新建连接（次/秒）

每个连接做一次完整的 TLS 1.3 握手。

| 组合 | 1 核 | 4 核 | 8 核 | 8 核扩展效率 | 服务端 µs/连接（1 / 4 / 8 核） | 客户端 µs/连接 | 相对 K1 |
|---|---|---|---|---|---|---|---|
| K1 X25519 + ECDSA P-256 | 4,423 | 17,147 | 34,033 | 96% | 226 / 228 / 227 | 374 | 1.00 |
| K2 X25519MLKEM768 + ECDSA P-256 | 3,521 | 13,698 | 27,041 | 96% | 284 / 287 / 286 | 478 | 0.80 |
| K3 X25519MLKEM768 + ML-DSA-65 | 813 | 3,178 | 6,286 | 97% | 1,230 / 1,235 / 1,239 | 589 | 0.19 |
| K4 curveSM2 + SM2 | 2,252 | 8,781 | 17,361 | 96% | 444 / 447 / 448 | 635 | 0.51 |
| K5 curveSM2MLKEM768 + SM2 | 1,973 | 7,641 | 15,097 | 96% | 507 / 515 / 515 | 752 | 0.45 |
| K6 curveSM2MLKEM768 + ML-DSA-65 | 671 | 2,588 | 5,144 | 96% | 1,493 / 1,511 / 1,513 | 894 | 0.15 |
| K7 SecP256r1MLKEM768 + ECDSA P-256 | 3,157 | 12,369 | 24,422 | 97% | 317 / 318 / 319 | 514 | 0.72 |
| K8 X25519 + RSA-2048 | 1,804 | 6,933 | 13,403 | 93% | 555 / 566 / 580 | 307 | 0.40 |

空载握手时延（1 核，客户端校验证书链）：K3 p50 1,585 µs / p99 4,407 µs。

#### HTTPS 吞吐（长连接，Gbit/s）

| 套件 | 1 核 | 4 核 | 8 核 |
|---|---|---|---|
| AES-128-GCM | 16.55 | 62.02 | 124.54 |
| AES-256-GCM | 16.18 | 60.64 | 120.77 |
| ChaCha20-Poly1305 | 10.92 | 41.31 | 83.09 |
| SM4-GCM | 0.83 | 3.32 | 6.64 |

#### 原语时延（单核，铜锁 8.5.0 纯软件，µs/次）

| 算法 | keygen / sign | encaps / verify | decaps / derive | 备注 |
|---|---|---|---|---|
| ML-KEM-512 | — | 18.20 | 27.60 | |
| ML-KEM-768 | 41.2 | 23.40 | 36.30 | keygen 为 fpga 对照实测的软件值 |
| ML-KEM-1024 | — | 31.00 | 47.60 | |
| ML-DSA-65 | 975 | — | — | 签名 |
| SM2 | 84.00（sign） | 166.40（verify） | 123.00（ECDH） | |
| ECDSA-P256 | 27.90（sign） | 84.00（verify） | — | |
| X25519 | — | — | 39.30 | derive |

#### SM4 / SM3 单核基线

| 算法 / 实现 | 吞吐 | 每字节 |
|---|---|---|
| SM4-GCM，铜锁 C 实现（16 KB 块） | 0.867 Gbit/s（108.4 MB/s） | 9.22 ns/B |
| SM3，铜锁 C 实现（16 KB 块） | 2.43 Gbit/s（303.2 MB/s） | 3.30 ns/B |
| AES-128-GCM，铜锁（16 KB 块，对照） | 106 Gbit/s（13.21 GB/s） | 0.075 ns/B |

SM4 不同软件实现的单核对比（16 KB）：铜锁 C 的 ECB / CBC / CTR / GCM 为 0.78–0.89 Gbit/s；内核 `sm4-aesni-avx2` 的 CTR / CBC 解密约 4.4 Gbit/s、GCM（8 KB）3.3 Gbit/s；cryptography-primitives 2.4.0 的 16 路 AVX-512+GFNI 实现 GCM 18.0 Gbit/s（只有 1 路消息时 1.1 Gbit/s）。CBC 加密无法并行，所有实现都在 0.54–0.78 Gbit/s。

### AVX-512 对照（`avx512`，2026-12-05）

QAT_SW 场景，K5 / K6（curveSM2MLKEM768）在 QAT_Engine 的 EC keymgmt 下不兼容未测。

| 项目 | 1 核 | 4 核 | 8 核 |
|---|---|---|---|
| K1 新建（次/秒） | 3,660 | 14,192 | 28,111 |
| K2 新建（次/秒） | 3,171 | 12,386 | 24,227 |
| K3 新建（次/秒） | 1,779 | 6,935 | 13,668 |
| K3 服务端 µs/连接 | 563 | 567 | 567 |
| AES-128-GCM 吞吐（Gbit/s） | 16.24 | 61.29 | 121.64 |
| SM4-GCM 吞吐（Gbit/s） | 0.83 | 3.31 | 6.62 |
| ML-KEM-768 encaps（µs） | 25.4 | — | — |
| ML-DSA-65 sign（µs） | 260 | — | — |
| K3 空载握手时延 p50 / p99（µs） | 1,045 / 1,597 | — | — |

### 国密 TLCP（K9 / K10，2026-12-11）

协议版本 NTLSv1.1、双证书，客户端 6 个单线程 wrk（CPU 10–15）；5.15 环境与上面相同（16 核窗口内测量）。

| 组合 | 1 / 4 / 8 核新建/秒 | 服务端 µs/连接（1 / 4 / 8 核） | 空载握手 p50 / p99 µs |
|---|---|---|---|
| K9 ECC-SM2-SM4-GCM-SM3（静态） | 3,172 / 11,082 / 10,967 | 315 / 313 / 318 | 1,149.6 / 1,168.2 |
| K10 ECDHE-SM2-SM4-GCM-SM3（双向） | 856 / 3,378 / 6,620 | 1,170 / 1,181 / 1,189 | 2,538.5 / 2,568.9 |

K9 的 8 核新建数受客户端 6 核限制（服务端 CPU 只有 44%），多核档以服务端 µs/连接为准。

### 固件版本基线（每个版本一测）

`deploy/yuansec_perf_test.sh -l standard --mode engine`，每项 30 秒、全程绑核，结果落 `deploy/results/<run_id>/`（`summary.md` + `results.csv` + `env.txt`）。
网口吞吐：`yuannic.ko` + iperf3 15 进程单向，两个 100G 口用光纤直连（CMAC 真实收发），PCIe% = 2 × 单向 / 126.03 Gbit/s；HTTPS：nginx + 铜锁，1 MiB 响应、wrk 长连接；引擎回环：`/dev/yuanpqc` PIO 同步 ioctl 1000 次。

| 版本 | 日期 | 关键变化 | TCP A→B 发送 / 接收 Gbps（PCIe%） | TCP B→A 发送 / 接收 Gbps（PCIe%） | HTTPS PQC req/s（Gbps / PCIe%） | HTTPS 国密 req/s（Gbps / PCIe%） | 引擎回环 64B p50 | 引擎回环 8KB p50 | RSS 8 队列 |
|---|---|---|---|---|---|---|---|---|---|
| R26.12.03-B0023 | 2026-12-09 | 修复 `rr_arbiter` 队列指针越界导致的 C2H 停摆；测试仪删除后的第一版 | 56.36 / 54.11（89.4 / 85.9） | 44.44 / 43.88（70.5 / 69.6） | 6921（58.06 / 92.1） | 1374（11.53 / 18.3） | 30.0 µs | 1970.9 µs | 1.07× |
| R26.12.04-B0030 | 2026-12-22 | 引擎 RTL 时序整改（WNS +0.020）；引擎完成中断改为复用 PF0 user 向量（队列向量保持 8 个） | 42.24 / 41.39（67.0 / 65.7） | 48.31 / 47.23（76.7 / 75.0） | 6139（51.5 / 81.7） | 1363（11.43 / 18.1） | 27.4 µs | 1984.1 µs | 1.10× |
| R26.12.04-B0031 | 2026-12-23 | 引擎中断接 QDMA + ML-KEM 接入 16 lane 引擎；provider 异步；ML-KEM 上板 ACVP 通过 | 54.31 / 52.64（86.2 / 83.5） | 52.81 / 48.50（83.8 / 77.0） | 6687（56.09 / 89.0） | 1365（11.45 / 18.2） | 27.82 µs | 1981.84 µs | 1.02× |
| R26.12.04-B0033 | 2026-12-24 | 环（ring）控制器首次进整片；WNS +0.024 / WHS +0.010 | 53.58 / 53.13（85.0 / 84.3） | 49.15 / 48.43（78.0 / 76.9） | 6698（56.19 / 89.2） | 1366（11.46 / 18.2） | 27.80 µs | 1981.11 µs | 1.08× |
| R26.12.04-B0035 | 2026-12-25 | 环数据面接入顶层；WNS +0.015 / WHS +0.010；驱动轮询优化 | 52.27 / 50.45（82.9 / 80.1） | 49.03 / 46.88（77.8 / 74.4） | 6671（55.96 / 88.8） | 1362（11.43 / 18.1） | 21.06 µs | 1978.18 µs | 1.07× |

各版本引擎 PIO 回环（p50，括号内为 p99）：

| 版本 | 64 B | 512 B | 4 KB | 8 KB |
|---|---|---|---|---|
| B0023 | 30.0 µs（37.1） | 136.9 µs（146.2） | 995.5 µs（1,101.2） | 1,970.9 µs（2,080.8） |
| B0030 | 27.4 µs | — | — | 1,984.1 µs |
| B0031 | 27.82 µs（28.11） | 135.34 µs | 998.12 µs | 1,981.84 µs（1,994.83） |
| B0033 | 27.80 µs（28.08） | 134.72 µs | 998.52 µs | 1,981.11 µs（1,989.47） |
| B0035 | 21.06 µs（21.53） | 133.82 µs | 991.72 µs | 1,978.18 µs（1,986.14） |

B0023 的 64 B / 512 B / 4 KB / 8 KB 吞吐分别为 33,133 / 7,253 / 1,002 / 507 req/s。ML-KEM-768 走 FPGA PIO（`fpga` 场景，yuanpqc device 后端）的 keygen / encaps / decaps：B0031 为 775.9 / 345.8 / 245.6 µs，B0033 为 777.1 / 346.2 / 246.8 µs，B0035 为 772.3 / 341.2 / 242.8 µs（纯软件 41.2 / 23.4 / 36.4 µs）；PIO 路径的瓶颈是主机逐 32 位字读 BAR2 输出缓冲，环 / DMA 路径尚待上板实测。

### 结论

- **全 PQC 证书让新建能力降到经典配置的 18.5%**。ML-DSA-65 签名约占服务端每连接 CPU 的 79%；
  ML-KEM 和 ML-DSA 都卸载后，单核新建能力的上限约是现在的 5 倍。所以 **FPGA 引擎先做 ML-DSA**。
- 只用混合密钥交换时，ML-KEM 只占服务端 CPU 的 4–8%，单独卸载 ML-KEM 的收益不到 10%。
- **QAT 不能替代 FPGA**：本机的 QAT Gen4 硬件不支持 ML-KEM / ML-DSA。Intel 的方案里这两种算法由 AVX-512 软件（IPsec MB）完成，仍然占用 CPU 核。
  两者可以互补：经典算法交给 QAT，PQC 交给 FPGA。
- **AVX-512 对照**：ML-DSA-65 签名 975 → 260 µs，全 PQC 组合服务端 CPU 从 1,235 降到 567 µs/连接（新建 ×2.18）；ML-KEM 没有变快，
  X25519 等经典算法在同步模式下反而慢 10–21%。**FPGA 要对标的是 260 µs 的 AVX-512 签名**，单实例 1 万次/秒的签名能力只相当于 2.6 个 AVX-512 核。
- 国密吞吐的瓶颈在 SM4（铜锁在 x86 上没有 SM4 汇编，单核 0.11 GB/s），SM4-GCM 只有 AES-GCM 的约 1/20，是 inline 加速的方向。
- 每个核的新建能力基本不随核数变化（8 核扩展效率 93–97%），所以各场景主要比较"服务端 CPU µs/连接"。
- 固件版本间：PQC HTTPS 稳定在约 6,670 req/s（PCIe 约 89%，瓶颈在网卡 / PCIe 而非 ML-KEM），国密约 1,365 req/s（SM2 软件签名瓶颈），
  引擎 64 B 时延随驱动轮询优化从 30.0 µs 降到 21.1 µs；TCP 吞吐在 52–56 Gbps 之间，受温度与重传波动影响。
  B0030 曾因驱动为引擎中断单独占用 PF0 一个队列向量导致 PQC HTTPS 下降约 60%，改为复用 user 向量后恢复，表中为修复后数据。

## 产品规格

<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr>
<td width="25%" valign="top" align="center" style="border:0;padding:0">
  <img src="https://cdn.jsdelivr.net/gh/YuanGrid/YuanSec@ed81694d/docs/image/YuanSec-100G-dual-port-full.png" alt="YuanNIC-NM100-A（全高挡片）" width="100%" style="max-width:200px;height:auto"><br>
  <sub>全高挡片</sub><br><br>
  <img src="https://cdn.jsdelivr.net/gh/YuanGrid/YuanSec@ed81694d/docs/image/YuanSec-100G-dual-port-half.png" alt="YuanNIC-NM100-A（半高挡片）" width="100%" style="max-width:200px;height:auto"><br>
  <sub>半高挡片</sub>
</td>
<td width="75%" valign="top" style="border:0;padding:0">
  <b>型号</b>：YuanNIC-NM100-A（<code>YN2X100GVU3PA</code>）<br>
  <b>FPGA</b>：AMD Virtex UltraScale+ VU3P（<code>xcvu3p-ffvc1517-2-i</code>），Vivado 2026.2<br>
  <b>网口</b>：2 × 100G QSFP28（CMAC，RS-FEC）<br>
  <b>主机接口</b>：PCIe Gen3 x16，QDMA（2 个 PF、512 个队列），主机侧约 126 Gbit/s<br>
  <b>基础设计</b>：AMD OpenNIC shell<br>
  <b>现有功能</b>：网卡；flash 在线升级（base / active 双镜像，出错回退）；PQC / 国密卸载引擎（16 lane 并行，ML-KEM-512/768/1024、SM4 ECB/CBC/CTR/GCM、SM3、环 DMA）；Linux 内核驱动、DPDK PMD、OpenSSL provider（yuanpqc）
</td>
</tr>
</table>

板卡本体为半高半长，挡片按机箱槽位选配：上表同一块卡的两种形态，全高与半高只换挡片，板卡本体与端口相同。
<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr>
<td width="25%" valign="top" align="center" style="border:0;padding:0">
  <img src="https://cdn.jsdelivr.net/gh/YuanGrid/YuanSec@08476d96/docs/image/YuanSec-4X10G-full.webp" alt="YuanNIC-NM40-B（全高挡片）" width="100%" style="max-width:200px;height:auto"><br>
  <sub>全高挡片</sub><br><br>
  <img src="https://cdn.jsdelivr.net/gh/YuanGrid/YuanSec@08476d96/docs/image/YuanSec-4X10G-half.webp" alt="YuanNIC-NM40-B（半高挡片）" width="100%" style="max-width:200px;height:auto"><br>
  <sub>半高挡片</sub>
</td>
<td width="75%" valign="top" style="border:0;padding:0">
  <b>型号</b>：YuanNIC-NM40-B（<code>YN4X010GVU3PB</code>）<br>
  <b>FPGA</b>：AMD Virtex UltraScale+ VU3P（<code>xcvu3p-ffvc1517-2-i</code>），Vivado 2026.2<br>
  <b>网口</b>：4 × 10G SFP+（4 口 10G MAC）<br>
  <b>主机接口</b>：PCIe Gen3 x16，QDMA（4 个 PF，每 PF 对应一个 SFP+ 口）<br>
  <b>基础设计</b>：AMD OpenNIC shell<br>
  <b>现有功能</b>：网卡；flash 在线升级（base / active 双镜像，出错回退）
</td>
</tr>
</table>

YuanNIC-NM40-B 为半高半长板卡，全高 / 半高两种挡片只差挡片，板卡本体与 4 个 SFP+ 端口相同。
打流测试用外部 ConnectX-7 + DPDK，卡上原有的硬件测试仪已从 active 版本移除，资源留给 PQC / 国密加速。

## 仓库结构

```
code/vivado/YuanNIC-NM100-A/   NM100-A 工程（active = release 主线，boot = base/golden，出错回退用）
code/vivado/YuanNIC-NM40-B/    NM40-B 工程（4 × 10G，active / boot 同上）
code/kernel/                   Linux 内核驱动 yuannic.ko（网卡 + 控制字符设备 /dev/yuannic）
code/ynictrl/                  flash 烧写 / 管理工具 ynictrl
code/pqc/                      OpenSSL provider yuanpqc + FPGA 引擎的软件设备模拟器（C 参考模型）
code/dpdk/                     DPDK QDMA PMD（net_qdma，AXI-Stream 模式）
code/github/                   第三方开源代码原样导入
deploy/                        依赖安装、烧写、功能测试、基线测试、寄存器调试脚本
docs/                          板卡手册、寄存器表、flash 分区与多重引导文档、图示与标识（image/、logo/）
```

`code/github/` 下的第三方源码保持上游原样，只做 out-of-tree 编译，各目录保留自己的许可证：

| 目录 | 上游 | 版本 | 许可证 |
|---|---|---|---|
| `Tongsuo/` | [Tongsuo](https://github.com/Tongsuo-Project/Tongsuo) | 8.5.0（OpenSSL 3.5.4） | Apache-2.0 |
| `nginx/` | [nginx](https://github.com/nginx/nginx) | 1.30.8 | BSD-2-Clause |
| `wrk/` | [wrk](https://github.com/wg/wrk) | `a211dd5` | Modified Apache-2.0 |
| `intel-ipsec-mb/` | [intel-ipsec-mb](https://github.com/intel/intel-ipsec-mb) | v3.0.0 | BSD-3-Clause |
| `cryptography-primitives/` | [cryptography-primitives](https://github.com/intel/cryptography-primitives) | v2.4.0 | Apache-2.0 |
| `QAT_Engine/` | [QAT_Engine](https://github.com/intel/QAT_Engine) | v2.3.0 | BSD-3-Clause |
| `ACVP-Server/` | [ACVP-Server](https://github.com/usnistgov/ACVP-Server) | `v1.1.0.44`（ML-KEM / ML-DSA 测试向量） | NIST 软件声明 |
| `verilator/` | [verilator](https://github.com/verilator/verilator) | v5.046 | LGPL-3.0 / Artistic-2.0 |
| `dpdk/` | [dpdk](https://github.com/DPDK/dpdk) | 25.11.4 | BSD-3-Clause / LGPL-2.1 |

## 快速开始

主机侧要求 Ubuntu 22.04.5 LTS、x86_64；FPGA 需要 Vivado 2026.2。

```sh
sudo deploy/yuansec_install.sh          # 安装编译依赖（apt，只用 Ubuntu 官方源）
make -C code                            # 内核驱动 yuannic.ko + 管理工具 ynictrl
sudo deploy/yuansec_install.sh github   # 第三方组件依赖
make -C code/github                     # 第三方组件，约 1 分钟，装到 output/github/install/
make -C code/pqc check                  # yuanpqc provider：ACVP 向量、EVP、TLS 握手测试
```

FPGA 工程用 Vivado 2026.2 打开对应的 `.xpr` 直接编译：`code/vivado/YuanNIC-NM100-A/active/YuanSec-2X100G.xpr`（boot 同名目录下是 base/golden 镜像），NM40-B 为 `YuanSec-4X10G.xpr`。

`deploy/` 下的脚本：

| 脚本 | 用途 |
|---|---|
| `yuansec_install.sh` | 编译依赖安装，按 `base` / `github` / `kernel` / `test` 分组 |
| `flash_and_init.sh` | 烧写镜像并完成驱动加载、网口配置 |
| `yuansec_func_test.sh` | 功能测试（一版一验）：镜像、驱动、链路、收发、计数器、复位、中断、TLS 握手等 PASS / FAIL 清单 |
| `yuansec_perf_test.sh` | 版本级回归基线：网口直连吞吐、引擎时延与吞吐、算法正确性、对称算法 |
| `yuancli` | BAR2 寄存器调试与 `reset` 等维护命令 |
| `yuannic_user_build.sh` | 生成用户包 |

## 技术路线

PQC 卸载分六个阶段推进，当前 P0–P3 已完成，P4 进行中：

| 阶段 | 内容 | 状态 |
|---|---|---|
| P0 环境与基线 | 铜锁编译；基线测试体系（无 QAT / AVX-512 / QAT / FPGA 六个场景）；纯软件基准 | 纯软件、AVX-512 两个场景已完成；QAT 场景待确认 |
| P1 软件 provider | `code/pqc/` 的 provider 骨架 + 软件设备模拟器，先做 ML-KEM-768 | **已完成**：yuanpqc（ML-KEM-512/768/1024）+ 模拟器；NIST ACVP 向量、混合组 TLS 握手、设备不可用时自动回退均已验证 |
| P2 RTL 仿真 | ML-KEM / ML-DSA 引擎，用 NIST ACVP 测试向量仿真 | **已完成**：ML-KEM-512/768/1024、SM4（ECB/CBC/CTR/GCM）、SM3 引擎 RTL 与仿真（NIST ACVP 向量）；ML-DSA 引擎随后续版本加入 |
| P3 上板联调 | BAR2 `0x100000` 寄存器窗口、驱动字符设备、provider 接硬件 | **已完成**：16 lane 并行，ML-KEM / SM4 / SM3 上板通过；provider 设备后端与自动回退已验证 |
| P4 性能 | QDMA 专用队列、异步、批量；与纯软件、QAT 对比 | 进行中：环 DMA 已接入数据面（尚未上板实测）；基准测试体系已建立 |
| P5 扩展 | 其他参数集、SLH-DSA、DPDK cryptodev、内核 crypto API | 待开始（SM4-CCM / XTS、ML-DSA 硬件接入在研） |

P1 的收获值得单独说一句：provider 骨架和软件模拟器先于 RTL 存在，让算法、接口与回退逻辑在没有硬件的情况下就能被验证。等到 P3 真正上板时，软件这一侧已经是通的。

## 相关项目

- [YuanRDMA](https://github.com/YuanGrid/YuanRDMA) — 400G RoCEv2 RDMA 智能网卡
- [YuanEdge](https://github.com/YuanGrid/YuanEdge) — CPU + GPU + FPGA 确定性具身智能
- [YuanLinear](https://github.com/YuanGrid/YuanLinear) — 面向 6G 前端的神经网络预失真

## 合作与联系

YuanSec 以开源方式推进。密码算法硬件实现、PQC 迁移工程化、安全数据面的协议解析与卸载、基线测试方法，都是我们希望共建的方向。

有意参与的单位或个人，欢迎通过邮件 [hfli@yuangrid.com](mailto:hfli@yuangrid.com) 或电话 / 微信 18362630238 与我们联系。

## 版权

Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）。[Apache-2.0](LICENSE)。

`code/github/` 下的第三方源码保留各自许可证（Apache-2.0、BSD、Modified Apache 2.0、LGPL 等），见各目录的 LICENSE 文件。
