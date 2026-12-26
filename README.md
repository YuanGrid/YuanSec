# 垣易科技 YuanGrid / YuanSec

简体中文 | [English](README_en.md)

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

## 为什么要把 PQC 卸载进硬件

这不是一个预设的命题，而是实测数据推出来的结论。我们用铜锁 8.5.0（OpenSSL 3.5.4）纯软件实现、nginx 1.30.8 作服务端、wrk 作客户端，每个连接做一次完整的 TLS 1.3 握手，在 Xeon Gold 6454S（32 核，2.8 GHz）上跑基线：

| 握手组合 | 新建连接/秒（1 / 4 / 8 核） | 服务端 CPU µs/连接 | 相对经典 |
|---|---|---|---|
| X25519 + ECDSA P-256（经典） | 4,423 / 17,147 / 34,033 | 227 | 1.00 |
| X25519MLKEM768 + ECDSA P-256（混合密钥交换） | 3,521 / 13,698 / 27,041 | 286 | 0.80 |
| **X25519MLKEM768 + ML-DSA-65（全 PQC）** | **813 / 3,178 / 6,286** | **1,235** | **0.18** |
| curveSM2MLKEM768 + SM2（国密 + PQC 混合） | 1,973 / 7,641 / 15,097 | 515 | 0.45 |
| curveSM2MLKEM768 + ML-DSA-65 | 671 / 2,588 / 5,144 | 1,511 | 0.15 |

HTTPS 吞吐（长连接，1 / 4 / 8 核）：AES-128-GCM 16.6 / 62.0 / 124.5 Gbit/s，SM4-GCM 0.83 / 3.32 / 6.64 Gbit/s。

几条关键结论：

**全 PQC 证书把新建能力压到经典配置的 18.5%。** ML-DSA-65 签名占服务端每连接 CPU 的约 79%。这意味着量子安全的代价不是"稍慢一点"，而是一个数量级的容量损失——除非签名运算不落在通用核上。

**单独卸载 ML-KEM 收益不到 10%。** 只用混合密钥交换时，ML-KEM 只占服务端 CPU 的 4–8%。所以引擎先做 ML-DSA，而不是先做 KEM。

**QAT 替代不了 FPGA。** 本机 4 块 Intel QAT Gen4 硬件不支持 ML-KEM / ML-DSA，Intel 的方案里这两种算法由 AVX-512 软件完成，仍然占用 CPU 核。两者是互补关系：经典算法交给 QAT，PQC 交给 FPGA。

**AVX-512 是对标基准，不是退路。** AVX-512 把 ML-DSA-65 签名从 975 µs 降到 260 µs，全 PQC 组合服务端 CPU 从 1,235 降到 567 µs/连接。FPGA 引擎要打的是 260 µs 这条线，单实例 1 万次/秒的签名能力只相当于 2.6 个 AVX-512 核。

**国密的瓶颈在 SM4。** 铜锁在 x86 上没有 SM4 汇编，单核 0.11 GB/s，SM4-GCM 只有 AES-GCM 的约 1/20，是 inline 加速的明确方向。

## 产品规格

<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr>
<td width="62%" valign="top" style="border:0;padding:0">

| 项 | 内容 |
|---|---|
| 型号 | YuanNIC-NM100-A（`YN2X100GVU3PA`） |
| FPGA | AMD Virtex UltraScale+ VU3P（`xcvu3p-ffvc1517-2-i`），Vivado 2026.2 |
| 网口 | 2 × 100G QSFP28（CMAC，RS-FEC） |
| 主机接口 | PCIe Gen3 x16，QDMA（2 个 PF、512 个队列），主机侧约 126 Gbit/s |
| 基础设计 | AMD OpenNIC shell |
| 现有功能 | 网卡；flash 在线升级（base / active 双镜像，出错回退）；PQC / 国密卸载引擎（16 lane 并行，ML-KEM-512/768/1024、SM4 ECB/CBC/CTR/GCM、SM3、环 DMA）；Linux 内核驱动、DPDK PMD、OpenSSL provider（yuanpqc） |

</td>
<td width="38%" valign="middle" align="center" style="border:0;padding:0">
  <img src="docs/image/YuanSec-100G-dual-port-full.png" alt="YuanNIC-NM100-A（全高挡片）" width="200"><br>
  <sub>全高挡片</sub><br><br>
  <img src="docs/image/YuanSec-100G-dual-port-half.png" alt="YuanNIC-NM100-A（半高挡片）" width="200"><br>
  <sub>半高挡片</sub>
</td>
</tr>
</table>

板卡本体为半高半长，挡片按机箱槽位选配：上表同一块卡的两种形态，全高与半高只换挡片，板卡本体与端口相同。打流测试用外部 ConnectX-7 + DPDK，卡上原有的硬件测试仪已从 active 版本移除，资源留给 PQC / 国密加速。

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
