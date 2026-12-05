# YuanGrid / YuanSec

English | [简体中文](README.md)

<p align="center">
  <img src="docs/image/YuanSec-100G-dual-port-full.png" alt="YuanSec dual-port 100G FPGA NIC" width="420">
</p>

<p align="center">
  <img src="https://img.shields.io/badge/FPGA-VIRTEX%20ULTRASCALE%2B%20VU3P-612B9B?style=flat-square&labelColor=B48B2E" alt="FPGA Virtex UltraScale+ VU3P">
  <img src="https://img.shields.io/badge/ETHERNET-2%20x%20100G-612B9B?style=flat-square&labelColor=B48B2E" alt="ETHERNET 2 x 100G">
  <img src="https://img.shields.io/badge/PORT-2%20x%20QSFP28-612B9B?style=flat-square&labelColor=B48B2E" alt="PORT 2 x QSFP28">
  <img src="https://img.shields.io/badge/FORM%20FACTOR-HALF%20HEIGHT-612B9B?style=flat-square&labelColor=B48B2E" alt="FORM FACTOR HALF HEIGHT">
  <img src="https://img.shields.io/badge/DATAPLANE-DPDK%20%2B%20NETDEV-612B9B?style=flat-square&labelColor=B48B2E" alt="DATAPLANE DPDK + NETDEV">
</p>

<p align="center">
  <img src="https://img.shields.io/badge/CRYPTO-PQC%20%7C%20SM%20SERIES-612B9B?style=flat-square&labelColor=B48B2E" alt="CRYPTO PQC | SM Series">
  <img src="https://img.shields.io/badge/OFFLOAD-IPSEC%20%7C%20MACSEC-612B9B?style=flat-square&labelColor=B48B2E" alt="OFFLOAD IPSEC | MACSEC">
  <img src="https://img.shields.io/badge/PATH-CUSTOMIZABLE%20FAST--PATH-612B9B?style=flat-square&labelColor=B48B2E" alt="PATH CUSTOMIZABLE FAST-PATH">
  <img src="https://img.shields.io/badge/LICENSE-APACHE--2.0-612B9B?style=flat-square&labelColor=B48B2E" alt="LICENSE APACHE-2.0">
</p>

YuanSec is an open-source security engineering project from [YuanGrid](http://www.yuangrid.com), built on a dual-port 100G FPGA NIC (Xilinx VU3P). It moves security processing into programmable logic: packets enter the FPGA from the wire, and parsing, inspection and cryptographic operations all happen in the data plane. The host sees nothing more than a standard NIC plus a userspace forwarding path.

The problem it targets is tightening. Links have moved from 25G to 100G to 400G, while encryption and inspection still sit on general-purpose CPUs. Handshakes can be slow; per-packet encryption and per-packet matching cannot. Once a 100G port is saturated with IPsec or MACsec, general-purpose cores spend all their cycles on cipher work and the forwarding path is left queuing. YuanSec pushes that work down — block ciphers, hashes and post-quantum algorithms unfold in parallel across the FPGA pipeline, packets never land in host memory, and the CPU is left with policy and control plane.

Post-quantum migration is the other driver. PQC algorithms (lattice-based KEMs and signatures) cost one to two orders of magnitude more computation than RSA / ECC, and a software implementation makes both handshake latency and throughput hard to accept. When key exchange happens in hardware, the cost of quantum resistance is absorbed into the link budget instead of being passed on as application-side waiting.

> This repository is the open-source project for YuanSec. Source is released under Apache-2.0.

## Contents

- [1 Positioning](#1-positioning)
- [2 Use cases](#2-use-cases)
- [3 Architecture](#3-architecture)
  - [3.1 Security data plane](#31-security-data-plane)
  - [3.2 Hardware and software layers](#32-hardware-and-software-layers)
- [4 Key features](#4-key-features)
  - [4.1 Line-rate forwarding](#41-line-rate-forwarding)
  - [4.2 Crypto and protocol offload](#42-crypto-and-protocol-offload)
  - [4.3 Inspection and audit](#43-inspection-and-audit)
  - [4.4 Policy and programmability](#44-policy-and-programmability)
- [5 Hardware platform](#5-hardware-platform)
- [6 Software stack](#6-software-stack)
- [7 Repository layout](#7-repository-layout)
- [8 Current status](#8-current-status)
- [9 Roadmap](#9-roadmap)
- [10 Contributing](#10-contributing)
- [11 License](#11-license)

## 1 Positioning

YuanSec is not security software installed on a server. It is a hardware data plane sitting between the wire and the host. It shares the engineering method of its sibling YuanRDMA — RTL, drivers, userspace code and simulation benches live in one repository, and changes are verified in simulation before they reach hardware — but the goal is different. YuanRDMA optimizes low latency and high bandwidth for transport; YuanSec optimizes getting security processing into the pipeline at the same line rate.

It serves three needs: taking encryption off general-purpose cores so a 100G port stays at line rate with IPsec or MACsec enabled; preparing a hardware path for post-quantum migration so PQC cost does not land on handshake latency; and providing a programmable inspection and enforcement plane whose rules, match fields and actions can be tailored to the workload.

## 2 Use cases

Security gateways and firewalls. Inspection and forwarding share one card. Packets matching a policy can be dropped, mirrored or rewritten in userspace, without another trip through the kernel stack.

Traffic audit platforms. Bypass analysis and timestamped logging are done in hardware. Audit traffic does not consume cycles on production hosts and does not alter the production path.

DDoS protection and scrubbing. Multi-field classification and flow-table matching unfold in hardware; anomalous traffic is identified before it reaches the host, and scrubbing and forwarding share one control plane.

Crypto acceleration systems. SM-series, PQC, AES / RSA and similar operations are packaged as hardware pipelines for upper-layer protocols (IPsec, MACsec, TLS offload) to call directly.

What these have in common: security processing has to keep up with the link rather than making the link wait for it.

## 3 Architecture

### 3.1 Security data plane

The data plane is a four-stage pipeline:

```
receive / transmit  →  parse  →  inspect  →  enforce
```

**Receive / transmit**: packets move through dual 100G ports over standard Ethernet. Hardware-side descriptors and queues are managed directly by the userspace driver.

**Parse**: multi-field classification, timestamping and flow-table matching happen in programmable logic. The parse result is not a log for software to read later, it is the input to the next stage — inspection and enforcement consume those fields directly, with no round trip.

**Inspect**: anomaly detection, rule filtering and bypass analysis. Match operations unfold in hardware and rule tables are replaceable with the workload.

**Enforce**: on a policy match, a packet can be dropped, mirrored or rewritten. Enforcement happens in the data plane and does not return to the host stack.

Crypto and protocol offload hang off the pipeline in parallel: packets are encrypted, decrypted and verified before leaving the FPGA, and plaintext never lands in host memory.

### 3.2 Hardware and software layers

The hardware layer is programmable logic carrying line-rate parsing, matching and crypto. The software layer is DPDK plus Linux netdev — queue management, policy distribution and control plane. The contract between them is queues and descriptors: a policy change is a reconfiguration, not a firmware rebuild.

The point of that split is that changing one thing stays affordable. Swapping a match field, adding a rule, or tuning an algorithm parameter should not force a redesign of the whole data plane.

## 4 Key features

### 4.1 Line-rate forwarding

- Dual 100G ports over standard Ethernet; presents as a standard NIC to the host.
- Multi-queue, zero-copy and load distribution; inspection and forwarding on the same card.
- Userspace path bypasses the kernel stack, eliminating interrupts, context switches and memory copies.
- Customizable fast-path: forwarding logic is programmable and not confined to a fixed pipeline.

### 4.2 Crypto and protocol offload

- **Block ciphers**: AES / RSA and other mainstream algorithms implemented as hardware pipelines.
- **SM series**: support for the Chinese national cryptographic standards.
- **PQC**: hardware acceleration for post-quantum algorithms (lattice-based KEMs and signatures) used in quantum-safe key exchange.
- **Protocols**: IPsec and MACsec hardware offload.
- Packets never land in host memory; keys and algorithm parameters are provisioned from the control plane.

### 4.3 Inspection and audit

- Multi-field classification, timestamping and flow-table matching in hardware.
- Anomaly detection, rule filtering and bypass analysis with real-time blocking and logging.
- Covers three delivery forms: security gateways / firewalls, traffic audit platforms, and DDoS protection and scrubbing.

### 4.4 Policy and programmability

- Match fields, actions and rule tables are tailored to the workload and managed through the same control plane as network policy.
- The forwarding path is customizable; protocol fields and offload logic are open at the RTL level.
- Hardware-rooted zero trust: policy is enforced in the data plane rather than depending on a host-side agent.

## 5 Hardware platform

<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr>
<td width="58%" valign="top" style="border:0;padding:0">

<table width="100%" style="width:100%">
<tr><th style="width:40%">Item</th><th style="width:60%">Specification</th></tr>
<tr><td style="width:40%">FPGA device</td><td style="width:60%">Xilinx Virtex UltraScale+ <code>VU3P</code></td></tr>
<tr><td style="width:40%">Ports</td><td style="width:60%">2 × 100G QSFP28</td></tr>
<tr><td style="width:40%">Form factor</td><td style="width:60%">Half-height, half-length PCIe card</td></tr>
<tr><td style="width:40%">Data plane</td><td style="width:60%">Programmable FPGA fast-path</td></tr>
<tr><td style="width:40%">Host side</td><td style="width:60%">DPDK + Linux netdev</td></tr>
<tr><td style="width:40%">Security offload</td><td style="width:60%">SM series / PQC / IPsec / MACsec</td></tr>
</table>

</td>
<td width="42%" valign="middle" align="center" style="border:0;padding:0">
  <img src="docs/image/YuanSec-100G-dual-port-half.png" alt="YuanSec 100G dual-port NIC" width="300">
</td>
</tr>
</table>

## 6 Software stack

<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr><td style="border:0;padding:0">

<table width="100%" style="width:100%">
<tr><th style="width:24%"><strong>Layer</strong></th><th style="width:76%"><strong>Description</strong></th></tr>
<tr><td style="width:24%">Hardware data plane</td><td style="width:76%">FPGA programmable logic: parsing, matching, crypto and forwarding at line rate, without packets landing in host memory</td></tr>
<tr><td style="width:24%">Userspace driver</td><td style="width:76%">DPDK poll-mode path; multiple queues bound directly to hardware queues, huge pages as buffers</td></tr>
<tr><td style="width:24%">Kernel path</td><td style="width:76%">Linux netdev; the port registers as a standard Ethernet device and uses the existing system network stack</td></tr>
<tr><td style="width:24%">Control plane</td><td style="width:76%">Distribution of rule tables, keys and algorithm parameters, through the same control plane as network policy</td></tr>
<tr><td style="width:24%">Build</td><td style="width:76%">FPGA toolchain for firmware; the userspace side builds from source in this repository</td></tr>
</table>

</td></tr>
</table>

Both receive paths share one set of hardware queues and can coexist on the same card: use the userspace path where determinism and very low jitter matter, and netdev where coexistence with the existing system stack matters.

## 7 Repository layout

This repository currently contains the base documentation and license. Engineering code will be opened in the following structure:

```
README.md            This document
README_en.md         Simplified Chinese version
LICENSE              Apache-2.0
docs/
  image/             Hardware and architecture figures
  logo/              Company mark
```

The sibling projects [YuanRDMA](https://github.com/YuanGrid/YuanRDMA), [YuanEdge](https://github.com/YuanGrid/YuanEdge) and [YuanLinear](https://github.com/YuanGrid/YuanLinear) already publish complete engineering repositories and can serve as a reference for this method.

## 8 Current status

YuanSec is at an early stage. This repository currently holds the project description and license only; RTL, drivers and userspace code are not published yet.

To be explicit: the architecture description and feature list in this document come from the product definition, not from measurements of code in this repository. Hardware specifications (device, port count and form factor) are settled product parameters; software stack details, performance numbers and resource utilization will be filled in as code is opened, and are not promised before that.

If you are looking for an open-source project you can run today, start with [YuanRDMA](https://github.com/YuanGrid/YuanRDMA) — a validated RDMA NIC project with bidirectional interoperability against NVIDIA ConnectX-7.

## 9 Roadmap

The intended order of publication:

**Data plane**: line-rate forwarding and parse pipeline, flow-table matching, packet enforcement actions.

**Crypto engine**: hardware block ciphers and hashes, SM-series support, IPsec / MACsec offload paths.

**Post-quantum**: hardware acceleration for PQC algorithms (KEMs and signatures) and integration with the key exchange flow.

**Tooling and verification**: control plane tools, register and counter readout, simulation benches and on-hardware regression flows.

Timing depends on engineering pace; no dates are committed at this point.

## 10 Contributing

YuanSec is being built in the open and we would like it to grow through collaboration. We are especially interested in:

- People with high-speed FPGA data plane experience who want to work on line-rate parsing and matching
- People who have implemented crypto algorithms in hardware (SM series, AES, PQC)
- People who have run security gateways, audit or scrubbing in production and can bring real requirements
- People willing to pin down the numbers with simulation and on-hardware testing

To get involved, reach us at [hfli@yuangrid.com](mailto:hfli@yuangrid.com) or by phone / WeChat at +86 18362630238.

Documentation is primarily in Chinese; technical terms are kept in English.

## 11 License

[Apache-2.0](LICENSE). Third-party open-source components retain their own licenses and original license headers. All other portions are copyright YuanGrid.

## References

- [YuanRDMA](https://github.com/YuanGrid/YuanRDMA) — open-source 400G RoCEv2 RDMA SmartNIC project
- [YuanEdge](https://github.com/YuanGrid/YuanEdge) — deterministic embodied AI on CPU + GPU + FPGA
- [YuanLinear](https://github.com/YuanGrid/YuanLinear) — neural-network predistortion for 6G front-ends
- [DPDK](https://www.dpdk.org/) — high-performance userspace packet processing framework
