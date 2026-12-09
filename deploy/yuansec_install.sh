#!/bin/bash
#
# YuanSec_Dev 主机依赖安装脚本（Ubuntu 22.04.5 LTS，x86_64）
#
# 用法：sudo deploy/yuansec_install.sh [-n] [组...]
#   不带组名时安装全部组。可在任意目录调用。
#   -n   只打印要执行的命令，不安装
# 组：
#   base     通用编译工具：gcc、make、perl、patch、git、curl、unzip、python3 等
#   github   code/github/Makefile 需要的工具：autoconf/automake/libtool（QAT_Engine）、cmake ≥ 3.18、nasm ≥ 2.14（IPsec MB）、
#            DPDK 25.11 需要的 meson / ninja（apt 源里 meson 0.61.2 满足 DPDK 的 >= 0.57.2）、libnuma-dev
#   kernel   内核驱动 code/kernel（yuannic.ko）需要的当前内核头文件
#   test     PQC 基线测试 test/pqc_baseline 需要的 msr 内核模块（读 APERF/MPERF 算实际频率），并设为开机自动加载
#
# 只用 Ubuntu 官方源，不改内核参数，不重启。Vivado 不在这里装（见 private/skill/yuansec_build.md）。
# RTL 仿真用 Verilator + cocotb，两者都不在 apt 源里，按 test/fpga_simulation/AGENTS.md 单独装。
# 说明文档：code/github/INSTALL.md
# Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）

set -euo pipefail

DRY=0
if [ "${1:-}" = "-n" ]; then DRY=1; shift; fi
GROUPS_TO_INSTALL=${*:-base github kernel test}

PKG_base="build-essential gcc g++ make perl patch git curl ca-certificates xz-utils unzip python3 pkg-config"
PKG_github="autoconf automake libtool cmake nasm meson ninja-build libnuma-dev python3-pyelftools"
PKG_kernel="linux-headers-$(uname -r) kmod"
PKG_test="kmod"

log() { echo "[yuansec_install] $*"; }
run() { if [ $DRY -eq 1 ]; then echo "+ $*"; else "$@"; fi; }

# 版本比较：ver_ge 实际版本 最低版本
ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]; }

# ---- 检查系统
. /etc/os-release
if [ "${ID:-}" != ubuntu ] || [ "${VERSION_ID:-}" != 22.04 ]; then
    log "警告：本脚本按 Ubuntu 22.04 编写，当前系统是 ${PRETTY_NAME:-未知}，包名或版本可能不同"
fi
[ "$(uname -m)" = x86_64 ] || { log "只支持 x86_64（IPsec MB、crypto_mb 需要 x86 AVX-512）"; exit 1; }
if [ $DRY -eq 0 ] && [ "$(id -u)" -ne 0 ]; then
    log "需要 root 权限，请用 sudo 运行"; exit 1
fi

pkgs=""
for g in $GROUPS_TO_INSTALL; do
    case $g in
    base|github|kernel|test) v=PKG_$g; pkgs="$pkgs ${!v}" ;;
    *) log "未知组 $g（可选 base github kernel test）"; exit 2 ;;
    esac
done
# github 组依赖 base 组的编译器
case " $GROUPS_TO_INSTALL " in *" github "*) pkgs="$PKG_base $pkgs" ;; esac
pkgs=$(echo $pkgs | tr ' ' '\n' | sort -u | tr '\n' ' ')

# ---- 安装
log "组：$GROUPS_TO_INSTALL"
log "软件包：$pkgs"
run env DEBIAN_FRONTEND=noninteractive apt-get update -q
run env DEBIAN_FRONTEND=noninteractive apt-get install -y -q $pkgs

# ---- test 组：msr 模块
case " $GROUPS_TO_INSTALL " in *" test "*)
    run modprobe msr
    if [ $DRY -eq 1 ]; then
        echo "+ echo msr > /etc/modules-load.d/yuansec_msr.conf"
    else
        echo msr > /etc/modules-load.d/yuansec_msr.conf
    fi
    ;;
esac

[ $DRY -eq 1 ] && exit 0

# ---- 检查结果
bad=0
check() {   # check 名称 实际版本 最低版本
    if [ -z "$2" ]; then
        log "缺少 $1"; bad=1
    elif ! ver_ge "$2" "$3"; then
        log "$1 版本 $2 太低，至少要 $3"; bad=1
    else
        log "$1 $2（要求 ≥ $3）"
    fi
}
check gcc "$(gcc -dumpfullversion 2>/dev/null || true)" 8.5
case " $GROUPS_TO_INSTALL " in *" github "*)
    check cmake "$(cmake --version 2>/dev/null | sed -n 's/^cmake version \([0-9.]*\).*/\1/p')" 3.18
    check nasm "$(nasm -v 2>/dev/null | sed -n 's/^NASM version \([0-9.]*\).*/\1/p')" 2.14
    check autoconf "$(autoconf --version 2>/dev/null | sed -n '1s/.* \([0-9.]*\)$/\1/p')" 2.69
    check libtool "$(libtoolize --version 2>/dev/null | sed -n '1s/.* \([0-9.]*\)$/\1/p')" 2.4
    # DPDK 用 meson + ninja 构建，版本要求见 code/github/dpdk/meson.build（>= 0.57.2）
    check meson "$(meson --version 2>/dev/null || true)" 0.57.2
    check ninja "$(ninja --version 2>/dev/null || true)" 1.8
    ;;
esac
case " $GROUPS_TO_INSTALL " in *" kernel "*)
    [ -d "/lib/modules/$(uname -r)/build" ] && log "内核头文件 $(uname -r)" || { log "缺少内核头文件 /lib/modules/$(uname -r)/build"; bad=1; }
    ;;
esac
case " $GROUPS_TO_INSTALL " in *" test "*)
    [ -e /dev/cpu/0/msr ] && log "msr 模块已加载（/dev/cpu/*/msr）" || { log "msr 模块没有加载"; bad=1; }
    ;;
esac
[ $bad -eq 0 ] && log "完成" || { log "有依赖没装好，见上面的提示"; exit 1; }
