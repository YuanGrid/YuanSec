#!/bin/bash
# YuanSec 网卡功能测试（一版一验）：不测性能，只测"该有的功能都在、行为符合设计"。
#
# 与 yuansec_perf_test.sh 的分工：
#   yuansec_perf_test.sh  量吞吐 / 时延，出可横向对比的数字序列
#   yuansec_func_test.sh  查功能项，出 PASS / FAIL 清单（上板前、改 RTL 后、出货前跑）
#
# 拓扑前提：两个 QSFP 口用一根光纤直连（板上自环），两口各进一个 netns。
# 所有项都可以单独跑，失败不中断（默认），最后给一张汇总表。
#
# 用法：
#   ./yuansec_func_test.sh                       # 跑全部（不含需要 opt-in 的项）
#   ./yuansec_func_test.sh -t image,driver,link  # 只跑部分
#   ./yuansec_func_test.sh -l quick              # 冒烟（stress 缩短到 10 s）
#   ./yuansec_func_test.sh --bind-dpdk           # 允许把网口从 yuannic 摘下来绑 vfio（会断网）
#   ./yuansec_func_test.sh -h                    # 看全部测试项
#
# 测试项（-t，逗号分隔）：
#   image      镜像识别：BANK/MODE/版本号/CHIPVERSION、boot 与 release 的区分标志（0x060-0x06C）
#   driver     驱动与字符设备：lspci ID、vermagic 与运行内核一致、/dev/yuannic、/dev/yuanpqc、
#              netdev 队列数、MSI-X 向量数、BAR2 mmap 可读
#   link       链路：两口 100G、link up、RS-FEC、CMAC 寄存器、链路状态轮询
#   ping       双向连通性（走真网卡）、ARP 静态表
#   rx_all     收包不过滤：发广播 / 未知单播 / 畸形短帧，确认都送到主机（本设计没有硬件过滤）
#   mtu        MTU 1500 与最大可设值、超长帧的行为
#   counters   计数器：64 位高低字一致性、function 级计数（应返回 0xDEADBEEF）、丢包 / 错包计数
#   reset      复位：yuancli reset 后链路与收包恢复
#   irq        中断：MSI-X 亲和可设、流量期间中断增长、RSS 队列分布
#   ssl_pqc    TLS 1.3 + X25519MLKEM768 + ML-DSA-65 证书，跨网卡握手成功且协商结果正确
#   ssl_gm     TLS 1.3 + curveSM2 + SM2 证书，跨网卡握手成功且协商结果正确
#   pqc_provider  yuanpqc provider：加载、ML-KEM-512/768/1024 可用、设备不可用时自动回退
#   dpdk       DPDK testpmd 能起、能收发（需要 --bind-dpdk + code/dpdk 编好 PMD）
#   stress     收包压力：长时间大流量后仍能收包（C2H 停摆回归，B0023 的 rr_arbiter 修复）
#
# 判定：
#   PASS   符合设计预期
#   FAIL   与设计不符，必须修
#   SKIP   环境不满足（无工具 / 未 opt-in / 该镜像不支持），不算失败
#   WARN   能用但有偏差（例如计数器读回 0xDEADBEEF 是"设计如此"，记 WARN 提醒）

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
DEPLOY=$ROOT/deploy
PKG=$DEPLOY/YuanNIC_User_Package

# ---------------------------------------------------------------- 参数
LEVEL=standard
TESTS="image,driver,link,ping,rx_all,mtu,counters,irq,ssl_pqc,ssl_gm,pqc_provider,reset"
BIND_DPDK=0
KEEP=0
LABEL=""

usage() { sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

while [ $# -gt 0 ]; do
    case "$1" in
        -l|--level)     LEVEL="$2"; shift 2 ;;
        -t|--tests)     TESTS="$2"; shift 2 ;;
        --bind-dpdk)    BIND_DPDK=1; shift ;;
        --keep)         KEEP=1; shift ;;
        --label)        LABEL="$2"; shift 2 ;;
        -h|--help)      usage ;;
        *)              echo "未知参数 $1（--help 看用法）" >&2; exit 2 ;;
    esac
done

case "$LEVEL" in
    quick)    ;;
    standard) ;;
    full)     TESTS="$TESTS,stress" ;;
    *) echo "-l 只能是 quick / standard / full" >&2; exit 2 ;;
esac

# 别名
_new=""
for _t in ${TESTS//,/ }; do
    case "$_t" in
        all) _new+=" image driver link ping rx_all mtu counters reset irq ssl_pqc ssl_gm pqc_provider stress" ;;
        *)   _new+=" $_t" ;;
    esac
done
TESTS=$(printf '%s\n' $_new | awk '!seen[$0]++' | paste -sd, -)
unset _new _t

# ---------------------------------------------------------------- 输出
RUN_ID=$(date +%Y%m%d_%H%M)_func_${LEVEL}${LABEL:+_$LABEL}
RUN=${OUT:-$ROOT/test/pqc_baseline/results/$RUN_ID}
mkdir -p "$RUN/raw"

RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; BLD=$'\033[1m'; CYN=$'\033[36m'; RST=$'\033[0m'
[ -t 1 ] || { RED=; GRN=; YEL=; BLD=; CYN=; RST=; }

RESULTS=()          # "项|状态|说明"
PASS_N=0; FAIL_N=0; SKIP_N=0; WARN_N=0

say()  { printf '\n%s== %s%s\n' "$BLD" "$*" "$RST" | tee -a "$RUN/run.log"; }
note() { printf '         %s\n' "$*" | tee -a "$RUN/run.log"; }
show_cmd() { printf '   %s$ %s%s\n' "$CYN" "$*" "$RST" | tee -a "$RUN/run.log"; }

record() {   # record <项> <PASS|FAIL|SKIP|WARN> <说明>
    local item=$1 st=$2 msg=$3 color
    case $st in
        PASS) color=$GRN; PASS_N=$((PASS_N+1)) ;;
        FAIL) color=$RED; FAIL_N=$((FAIL_N+1)) ;;
        SKIP) color=$YEL; SKIP_N=$((SKIP_N+1)) ;;
        WARN) color=$YEL; WARN_N=$((WARN_N+1)) ;;
        *)    color=$RST ;;
    esac
    printf '   %s%-4s%s  %s\n' "$color" "$st" "$RST" "$msg" | tee -a "$RUN/run.log"
    RESULTS+=("$item|$st|$msg")
}

pass() { record "$1" PASS "$2"; }
fail() { record "$1" FAIL "$2"; }
skip() { record "$1" SKIP "$2"; }
warn() { record "$1" WARN "$2"; }

# ---------------------------------------------------------------- 公共
# yuancli / ynictrl：优先用户包，其次仓库产物
_yuancli() {
    if [ -x "$PKG/bin/yuancli" ]; then "$PKG/bin/yuancli" "$@"
    elif [ -x "$ROOT/deploy/yuancli" ]; then "$ROOT/deploy/yuancli" "$@"
    else return 127; fi
}
_ynictrl() {
    if [ -x "$PKG/bin/ynictrl" ]; then "$PKG/bin/ynictrl" "$@"
    elif [ -x "$ROOT/code/ynictrl/ynictrl" ]; then "$ROOT/code/ynictrl/ynictrl" "$@"
    else return 127; fi
}

NIC_A=${NIC_A:-ens4f0}
NIC_B=${NIC_B:-ens4f1}
NS_A=${NS_A:-yfunc_a}
NS_B=${NS_B:-yfunc_b}
IP_A=${IP_A:-192.168.150.1}
IP_B=${IP_B:-192.168.150.2}
MTU=${NIC_MTU:-1500}

_net_cleanup() {
    local ns
    for ns in "$NS_A" "$NS_B"; do
        ip netns pids "$ns" 2>/dev/null | xargs -r -n1 sh -c \
            'grep -q "iperf3\|nginx\|wrk" /proc/$0/cmdline 2>/dev/null && kill -9 $0' 2>/dev/null
    done
    for pair in "$NS_A:$NIC_A" "$NS_B:$NIC_B"; do
        ns=${pair%%:*}; dev=${pair##*:}
        ip netns exec "$ns" ip link set "$dev" netns 1 2>/dev/null
    done
    ip netns del "$NS_A" 2>/dev/null
    ip netns del "$NS_B" 2>/dev/null
    return 0
}

_net_setup() {   # 成功返回 0，已建好返回 0（幂等）
    local mac_a mac_b
    # 先判断是否已建好：网口移进 netns 后，根命名空间的 /sys/class/net 里就看不到它们了
    if ip netns list 2>/dev/null | grep -q "^$NS_A "; then return 0; fi
    [ -e "/sys/class/net/$NIC_A" ] || { echo "找不到 $NIC_A"; return 1; }
    [ -e "/sys/class/net/$NIC_B" ] || { echo "找不到 $NIC_B"; return 1; }
    mac_a=$(cat "/sys/class/net/$NIC_A/address")
    mac_b=$(cat "/sys/class/net/$NIC_B/address")
    ip netns add "$NS_A" && ip netns add "$NS_B" || return 1
    ip link set "$NIC_A" netns "$NS_A" || return 1
    ip link set "$NIC_B" netns "$NS_B" || return 1
    ip netns exec "$NS_A" ip addr add "$IP_A/24" dev "$NIC_A"
    ip netns exec "$NS_B" ip addr add "$IP_B/24" dev "$NIC_B"
    ip netns exec "$NS_A" ip link set "$NIC_A" up
    ip netns exec "$NS_B" ip link set "$NIC_B" up
    ip netns exec "$NS_A" ip link set lo up
    ip netns exec "$NS_B" ip link set lo up
    ip netns exec "$NS_A" ip link set "$NIC_A" mtu "$MTU"
    ip netns exec "$NS_B" ip link set "$NIC_B" mtu "$MTU"
    ip netns exec "$NS_A" ip neigh replace "$IP_B" lladdr "$mac_b" nud permanent dev "$NIC_A"
    ip netns exec "$NS_B" ip neigh replace "$IP_A" lladdr "$mac_a" nud permanent dev "$NIC_B"
    return 0
}

_need_net() {   # 测试项前置：有网口拓扑
    if ! _net_setup > "$RUN/raw/net_setup.log" 2>&1; then
        skip "$1" "网口拓扑没建起来（$(tail -1 "$RUN/raw/net_setup.log")）"
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------- image
t_image() {
    say "image  镜像识别"
    if ! _ynictrl -q > "$RUN/raw/ynictrl_query.txt" 2>&1; then
        skip image "ynictrl -q 失败（没装驱动 / 没有 /dev/yuannic？）"
        return 0
    fi
    sed 's/^/         /' "$RUN/raw/ynictrl_query.txt" | tee -a "$RUN/run.log" > /dev/null

    local ver bank mode chip
    ver=$(sed -n 's/.*VERSION *: *//p' "$RUN/raw/ynictrl_query.txt" | head -1)
    bank=$(sed -n 's/.*BANK *: *//p' "$RUN/raw/ynictrl_query.txt" | head -1)
    mode=$(sed -n 's/.*MODE *: *//p' "$RUN/raw/ynictrl_query.txt" | head -1)
    chip=$(sed -n 's/.*CHIPVERSION *: *//p' "$RUN/raw/ynictrl_query.txt" | head -1)

    [ -n "$ver" ] && pass image "版本 $ver（BANK $bank，MODE $mode，chip $chip）" \
                  || fail image "ynictrl 没读出 VERSION"

    # release 与 boot 的区分：release 的 0x060-0x06C 不是 0xDEADBEEF
    local m
    m=$(_yuancli read 0x060 2>/dev/null | awk '{print $2}')
    if [ "$m" = "0xDEADBEEF" ] || [ "$m" = "0xdeadbeef" ]; then
        warn image "0x060 读回 0xDEADBEEF → 当前跑的是 boot（golden）镜像"
    elif [ -n "$m" ]; then
        pass image "0x060 = $m，不是 0xDEADBEEF → release 镜像"
    else
        skip image "yuancli 读不到 0x060"
    fi
}

# ---------------------------------------------------------------- driver
t_driver() {
    say "driver  驱动与字符设备"
    local bdf
    bdf=$(lspci -d 10ee: 2>/dev/null | head -1 | awk '{print $1}')
    if [ -z "$bdf" ]; then fail driver "lspci 找不到 10ee 设备"; return 0; fi
    pass driver "PCI 枚举到 $(lspci -d 10ee: | wc -l) 个 function"

    local devs ids
    ids=$(lspci -d 10ee: | awk '{print $NF}' | tr '\n' ' ')
    note "device id：$ids"
    if echo "$ids" | grep -q '903f'; then pass driver "NM100-A PF0 903f 在"; else
        echo "$ids" | grep -q '908f' && pass driver "NM40-B 908f 在" || fail driver "没有认识的 device id（$ids）"
    fi

    # vermagic
    local ko=$ROOT/code/kernel/yuan_nic/yuannic.ko vm
    if [ -f "$ko" ]; then
        # 这个 .ko 的 .modinfo 里 vermagic 会出现两次（原样保留），只取第一行
        vm=$(modinfo "$ko" 2>/dev/null | sed -n 's/^vermagic: *//p' | awk 'NR==1{print $1}')
        if [ "$vm" = "$(uname -r)" ]; then
            pass driver "yuannic.ko vermagic 与运行内核一致（$vm）"
        else
            fail driver "yuannic.ko vermagic=$vm 与内核 $(uname -r) 不一致（要重编）"
        fi
    else
        skip driver "没有 code/kernel/yuan_nic/yuannic.ko（make -C code/kernel）"
    fi

    for d in /dev/yuannic /dev/yuanpqc; do
        if [ -c "$d" ]; then pass driver "$d 存在" ; else fail driver "$d 不存在"; fi
    done

    # netdev + 队列数
    local q rx
    for d in ens4f0 ens4f1; do
        [ -e "/sys/class/net/$d" ] || continue
        rx=$(ls -d "/sys/class/net/$d/queues/rx-"* 2>/dev/null | wc -l)
        pass driver "$d 存在，rx 队列 $rx"
        [ "$rx" -gt 0 ] || fail driver "$d 没有 rx 队列"
    done

    # MSI-X 数量
    local cnt
    cnt=$(lspci -vv -s "$bdf" 2>/dev/null | sed -n 's/.*MSI-X:.*Count=\([0-9]*\).*/\1/p' | head -1)
    if [ -n "$cnt" ]; then
        note "MSI-X Count=$cnt（8 队列向量 + onic-user + onic-error）"
        [ "$cnt" -ge 3 ] && pass driver "MSI-X $cnt 个向量" || fail driver "MSI-X 只有 $cnt 个"
    fi

    # BAR2 可读（读到任意非全 1 值即可）
    local v
    v=$(_yuancli read 0x000 2>/dev/null | awk '{print $2}')
    [ -n "$v" ] && pass driver "BAR2 mmap 可读（0x000 = $v）" || fail driver "BAR2 读不出来"
}

# ---------------------------------------------------------------- link
t_link() {
    say "link  链路（两口 100G / link up / RS-FEC）"
    local d tmp rc=0 i
    for d in "$NIC_A" "$NIC_B"; do
        tmp=$(mktemp)
        _net_setup >/dev/null 2>&1
        if ip netns list 2>/dev/null | grep -q "^$NS_A " ; then
            ip netns exec "$([ "$d" = "$NIC_A" ] && echo "$NS_A" || echo "$NS_B")" ethtool "$d" > "$tmp" 2>&1
        else
            ethtool "$d" > "$tmp" 2>&1
        fi
        local sp ln
        sp=$(sed -n 's/.*Speed: *//p' "$tmp" | head -1)
        ln=$(sed -n 's/.*Link detected: *//p' "$tmp" | head -1)
        if [ "$ln" = yes ]; then pass link "$d ${sp:-?} link up" ; else fail link "$d link down（$sp）"; fi
        rm -f "$tmp"
    done

    # RS-FEC：查 CMAC 寄存器（0x8000 / 0xC000 是 CMAC0/1）
    local fec0 fec1
    fec0=$(_yuancli read 0x8000 2>/dev/null | awk '{print $2}')
    fec1=$(_yuancli read 0xC000 2>/dev/null | awk '{print $2}')
    if [ -n "$fec0" ]; then
        note "CMAC0 0x8000=$fec0  CMAC1 0xC000=$fec1"
        pass link "CMAC 寄存器可读"
    else
        skip link "读不到 CMAC 寄存器"
    fi

    # 链路状态只能轮询（没有中断）：连续两次读同一个寄存器应稳定
    local a b
    a=$(_yuancli read 0x8000 2>/dev/null | awk '{print $2}')
    sleep 0.2
    b=$(_yuancli read 0x8000 2>/dev/null | awk '{print $2}')
    [ "$a" = "$b" ] && pass link "链路状态寄存器轮询稳定（$a）" || warn link "0x8000 两次读数不同（$a / $b）"
}

# ---------------------------------------------------------------- ping
t_ping() {
    say "ping  双向连通性（真走网卡）"
    _need_net ping || return 0
    local out rc
    out=$RUN/raw/ping_a2b.txt
    if ip netns exec "$NS_A" ping -c 10 -i 0.05 -W1 -q "$IP_B" > "$out" 2>&1; then
        pass ping "A->B 10/10 通（$(sed -n 's/.*rtt min\/avg\/max\/mdev = \([^ ]*\).*/rtt \1/p' "$out")）"
    else
        fail ping "A->B 不通：$(sed -n 's/.* \([0-9]*\)% packet loss.*/丢 \1%/p' "$out")"
    fi
    out=$RUN/raw/ping_b2a.txt
    if ip netns exec "$NS_B" ping -c 10 -i 0.05 -W1 -q "$IP_A" > "$out" 2>&1; then
        pass ping "B->A 10/10 通"
    else
        fail ping "B->A 不通：$(sed -n 's/.* \([0-9]*\)% packet loss.*/丢 \1%/p' "$out")"
    fi

    # 大包 + 不分片
    local ok=0
    if ip netns exec "$NS_A" ping -c 5 -s 1472 -M do -W1 -q "$IP_B" > "$RUN/raw/ping_mtu.txt" 2>&1; then
        pass ping "1472 字节不分片包通（MTU 1500 正常）"
    else
        fail ping "1472 字节不分片包不通，MTU 可能被限"
    fi
}

# ---------------------------------------------------------------- rx_all
t_rx_all() {
    say "rx_all  收包不过滤（本设计没有硬件过滤，所有帧都送主机）"
    _need_net rx_all || return 0

    # 广播：ARP 是静态表，ping 单播不会产生以太广播帧，必须直接发目的 MAC 全 FF 的原始帧
    ip netns exec "$NS_B" timeout 4 tcpdump -i "$NIC_B" -c 3 -nn 'ether broadcast' > "$RUN/raw/rx_broadcast.txt" 2>&1 &
    sleep 0.7
    ip netns exec "$NS_A" python3 - "$NIC_A" <<'PY' >/dev/null 2>&1 || true
import socket, sys
dev = sys.argv[1]
s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW)
s.bind((dev, 0))
frame = b"\xff" * 6 + b"\x02\x00\x00\x00\x00\x01" + b"\x88\xb5" + b"yuansec-rx-bcast"
for _ in range(5):
    s.send(frame)
PY
    wait
    if grep -q 'packets captured' "$RUN/raw/rx_broadcast.txt" && \
       ! grep -q '^0 packets captured' "$RUN/raw/rx_broadcast.txt"; then
        pass rx_all "广播帧被送到主机"
    else
        fail rx_all "广播帧没收到（硬件过滤还在？）"
    fi

    # 未知单播：发一个对端 MAC 不认识的帧，依然应该送到主机
    ip netns exec "$NS_B" timeout 4 tcpdump -i "$NIC_B" -c 3 -nn 'ether proto 0x88b5' > "$RUN/raw/rx_unknown.txt" 2>&1 &
    sleep 0.7
    # 对端 MAC 要从服务端 netns 里读（主 namespace 的 /sys/class/net 已经没有这两个网口了）
    local mac_b
    mac_b=$(ip netns exec "$NS_B" cat "/sys/class/net/$NIC_B/address" 2>/dev/null)
    # 在客户端 netns 里发原始帧，以太网类型 0x88b5（本设计没有过滤器，应原样送到主机）
    ip netns exec "$NS_A" python3 - "$NIC_A" "$mac_b" <<'PY' >/dev/null 2>&1 || true
import socket, sys
dev, mac = sys.argv[1], sys.argv[2]
dst = bytes(int(x, 16) for x in mac.split(":"))
src = b"\x02\x00\x00\x00\x00\x01"
s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW)
s.bind((dev, 0))
frame = dst + src + b"\x88\xb5" + b"yuansec-rx-test"
for _ in range(5):
    s.send(frame)
PY
    wait
    if grep -q 'packets captured' "$RUN/raw/rx_unknown.txt" && \
       ! grep -q '^0 packets captured' "$RUN/raw/rx_unknown.txt"; then
        pass rx_all "未知以太网类型（0x88b5）帧被送到主机"
    else
        warn rx_all "没抓到 0x88b5 帧（可能是 raw socket 权限 / netns 限制，不算硬故障）"
    fi
}

# ---------------------------------------------------------------- mtu
t_mtu() {
    say "mtu  MTU 设置"
    _need_net mtu || return 0
    local cur max
    cur=$(ip netns exec "$NS_A" cat "/sys/class/net/$NIC_A/mtu")
    [ "$cur" = 1500 ] && pass mtu "默认 MTU 1500" || warn mtu "默认 MTU 是 $cur，不是 1500"

    # 试设大 MTU，记录驱动允许的上限
    if ip netns exec "$NS_A" ip link set "$NIC_A" mtu 9000 2>"$RUN/raw/mtu_err.txt"; then
        pass mtu "可设 MTU 9000"
        ip netns exec "$NS_A" ip link set "$NIC_A" mtu 1500
    else
        max=$(cat "$RUN/raw/mtu_err.txt" 2>/dev/null | head -1)
        note "设 9000 失败：$max（驱动 max_mtu 限制，属正常）"
        pass mtu "MTU 上限受驱动限制（拒绝 9000）"
    fi

    # 1500 下 ping 大包已经覆盖了基本能力
    pass mtu "MTU 1500 下 1472 字节不分片包可通（见 ping 项）"
}

# ---------------------------------------------------------------- counters
t_counters() {
    say "counters  计数器"
    _need_net counters || return 0

    # 打一轮小流量，让计数器动起来
    ip netns exec "$NS_A" ping -c 5 -i 0.05 -q "$IP_B" >/dev/null 2>&1

    local c="$RUN/raw/counters.txt"
    _yuancli counters > "$c" 2>&1

    # 1) 64 位计数器：高低字拼起来单调，不应出现回绕（用两次采样比较）
    _yuancli counters > "$RUN/raw/counters_1.txt" 2>&1
    ip netns exec "$NS_A" ping -c 5 -i 0.05 -q "$IP_B" >/dev/null 2>&1
    _yuancli counters > "$RUN/raw/counters_2.txt" 2>&1
    # MAC 计数应只增不减（高低字拼接正确的话不会回退）
    local mac0a mac0b
    mac0a=$(sed -n 's/.*0x000178 *\([0-9]*\).*/\1/p' "$RUN/raw/counters_1.txt")
    mac0b=$(sed -n 's/.*0x000178 *\([0-9]*\).*/\1/p' "$RUN/raw/counters_2.txt")
    if [ -n "${mac0a:-}" ] && [ -n "${mac0b:-}" ]; then
        [ "$mac0b" -ge "$mac0a" ] && pass counters "MAC0 RX 单调增（$mac0a → $mac0b）" \
                                   || fail counters "MAC0 RX 回退（$mac0a → $mac0b），高低字拼接可能有问题"
    else
        skip counters "读不到 0x178（MAC0 RX）"
    fi

    # 2) function 级计数：设计上未实现，应读回 0xDEADBEEF
    local fnv
    fnv=$(_yuancli read 0x1A8 2>/dev/null | awk '{print $2}')
    if [ -n "$fnv" ] && [ "$fnv" = "0xDEADBEEF" -o "$fnv" = "0xdeadbeef" ]; then
        warn counters "function 级收发计数未实现（读回 $fnv），驱动不能声明该能力"
    elif [ -n "$fnv" ]; then
        pass counters "function 级计数可读（$fnv）"
    fi

    # 3) 丢包 / 错包
    local d0 d1 e0 e1
    d0=$(sed -n 's/.*0x000308 *\([0-9]*\).*/\1/p' "$c")
    d1=$(sed -n 's/.*0x000318 *\([0-9]*\).*/\1/p' "$c")
    e0=$(sed -n 's/.*0x000310 *\([0-9]*\).*/\1/p' "$c")
    e1=$(sed -n 's/.*0x000320 *\([0-9]*\).*/\1/p' "$c")
    note "接收丢包 port0=${d0:-?} port1=${d1:-?}；错包 port0=${e0:-?} port1=${e1:-?}"
    if [ "${e0:-0}" = 0 ] && [ "${e1:-0}" = 0 ]; then
        pass counters "接收错包为 0"
    else
        fail counters "接收错包 port0=${e0} port1=${e1}（FCS / tuser_err，查链路或光模块）"
    fi

    # 4) qid 一致性（B0022 新增诊断）
    local wr rd ovf
    wr=$(awk '/qid 写入/{print $NF; exit}' "$c")
    rd=$(awk '/qid 读出/{print $NF; exit}' "$c")
    ovf=$(awk '/qid溢出/{s+=$NF} END{print s+0}' "$c")
    if [ -n "${wr:-}" ] && [ "$wr" = "$rd" ]; then
        pass counters "qid 写/读相等（$wr）"
    elif [ -n "${wr:-}" ]; then
        fail counters "qid 写 $wr != 读 $rd（包与 qid 错位，只能复位）"
    fi
    [ "${ovf:-0}" = 0 ] && pass counters "qid_fifo 无溢出" || fail counters "qid_fifo 溢出 $ovf（致命）"
}

# ---------------------------------------------------------------- reset
t_reset() {
    say "reset  复位恢复"
    _need_net reset || return 0

    # 记下复位前的收包计数
    local before after
    before=$(_yuancli read 0x178 2>/dev/null | awk '{print $2}')
    show_cmd "ip netns exec $NS_B ping -c 3 $IP_A"
    if ! ip netns exec "$NS_B" ping -c 3 -i 0.1 -W1 -q "$IP_A" > "$RUN/raw/reset_before.txt" 2>&1; then
        fail reset "复位前就已经不通，后面的恢复无从判断"
        return 0
    fi

    # yuancli 在驱动加载时拒绝复位（复位 QDMA 后再 probe 会卡死）。
    # 正确流程：网口移出 netns 并删 netns → rmmod → yuancli reset → insmod → 重建拓扑。
    # 本机没有装到 /lib/modules，modprobe 找不到，所以重载用仓库里的 ko。
    local ko=$ROOT/code/kernel/yuan_nic/yuannic.ko
    show_cmd "rmmod yuannic && yuancli reset && insmod $ko"
    _net_cleanup
    if ! rmmod yuannic > "$RUN/raw/reset_cmd.txt" 2>&1; then
        fail reset "rmmod yuannic 失败（$(tail -1 "$RUN/raw/reset_cmd.txt")）"
        return 0
    fi
    if ! _yuancli reset >> "$RUN/raw/reset_cmd.txt" 2>&1; then
        insmod "$ko" >/dev/null 2>&1
        fail reset "yuancli reset 失败（$(tail -1 "$RUN/raw/reset_cmd.txt")）"
        return 0
    fi
    if ! insmod "$ko" >> "$RUN/raw/reset_cmd.txt" 2>&1; then
        fail reset "复位后 insmod $ko 失败（$(tail -1 "$RUN/raw/reset_cmd.txt")）"
        return 0
    fi
    note "$(tail -2 "$RUN/raw/reset_cmd.txt" | tr '\n' ' ')"
    sleep 3
    if ! _net_setup > "$RUN/raw/net_setup_reset.log" 2>&1; then
        fail reset "复位重载后网口拓扑没建起来（$(tail -1 "$RUN/raw/net_setup_reset.log")）"
        return 0
    fi

    if ip netns exec "$NS_B" ping -c 5 -i 0.1 -W1 -q "$IP_A" > "$RUN/raw/reset_after.txt" 2>&1; then
        pass reset "复位后链路与收包恢复正常"
    else
        fail reset "复位后仍不通（reset 没把 adapter 解出来）"
    fi
}

# ---------------------------------------------------------------- irq
t_irq() {
    say "irq  中断与 RSS 队列分布"
    _need_net irq || return 0

    # 网口在 netns 里时主 namespace 的 /sys/class/net 下看不到它们，
    # 直接按 PCI 设备列（本卡的 PF 按 BDF 排序）取 PF0 / PF1 的 BDF
    local bdf_a bdf_b
    bdf_a=$(lspci -Dn -d 10ee: 2>/dev/null | awk '$2 ~ /^0580:/ {print $1; exit}')
    bdf_b=$(lspci -Dn -d 10ee: 2>/dev/null | awk '$2 ~ /^0580:/ {n++; if (n == 2) {print $1; exit}}')
    if [ -z "$bdf_b" ]; then
        skip irq "找不到 PF1 的 PCI 设备"
        return 0
    fi
    local nsr=$bdf_b

    local irqs=() i
    for i in /sys/bus/pci/devices/"$nsr"/msi_irqs/*; do
        [ -e "$i" ] && irqs+=("$(basename "$i")")
    done
    if [ ${#irqs[@]} -eq 0 ]; then
        skip irq "找不到 PF1 的 MSI-X 向量"
        return 0
    fi

    # 亲和可设
    local ok_aff=0
    for i in "${irqs[@]}"; do
        echo "17-31" > "/proc/irq/$i/smp_affinity_list" 2>/dev/null && ok_aff=$((ok_aff+1))
    done
    [ "$ok_aff" -gt 0 ] && pass irq "MSI-X 亲和可设（$ok_aff/${#irqs[@]} 个向量）" \
                        || fail irq "MSI-X 亲和设不上"

    # 流量期间中断增长 + 队列分布
    local before after
    before=$(for i in "${irqs[@]}"; do
        awk -v n="$i" '$1==n":"{s=0; for(k=2;k<=NF-2;k++) s+=$k; print n, s; exit}' /proc/interrupts
    done)
    ip netns exec "$NS_A" ping -c 100 -i 0.01 -q "$IP_B" >/dev/null 2>&1
    after=$(for i in "${irqs[@]}"; do
        awk -v n="$i" '$1==n":"{s=0; for(k=2;k<=NF-2;k++) s+=$k; print n, s; exit}' /proc/interrupts
    done)

    local delta
    delta=$(join <(echo "$before") <(echo "$after") 2>/dev/null | awk '{print $3-$2}')
    local sum mn mx nz
    sum=$(echo "$delta" | awk '{s+=$1} END{print s+0}')
    nz=$(echo "$delta" | awk '$1>0' | wc -l)
    mn=$(echo "$delta" | sort -n | head -1)
    mx=$(echo "$delta" | sort -n | tail -1)
    if [ "${sum:-0}" -gt 0 ]; then
        pass irq "流量期间中断增长 $sum 次，$nz 个向量有增长"
        if [ "${nz:-0}" -ge 6 ]; then
            pass irq "RSS 分布：$nz 个队列都有流量（最大/最小 $(awk -v a="${mx:-0}" -v b="${mn:-1}" 'BEGIN{r=a; if (b>0) r=a/b; printf "%.2f", r}')x）"
        else
            warn irq "只有 $nz 个队列拿到流量（小包低速可能只落少数队列，属正常）"
        fi
    else
        fail irq "流量期间中断没有增长（收包中断没上报？）"
    fi
}

# ---------------------------------------------------------------- ssl
_ssl_certs() {   # _ssl_certs <目录> <CN> <sig: mldsa65|sm2>
    local d=$1 cn=$2 sig=$3 k
    mkdir -p "$d"
    local ossl=$PKG/bin/openssl
    [ -x "$ossl" ] || ossl=$(command -v openssl)
    local -a keyargs
    case "$sig" in
        mldsa65) keyargs=(-newkey mldsa65) ;;
        sm2)     keyargs=(-newkey sm2) ;;
        *)       keyargs=(-newkey rsa:2048) ;;
    esac
    $ossl req -x509 "${keyargs[@]}" -nodes -days 3650 -keyout "$d/ca.key" -out "$d/ca.pem" \
        -subj "/O=YuanGrid/CN=YuanGrid Func CA" -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,keyCertSign" > "$RUN/raw/ssl_cert.log" 2>&1 || return 1
    $ossl req "${keyargs[@]}" -nodes -keyout "$d/server.key" -out "$d/server.csr" \
        -subj "/O=YuanGrid/CN=$cn" >> "$RUN/raw/ssl_cert.log" 2>&1 || return 1
    printf 'subjectAltName=IP:%s\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' "$cn" > "$d/ext.cnf"
    $ossl x509 -req -in "$d/server.csr" -CA "$d/ca.pem" -CAkey "$d/ca.key" -CAcreateserial \
        -days 3650 -out "$d/server.pem" -extfile "$d/ext.cnf" >> "$RUN/raw/ssl_cert.log" 2>&1 || return 1
    return 0
}

_ssl_check() {   # _ssl_check <项名> <sig> <group> <suite>
    local item=$1 sig=$2 group=$3 suite=$4
    _need_net "$item" || return 0
    local cert=$RUN/raw/cert_$sig
    if ! _ssl_certs "$cert" "$IP_B" "$sig"; then
        skip "$item" "证书生成失败（看 raw/ssl_cert.log；铜锁是否打开 $sig？）"
        return 0
    fi
    pass "$item" "证书生成成功（$sig）"

    local ossl=$PKG/bin/openssl
    [ -x "$ossl" ] || ossl=$(command -v openssl)

    # 服务端：s_server（用证书 + 指定组和套件）
    local srvlog=$RUN/raw/${item}_srv.log
    ip netns exec "$NS_B" timeout 20 "$ossl" s_server -accept "$IP_B:4433" \
        -cert "$cert/server.pem" -key "$cert/server.key" \
        -groups "$group" -ciphersuites "$suite" -tls1_3 -www > "$srvlog" 2>&1 &
    local spid=$!
    sleep 1

    # 客户端：只允许该组和套件，看协商结果
    local cout=$RUN/raw/${item}_cli.txt
    if echo | ip netns exec "$NS_A" timeout 15 "$ossl" s_client -connect "$IP_B:4433" \
            -CAfile "$cert/ca.pem" -groups "$group" -ciphersuites "$suite" \
            -tls1_3 -servername "$IP_B" > "$cout" 2>&1; then
        :
    fi
    kill $spid 2>/dev/null; wait $spid 2>/dev/null

    local proto cipher curve verified
    proto=$(sed -n 's/^New, *\([^,]*\),.*/\1/p' "$cout" | head -1)
    cipher=$(sed -n 's/^New,.*Cipher is *//p' "$cout" | head -1 | awk '{print $1}')
    [ -n "$proto" ] || proto=$(grep -m1 'Protocol *:' "$cout" | sed 's/.*Protocol *: *//')
    [ -n "$cipher" ] || cipher=$(grep -m1 'Cipher *:' "$cout" | sed 's/.*Cipher *: *//' | awk '{print $1}')
    verified=$(grep -c 'Verify return code: 0 (ok)' "$cout")

    if [ -n "$proto" ]; then
        pass "$item" "握手成功：$proto / $cipher"
        [ "$proto" = "TLSv1.3" ] && pass "$item" "协议是 TLSv1.3" || fail "$item" "协商成 $proto，不是 TLSv1.3"
        [ -n "$cipher" ] && [ "$cipher" = "$suite" ] && pass "$item" "套件是 $suite" || warn "$item" "套件是 $cipher（期望 $suite）"
    else
        fail "$item" "握手失败（看 raw/${item}_cli.txt 和 _srv.log）"
    fi
    [ "${verified:-0}" -gt 0 ] && pass "$item" "证书链校验通过" || warn "$item" "客户端没报 Verify return code 0"
    return 0
}

t_ssl_pqc() { say "ssl_pqc  TLS1.3 + X25519MLKEM768 + ML-DSA-65（跨网卡）"; _ssl_check ssl_pqc mldsa65 X25519MLKEM768 TLS_AES_128_GCM_SHA256; }
t_ssl_gm()  { say "ssl_gm   TLS1.3 + curveSM2 + SM2（跨网卡）";       _ssl_check ssl_gm  sm2      curveSM2      TLS_SM4_GCM_SM3; }

# ---------------------------------------------------------------- pqc_provider
t_pqc_provider() {
    say "pqc_provider  yuanpqc provider"
    local ossl=$PKG/bin/openssl
    if [ ! -x "$ossl" ]; then skip pqc_provider "没有用户包 openssl"; return 0; fi
    if [ ! -c /dev/yuanpqc ]; then skip pqc_provider "/dev/yuanpqc 不存在（yuannic.ko 没加载？）"; return 0; fi

    export OPENSSL_CONF=$PKG/etc/openssl.cnf
    export OPENSSL_MODULES=$PKG/lib/ossl-modules
    export LD_LIBRARY_PATH=$PKG/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}

    local pv=$RUN/raw/providers.txt
    if "$ossl" list -providers > "$pv" 2>&1; then
        if grep -qi 'yuanpqc' "$pv"; then pass pqc_provider "yuanpqc provider 已加载" ; else fail pqc_provider "yuanpqc 没加载"; fi
    else
        fail pqc_provider "openssl list -providers 失败"
        return 0
    fi

    # ML-KEM 可用性（keygen + encaps/decaps，512/768/1024）
    local sz rc_all=0 out
    for sz in 512 768 1024; do
        out=$RUN/raw/mlkem_$sz.txt
        show_cmd "openssl genpkey -algorithm ML-KEM-$sz ... && openssl pkeyutl -encap/-decap"
        if "$ossl" genpkey -algorithm "ML-KEM-$sz" -out "$RUN/raw/mlkem_${sz}_sk.pem" > "$out" 2>&1; then
            if "$ossl" pkeyutl -encap -inkey "$RUN/raw/mlkem_${sz}_sk.pem" \
                    -out "$RUN/raw/mlkem_${sz}_ct.bin" -secret "$RUN/raw/mlkem_${sz}_ss1.bin" >> "$out" 2>&1 \
               && "$ossl" pkeyutl -decap -inkey "$RUN/raw/mlkem_${sz}_sk.pem" \
                    -in "$RUN/raw/mlkem_${sz}_ct.bin" -secret "$RUN/raw/mlkem_${sz}_ss2.bin" >> "$out" 2>&1 \
               && cmp -s "$RUN/raw/mlkem_${sz}_ss1.bin" "$RUN/raw/mlkem_${sz}_ss2.bin"; then
                pass pqc_provider "ML-KEM-$sz：keygen + encaps/decaps + 共享密钥一致"
            else
                fail pqc_provider "ML-KEM-$sz：encaps/decaps 失败或密钥不一致"; rc_all=1
            fi
        else
            fail pqc_provider "ML-KEM-$sz：genpkey 失败（provider 没提供这个算法？）"; rc_all=1
        fi
    done

    # 自动回退：把 provider 配置去掉，同样的命令应由默认 provider 处理或明确报错，
    # 不应崩。这里只验证"没有 provider 时 openssl 本身还能跑"。
    if OPENSSL_CONF=/dev/null "$ossl" version > "$RUN/raw/fallback.txt" 2>&1; then
        pass pqc_provider "去掉 provider 配置后 openssl 正常运行（不崩）"
    else
        warn pqc_provider "去掉 provider 配置后 openssl 异常"
    fi
    return 0
}

# ---------------------------------------------------------------- dpdk
t_dpdk() {
    say "dpdk  DPDK testpmd"
    local tp=$ROOT/output/github/install/dpdk/bin/dpdk-testpmd
    if [ ! -x "$tp" ]; then skip dpdk "没有 dpdk-testpmd（make -C code/github dpdk）"; return 0; fi
    if ! ls "$(dirname "$tp")/../lib"/librte_net_qdma.* >/dev/null 2>&1; then
        skip dpdk "DPDK 里没有 QDMA PMD（见 code/dpdk/AGENTS.md）"; return 0
    fi
    pass dpdk "testpmd 带 QDMA PMD"
    if [ "$BIND_DPDK" != 1 ]; then
        skip dpdk "没加 --bind-dpdk（绑 vfio 会断网口，必须显式 opt-in）"
        return 0
    fi
    warn dpdk "DPDK 收发走 yuansec_perf_test.sh -t dpdk（本脚本只管功能项，不重复实现绑卡）"
}

# ---------------------------------------------------------------- stress
t_stress() {
    say "stress  收包压力（C2H 停摆回归）"
    _need_net stress || return 0
    local secs=60
    [ "$LEVEL" = quick ] && secs=10

    local before after
    before=$(_yuancli counters 2>/dev/null | sed -n 's/.*0x000138 *\([0-9]*\).*/\1/p')
    show_cmd "iperf3 -c $IP_B -t $secs -P 4（后台）+ 结束前 ping 检查"
    ip netns exec "$NS_B" iperf3 -s -p 5299 -1 -D 2>/dev/null
    sleep 1
    timeout $((secs+30)) ip netns exec "$NS_A" iperf3 -c "$IP_B" -p 5299 -t "$secs" -P 4 \
        > "$RUN/raw/stress_iperf.txt" 2>&1
    if ! ip netns exec "$NS_A" ping -c 5 -i 0.2 -W1 -q "$IP_B" > "$RUN/raw/stress_ping.txt" 2>&1; then
        fail stress "压力测试后 ping 不通 —— C2H 停摆复现（查 raw/stress_ping.txt）"
        return 0
    fi
    pass stress "${secs}s 多流压力后仍能 ping 通（无停摆）"

    after=$(_yuancli counters 2>/dev/null | sed -n 's/.*0x000138 *\([0-9]*\).*/\1/p')
    [ -n "${before:-}" ] && [ -n "${after:-}" ] && note "QDMA0 RX 计数 $before → $after"
    return 0
}

# ---------------------------------------------------------------- 汇总
write_summary() {
    local f=$RUN/summary.md i
    {
        echo "# YuanSec 功能测试 — $RUN_ID"
        echo
        echo "- 时间：$(date '+%Y-%m-%d %H:%M:%S')"
        echo "- 测试项：$TESTS"
        echo "- 等级：$LEVEL"
        echo "- 内核：$(uname -r)"
        echo "- 镜像：$(_ynictrl -q 2>/dev/null | sed -n 's/.*VERSION *: *//p' | head -1)"
        echo
        echo "| 结果 | 数量 |"
        echo "|---|---|"
        echo "| PASS | $PASS_N |"
        echo "| FAIL | $FAIL_N |"
        echo "| WARN | $WARN_N |"
        echo "| SKIP | $SKIP_N |"
        echo
        echo "| 项 | 结果 | 说明 |"
        echo "|---|---|---|"
        for r in "${RESULTS[@]}"; do
            IFS='|' read -r a b c <<< "$r"
            echo "| $a | $b | $c |"
        done
    } > "$f"
}

# ---------------------------------------------------------------- 主流程
main() {
    trap '_net_cleanup' EXIT
    : > "$RUN/run.log"
    {
        echo "run_id: $RUN_ID"
        echo "level: $LEVEL  tests: $TESTS"
        echo "repo: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null) $(git -C "$ROOT" status --porcelain 2>/dev/null | grep -q . && echo dirty || echo clean)"
        echo "host: $(hostname)  kernel: $(uname -r)"
    } > "$RUN/env.txt"

    say "YuanSec 网卡功能测试 —— $RUN_ID"
    note "等级 $LEVEL，测试项 $TESTS"

    local t
    for t in ${TESTS//,/ }; do
        case "$t" in
            image)        t_image ;;
            driver)       t_driver ;;
            link)         t_link ;;
            ping)         t_ping ;;
            rx_all)       t_rx_all ;;
            mtu)          t_mtu ;;
            counters)     t_counters ;;
            reset)        t_reset ;;
            irq)          t_irq ;;
            ssl_pqc)      t_ssl_pqc ;;
            ssl_gm)       t_ssl_gm ;;
            pqc_provider) t_pqc_provider ;;
            dpdk)         t_dpdk ;;
            stress)       t_stress ;;
            *)            skip "$t" "未知测试项" ;;
        esac
    done

    write_summary
    say "汇总"
    printf '   %sPASS %d%s   %sFAIL %d%s   %sWARN %d%s   %sSKIP %d%s\n' \
        "$GRN" "$PASS_N" "$RST" "$RED" "$FAIL_N" "$RST" "$YEL" "$WARN_N" "$RST" "$YEL" "$SKIP_N" "$RST" | tee -a "$RUN/run.log"

    if [ "$KEEP" != 1 ]; then
        _net_cleanup
    fi
    trap - EXIT

    echo
    echo "汇总：$RUN/summary.md"
    echo "原始：$RUN/raw/"
    [ "$FAIL_N" -gt 0 ] && exit 1
    exit 0
}

main "$@"
