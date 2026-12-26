# YuanGrid / YuanSec

English | [简体中文](README.md)

<p align="center">
  <img src="docs/logo/YuanSec.png" alt="YuanSec" width="880">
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

| Model | Name | Interface | Image prefix |
|---|---|---|---|
| **YuanNIC-NM100-A** | `YN2X100GVU3PA` | 2 × 100G QSFP28 (CMAC, RS-FEC) | `YN2X100GVU3PA` |
| **YuanNIC-NM40-B** | `YN4X010GVU3PB` | 4 × 10G SFP+ | `YN4X010GVU3PB` |

## Why PQC has to move into hardware

This is not an assumed premise; it is a conclusion from measurement. We ran a baseline with Tongsuo 8.5.0 (OpenSSL 3.5.4) in pure software, nginx 1.30.8 as the server and wrk as the client, on a Xeon Gold 6454S (32 cores, 2.8 GHz). Every connection performs a full TLS 1.3 handshake:

| Handshake | New connections/s (1 / 4 / 8 cores) | Server CPU µs per connection | Relative to classic |
|---|---|---|---|
| X25519 + ECDSA P-256 (classic) | 4,423 / 17,147 / 34,033 | 227 | 1.00 |
| X25519MLKEM768 + ECDSA P-256 (hybrid key exchange) | 3,521 / 13,698 / 27,041 | 286 | 0.80 |
| **X25519MLKEM768 + ML-DSA-65 (full PQC)** | **813 / 3,178 / 6,286** | **1,235** | **0.18** |
| curveSM2MLKEM768 + SM2 (SM + PQC hybrid) | 1,973 / 7,641 / 15,097 | 515 | 0.45 |
| curveSM2MLKEM768 + ML-DSA-65 | 671 / 2,588 / 5,144 | 1,511 | 0.15 |

HTTPS throughput (keep-alive, 1 / 4 / 8 cores): AES-128-GCM 16.6 / 62.0 / 124.5 Gbit/s; SM4-GCM 0.83 / 3.32 / 6.64 Gbit/s.

The findings:

**A full-PQC certificate cuts new-connection capacity to 18.5% of the classic setup.** ML-DSA-65 signing takes about 79% of the server CPU per connection. The cost of quantum resistance is therefore not "a bit slower" but an order of magnitude in capacity — unless signing moves off general-purpose cores.

**Offloading ML-KEM alone gains less than 10%.** With hybrid key exchange only, ML-KEM is 4–8% of server CPU. This is why the engine starts with ML-DSA rather than the KEM.

**QAT cannot replace the FPGA.** The four Intel QAT Gen4 cards in this machine do not support ML-KEM or ML-DSA; in Intel's solution those algorithms run as AVX-512 software and still consume CPU cores. The two are complementary: classic algorithms on QAT, PQC on the FPGA.

**AVX-512 is the bar to beat, not an excuse.** AVX-512 brings ML-DSA-65 signing from 975 µs down to 260 µs, and the full-PQC combination from 1,235 to 567 server CPU µs per connection. The FPGA engine has to beat 260 µs; one instance at 10,000 signatures/s equals only 2.6 AVX-512 cores.

**The SM bottleneck is SM4.** Tongsuo has no SM4 assembly on x86 — 0.11 GB/s per core — so SM4-GCM reaches only about 1/20 of AES-GCM. That is a clear candidate for inline acceleration.

## Product specifications

<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr>
<td width="62%" valign="top" style="border:0;padding:0">

| Item | Details |
|---|---|
| Model | YuanNIC-NM100-A (`YN2X100GVU3PA`) |
| FPGA | AMD Virtex UltraScale+ VU3P (`xcvu3p-ffvc1517-2-i`), Vivado 2026.2 |
| Network | 2 × 100G QSFP28 (CMAC, RS-FEC) |
| Host interface | PCIe Gen3 x16, QDMA (2 PFs, 512 queues), about 126 Gbit/s to the host |
| Base design | AMD OpenNIC shell |
| Existing features | NIC; in-field flash update (base / active dual images with fallback); PQC / SM offload engine (16 lanes, ML-KEM-512/768/1024, SM4 ECB/CBC/CTR/GCM, SM3, ring DMA); Linux kernel driver, DPDK PMD, OpenSSL provider (yuanpqc) |

</td>
<td width="38%" valign="middle" align="center" style="border:0;padding:0">
  <img src="docs/image/YuanSec-100G-dual-port-full.png" alt="YuanNIC-NM100-A (full-height bracket)" width="200"><br>
  <sub>full-height bracket</sub><br><br>
  <img src="docs/image/YuanSec-100G-dual-port-half.png" alt="YuanNIC-NM100-A (half-height bracket)" width="200"><br>
  <sub>half-height bracket</sub>
</td>
</tr>
</table>

The card is half-height, half-length; the bracket is chosen to suit the chassis slot. The table above shows the same card in both forms — full-height and half-height differ only in the bracket, the card and its ports are identical. Traffic generation for tests uses an external ConnectX-7 with DPDK; the on-card hardware traffic tester has been removed from the active image to free resources for PQC and SM acceleration.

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

| Directory | Upstream | Version | License |
|---|---|---|---|
| `Tongsuo/` | [Tongsuo](https://github.com/Tongsuo-Project/Tongsuo) | 8.5.0 (OpenSSL 3.5.4) | Apache-2.0 |
| `nginx/` | [nginx](https://github.com/nginx/nginx) | 1.30.8 | BSD-2-Clause |
| `wrk/` | [wrk](https://github.com/wg/wrk) | `a211dd5` | Modified Apache-2.0 |
| `intel-ipsec-mb/` | [intel-ipsec-mb](https://github.com/intel/intel-ipsec-mb) | v3.0.0 | BSD-3-Clause |
| `cryptography-primitives/` | [cryptography-primitives](https://github.com/intel/cryptography-primitives) | v2.4.0 | Apache-2.0 |
| `QAT_Engine/` | [QAT_Engine](https://github.com/intel/QAT_Engine) | v2.3.0 | BSD-3-Clause |
| `ACVP-Server/` | [ACVP-Server](https://github.com/usnistgov/ACVP-Server) | `v1.1.0.44` (ML-KEM / ML-DSA vectors) | NIST software notice |
| `verilator/` | [verilator](https://github.com/verilator/verilator) | v5.046 | LGPL-3.0 / Artistic-2.0 |
| `dpdk/` | [dpdk](https://github.com/DPDK/dpdk) | 25.11.4 | BSD-3-Clause / LGPL-2.1 |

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

| Script | Purpose |
|---|---|
| `yuansec_install.sh` | dependency install, grouped as `base` / `github` / `kernel` / `test` |
| `flash_and_init.sh` | flash an image, load the driver and configure the ports |
| `yuansec_func_test.sh` | functional test (per release): PASS / FAIL list for image, driver, link, traffic, counters, reset, interrupts, TLS handshakes |
| `yuansec_perf_test.sh` | per-version regression baseline: direct-link throughput, engine latency and throughput, algorithm correctness, symmetric throughput |
| `yuancli` | BAR2 register debug and maintenance commands such as `reset` |
| `yuannic_user_build.sh` | build the user package |

## Technical roadmap

PQC offload proceeds in six stages; P0–P3 are complete and P4 is in progress:

| Stage | Content | Status |
|---|---|---|
| P0 Environment and baseline | Tongsuo build; baseline framework (six scenarios: no QAT / AVX-512 / QAT / FPGA and combinations); pure software baseline | Pure software and AVX-512 baselines done; QAT scenario to be confirmed |
| P1 Software provider | Provider skeleton in `code/pqc/` + software device model, starting with ML-KEM-768 | **Done**: yuanpqc (ML-KEM-512/768/1024) + device model; NIST ACVP vectors, hybrid-group TLS handshakes, and automatic fallback when the device is unavailable all verified |
| P2 RTL simulation | ML-KEM / ML-DSA engines simulated with NIST ACVP vectors | **Done**: ML-KEM-512/768/1024, SM4 (ECB/CBC/CTR/GCM) and SM3 engine RTL and simulation (NIST ACVP vectors); ML-DSA engine follows in a later release |
| P3 Board bring-up | BAR2 `0x100000` register window, driver character device, provider on real hardware | **Done**: 16 parallel lanes; ML-KEM / SM4 / SM3 verified on board; provider device backend and automatic fallback verified |
| P4 Performance | Dedicated QDMA queues, async, batching; compared with software and QAT | In progress: ring DMA integrated into the data path (not yet measured on board); baseline test framework in place |
| P5 Extensions | Other parameter sets, SLH-DSA, DPDK cryptodev, Linux crypto API | Not started (SM4-CCM / XTS and ML-DSA hardware integration under development) |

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
