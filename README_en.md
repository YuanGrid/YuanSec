# YuanGrid / YuanSec

English | [简体中文](README.md)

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
  <img src="https://img.shields.io/badge/SM%20SERIES-SM2%20%7C%20SM4-612B9B?style=flat-square&labelColor=B48B2E" alt="SM Series SM2 | SM4">
  <img src="https://img.shields.io/badge/OFFLOAD-IPSEC%20%7C%20MACSEC-612B9B?style=flat-square&labelColor=B48B2E" alt="OFFLOAD IPSEC | MACSEC">
  <img src="https://img.shields.io/badge/LICENSE-APACHE--2.0-612B9B?style=flat-square&labelColor=B48B2E" alt="LICENSE APACHE-2.0">
</p>

YuanSec is the open-source post-quantum cryptography (PQC) hardware offload project from [YuanGrid](http://www.yuangrid.com). This repository holds the YuanSec source: FPGA projects, the Linux kernel driver, the management tool, the OpenSSL provider and the deployment scripts.

Two boards are supported, both on AMD Virtex UltraScale+ VU3P with the OpenNIC shell; PQC offload targets NM100-A first.

<table width="100%">
<thead>
<tr><th align="left" width="296">Model</th><th align="left" width="256">Name</th><th align="left" width="592">Interface</th><th align="left" width="256">Image prefix</th></tr>
</thead>
<tbody>
<tr><td align="left"><b>YuanNIC-NM100-A</b></td><td align="left"><code>YN2X100GVU3PA</code></td><td align="left">2 × 100G QSFP28 (CMAC, RS-FEC)</td><td align="left"><code>YN2X100GVU3PA</code></td></tr>
<tr><td align="left"><b>YuanNIC-NM40-B</b></td><td align="left"><code>YN4X010GVU3PB</code></td><td align="left">4 × 10G SFP+</td><td align="left"><code>YN4X010GVU3PB</code></td></tr>
</tbody>
</table>

## Baseline performance

The baselines come in two kinds: **software / accelerator scenario comparison** answers "how far apart are software and hardware", and **firmware version regression** answers "is this image faster or slower than the previous release". Every test pins cores, runs each point for 30 s (3 × 10 s, median), and checks that the machine is idle before starting.

### Test environment and method

Machine: Xeon Gold 6454S (Sapphire Rapids, 32 cores without SMT, fixed 2.8 GHz; AES-NI / VAES / VPCLMULQDQ / GFNI / AVX-512, no SM4-NI), Linux 5.15.0-208-generic.
Software: Tongsuo 8.5.0 (OpenSSL 3.5.4, `enable-ec_sm2p_64_gcc_128`), nginx 1.30.8 as the server, wrk (`a211dd5`, with the handshake busy-loop patch) as the client.
Server nginx workers are pinned (1 / 4 / 8 cores map to CPU 2 / 2–5 / 2–9), 20 single-thread wrk clients are pinned to CPUs 12–31 and the latency client to CPU 1; during measurement the server frequency stays at 2800 MHz, errors are 0, and run-to-run variation is ≤ 1.5%.

Scenarios:
- `sw`: Tongsuo default provider, pure software baseline;
- `avx512`: QAT_Engine 2.3.0 QAT_SW (ML-KEM / ML-DSA via AVX-512 code in Intel IPsec MB 3.0.0; ECDSA / ECDH / SM2 / SM3 / SM4 via multi-buffer code in cryptography-primitives 2.4.0);
- `fpga`: server ML-KEM on the FPGA engine, ML-DSA falls back to the default provider;
- `fpga_qat` and the QAT hardware scenario: planned (QAT needs kernel IOMMU parameters).

Handshake combinations: K1 X25519 + ECDSA P-256 (classic); K2 X25519MLKEM768 + ECDSA P-256; K3 X25519MLKEM768 + ML-DSA-65 (full PQC); K4 curveSM2 + SM2; K5 curveSM2MLKEM768 + SM2; K6 curveSM2MLKEM768 + ML-DSA-65; K7 SecP256r1MLKEM768 + ECDSA P-256; K8 X25519 + RSA-2048; K9 ECC-SM2-SM4-GCM-SM3 (TLCP static); K10 ECDHE-SM2-SM4-GCM-SM3 (TLCP mutual).

How to run:

```sh
# Software scenario baseline: 1 / 4 / 8 server cores, about 30 minutes
test/pqc_baseline/run_baseline.sh -s sw
# Firmware version regression (standard items: net,nic,ssl_pqc,ssl_gm,engine,algo,sym)
sudo deploy/yuansec_perf_test.sh -l standard --mode engine
# Only NIC and HTTPS
sudo deploy/yuansec_perf_test.sh -l standard -t net,nic,ssl_pqc,ssl_gm
# Compare with the previous release
test/pqc_baseline/compare_results.py results/<old>/results.csv results/<new>/results.csv
```

### Software baseline (`sw`, 2026-12-05)

#### TLS 1.3 new connections (connections/s)

Every connection performs a full TLS 1.3 handshake.

<table width="100%">
<thead>
<tr><th align="left" width="317">Combination</th><th align="left" width="112">1 core</th><th align="left" width="112">4 cores</th><th align="left" width="112">8 cores</th><th align="left" width="131">8-core scaling</th><th align="left" width="299">Server µs/connection (1 / 4 / 8)</th><th align="left" width="187">Client µs/connection</th><th align="left" width="131">Relative to K1</th></tr>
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

Unloaded handshake latency (1 core, client validates the certificate chain): K3 p50 1,585 µs / p99 4,407 µs.

#### HTTPS throughput (keep-alive, Gbit/s)

<table width="100%">
<thead>
<tr><th align="left" width="449">Suite</th><th align="left" width="317">1 core</th><th align="left" width="317">4 cores</th><th align="left" width="317">8 cores</th></tr>
</thead>
<tbody>
<tr><td align="left">AES-128-GCM</td><td align="left">16.55</td><td align="left">62.02</td><td align="left">124.54</td></tr>
<tr><td align="left">AES-256-GCM</td><td align="left">16.18</td><td align="left">60.64</td><td align="left">120.77</td></tr>
<tr><td align="left">ChaCha20-Poly1305</td><td align="left">10.92</td><td align="left">41.31</td><td align="left">83.09</td></tr>
<tr><td align="left">SM4-GCM</td><td align="left">0.83</td><td align="left">3.32</td><td align="left">6.64</td></tr>
</tbody>
</table>

#### Primitive latency (single core, Tongsuo 8.5.0 pure software, µs/op)

<table width="100%">
<thead>
<tr><th align="left" width="156">Algorithm</th><th align="left" width="169">keygen / sign</th><th align="left" width="194">encaps / verify</th><th align="left" width="194">decaps / derive</th><th align="left" width="687">Note</th></tr>
</thead>
<tbody>
<tr><td align="left">ML-KEM-512</td><td align="left">—</td><td align="left">18.20</td><td align="left">27.60</td><td align="left"></td></tr>
<tr><td align="left">ML-KEM-768</td><td align="left">41.2</td><td align="left">23.40</td><td align="left">36.30</td><td align="left">keygen is the software value from the <code>fpga</code> comparison</td></tr>
<tr><td align="left">ML-KEM-1024</td><td align="left">—</td><td align="left">31.00</td><td align="left">47.60</td><td align="left"></td></tr>
<tr><td align="left">ML-DSA-65</td><td align="left">975</td><td align="left">—</td><td align="left">—</td><td align="left">sign</td></tr>
<tr><td align="left">SM2</td><td align="left">84.00 (sign)</td><td align="left">166.40 (verify)</td><td align="left">123.00 (ECDH)</td><td align="left"></td></tr>
<tr><td align="left">ECDSA-P256</td><td align="left">27.90 (sign)</td><td align="left">84.00 (verify)</td><td align="left">—</td><td align="left"></td></tr>
<tr><td align="left">X25519</td><td align="left">—</td><td align="left">—</td><td align="left">39.30</td><td align="left">derive</td></tr>
</tbody>
</table>

#### SM4 / SM3 single-core baseline

<table width="100%">
<thead>
<tr><th align="left" width="783">Algorithm / implementation</th><th align="left" width="417">Throughput</th><th align="left" width="200">Per byte</th></tr>
</thead>
<tbody>
<tr><td align="left">SM4-GCM, Tongsuo C implementation (16 KB block)</td><td align="left">0.867 Gbit/s (108.4 MB/s)</td><td align="left">9.22 ns/B</td></tr>
<tr><td align="left">SM3, Tongsuo C implementation (16 KB block)</td><td align="left">2.43 Gbit/s (303.2 MB/s)</td><td align="left">3.30 ns/B</td></tr>
<tr><td align="left">AES-128-GCM, Tongsuo (16 KB block, reference)</td><td align="left">106 Gbit/s (13.21 GB/s)</td><td align="left">0.075 ns/B</td></tr>
</tbody>
</table>

Single-core SM4 implementation comparison (16 KB): Tongsuo C ECB / CBC / CTR / GCM reaches 0.78–0.89 Gbit/s; kernel `sm4-aesni-avx2` reaches about 4.4 Gbit/s for CTR / CBC decrypt and 3.3 Gbit/s for GCM (8 KB); the 16-way AVX-512+GFNI implementation in cryptography-primitives 2.4.0 reaches 18.0 Gbit/s for GCM (1.1 Gbit/s with only one message in flight). CBC encryption cannot be parallelized and every implementation stays at 0.54–0.78 Gbit/s.

### AVX-512 comparison (`avx512`, 2026-12-05)

QAT_SW scenario; K5 / K6 (curveSM2MLKEM768) are incompatible with the QAT_Engine EC keymgmt and were not measured.

<table width="100%">
<thead>
<tr><th align="left" width="690">Item</th><th align="left" width="249">1 core</th><th align="left" width="230">4 cores</th><th align="left" width="230">8 cores</th></tr>
</thead>
<tbody>
<tr><td align="left">K1 new connections (/s)</td><td align="left">3,660</td><td align="left">14,192</td><td align="left">28,111</td></tr>
<tr><td align="left">K2 new connections (/s)</td><td align="left">3,171</td><td align="left">12,386</td><td align="left">24,227</td></tr>
<tr><td align="left">K3 new connections (/s)</td><td align="left">1,779</td><td align="left">6,935</td><td align="left">13,668</td></tr>
<tr><td align="left">K3 server µs/connection</td><td align="left">563</td><td align="left">567</td><td align="left">567</td></tr>
<tr><td align="left">AES-128-GCM throughput (Gbit/s)</td><td align="left">16.24</td><td align="left">61.29</td><td align="left">121.64</td></tr>
<tr><td align="left">SM4-GCM throughput (Gbit/s)</td><td align="left">0.83</td><td align="left">3.31</td><td align="left">6.62</td></tr>
<tr><td align="left">ML-KEM-768 encaps (µs)</td><td align="left">25.4</td><td align="left">—</td><td align="left">—</td></tr>
<tr><td align="left">ML-DSA-65 sign (µs)</td><td align="left">260</td><td align="left">—</td><td align="left">—</td></tr>
<tr><td align="left">K3 unloaded handshake p50 / p99 (µs)</td><td align="left">1,045 / 1,597</td><td align="left">—</td><td align="left">—</td></tr>
</tbody>
</table>

### Chinese TLCP (K9 / K10, 2026-12-11)

NTLSv1.1 with dual certificates; client is 6 single-thread wrk processes (CPUs 10–15); same machine and software as above (measured in a 16-core window).

<table width="100%">
<thead>
<tr><th align="left" width="361">Combination</th><th align="left" width="371">New connections/s (1 / 4 / 8 cores)</th><th align="left" width="339">Server µs/connection (1 / 4 / 8)</th><th align="left" width="329">Unloaded handshake p50 / p99 µs</th></tr>
</thead>
<tbody>
<tr><td align="left">K9 ECC-SM2-SM4-GCM-SM3 (static)</td><td align="left">3,172 / 11,082 / 10,967</td><td align="left">315 / 313 / 318</td><td align="left">1,149.6 / 1,168.2</td></tr>
<tr><td align="left">K10 ECDHE-SM2-SM4-GCM-SM3 (mutual)</td><td align="left">856 / 3,378 / 6,620</td><td align="left">1,170 / 1,181 / 1,189</td><td align="left">2,538.5 / 2,568.9</td></tr>
</tbody>
</table>

K9 at 8 cores is limited by the 6 client cores (server CPU only 44%); compare multi-core numbers by server µs/connection.

### Firmware version baseline (one run per image)

`deploy/yuansec_perf_test.sh -l standard --mode engine`, 30 s per point, cores pinned; results go to `deploy/results/<run_id>/` (`summary.md` + `results.csv` + `env.txt`).
NIC throughput: `yuannic.ko` + iperf3 with 15 processes, unidirectional, over the two 100G ports connected back-to-back by fibre (real CMAC traffic); PCIe% = 2 × unidirectional / 126.03 Gbit/s. HTTPS: nginx + Tongsuo, 1 MiB response, wrk keep-alive. Engine loopback: `/dev/yuanpqc` PIO synchronous ioctl, 1000 iterations.

<table width="100%">
<thead>
<tr><th align="left" width="90">Release</th><th align="left" width="90">Date</th><th align="left" width="507">Key change</th><th align="left" width="129">TCP A→B TX / RX Gbit/s (PCIe%)</th><th align="left" width="129">TCP B→A TX / RX Gbit/s (PCIe%)</th><th align="left" width="137">HTTPS PQC req/s (Gbit/s / PCIe%)</th><th align="left" width="133">HTTPS SM req/s (Gbit/s / PCIe%)</th><th align="left" width="99">Engine loopback 64B p50</th><th align="left" width="99">Engine loopback 8KB p50</th><th align="left" width="90">RSS 8 queues</th></tr>
</thead>
<tbody>
<tr><td align="left">R26.12.03-B0023</td><td align="left">2026-12-09</td><td align="left">Fixed the C2H stall caused by the <code>rr_arbiter</code> queue-pointer overrun; first release after the traffic tester was removed</td><td align="left">56.36 / 54.11 (89.4 / 85.9)</td><td align="left">44.44 / 43.88 (70.5 / 69.6)</td><td align="left">6921 (58.06 / 92.1)</td><td align="left">1374 (11.53 / 18.3)</td><td align="left">30.0 µs</td><td align="left">1970.9 µs</td><td align="left">1.07×</td></tr>
<tr><td align="left">R26.12.04-B0030</td><td align="left">2026-12-22</td><td align="left">Engine RTL timing fixes (WNS +0.020); engine completion interrupt shares the PF0 user vector (queue vectors stay at 8)</td><td align="left">42.24 / 41.39 (67.0 / 65.7)</td><td align="left">48.31 / 47.23 (76.7 / 75.0)</td><td align="left">6139 (51.5 / 81.7)</td><td align="left">1363 (11.43 / 18.1)</td><td align="left">27.4 µs</td><td align="left">1984.1 µs</td><td align="left">1.10×</td></tr>
<tr><td align="left">R26.12.04-B0031</td><td align="left">2026-12-23</td><td align="left">Engine interrupt wired to QDMA + ML-KEM on the 16-lane engine; async provider; ML-KEM ACVP passed on board</td><td align="left">54.31 / 52.64 (86.2 / 83.5)</td><td align="left">52.81 / 48.50 (83.8 / 77.0)</td><td align="left">6687 (56.09 / 89.0)</td><td align="left">1365 (11.45 / 18.2)</td><td align="left">27.82 µs</td><td align="left">1981.84 µs</td><td align="left">1.02×</td></tr>
<tr><td align="left">R26.12.04-B0033</td><td align="left">2026-12-24</td><td align="left">Ring controller in the full image for the first time; WNS +0.024 / WHS +0.010</td><td align="left">53.58 / 53.13 (85.0 / 84.3)</td><td align="left">49.15 / 48.43 (78.0 / 76.9)</td><td align="left">6698 (56.19 / 89.2)</td><td align="left">1366 (11.46 / 18.2)</td><td align="left">27.80 µs</td><td align="left">1981.11 µs</td><td align="left">1.08×</td></tr>
<tr><td align="left">R26.12.04-B0035</td><td align="left">2026-12-25</td><td align="left">Ring data path wired into the top level; WNS +0.015 / WHS +0.010; driver polling optimization</td><td align="left">52.27 / 50.45 (82.9 / 80.1)</td><td align="left">49.03 / 46.88 (77.8 / 74.4)</td><td align="left">6671 (55.96 / 88.8)</td><td align="left">1362 (11.43 / 18.1)</td><td align="left">21.06 µs</td><td align="left">1978.18 µs</td><td align="left">1.07×</td></tr>
</tbody>
</table>

Engine PIO loopback per release (p50, p99 in parentheses):

<table width="100%">
<thead>
<tr><th align="left" width="200">Release</th><th align="left" width="267">64 B</th><th align="left" width="267">512 B</th><th align="left" width="300">4 KB</th><th align="left" width="367">8 KB</th></tr>
</thead>
<tbody>
<tr><td align="left">B0023</td><td align="left">30.0 µs (37.1)</td><td align="left">136.9 µs (146.2)</td><td align="left">995.5 µs (1,101.2)</td><td align="left">1,970.9 µs (2,080.8)</td></tr>
<tr><td align="left">B0030</td><td align="left">27.4 µs</td><td align="left">—</td><td align="left">—</td><td align="left">1,984.1 µs</td></tr>
<tr><td align="left">B0031</td><td align="left">27.82 µs (28.11)</td><td align="left">135.34 µs</td><td align="left">998.12 µs</td><td align="left">1,981.84 µs (1,994.83)</td></tr>
<tr><td align="left">B0033</td><td align="left">27.80 µs (28.08)</td><td align="left">134.72 µs</td><td align="left">998.52 µs</td><td align="left">1,981.11 µs (1,989.47)</td></tr>
<tr><td align="left">B0035</td><td align="left">21.06 µs (21.53)</td><td align="left">133.82 µs</td><td align="left">991.72 µs</td><td align="left">1,978.18 µs (1,986.14)</td></tr>
</tbody>
</table>

B0023 reaches 33,133 / 7,253 / 1,002 / 507 req/s at 64 B / 512 B / 4 KB / 8 KB. ML-KEM-768 on the FPGA PIO path (`fpga` scenario, yuanpqc device backend) keygen / encaps / decaps in µs: B0031 775.9 / 345.8 / 245.6, B0033 777.1 / 346.2 / 246.8, B0035 772.3 / 341.2 / 242.8 (pure software 41.2 / 23.4 / 36.4); the PIO bottleneck is the host reading the BAR2 output buffer 32 bits at a time, and the ring / DMA path still awaits on-board measurement.

### Findings

- **A full-PQC certificate cuts the connection rate to 18.5% of the classic setup.** ML-DSA-65 signing takes about 79% of the server
  CPU per connection. Offloading both ML-KEM and ML-DSA raises the per-core ceiling about 5 times, so **the FPGA engine starts with ML-DSA**.
- With hybrid key exchange only, ML-KEM is 4–8% of the server CPU; offloading ML-KEM alone gains less than 10%.
- **QAT cannot replace the FPGA**: the QAT Gen4 hardware in this machine does not support ML-KEM or ML-DSA. In Intel's solution these
  run as AVX-512 software (IPsec MB) and still use CPU cores. The two complement each other: classic algorithms on QAT, PQC on the FPGA.
- **AVX-512 comparison**: ML-DSA-65 signing drops from 975 to 260 µs, and the full-PQC combination needs 567 instead of 1,235 server CPU µs
  per connection (2.18× new connections). ML-KEM is not faster, and classic algorithms such as X25519 get 10–21% slower in synchronous mode.
  **The FPGA has to beat the 260 µs AVX-512 signature**; one engine instance at 10,000 signatures/s equals only 2.6 AVX-512 cores.
- Chinese SM throughput is limited by SM4 (Tongsuo has no SM4 assembly on x86, 0.11 GB/s per core); SM4-GCM reaches only about 1/20
  of AES-GCM, a candidate for inline acceleration.
- The per-core connection rate barely changes with the core count (93–97% scaling at 8 cores), so scenarios are compared mainly by
  server CPU µs per connection.
- Across firmware releases: HTTPS PQC stays around 6,670 req/s (PCIe about 89%; the bottleneck is the NIC / PCIe, not ML-KEM), SM HTTPS
  around 1,365 req/s (SM2 software signing bottleneck), and the 64 B engine latency drops from 30.0 to 21.1 µs with the driver polling
  optimization; TCP throughput sits between 52 and 56 Gbit/s, varying with temperature and retransmissions. B0030 had about 60% lower
  PQC HTTPS when the driver gave the engine interrupt its own PF0 queue vector; it recovered after sharing the user vector, and the table
  uses the fixed measurements.

## Product specifications

<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr>
<td width="25%" valign="top" align="center" style="border:0;padding:0">
  <img src="https://cdn.jsdelivr.net/gh/YuanGrid/YuanSec@ed81694d/docs/image/YuanSec-100G-dual-port-full.png" alt="YuanNIC-NM100-A (full-height bracket)" width="100%" style="max-width:200px;height:auto"><br>
  <sub>full-height bracket</sub><br><br>
  <img src="https://cdn.jsdelivr.net/gh/YuanGrid/YuanSec@ed81694d/docs/image/YuanSec-100G-dual-port-half.png" alt="YuanNIC-NM100-A (half-height bracket)" width="100%" style="max-width:200px;height:auto"><br>
  <sub>half-height bracket</sub>
</td>
<td width="75%" valign="top" style="border:0;padding:0">
  <b>Model</b>: YuanNIC-NM100-A (<code>YN2X100GVU3PA</code>)<br>
  <b>FPGA</b>: AMD Virtex UltraScale+ VU3P (<code>xcvu3p-ffvc1517-2-i</code>), Vivado 2026.2<br>
  <b>Network</b>: 2 × 100G QSFP28 (CMAC, RS-FEC)<br>
  <b>Host interface</b>: PCIe Gen3 x16, QDMA (2 PFs, 512 queues), about 126 Gbit/s to the host<br>
  <b>Base design</b>: AMD OpenNIC shell<br>
  <b>Existing features</b>: NIC; in-field flash update (base / active dual images with fallback); PQC / SM offload engine (16 lanes, ML-KEM-512/768/1024, SM4 ECB/CBC/CTR/GCM, SM3, ring DMA); Linux kernel driver, DPDK PMD, OpenSSL provider (yuanpqc)
</td>
</tr>
</table>

The card is half-height, half-length; the bracket is chosen to suit the chassis slot. The table above shows the same card in both forms — full-height and half-height differ only in the bracket, the card and its ports are identical.
<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr>
<td width="25%" valign="top" align="center" style="border:0;padding:0">
  <img src="https://cdn.jsdelivr.net/gh/YuanGrid/YuanSec@08476d96/docs/image/YuanSec-4X10G-full.webp" alt="YuanNIC-NM40-B (full-height bracket)" width="100%" style="max-width:200px;height:auto"><br>
  <sub>full-height bracket</sub><br><br>
  <img src="https://cdn.jsdelivr.net/gh/YuanGrid/YuanSec@08476d96/docs/image/YuanSec-4X10G-half.webp" alt="YuanNIC-NM40-B (half-height bracket)" width="100%" style="max-width:200px;height:auto"><br>
  <sub>half-height bracket</sub>
</td>
<td width="75%" valign="top" style="border:0;padding:0">
  <b>Model</b>: YuanNIC-NM40-B (<code>YN4X010GVU3PB</code>)<br>
  <b>FPGA</b>: AMD Virtex UltraScale+ VU3P (<code>xcvu3p-ffvc1517-2-i</code>), Vivado 2026.2<br>
  <b>Network</b>: 4 × 10G SFP+ (four 10G MAC ports)<br>
  <b>Host interface</b>: PCIe Gen3 x16, QDMA (4 PFs, one per SFP+ port)<br>
  <b>Base design</b>: AMD OpenNIC shell<br>
  <b>Existing features</b>: NIC; in-field flash update (base / active dual images with fallback)
</td>
</tr>
</table>

YuanNIC-NM40-B is a half-height, half-length card; the full-height and half-height variants differ only in the bracket, the card and its four SFP+ ports are identical.
 Traffic generation for tests uses an external ConnectX-7 with DPDK; the on-card hardware traffic tester has been removed from the active image to free resources for PQC and SM acceleration.

## Repository layout

```
code/vivado/YuanNIC-NM100-A/   NM100-A projects (active = release line, boot = base/golden fallback)
code/vivado/YuanNIC-NM40-B/    NM40-B projects (4 x 10G, active / boot as above)
code/kernel/                   Linux kernel driver yuannic.ko (NIC + /dev/yuannic control device)
code/ynictrl/                  flash programming / management tool ynictrl
code/pqc/                      OpenSSL provider yuanpqc + software model of the FPGA engine (C reference model)
code/dpdk/                     DPDK QDMA PMD (net_qdma, AXI-Stream mode)
code/github/                   unmodified third-party open-source sources
deploy/                        dependency install, flashing, functional test, baseline test and register debug scripts
docs/                          board manual, register map, flash partition and multiboot docs, images and branding (image/, logo/)
```

Third-party sources under `code/github/` are kept unmodified and built out-of-tree; each keeps its own license:

<table width="100%">
<thead>
<tr><th align="left" width="320">Directory</th><th align="left" width="307">Upstream</th><th align="left" width="467">Version</th><th align="left" width="307">License</th></tr>
</thead>
<tbody>
<tr><td align="left"><code>Tongsuo/</code></td><td align="left"><a href="https://github.com/Tongsuo-Project/Tongsuo">Tongsuo</a></td><td align="left">8.5.0 (OpenSSL 3.5.4)</td><td align="left">Apache-2.0</td></tr>
<tr><td align="left"><code>nginx/</code></td><td align="left"><a href="https://github.com/nginx/nginx">nginx</a></td><td align="left">1.30.8</td><td align="left">BSD-2-Clause</td></tr>
<tr><td align="left"><code>wrk/</code></td><td align="left"><a href="https://github.com/wg/wrk">wrk</a></td><td align="left"><code>a211dd5</code></td><td align="left">Modified Apache-2.0</td></tr>
<tr><td align="left"><code>intel-ipsec-mb/</code></td><td align="left"><a href="https://github.com/intel/intel-ipsec-mb">intel-ipsec-mb</a></td><td align="left">v3.0.0</td><td align="left">BSD-3-Clause</td></tr>
<tr><td align="left"><code>cryptography-primitives/</code></td><td align="left"><a href="https://github.com/intel/cryptography-primitives">cryptography-primitives</a></td><td align="left">v2.4.0</td><td align="left">Apache-2.0</td></tr>
<tr><td align="left"><code>QAT_Engine/</code></td><td align="left"><a href="https://github.com/intel/QAT_Engine">QAT_Engine</a></td><td align="left">v2.3.0</td><td align="left">BSD-3-Clause</td></tr>
<tr><td align="left"><code>ACVP-Server/</code></td><td align="left"><a href="https://github.com/usnistgov/ACVP-Server">ACVP-Server</a></td><td align="left"><code>v1.1.0.44</code> (ML-KEM / ML-DSA vectors)</td><td align="left">NIST software notice</td></tr>
<tr><td align="left"><code>verilator/</code></td><td align="left"><a href="https://github.com/verilator/verilator">verilator</a></td><td align="left">v5.046</td><td align="left">LGPL-3.0 / Artistic-2.0</td></tr>
<tr><td align="left"><code>dpdk/</code></td><td align="left"><a href="https://github.com/DPDK/dpdk">dpdk</a></td><td align="left">25.11.4</td><td align="left">BSD-3-Clause / LGPL-2.1</td></tr>
</tbody>
</table>

## Getting started

Host side requires Ubuntu 22.04.5 LTS on x86_64; the FPGA projects need Vivado 2026.2.

```sh
sudo deploy/yuansec_install.sh          # install build dependencies (apt, Ubuntu official repos only)
make -C code                            # kernel driver yuannic.ko + management tool ynictrl
sudo deploy/yuansec_install.sh github   # dependencies for third-party components
make -C code/github                     # third-party components, about 1 minute, into output/github/install/
make -C code/pqc check                  # yuanpqc provider: ACVP vectors, EVP, TLS handshake tests
```

Open the relevant `.xpr` in Vivado 2026.2 to build the FPGA images: `code/vivado/YuanNIC-NM100-A/active/YuanSec-2X100G.xpr` (the `boot/` directory holds the base/golden image), and `YuanSec-4X10G.xpr` for NM40-B.

Scripts under `deploy/`:

<table width="100%">
<thead>
<tr><th align="left" width="193">Script</th><th align="left" width="1207">Purpose</th></tr>
</thead>
<tbody>
<tr><td align="left"><code>yuansec_install.sh</code></td><td align="left">dependency install, grouped as <code>base</code> / <code>github</code> / <code>kernel</code> / <code>test</code></td></tr>
<tr><td align="left"><code>flash_and_init.sh</code></td><td align="left">flash an image, load the driver and configure the ports</td></tr>
<tr><td align="left"><code>yuansec_func_test.sh</code></td><td align="left">functional test (per release): PASS / FAIL list for image, driver, link, traffic, counters, reset, interrupts, TLS handshakes</td></tr>
<tr><td align="left"><code>yuansec_perf_test.sh</code></td><td align="left">per-version regression baseline: direct-link throughput, engine latency and throughput, algorithm correctness, symmetric throughput</td></tr>
<tr><td align="left"><code>yuancli</code></td><td align="left">BAR2 register debug and maintenance commands such as <code>reset</code></td></tr>
<tr><td align="left"><code>yuannic_user_build.sh</code></td><td align="left">build the user package</td></tr>
</tbody>
</table>

## Technical roadmap

PQC offload proceeds in six stages; P0–P3 are complete and P4 is in progress:

<table width="100%">
<thead>
<tr><th align="left" width="120">Stage</th><th align="left" width="539">Content</th><th align="left" width="740">Status</th></tr>
</thead>
<tbody>
<tr><td align="left">P0 Environment and baseline</td><td align="left">Tongsuo build; baseline framework (six scenarios: no QAT / AVX-512 / QAT / FPGA and combinations); pure software baseline</td><td align="left">Pure software and AVX-512 baselines done; QAT scenario to be confirmed</td></tr>
<tr><td align="left">P1 Software provider</td><td align="left">Provider skeleton in <code>code/pqc/</code> + software device model, starting with ML-KEM-768</td><td align="left"><b>Done</b>: yuanpqc (ML-KEM-512/768/1024) + device model; NIST ACVP vectors, hybrid-group TLS handshakes, and automatic fallback when the device is unavailable all verified</td></tr>
<tr><td align="left">P2 RTL simulation</td><td align="left">ML-KEM / ML-DSA engines simulated with NIST ACVP vectors</td><td align="left"><b>Done</b>: ML-KEM-512/768/1024, SM4 (ECB/CBC/CTR/GCM) and SM3 engine RTL and simulation (NIST ACVP vectors); ML-DSA engine follows in a later release</td></tr>
<tr><td align="left">P3 Board bring-up</td><td align="left">BAR2 <code>0x100000</code> register window, driver character device, provider on real hardware</td><td align="left"><b>Done</b>: 16 parallel lanes; ML-KEM / SM4 / SM3 verified on board; provider device backend and automatic fallback verified</td></tr>
<tr><td align="left">P4 Performance</td><td align="left">Dedicated QDMA queues, async, batching; compared with software and QAT</td><td align="left">In progress: ring DMA integrated into the data path (not yet measured on board); baseline test framework in place</td></tr>
<tr><td align="left">P5 Extensions</td><td align="left">Other parameter sets, SLH-DSA, DPDK cryptodev, Linux crypto API</td><td align="left">Not started (SM4-CCM / XTS and ML-DSA hardware integration under development)</td></tr>
</tbody>
</table>

One thing from P1 is worth calling out: the provider skeleton and the software device model exist before the RTL does, so the algorithms, interface and fallback logic can all be verified without hardware. By the time P3 brings the card up, the software side is already working.

## Related projects

- [YuanRDMA](https://github.com/YuanGrid/YuanRDMA) — 400G RoCEv2 RDMA SmartNIC
- [YuanEdge](https://github.com/YuanGrid/YuanEdge) — deterministic embodied AI on CPU + GPU + FPGA
- [YuanLinear](https://github.com/YuanGrid/YuanLinear) — neural-network predistortion for 6G front-ends

## Contact

YuanSec is developed in the open. Hardware implementation of cryptographic algorithms, engineering the PQC migration, protocol parsing and offload in the security data plane, and baseline test methodology are all areas we want to build with others.

Reach us at [hfli@yuangrid.com](mailto:hfli@yuangrid.com) or by phone / WeChat at +86 18362630238.

## Copyright

Copyright (c) 2026 Suzhou YuanGrid Technology Co., Ltd. [Apache-2.0](LICENSE).

Third-party sources under `code/github/` keep their own licenses (Apache-2.0, BSD, Modified Apache 2.0, LGPL, etc.); see the LICENSE file in each directory.
