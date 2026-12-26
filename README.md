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

<table width="100%">
<thead>
<tr><th align="left" width="292">型号</th><th align="left" width="253">名称</th><th align="left" width="603">接口</th><th align="left" width="253">镜像前缀</th></tr>
</thead>
<tbody>
<tr><td align="left"><b>YuanNIC-NM100-A</b></td><td align="left"><code>YN2X100GVU3PA</code></td><td align="left">2 × 100G QSFP28（CMAC，RS-FEC）</td><td align="left"><code>YN2X100GVU3PA</code></td></tr>
<tr><td align="left"><b>YuanNIC-NM40-B</b></td><td align="left"><code>YN4X010GVU3PB</code></td><td align="left">4 × 10G SFP+</td><td align="left"><code>YN4X010GVU3PB</code></td></tr>
</tbody>
</table>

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

<table width="100%">
<thead>
<tr><th align="left" width="345">组合</th><th align="left" width="122">1 核</th><th align="left" width="122">4 核</th><th align="left" width="122">8 核</th><th align="left" width="122">8 核扩展效率</th><th align="left" width="304">服务端 µs/连接（1 / 4 / 8 核）</th><th align="left" width="142">客户端 µs/连接</th><th align="left" width="122">相对 K1</th></tr>
</thead>
<tbody>
<tr><td align="left">K1 X25519 + ECDSA P-256</td><td align="left">4,423</td><td align="left">17,147</td><td align="left">34,033</td><td align="left">96%</td><td align="left">226 / 228 / 227</td><td align="left">374</td><td align="left">1.00</td></tr>
<tr><td align="left">K2 X25519MLKEM768 + ECDSA P-256</td><td align="left">3,521</td><td align="left">13,698</td><td align="left">27,041</td><td align="left">96%</td><td align="left">284 / 287 / 286</td><td align="left">478</td><td align="left">0.80</td></tr>
<tr><td align="left">K3 X25519MLKEM768 + ML-DSA-65</td><td align="left">813</td><td align="left">3,178</td><td align="left">6,286</td><td align="left">97%</td><td align="left">1,230 / 1,235 / 1,239</td><td align="left">589</td><td align="left">0.19</td></tr>
<tr><td align="left">K4 curveSM2 + SM2</td><td align="left">2,252</td><td align="left">8,781</td><td align="left">17,361</td><td align="left">96%</td><td align="left">444 / 447 / 448</td><td align="left">635</td><td align="left">0.51</td></tr>
<tr><td align="left">K5 curveSM2MLKEM768 + SM2</td><td align="left">1,973</td><td align="left">7,641</td><td align="left">15,097</td><td align="left">96%</td><td align="left">507 / 515 / 515</td><td align="left">752</td><td align="left">0.45</td></tr>
<tr><td align="left">K6 curveSM2MLKEM768 + ML-DSA-65</td><td align="left">671</td><td align="left">2,588</td><td align="left">5,144</td><td align="left">96%</td><td align="left">1,493 / 1,511 / 1,513</td><td align="left">894</td><td align="left">0.15</td></tr>
<tr><td align="left">K7 SecP256r1MLKEM768 + ECDSA P-256</td><td align="left">3,157</td><td align="left">12,369</td><td align="left">24,422</td><td align="left">97%</td><td align="left">317 / 318 / 319</td><td align="left">514</td><td align="left">0.72</td></tr>
<tr><td align="left">K8 X25519 + RSA-2048</td><td align="left">1,804</td><td align="left">6,933</td><td align="left">13,403</td><td align="left">93%</td><td align="left">555 / 566 / 580</td><td align="left">307</td><td align="left">0.40</td></tr>
</tbody>
</table>

空载握手时延（1 核，客户端校验证书链）：K3 p50 1,585 µs / p99 4,407 µs。

#### HTTPS 吞吐（长连接，Gbit/s）

<table width="100%">
<thead>
<tr><th align="left" width="449">套件</th><th align="right" width="317">1 核</th><th align="right" width="317">4 核</th><th align="right" width="317">8 核</th></tr>
</thead>
<tbody>
<tr><td align="left">AES-128-GCM</td><td align="right">16.55</td><td align="right">62.02</td><td align="right">124.54</td></tr>
<tr><td align="left">AES-256-GCM</td><td align="right">16.18</td><td align="right">60.64</td><td align="right">120.77</td></tr>
<tr><td align="left">ChaCha20-Poly1305</td><td align="right">10.92</td><td align="right">41.31</td><td align="right">83.09</td></tr>
<tr><td align="left">SM4-GCM</td><td align="right">0.83</td><td align="right">3.32</td><td align="right">6.64</td></tr>
</tbody>
</table>

#### 原语时延（单核，铜锁 8.5.0 纯软件，µs/次）

<table width="100%">
<thead>
<tr><th align="left" width="193">算法</th><th align="left" width="209">keygen / sign</th><th align="left" width="257">encaps / verify</th><th align="left" width="241">decaps / derive</th><th align="left" width="499">备注</th></tr>
</thead>
<tbody>
<tr><td align="left">ML-KEM-512</td><td align="left">—</td><td align="left">18.20</td><td align="left">27.60</td><td align="left"></td></tr>
<tr><td align="left">ML-KEM-768</td><td align="left">41.2</td><td align="left">23.40</td><td align="left">36.30</td><td align="left">keygen 为 fpga 对照实测的软件值</td></tr>
<tr><td align="left">ML-KEM-1024</td><td align="left">—</td><td align="left">31.00</td><td align="left">47.60</td><td align="left"></td></tr>
<tr><td align="left">ML-DSA-65</td><td align="left">975</td><td align="left">—</td><td align="left">—</td><td align="left">签名</td></tr>
<tr><td align="left">SM2</td><td align="left">84.00（sign）</td><td align="left">166.40（verify）</td><td align="left">123.00（ECDH）</td><td align="left"></td></tr>
<tr><td align="left">ECDSA-P256</td><td align="left">27.90（sign）</td><td align="left">84.00（verify）</td><td align="left">—</td><td align="left"></td></tr>
<tr><td align="left">X25519</td><td align="left">—</td><td align="left">—</td><td align="left">39.30</td><td align="left">derive</td></tr>
</tbody>
</table>

#### SM4 / SM3 单核基线

<table width="100%">
<thead>
<tr><th align="left" width="671">算法 / 实现</th><th align="left" width="499">吞吐</th><th align="left" width="230">每字节</th></tr>
</thead>
<tbody>
<tr><td align="left">SM4-GCM，铜锁 C 实现（16 KB 块）</td><td align="left">0.867 Gbit/s（108.4 MB/s）</td><td align="left">9.22 ns/B</td></tr>
<tr><td align="left">SM3，铜锁 C 实现（16 KB 块）</td><td align="left">2.43 Gbit/s（303.2 MB/s）</td><td align="left">3.30 ns/B</td></tr>
<tr><td align="left">AES-128-GCM，铜锁（16 KB 块，对照）</td><td align="left">106 Gbit/s（13.21 GB/s）</td><td align="left">0.075 ns/B</td></tr>
</tbody>
</table>

SM4 不同软件实现的单核对比（16 KB）：铜锁 C 的 ECB / CBC / CTR / GCM 为 0.78–0.89 Gbit/s；内核 `sm4-aesni-avx2` 的 CTR / CBC 解密约 4.4 Gbit/s、GCM（8 KB）3.3 Gbit/s；cryptography-primitives 2.4.0 的 16 路 AVX-512+GFNI 实现 GCM 18.0 Gbit/s（只有 1 路消息时 1.1 Gbit/s）。CBC 加密无法并行，所有实现都在 0.54–0.78 Gbit/s。

### AVX-512 对照（`avx512`，2026-12-05）

QAT_SW 场景，K5 / K6（curveSM2MLKEM768）在 QAT_Engine 的 EC keymgmt 下不兼容未测。

<table width="100%">
<thead>
<tr><th align="left" width="638">项目</th><th align="left" width="268">1 核</th><th align="left" width="247">4 核</th><th align="left" width="247">8 核</th></tr>
</thead>
<tbody>
<tr><td align="left">K1 新建（次/秒）</td><td align="left">3,660</td><td align="left">14,192</td><td align="left">28,111</td></tr>
<tr><td align="left">K2 新建（次/秒）</td><td align="left">3,171</td><td align="left">12,386</td><td align="left">24,227</td></tr>
<tr><td align="left">K3 新建（次/秒）</td><td align="left">1,779</td><td align="left">6,935</td><td align="left">13,668</td></tr>
<tr><td align="left">K3 服务端 µs/连接</td><td align="left">563</td><td align="left">567</td><td align="left">567</td></tr>
<tr><td align="left">AES-128-GCM 吞吐（Gbit/s）</td><td align="left">16.24</td><td align="left">61.29</td><td align="left">121.64</td></tr>
<tr><td align="left">SM4-GCM 吞吐（Gbit/s）</td><td align="left">0.83</td><td align="left">3.31</td><td align="left">6.62</td></tr>
<tr><td align="left">ML-KEM-768 encaps（µs）</td><td align="left">25.4</td><td align="left">—</td><td align="left">—</td></tr>
<tr><td align="left">ML-DSA-65 sign（µs）</td><td align="left">260</td><td align="left">—</td><td align="left">—</td></tr>
<tr><td align="left">K3 空载握手时延 p50 / p99（µs）</td><td align="left">1,045 / 1,597</td><td align="left">—</td><td align="left">—</td></tr>
</tbody>
</table>

### 国密 TLCP（K9 / K10，2026-12-11）

协议版本 NTLSv1.1、双证书，客户端 6 个单线程 wrk（CPU 10–15）；5.15 环境与上面相同（16 核窗口内测量）。

<table width="100%">
<thead>
<tr><th align="left" width="432">组合</th><th align="left" width="301">1 / 4 / 8 核新建/秒</th><th align="left" width="393">服务端 µs/连接（1 / 4 / 8 核）</th><th align="left" width="275">空载握手 p50 / p99 µs</th></tr>
</thead>
<tbody>
<tr><td align="left">K9 ECC-SM2-SM4-GCM-SM3（静态）</td><td align="left">3,172 / 11,082 / 10,967</td><td align="left">315 / 313 / 318</td><td align="left">1,149.6 / 1,168.2</td></tr>
<tr><td align="left">K10 ECDHE-SM2-SM4-GCM-SM3（双向）</td><td align="left">856 / 3,378 / 6,620</td><td align="left">1,170 / 1,181 / 1,189</td><td align="left">2,538.5 / 2,568.9</td></tr>
</tbody>
</table>

K9 的 8 核新建数受客户端 6 核限制（服务端 CPU 只有 44%），多核档以服务端 µs/连接为准。

### 固件版本基线（每个版本一测）

`deploy/yuansec_perf_test.sh -l standard --mode engine`，每项 30 秒、全程绑核，结果落 `deploy/results/<run_id>/`（`summary.md` + `results.csv` + `env.txt`）。
网口吞吐：`yuannic.ko` + iperf3 15 进程单向，两个 100G 口用光纤直连（CMAC 真实收发），PCIe% = 2 × 单向 / 126.03 Gbit/s；HTTPS：nginx + 铜锁，1 MiB 响应、wrk 长连接；引擎回环：`/dev/yuanpqc` PIO 同步 ioctl 1000 次。

<table width="100%">
<thead>
<tr><th align="left" width="90">版本</th><th align="left" width="90">日期</th><th align="left" width="428">关键变化</th><th align="left" width="160">TCP A→B 发送 / 接收 Gbps（PCIe%）</th><th align="left" width="160">TCP B→A 发送 / 接收 Gbps（PCIe%）</th><th align="left" width="151">HTTPS PQC req/s（Gbps / PCIe%）</th><th align="left" width="156">HTTPS 国密 req/s（Gbps / PCIe%）</th><th align="left" width="90">引擎回环 64B p50</th><th align="left" width="90">引擎回环 8KB p50</th><th align="left" width="90">RSS 8 队列</th></tr>
</thead>
<tbody>
<tr><td align="left">R26.12.03-B0023</td><td align="left">2026-12-09</td><td align="left">修复 <code>rr_arbiter</code> 队列指针越界导致的 C2H 停摆；测试仪删除后的第一版</td><td align="left">56.36 / 54.11（89.4 / 85.9）</td><td align="left">44.44 / 43.88（70.5 / 69.6）</td><td align="left">6921（58.06 / 92.1）</td><td align="left">1374（11.53 / 18.3）</td><td align="left">30.0 µs</td><td align="left">1970.9 µs</td><td align="left">1.07×</td></tr>
<tr><td align="left">R26.12.04-B0030</td><td align="left">2026-12-22</td><td align="left">引擎 RTL 时序整改（WNS +0.020）；引擎完成中断改为复用 PF0 user 向量（队列向量保持 8 个）</td><td align="left">42.24 / 41.39（67.0 / 65.7）</td><td align="left">48.31 / 47.23（76.7 / 75.0）</td><td align="left">6139（51.5 / 81.7）</td><td align="left">1363（11.43 / 18.1）</td><td align="left">27.4 µs</td><td align="left">1984.1 µs</td><td align="left">1.10×</td></tr>
<tr><td align="left">R26.12.04-B0031</td><td align="left">2026-12-23</td><td align="left">引擎中断接 QDMA + ML-KEM 接入 16 lane 引擎；provider 异步；ML-KEM 上板 ACVP 通过</td><td align="left">54.31 / 52.64（86.2 / 83.5）</td><td align="left">52.81 / 48.50（83.8 / 77.0）</td><td align="left">6687（56.09 / 89.0）</td><td align="left">1365（11.45 / 18.2）</td><td align="left">27.82 µs</td><td align="left">1981.84 µs</td><td align="left">1.02×</td></tr>
<tr><td align="left">R26.12.04-B0033</td><td align="left">2026-12-24</td><td align="left">环（ring）控制器首次进整片；WNS +0.024 / WHS +0.010</td><td align="left">53.58 / 53.13（85.0 / 84.3）</td><td align="left">49.15 / 48.43（78.0 / 76.9）</td><td align="left">6698（56.19 / 89.2）</td><td align="left">1366（11.46 / 18.2）</td><td align="left">27.80 µs</td><td align="left">1981.11 µs</td><td align="left">1.08×</td></tr>
<tr><td align="left">R26.12.04-B0035</td><td align="left">2026-12-25</td><td align="left">环数据面接入顶层；WNS +0.015 / WHS +0.010；驱动轮询优化</td><td align="left">52.27 / 50.45（82.9 / 80.1）</td><td align="left">49.03 / 46.88（77.8 / 74.4）</td><td align="left">6671（55.96 / 88.8）</td><td align="left">1362（11.43 / 18.1）</td><td align="left">21.06 µs</td><td align="left">1978.18 µs</td><td align="left">1.07×</td></tr>
</tbody>
</table>

各版本引擎 PIO 回环（p50，括号内为 p99）：

<table width="100%">
<thead>
<tr><th align="left" width="191">版本</th><th align="left" width="270">64 B</th><th align="left" width="270">512 B</th><th align="left" width="302">4 KB</th><th align="left" width="366">8 KB</th></tr>
</thead>
<tbody>
<tr><td align="left">B0023</td><td align="left">30.0 µs（37.1）</td><td align="left">136.9 µs（146.2）</td><td align="left">995.5 µs（1,101.2）</td><td align="left">1,970.9 µs（2,080.8）</td></tr>
<tr><td align="left">B0030</td><td align="left">27.4 µs</td><td align="left">—</td><td align="left">—</td><td align="left">1,984.1 µs</td></tr>
<tr><td align="left">B0031</td><td align="left">27.82 µs（28.11）</td><td align="left">135.34 µs</td><td align="left">998.12 µs</td><td align="left">1,981.84 µs（1,994.83）</td></tr>
<tr><td align="left">B0033</td><td align="left">27.80 µs（28.08）</td><td align="left">134.72 µs</td><td align="left">998.52 µs</td><td align="left">1,981.11 µs（1,989.47）</td></tr>
<tr><td align="left">B0035</td><td align="left">21.06 µs（21.53）</td><td align="left">133.82 µs</td><td align="left">991.72 µs</td><td align="left">1,978.18 µs（1,986.14）</td></tr>
</tbody>
</table>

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

<table width="100%">
<thead>
<tr><th align="left" width="314">目录</th><th align="left" width="301">上游</th><th align="left" width="484">版本</th><th align="left" width="301">许可证</th></tr>
</thead>
<tbody>
<tr><td align="left"><code>Tongsuo/</code></td><td align="left"><a href="https://github.com/Tongsuo-Project/Tongsuo">Tongsuo</a></td><td align="left">8.5.0（OpenSSL 3.5.4）</td><td align="left">Apache-2.0</td></tr>
<tr><td align="left"><code>nginx/</code></td><td align="left"><a href="https://github.com/nginx/nginx">nginx</a></td><td align="left">1.30.8</td><td align="left">BSD-2-Clause</td></tr>
<tr><td align="left"><code>wrk/</code></td><td align="left"><a href="https://github.com/wg/wrk">wrk</a></td><td align="left"><code>a211dd5</code></td><td align="left">Modified Apache-2.0</td></tr>
<tr><td align="left"><code>intel-ipsec-mb/</code></td><td align="left"><a href="https://github.com/intel/intel-ipsec-mb">intel-ipsec-mb</a></td><td align="left">v3.0.0</td><td align="left">BSD-3-Clause</td></tr>
<tr><td align="left"><code>cryptography-primitives/</code></td><td align="left"><a href="https://github.com/intel/cryptography-primitives">cryptography-primitives</a></td><td align="left">v2.4.0</td><td align="left">Apache-2.0</td></tr>
<tr><td align="left"><code>QAT_Engine/</code></td><td align="left"><a href="https://github.com/intel/QAT_Engine">QAT_Engine</a></td><td align="left">v2.3.0</td><td align="left">BSD-3-Clause</td></tr>
<tr><td align="left"><code>ACVP-Server/</code></td><td align="left"><a href="https://github.com/usnistgov/ACVP-Server">ACVP-Server</a></td><td align="left"><code>v1.1.0.44</code>（ML-KEM / ML-DSA 测试向量）</td><td align="left">NIST 软件声明</td></tr>
<tr><td align="left"><code>verilator/</code></td><td align="left"><a href="https://github.com/verilator/verilator">verilator</a></td><td align="left">v5.046</td><td align="left">LGPL-3.0 / Artistic-2.0</td></tr>
<tr><td align="left"><code>dpdk/</code></td><td align="left"><a href="https://github.com/DPDK/dpdk">dpdk</a></td><td align="left">25.11.4</td><td align="left">BSD-3-Clause / LGPL-2.1</td></tr>
</tbody>
</table>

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

<table width="100%">
<thead>
<tr><th align="left" width="258">脚本</th><th align="left" width="1142">用途</th></tr>
</thead>
<tbody>
<tr><td align="left"><code>yuansec_install.sh</code></td><td align="left">编译依赖安装，按 <code>base</code> / <code>github</code> / <code>kernel</code> / <code>test</code> 分组</td></tr>
<tr><td align="left"><code>flash_and_init.sh</code></td><td align="left">烧写镜像并完成驱动加载、网口配置</td></tr>
<tr><td align="left"><code>yuansec_func_test.sh</code></td><td align="left">功能测试（一版一验）：镜像、驱动、链路、收发、计数器、复位、中断、TLS 握手等 PASS / FAIL 清单</td></tr>
<tr><td align="left"><code>yuansec_perf_test.sh</code></td><td align="left">版本级回归基线：网口直连吞吐、引擎时延与吞吐、算法正确性、对称算法</td></tr>
<tr><td align="left"><code>yuancli</code></td><td align="left">BAR2 寄存器调试与 <code>reset</code> 等维护命令</td></tr>
<tr><td align="left"><code>yuannic_user_build.sh</code></td><td align="left">生成用户包</td></tr>
</tbody>
</table>

## 技术路线

PQC 卸载分六个阶段推进，当前 P0–P3 已完成，P4 进行中：

<table width="100%">
<thead>
<tr><th align="left" width="107">阶段</th><th align="left" width="509">内容</th><th align="left" width="784">状态</th></tr>
</thead>
<tbody>
<tr><td align="left">P0 环境与基线</td><td align="left">铜锁编译；基线测试体系（无 QAT / AVX-512 / QAT / FPGA 六个场景）；纯软件基准</td><td align="left">纯软件、AVX-512 两个场景已完成；QAT 场景待确认</td></tr>
<tr><td align="left">P1 软件 provider</td><td align="left"><code>code/pqc/</code> 的 provider 骨架 + 软件设备模拟器，先做 ML-KEM-768</td><td align="left"><b>已完成</b>：yuanpqc（ML-KEM-512/768/1024）+ 模拟器；NIST ACVP 向量、混合组 TLS 握手、设备不可用时自动回退均已验证</td></tr>
<tr><td align="left">P2 RTL 仿真</td><td align="left">ML-KEM / ML-DSA 引擎，用 NIST ACVP 测试向量仿真</td><td align="left"><b>已完成</b>：ML-KEM-512/768/1024、SM4（ECB/CBC/CTR/GCM）、SM3 引擎 RTL 与仿真（NIST ACVP 向量）；ML-DSA 引擎随后续版本加入</td></tr>
<tr><td align="left">P3 上板联调</td><td align="left">BAR2 <code>0x100000</code> 寄存器窗口、驱动字符设备、provider 接硬件</td><td align="left"><b>已完成</b>：16 lane 并行，ML-KEM / SM4 / SM3 上板通过；provider 设备后端与自动回退已验证</td></tr>
<tr><td align="left">P4 性能</td><td align="left">QDMA 专用队列、异步、批量；与纯软件、QAT 对比</td><td align="left">进行中：环 DMA 已接入数据面（尚未上板实测）；基准测试体系已建立</td></tr>
<tr><td align="left">P5 扩展</td><td align="left">其他参数集、SLH-DSA、DPDK cryptodev、内核 crypto API</td><td align="left">待开始（SM4-CCM / XTS、ML-DSA 硬件接入在研）</td></tr>
</tbody>
</table>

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
