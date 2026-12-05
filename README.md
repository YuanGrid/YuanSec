# 垣易科技 YuanGrid / YuanSec

简体中文 | [English](README_en.md)

<p align="center">
  <img src="docs/image/YuanSec-100G-dual-port-full.png" alt="YuanSec 双口 100G FPGA 网卡" width="420">
</p>

<p align="center">
  <img src="https://img.shields.io/badge/FPGA-VIRTEX%20ULTRASCALE%2B%20VU3P-612B9B?style=flat-square&labelColor=B48B2E" alt="FPGA Virtex UltraScale+ VU3P">
  <img src="https://img.shields.io/badge/ETHERNET-2%20x%20100G-612B9B?style=flat-square&labelColor=B48B2E" alt="ETHERNET 2 x 100G">
  <img src="https://img.shields.io/badge/PORT-2%20x%20QSFP28-612B9B?style=flat-square&labelColor=B48B2E" alt="PORT 2 x QSFP28">
  <img src="https://img.shields.io/badge/FORM%20FACTOR-HALF%20HEIGHT-612B9B?style=flat-square&labelColor=B48B2E" alt="FORM FACTOR HALF HEIGHT">
  <img src="https://img.shields.io/badge/DATAPLANE-DPDK%20%2B%20NETDEV-612B9B?style=flat-square&labelColor=B48B2E" alt="DATAPLANE DPDK + NETDEV">
</p>

<p align="center">
  <img src="https://img.shields.io/badge/CRYPTO-PQC%20%7C%20%E5%9B%BD%E5%AF%86-612B9B?style=flat-square&labelColor=B48B2E" alt="CRYPTO PQC | 国密">
  <img src="https://img.shields.io/badge/OFFLOAD-IPSEC%20%7C%20MACSEC-612B9B?style=flat-square&labelColor=B48B2E" alt="OFFLOAD IPSEC | MACSEC">
  <img src="https://img.shields.io/badge/PATH-CUSTOMIZABLE%20FAST--PATH-612B9B?style=flat-square&labelColor=B48B2E" alt="PATH CUSTOMIZABLE FAST-PATH">
  <img src="https://img.shields.io/badge/LICENSE-APACHE--2.0-612B9B?style=flat-square&labelColor=B48B2E" alt="LICENSE APACHE-2.0">
</p>

YuanSec 是[垣易科技](http://www.yuangrid.com)（[YuanGrid](http://www.yuangrid.com)）面向网络安全的开源工程，跑在一块双口 100G 的 FPGA 网卡上（Xilinx VU3P）。它把安全处理搬进可编程逻辑：报文从网口进入 FPGA，解析、检测与密码运算在数据面完成，主机侧只看到一块标准网卡加一个用户态转发路径。

这个项目要解决的是一个正在收紧的矛盾。链路从 25G、100G 走到 400G，加密与检测却仍然挤在通用 CPU 上：握手可以慢慢做，逐包加解密和逐包匹配不能。一旦 100G 口开满 IPsec 或 MACsec，通用核把全部时间花在密码运算上，转发面就只剩排队。YuanSec 的做法是把这部分下沉——分组密码、哈希与后量子算法在 FPGA 流水线里并行展开，报文不落主机内存，CPU 只负责策略与控制面。

后量子迁移是这条技术路线的另一个驱动力。PQC 算法（格基 KEM 与签名）的运算量比 RSA / ECC 高出一到两个数量级，软件实现的握手延迟和吞吐都难以接受。若密钥交换在硬件里完成，量子安全的代价就可以被吸收进链路预算，而不是转嫁成应用侧的等待。

> 本仓库是 YuanSec 的开源工程，以 Apache-2.0 协议开放源码。

## 目录

- [1 项目定位](#1-项目定位)
- [2 应用场景](#2-应用场景)
- [3 系统架构](#3-系统架构)
  - [3.1 安全数据面](#31-安全数据面)
  - [3.2 软硬件分层](#32-软硬件分层)
- [4 主要特性](#4-主要特性)
  - [4.1 线速转发](#41-线速转发)
  - [4.2 密码与协议卸载](#42-密码与协议卸载)
  - [4.3 检测与审计](#43-检测与审计)
  - [4.4 策略与可编程](#44-策略与可编程)
- [5 硬件平台](#5-硬件平台)
- [6 软件栈](#6-软件栈)
- [7 仓库结构](#7-仓库结构)
- [8 当前状态](#8-当前状态)
- [9 路线图](#9-路线图)
- [10 参与开发](#10-参与开发)
- [11 许可证](#11-许可证)

## 1 项目定位

YuanSec 不是一套装在服务器上的安全软件，而是一条放在网口与主机之间的硬件数据面。它和同门的 YuanRDMA 共享同一套工程方法——RTL、驱动、用户态代码与仿真台同仓，改动先在仿真里验证再上板——但目标不同：YuanRDMA 追求的是低时延高带宽的传输，YuanSec 追求的是在同样的线速下把安全处理做进流水线。

定位上，它服务三类需求：一是把加解密从通用核上摘下来，让 100G 口在开启 IPsec / MACsec 后仍能保持线速；二是为后量子迁移准备一条硬件通路，让 PQC 的运算开销不落在握手延迟上；三是提供一个可编程的检测与处置平面，规则、匹配字段与动作都可以随业务裁剪。

## 2 应用场景

安全网关与防火墙。检测面与转发面在同一块卡上，命中策略的报文可在用户态被丢弃、镜像或改写，无需再绕一次内核协议栈。

流量审计平台。旁路分析与时序留痕由硬件完成，审计流量的采集不占用业务主机的 CPU，也不改变业务路径。

DDoS 防护与清洗。多维字段分类与流表匹配在硬件展开，异常流量在进入主机之前就被识别，清洗动作与转发动作同一套配置面管理。

密码加速系统。国密、PQC、AES / RSA 等运算封装成硬件流水线，供上层协议（IPsec、MACsec、TLS 卸载）直接调用。

这些场景的共同点是：安全处理必须跟上链路速率，而不是让链路等安全处理。

## 3 系统架构

### 3.1 安全数据面

YuanSec 的数据面是一条四段流水线：

```
收发  →  解析  →  检测  →  处置
```

**收发**：报文从双口 100G 进出，走标准以太网协议。硬件侧的收发描述符与队列由用户态驱动直接管理。

**解析**：多维字段分类、时间戳与流表匹配在可编程逻辑里完成。解析结果不是给软件看的日志，而是下一段的输入——检测与处置都直接消费这些字段，避免来回搬运。

**检测**：异常识别、规则过滤与旁路分析。匹配动作在硬件展开，规则表可随业务替换。

**处置**：命中策略后，报文可被丢弃、镜像或改写。处置发生在数据面，不回到主机协议栈。

密码运算与协议卸载平行挂在流水线上：报文在离开 FPGA 之前完成加解密与校验，明文不落主机内存。

### 3.2 软硬件分层

硬件层是可编程逻辑，承担线速的解析、匹配与密码运算；软件层是 DPDK 与 Linux netdev 两条路径，承担队列管理、策略下发与控制面。两者之间的契约是队列与描述符——换策略只需重配，不必重编固件。

这种分层的目的，是让"改一件事"的代价可控：换匹配字段、加一条规则、调一个算法参数，都不应该导致整条数据面重新设计。

## 4 主要特性

### 4.1 线速转发

- 双口 100G，标准以太网协议，主机侧呈现为标准网卡。
- 多队列、零拷贝与负载分发，检测面与转发面同卡。
- 用户态路径绕过内核协议栈，省掉中断、上下文切换与内存拷贝。
- 自定义 fast-path：转发逻辑可编程，不受固定 pipeline 限制。

### 4.2 密码与协议卸载

- **分组密码**：AES / RSA 等主流算法在硬件流水线完成。
- **国密**：SM 系列算法支持。
- **PQC**：后量子密码算法（格基 KEM 与签名）硬件加速，用于量子安全密钥交换。
- **协议**：IPsec / MACsec 硬件卸载。
- 报文不落主机内存，密钥与算法由配置面下发。

### 4.3 检测与审计

- 多维字段分类、时间戳与流表匹配由硬件完成。
- 异常识别、规则过滤与旁路分析，实时拦截并留痕。
- 覆盖安全网关 / 防火墙、流量审计、DDoS 防护清洗三类交付形态。

### 4.4 策略与可编程

- 匹配字段、动作与规则表按业务裁剪，与网络策略同配置面管理。
- 转发路径可定制，协议字段与卸载逻辑在 RTL 层开放。
- 硬件级零信任：策略在数据面执行，不依赖主机侧代理。

## 5 硬件平台

<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr>
<td width="58%" valign="top" style="border:0;padding:0">

<table width="100%" style="width:100%">
<tr><th style="width:40%">项</th><th style="width:60%">规格</th></tr>
<tr><td style="width:40%">FPGA 器件</td><td style="width:60%">Xilinx Virtex UltraScale+ <code>VU3P</code></td></tr>
<tr><td style="width:40%">网口</td><td style="width:60%">2 × 100G QSFP28</td></tr>
<tr><td style="width:40%">板型</td><td style="width:60%">半高半长 PCIe 插卡</td></tr>
<tr><td style="width:40%">数据面</td><td style="width:60%">可编程 FPGA fast-path</td></tr>
<tr><td style="width:40%">主机侧</td><td style="width:60%">DPDK + Linux netdev</td></tr>
<tr><td style="width:40%">安全卸载</td><td style="width:60%">国密 / PQC / IPsec / MACsec</td></tr>
</table>

</td>
<td width="42%" valign="middle" align="center" style="border:0;padding:0">
  <img src="docs/image/YuanSec-100G-dual-port-half.png" alt="YuanSec 100G 双口网卡" width="300">
</td>
</tr>
</table>

## 6 软件栈

<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr><td style="border:0;padding:0">

<table width="100%" style="width:100%">
<tr><th style="width:24%"><strong>层</strong></th><th style="width:76%"><strong>说明</strong></th></tr>
<tr><td style="width:24%">硬件数据面</td><td style="width:76%">FPGA 可编程逻辑：解析、匹配、密码运算与转发，线速处理，报文不落主机内存</td></tr>
<tr><td style="width:24%">用户态驱动</td><td style="width:76%">DPDK Poll Mode 路径，多队列直连硬件队列，大页内存作缓冲</td></tr>
<tr><td style="width:24%">内核路径</td><td style="width:76%">Linux netdev，网口注册为标准以太网设备，沿用系统既有网络栈</td></tr>
<tr><td style="width:24%">控制面</td><td style="width:76%">规则表、密钥与算法参数的配置下发，与网络策略同一配置面</td></tr>
<tr><td style="width:24%">构建</td><td style="width:76%">FPGA 工具链出固件；用户态部分随仓库源码构建</td></tr>
</table>

</td></tr>
</table>

两条收包路径共用同一套硬件队列，可在同一块卡上按业务并存：需要确定性与极低抖动时走用户态，需要与系统既有网络栈共存时走 netdev。

## 7 仓库结构

本仓库当前包含基础文档与许可证，工程代码将按下列结构陆续开放：

```
README.md            本文档
README_en.md         英文版
LICENSE              Apache-2.0
docs/
  image/             硬件与架构配图
  logo/              公司标识
```

同门的 [YuanRDMA](https://github.com/YuanGrid/YuanRDMA)、[YuanEdge](https://github.com/YuanGrid/YuanEdge)、[YuanLinear](https://github.com/YuanGrid/YuanLinear) 已经开放了完整工程，可作为这套工程方法的参照。

## 8 当前状态

YuanSec 处于早期阶段。本仓库目前只包含项目说明与许可证，RTL、驱动与用户态代码尚未放出。

需要说明的是：本文档中的架构描述与特性清单来自产品设计口径，而不是本仓库代码的实测结果。硬件规格（器件型号、端口数量与板型）是确定的产品参数；软件栈细节、性能数字与资源占用会随代码开放逐步补齐，在此之前不作承诺。

如果你关注的是可立即运行的开源工程，建议先看 [YuanRDMA](https://github.com/YuanGrid/YuanRDMA)——那是一个已经上板验证、与 NVIDIA ConnectX-7 双向互通的 RDMA 网卡项目。

## 9 路线图

后续开放的顺序大致如下：

**数据面**：线速转发与解析流水线、流表匹配、报文处置动作。

**密码引擎**：分组密码与哈希的硬件实现，国密算法支持，IPsec / MACsec 卸载路径。

**后量子**：PQC 算法（KEM 与签名）的硬件加速，以及与密钥交换流程的对接。

**工具与验证**：配置面工具、寄存器与计数器读取、仿真台与上板回归流程。

具体时间表取决于工程节奏，暂不对外承诺日期。

## 10 参与开发

YuanSec 以开源方式推进，也希望以共建方式生长。我们尤其欢迎这几类参与：

- 有 FPGA 高速数据面经验，愿意一起做线速解析与匹配的
- 做过密码算法硬件实现（国密、AES、PQC）的
- 在真实网络里跑过安全网关、审计或清洗业务，能提出场景需求的
- 愿意用仿真与上板测试把指标钉死的

有意参与的单位或个人，欢迎通过邮件 [hfli@yuangrid.com](mailto:hfli@yuangrid.com) 或电话 / 微信 18362630238 与我们联系。

文档以中文为主，技术名词保留英文。

## 11 许可证

[Apache-2.0](LICENSE)。第三方开源组件遵循各自的许可证，保留原有 license 头。其余部分版权归垣易科技（YuanGrid）所有。

## 参考

- [YuanRDMA](https://github.com/YuanGrid/YuanRDMA) — 400G RoCEv2 RDMA 智能网卡开源工程
- [YuanEdge](https://github.com/YuanGrid/YuanEdge) — CPU + GPU + FPGA 确定性具身智能工程
- [YuanLinear](https://github.com/YuanGrid/YuanLinear) — 面向 6G 前端的神经网络预失真工程
- [DPDK](https://www.dpdk.org/) — 用户态高速报文处理框架
