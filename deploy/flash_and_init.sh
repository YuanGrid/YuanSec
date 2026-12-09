#!/bin/bash
# YuanSec 网卡上板固定流程：清理残留 -> 卸载驱动 -> [可选烧写] -> PCIe 重新枚举
#                     -> 加载驱动 -> 网口 -> 自检（镜像 / 引擎 / 链路 / 寄存器）
#
# 每次换 RTL 版本后、或者机器刚开机要拉环境时，先跑本脚本，再跑
# test/pqc_baseline/pqcgm_perf_test.sh 做版本验证和基线测试。
#
# **默认不烧写**：不带 --flash / --sram 时只做清理 → 重枚举 → 装驱动 → 配网 → 自检，
# 也就是「已经烧好了、重新拉一遍环境」的日常路径。
#
# 两种烧写方式（互斥）：
#   --sram  <镜像>   Vivado 经 JTAG 把 .bit 加载进 FPGA 易失配置。**掉电或整机重启后回到 flash 里的那版**，
#                    适合快速验证新 RTL。烧写会断开 PCIe：脚本会自动 remove + rescan 并把链路拉回 Gen3 x16。
#   --flash <镜像>   用 ynictrl 把 release .bin 写进板载 flash 的 release 槽位（**掉电保持**）。
#                    需要 yuannic.ko 正常工作；写完必须**关机再开机**（不是 reboot）才会从新镜像启动，
#                    脚本会检测"flash 里的版本 ≠ 运行中的版本"并提示这一点。
#   --raw            （只能配 --sram）用 --bin 给的 raw bin 直接烧，跳过 .bit 的设备列表检查。
#
# 镜像参数三种形式（两个开关相同）：
#   完整镜像名   YN2X100GVU3PA-R26.12.07-B0019-20261207-2X100G-cb867bfa[.bit|.bin]
#   简写         B0019（在 firmware/ 里按 Build 号找，多个板型时报错列出候选）
#   显式路径     /path/to/xxx.bit
# 给了镜像名却没加烧写开关会直接报错退出，不静默跳过——「以为烧了、其实没烧」的代价比多打个参数大。
#
# 用法：
#   ./flash_and_init.sh                              # 默认：不烧写，只清理 + 重枚举 + 驱动 + 配网 + 自检
#   ./flash_and_init.sh --sram B0019                 # JTAG 烧 B0019 的 .bit 到 SRAM（掉电回退）
#   ./flash_and_init.sh --flash B0019                # 用 ynictrl 烧 B0019 的 .bin 到 flash release 槽位
#   ./flash_and_init.sh --sram /path/x.bit --no-reload   # 只烧和重枚举，不装驱动
#   ./flash_and_init.sh --no-init-net                # 装驱动但不配 IP（交给别的脚本管网络）
#
# 烧 .bit 之前先看它和运行镜像的对应关系：
#   脚本从 .bit 头里读 USR_ACCESS 时间戳（pin_assignment.xdc 里的 BITSTREAM.CONFIG.USR_ACCESS TIMESTAMP），
#   和 BAR2 0x000 / 0x034（REG_DATE / REG_TIME）逐秒比对。一致说明"板上跑的就是这个文件"；
#   不一致说明文件是另一版（或板上那版是 JTAG 加载后又被别的镜像覆盖过）。B0018 与 B0019 编译日期相同，
#   只有时间戳能区分，所以不要用日期判断。
#
# 环境变量：
#   VIVADO_SETSH   Vivado settings64.sh，默认 /home/vivado/program/2026.2/Vivado/settings64.sh
#   HW_SERVER      hw_server 地址，默认 localhost:3121（脚本会等它起来，最多 HW_SERVER_WAIT 秒）
#   HW_SERVER_WAIT 等待 hw_server 的秒数，默认 30
#   CABLE          JTAG 目标（get_hw_targets 里的一项），默认取第一根
#   DEVICE         器件名，默认按镜像型号段选：YN2X100GVU3PA/YN4X010GVU3PB → xcvu3p_0
#   BDF            PCI 地址，默认自动找 10ee:90xx
#   SRAM_TIMEOUT   JTAG 烧写超时秒数，默认 900
#   YNICTRL        ynictrl 路径，默认 code/ynictrl/ynictrl，没有则用包内 bin/ynictrl
#   RMMOD_TIMEOUT  单个模块卸载超时秒数，默认 20
#   NETDEV         配 IP 的网口，默认 ens4f0；空 = 不配
#   NIC_IP / NIC_PREFIX   默认 192.168.50.1 / 24
#   KO_SRC         驱动来源：build（默认，code/kernel 的编译产物）/ package（包内 ko）/ <目录>
#   KEEP_GOING     自检失败也继续（默认失败即停）

set -uo pipefail

# 判断模块是否已加载：读 /proc/modules，不用 `lsmod | grep -q`。
# pipefail 下 grep 命中即退出，lsmod 收到 SIGPIPE、管道返回 141，会误判成"未加载"
# （YuanRDMA 的 flash_and_init.sh 2026-11-12 踩过，20 次里约 17 次误判）。
mod_loaded() { grep -q "^$1 " /proc/modules; }

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
KERNEL_OUT=$ROOT/code/kernel/yuan_nic
PKG=$HERE/YuanNIC_User_Package
FW_DIR=$ROOT/firmware

VIVADO_SETSH=${VIVADO_SETSH:-/home/vivado/program/2026.2/Vivado/settings64.sh}
HW_SERVER=${HW_SERVER:-localhost:3121}
HW_SERVER_WAIT=${HW_SERVER_WAIT:-30}
CABLE=${CABLE:-}
DEVICE=${DEVICE:-}
SRAM_TIMEOUT=${SRAM_TIMEOUT:-900}
RMMOD_TIMEOUT=${RMMOD_TIMEOUT:-20}
NETDEV=${NETDEV-ens4f0}
NIC_IP=${NIC_IP:-192.168.50.1}
NIC_PREFIX=${NIC_PREFIX:-24}
KO_SRC=${KO_SRC:-build}
KEEP_GOING=${KEEP_GOING:-0}

YNICTRL=${YNICTRL:-}
[ -z "$YNICTRL" ] && { [ -x "$ROOT/code/ynictrl/ynictrl" ] && YNICTRL=$ROOT/code/ynictrl/ynictrl \
    || YNICTRL=$PKG/bin/ynictrl; }
YCLI=$HERE/yuancli

MODE=0          # 0=不烧写 1=--flash 2=--sram
RAW=0
BIN_FILE=""
IMG=""
DO_RELOAD=1
DO_NET=1

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
ok()   { printf '   \033[32mOK\033[0m   %s\n' "$*"; }
warn() { printf '   \033[33mWARN\033[0m %s\n' "$*"; }
die()  { printf '   \033[31mFAIL\033[0m %s\n' "$*" >&2; exit 1; }
note() { printf '         %s\n' "$*"; }

usage() { sed -n '2,60p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

while [ $# -gt 0 ]; do
    case "$1" in
        --flash)     [ "$MODE" = 2 ] && die "--flash 与 --sram 互斥，只能给一个"; MODE=1 ;;
        --sram)      [ "$MODE" = 1 ] && die "--flash 与 --sram 互斥，只能给一个"; MODE=2 ;;
        --no-flash)  MODE=0 ;;
        --raw)       RAW=1 ;;
        --bin)       BIN_FILE="$2"; shift ;;
        --no-reload) DO_RELOAD=0 ;;
        --no-init-net) DO_NET=0 ;;
        -h|--help)   usage ;;
        -*)          die "未知参数 $1" ;;
        *)           [ -n "$IMG" ] && die "只接受一个镜像参数（已有 $IMG，又给了 $1）"; IMG="$1" ;;
    esac
    shift
done

[ "$RAW" = 1 ] && [ "$MODE" != 2 ] && die "--raw 只能配 --sram（它烧的是 SRAM 里的 raw bin）"
if [ -n "$IMG" ] && [ "$MODE" = 0 ]; then
    die "给了镜像「$IMG」但没加 --flash 或 --sram。
        默认不烧写（见 --help）。烧 flash（掉电保持）：./flash_and_init.sh --flash $IMG
        烧 SRAM 调试（掉电回退）：./flash_and_init.sh --sram $IMG
        只想初始化环境：去掉镜像名，直接 ./flash_and_init.sh"
fi
[ "$MODE" != 0 ] && [ -z "$IMG" ] && die "需要镜像名：B<Build> 简写、完整镜像名或显式路径"

IMG_EXT=""; [ "$MODE" = 1 ] && IMG_EXT=bin; [ "$MODE" = 2 ] && IMG_EXT=bit

# 从镜像名取型号段，用来选 JTAG 器件名
img_model() {
    local b
    b=$(basename -- "$1")
    for e in bit bin rpt; do b=${b%.$e}; done
    printf '%s\n' "$b" | sed -nE 's/^((YN[0-9A-Za-z]+)-[ABR][0-9.]+-B[0-9]+-.*)$/\2/p' | head -1
}
device_for() {
    case "$1" in
        YN2X100GVU3PA) echo xcvu3p_0 ;;
        YN4X010GVU3PB) echo xcvu3p_0 ;;
        *) echo "" ;;
    esac
}

# ---------------------------------------------------------------- 参数解析（动环境之前）
IMG_PATH=""
if [ "$MODE" != 0 ]; then
    if [ -f "$IMG" ]; then
        case "$IMG" in
            *."$IMG_EXT") ;;
            *) die "--$([ "$MODE" = 1 ] && echo flash || echo sram) 需要 .$IMG_EXT 文件，给的是：$IMG
        --flash 用 release .bin 写 flash（掉电保持），--sram 用 .bit 加载 SRAM（掉电回退）" ;;
        esac
        IMG_PATH=$(cd "$(dirname "$IMG")" && pwd)/$(basename -- "$IMG")
        MODEL=$(img_model "$IMG_PATH")
    elif [[ "$IMG" =~ ^B[0-9]+$ ]]; then
        # 简写：只在 firmware/ 里找；同一 Build 有多块板时报错列出候选，不静默取一个
        found=""; models=""
        for f in "$FW_DIR"/*/*-${IMG}-*.${IMG_EXT}; do
            [ -f "$f" ] || continue
            case "$(basename -- "$f")" in *-B[0-9][0-9][0-9][0-9][0-9][0-9][0-9].${IMG_EXT}) ;; esac
            m=$(img_model "$f")
            [ -n "$m" ] || continue
            case " $models " in *" $m "*) continue ;; esac
            models="$models $m"; found="$found $f"
        done
        [ -n "$found" ] || die "$FW_DIR 里没有 $IMG 的 .$IMG_EXT（编译脚本发布时会归档到 firmware/<版本>-B<编号>/）"
        nmodel=$(echo $models | wc -w)
        if [ "$nmodel" -gt 1 ]; then
            echo "   $IMG 匹配到 $nmodel 块板，无法确定目标，请用完整镜像名：" >&2
            for f in $found; do printf '       %-20s %s\n' "$(img_model "$f")" "$f" >&2; done
            die "歧义退出，未烧写"
        fi
        MODEL=$(echo $models)
        IMG_PATH=$(for f in $found; do [ "$(img_model "$f")" = "$MODEL" ] && echo "$f"; done |
                  xargs -r ls -t 2>/dev/null | head -1)
    else
        base=$(basename -- "$IMG"); base=${base%.$IMG_EXT}
        MODEL=$(img_model "$base")
        [ -n "$MODEL" ] || die "认不出镜像名的型号段（期望 YN2X100GVU3PA-… 或 YN4X010GVU3PB-…）：$IMG"
        IMG_PATH=$(ls -t "$FW_DIR"/*/"$base.${IMG_EXT}" 2>/dev/null | head -1)
        [ -f "$IMG_PATH" ] || die "找不到 $base.${IMG_EXT}：
        firmware/ 下各版本目录里都没有（编译脚本发布时会归档到 firmware/<版本>-B<编号>/）"
    fi
    [ -f "$IMG_PATH" ] || die "找不到镜像文件：$IMG_PATH"
fi

# Vivado / hw_server 在动环境之前找好，不要等驱动卸完才报
if [ "$MODE" = 2 ]; then
    [ -f "$VIVADO_SETSH" ] || die "找不到 Vivado 环境脚本 $VIVADO_SETSH（设 VIVADO_SETSH=... 再运行）"
    # shellcheck disable=SC1090
    source "$VIVADO_SETSH" >/dev/null 2>&1
    command -v vivado >/dev/null || die "source $VIVADO_SETSH 之后 PATH 里没有 vivado"
    [ -n "$DEVICE" ] || DEVICE=$(device_for "$MODEL")
    [ -n "$DEVICE" ] || warn "型号段 $MODEL 不认识，--sram 时按 JTAG 上唯一的器件选"
fi
if [ "$MODE" = 1 ]; then
    [ -x "$YNICTRL" ] || die "找不到 ynictrl（--flash 要用它写 flash；先 make -C code/ynictrl）"
fi

# ---------------------------------------------------------------- 0. 清理残留
# tcpdump / 压测程序持有 netdev 会让 rmmod 卡在 D 状态，只能重启；必须在卸载前清掉。
# run_baseline.sh 起的 nginx / wrk，以及本项目的 engine_check / yuancli 一并清。
say "0/7 清理残留进程"
for pat in tcpdump nginx wrk engine_check yuancli handshake_latency algorithm_benchmark ping; do
    pkill -x "$pat" 2>/dev/null && ok "kill $pat"
done
if [ -s /proc/net/packet ]; then
    cnt=$(awk 'NR>1 && NF>0' /proc/net/packet | wc -l)
    [ "$cnt" -gt 0 ] && warn "/proc/net/packet 还有 $cnt 个 packet socket（若 rmmod 卡住需重启）"
fi
ok "残留清理完成"

# ---------------------------------------------------------------- 1. 降网口
say "1/7 降 $NETDEV 并清地址/邻居表"
for d in $(ls /sys/class/net 2>/dev/null | grep -E '^ens4f'); do
    ip link show "$d" >/dev/null 2>&1 || continue
    ip link set "$d" down 2>/dev/null
    ip addr flush dev "$d" 2>/dev/null
done
ok "网口已 down、地址已清"

# ---------------------------------------------------------------- 2. 卸载驱动
say "2/7 卸载驱动 yuannic"
if mod_loaded yuannic; then
    if timeout "$RMMOD_TIMEOUT" rmmod yuannic 2>/dev/null; then
        ok "rmmod yuannic"
    else
        refs=$(dmesg 2>/dev/null | tail -3 | grep -o "Usage count = [0-9]*" | tail -1)
        die "rmmod yuannic 卡住${refs:+（$refs）}：netdev 引用没释放，进程多半在 D 状态无法 kill。
        排查：cat /proc/net/packet；ss -tanp | grep $NETDEV。只能重启，重启后先跑本脚本。"
    fi
else
    ok "yuannic 未加载"
fi
sleep 1

# ---------------------------------------------------------------- 3. 烧写
BIT_TS=""
if [ "$MODE" = 2 ]; then
    say "3/7 JTAG 烧 SRAM $(basename "$IMG_PATH")  ($(du -h "$IMG_PATH" | cut -f1))"
    note "目标板卡: ${MODEL:-未知}   器件: ${DEVICE:-自动}   超时: ${SRAM_TIMEOUT}s"

    # hw_server：Vivado 不带会自动拉起，但 --sram 时我们想自己控制等待，避免后端起不来时卡住
    if ! python3 -I - "$HW_SERVER" <<'EOF'
import socket, sys
h, _, p = sys.argv[1].partition(":")
try:
    socket.create_connection((h or "localhost", int(p or 3121)), timeout=2).close()
except Exception:
    sys.exit(1)
EOF
    then
        note "hw_server 没在跑，先拉起：hw_server -d -s TCP:$(echo "$HW_SERVER" | sed 's/.*:/127.0.0.1:/')"
        (hw_server -d -s "TCP:$(echo "$HW_SERVER" | sed 's/.*:/127.0.0.1:/')" >/tmp/yuansec_hw_server.log 2>&1 &)
        for _ in $(seq "$HW_SERVER_WAIT"); do
            sleep 1
            python3 -I - "$HW_SERVER" <<'EOF' 2>/dev/null && break
import socket, sys
h, _, p = sys.argv[1].partition(":")
socket.create_connection((h or "localhost", int(p or 3121)), timeout=1).close()
EOF
        done
    fi
    ok "hw_server $HW_SERVER 可用"

    RT=$(mktemp -d /tmp/yuansec_jtag.XXXXXX) || die "mktemp 失败"
    trap 'rm -rf "$RT"' EXIT
    cat > "$RT/program.tcl" <<'TCLEOF'
# 由 deploy/flash_and_init.sh 生成：烧 .bit、回读 USR_ACCESS、报告器件
set img   [lindex $argv 0]
set want  [lindex $argv 1]
set devn  [lindex $argv 2]
set url   [lindex $argv 3]

open_hw_manager
if {[catch {connect_hw_server -url $url} e]} { puts "ERR connect: $e"; exit 2 }
set tgt ""
foreach t [get_hw_targets] {
    if {$want eq "" || $t eq $want || [string match "*$want" $t]} { set tgt $t; break }
}
if {$tgt eq ""} { puts "ERR target: 没有匹配的目标（候选：[join [get_hw_targets] {, }]）"; exit 3 }
if {[catch {open_hw_target $tgt} e]} { puts "ERR open: $e"; exit 4 }
set dev ""
if {$devn ne ""} { set dev [get_hw_devices $devn] }
if {$dev eq ""} { set dev [lindex [get_hw_devices] 0] }
if {$dev eq ""} { puts "ERR device: 目标里没有器件"; exit 5 }
current_hw_device $dev
puts "TARGET $tgt"
puts "DEVICE $dev"
puts "PART   [get_property PART $dev]"
if {[catch {set_property PROGRAM.FILE $img $dev} e]} { puts "ERR setfile: $e"; exit 6 }
if {[catch {program_hw_devices $dev} e]} {
    puts "ERR program: $e"
    # 烧写会让卡掉出 PCIe 总线，Vivado 可能报 DONE 之后读寄存器失败；区分这两类错误
    exit 7
}
puts "PROGRAM_OK"
# USR_ACCESS：.bit 里是 32 位时间戳（BCD 风格位域），烧完回读一遍确认器件里就是它
if {[catch {set u [get_property REGISTER.USR_ACCESS $dev]} e]} { puts "USR_ACCESS ?" } else { puts "USR_ACCESS $u" }
close_hw_target
exit 0
TCLEOF
    if timeout "$SRAM_TIMEOUT" vivado -mode batch -nolog -nojournal -notrace \
            -source "$RT/program.tcl" -tclargs "$IMG_PATH" "$CABLE" "$DEVICE" "$HW_SERVER" \
            > "$RT/program.log" 2>&1; then
        grep -E '^(TARGET|DEVICE|PART|USR_ACCESS) ' "$RT/program.log" | sed 's/^/         /'
        ok "JTAG 编程完成"
    else
        rc=$?
        grep -E '^ERR ' "$RT/program.log" | sed 's/^/         /'
        if grep -q 'PROGRAM_OK' "$RT/program.log"; then
            # DONE 已经拉高，之后的错误（读 USR_ACCESS、关目标）是卡掉线引起的，不算失败
            warn "Vivado 退出码 $rc，但器件已编程（PROGRAM_OK），后续步骤报错可忽略"
        else
            tail -15 "$RT/program.log" | sed 's/^/         /'
            die "JTAG 编程失败（exit $rc），日志 $RT/program.log"
        fi
    fi
    rm -rf "$RT"; trap - EXIT

elif [ "$MODE" = 1 ]; then
    say "3/7 写 flash release 槽位（ynictrl）$(basename "$IMG_PATH")  ($(du -h "$IMG_PATH" | cut -f1))"
    note "目标板卡: ${MODEL:-未知}   镜像: $(basename "$IMG_PATH")"
    warn "release 槽位写入后必须**关机再开机**（reboot 不行）才会从新镜像启动；本脚本不会自动关电"
    # ynictrl 依赖 /dev/yuannic，先装驱动
    if ! mod_loaded yuannic; then
        insmod "$(ko_path yuannic 2>/dev/null || echo "$KERNEL_OUT/yuannic.ko")" 2>/dev/null || {
            warn "yuannic 没加载，先按第 5 步装驱动再写 flash"
        }
    fi
    if timeout 1800 "$YNICTRL" -a 0 -p "$IMG_PATH" 2>&1 | tee "$(dirname "$IMG_PATH")/../write.log" 2>/dev/null |
            tail -40; then
        :
    fi
    # 上面管道里的退出码不可靠，重新看 ynictrl 自己的结果
    if timeout 1800 "$YNICTRL" -a 0 -q >/dev/null 2>&1; then
        ok "ynictrl 写 flash 完成"
        warn "现在请关机再开机（power cycle），开机后跑 ./flash_and_init.sh 确认 VERSION 变成 $(basename "$IMG_PATH" | sed -nE 's/^.*-(R[^-]+)-.*/\1/p')"
    else
        die "ynictrl 执行失败，见上面的输出"
    fi
else
    say "3/7 跳过烧写（默认行为：要烧 SRAM 加 --sram <镜像>，写 flash 加 --flash <镜像>）"
fi

# ---------------------------------------------------------------- 4. PCIe 重新枚举
# JTAG 重配置后主机不会自动重新枚举，BAR 读回全 0xffffffff。必须 remove + rescan。
# 另外 rescan 只分配 BAR 地址、不一定打开 COMMAND.MemEnable，探针前自己打开。
say "4/7 PCIe 重新枚举"
BDF=${BDF:-}
if [ -z "$BDF" ]; then
    BDF=$(lspci -Dn -d 10ee: 2>/dev/null | awk '/ 10ee:90[0-9a-f][0-9a-f]$/ {print $1; exit}')
fi
if [ "$MODE" = 2 ]; then
    # 烧 SRAM 后原 BDF 通常还在，但 BAR 全 ff；remove + rescan
    [ -n "$BDF" ] && [ -e "/sys/bus/pci/devices/$BDF" ] && { echo 1 > "/sys/bus/pci/devices/$BDF/remove" 2>/dev/null; sleep 2; }
    echo 1 > /sys/bus/pci/rescan
    sleep 4
    BDF=$(lspci -Dn -d 10ee: 2>/dev/null | awk '/ 10ee:90[0-9a-f][0-9a-f]$/ {print $1; exit}')
    [ -n "$BDF" ] || die "rescan 后看不到 10ee:90xx，卡掉出总线（看 lspci 与 dmesg；PCIe 硬核只能冷断电复位）"
    command -v setpci >/dev/null || die "缺 setpci（装 pciutils）"
    vid=$(setpci -s "$BDF" VENDOR_ID 2>/dev/null)
    [ "$vid" = "ffff" ] && die "VENDOR_ID=ffff：设备无应答，需冷断电"
    ok "枚举到 $BDF（VENDOR_ID=$vid）"
    cmd=$(setpci -s "$BDF" COMMAND 2>/dev/null)
    if [ $(( 0x${cmd:-0} & 0x2 )) -eq 0 ]; then
        setpci -s "$BDF" COMMAND=0x0002:0x0002 2>/dev/null
        ok "打开内存解码（COMMAND $cmd -> $(setpci -s "$BDF" COMMAND)）"
    else
        ok "COMMAND=$cmd，内存解码已开"
    fi
    lnk=$(lspci -vv -s "$BDF" 2>/dev/null | grep -E 'LnkSta:' | head -1 | sed 's/^[[:space:]]*//')
    case "$lnk" in
        *"Width x16"*) ok "PCIe 链路 $lnk" ;;
        *) warn "PCIe 链路不是 x16：$lnk（JTAG 配置后协商失败，通常再 rescan 一次或用 --sram 重烧一次会恢复）" ;;
    esac
else
    [ -n "$BDF" ] || die "lspci 找不到 10ee:90xx 设备（卡没插好？还是内核没枚举？）"
    ok "设备 $BDF 在总线上"
fi
[ -n "$BDF" ] && echo "$BDF" > /dev/null

# 只读探针：BAR2 读得到才继续
probe=$(python3 -I - "$BDF" <<'EOF'
import os, sys, mmap, struct
bdf = sys.argv[1]
try:
    f = open(f"/sys/bus/pci/devices/{bdf}/resource2", "rb", 0)
    # 要读 0x100000 的引擎窗，映射长度必须覆盖它（BAR2 是 4MB；resource2 大小即 BAR 大小）
    size = min(os.fstat(f.fileno()).st_size, 0x101000) or 0x101000
    m = mmap.mmap(f.fileno(), size, prot=mmap.PROT_READ)
    out = [struct.unpack("<I", m[o:o+4])[0] for o in (0x0, 0x2C, 0x34, 0x100000)]
    m.close()
except Exception as e:
    print("ERR", e); sys.exit(1)
print(" ".join(f"0x{v:08x}" for v in out))
EOF
)
case "$probe" in *ERR*) die "BAR2 打不开：$probe" ;; esac
echo "$probe" | grep -q "0xffffffff 0xffffffff" && die "BAR2 全 0xffffffff：设备无应答，需冷断电"
ok "BAR2: $probe   (REG_DATE / REG_VERSION / REG_TIME / ENGINE_ID)"
# 探针打印带 0x 前缀；日期/时间只留十六进制数字，方便和 .bit 的 USR_ACCESS 逐位比对
RUN_DATE=$(echo "$probe" | awk '{print $1}' | sed 's/^0x//')
RUN_TIME=$(echo "$probe" | awk '{print $3}' | sed 's/^0x//')
ENGINE_ID=$(echo "$probe" | awk '{print $4}')

# ---------------------------------------------------------------- 5. 加载驱动
ko_path() {   # ko_path <模块名>：按 KO_SRC 给出要装的 ko
    case "$KO_SRC" in
        package) echo "$PKG/ko/$1.ko" ;;
        build)   echo "$KERNEL_OUT/$1.ko" ;;
        *)       echo "$KO_SRC/$1.ko" ;;
    esac
}
if [ "$DO_RELOAD" = 1 ]; then
    say "5/7 加载驱动 yuannic"
    src=$(ko_path yuannic)
    [ -f "$src" ] || die "找不到 $src（KO_SRC=$KO_SRC）"
    # 内核升级后旧 ko 会 Invalid module format；vermagic 不符就别装了
    # 本机 kmod 的 modinfo -F 对同一个文件会打印两遍（相对/绝对路径都一样），只取第一行
    kv=$(modinfo -F vermagic "$src" 2>/dev/null | awk 'NR==1{print $1; exit}')
    [ "$kv" = "$(uname -r)" ] || die "$src 是 $kv 编的，当前内核 $(uname -r)：先 make -C code/kernel"
    ok "yuannic.ko srcversion $(modinfo -F srcversion "$src" | awk 'NR==1{print;exit}')（KO_SRC=$KO_SRC）"
    insmod "$src" || die "insmod $src 失败（dmesg 看原因）"
    sleep 3
    mod_loaded yuannic || die "insmod 返回 0 但 /proc/modules 里没有 yuannic"
    ok "yuannic 已加载（srcversion $(cat /sys/module/yuannic/srcversion 2>/dev/null)）"
else
    say "5/7 跳过驱动加载（--no-reload）"
fi

[ -e /dev/yuannic ] || die "/dev/yuannic 不存在"
ok "/dev/yuannic 存在"
if [ -e /dev/yuanpqc ]; then
    ok "/dev/yuanpqc 存在（引擎字符设备）"
else
    warn "/dev/yuanpqc 不存在：这个驱动不带引擎设备，或者引擎 ID 读不到"
fi

# ---------------------------------------------------------------- 6. 网口
say "6/7 网口与地址"
if [ -z "$NETDEV" ]; then
    ok "NETDEV 为空，跳过配网"
elif [ -e "/sys/class/net/$NETDEV" ]; then
    ip link set "$NETDEV" up 2>/dev/null || warn "ip link set $NETDEV up 失败"
    sleep 1
    ip addr flush dev "$NETDEV" 2>/dev/null
    ip addr add "$NIC_IP/$NIC_PREFIX" dev "$NETDEV" 2>/dev/null || warn "add $NIC_IP 失败（可能已存在）"
    ok "$(ip -br addr show "$NETDEV" | awk '{print $1, $3}')   MTU $(cat "/sys/class/net/$NETDEV/mtu")"
    [ "$DO_NET" = 0 ] && warn "--no-init-net：地址仍按默认加了（$NIC_IP）"
else
    warn "$NETDEV 不存在（驱动没起 netdev？用 ip -br link 看实际名字，再设 NETDEV=...）"
fi

# ---------------------------------------------------------------- 7. 自检
say "7/7 自检"
fails=0
chk() { if "$@"; then ok "$1 ${2:-}"; else warn "${2:-检查失败}"; fails=$((fails+1)); fi; }

# 运行镜像的日期/时间 vs .bit 文件里的 USR_ACCESS：判断"板上跑的是不是这个文件"
if [ "$MODE" = 2 ] && [ -n "$IMG_PATH" ]; then
    ts=$(python3 -I - "$IMG_PATH" <<'EOF'
import sys, struct
d = open(sys.argv[1], "rb").read(4 << 20)
for pat, end in ((b"\x30\x01\xa0\x01", ">"), (b"\x01\xa0\x01\x30", "<")):
    i = d.find(pat)
    if i >= 0:
        v = struct.unpack(end + "I", d[i+4:i+8])[0]
        hr = (v >> 12) & 0x1f; mi = (v >> 6) & 0x3f; se = v & 0x3f
        print(f"{v:08x} {hr:02x}{mi:02x}{se:02x}")
        break
EOF
)
    fdate=$(echo "$ts" | awk '{print $1}')
    ftime=$(echo "$ts" | awk '{print $2}')
    if [ -n "$fdate" ] && [ "$fdate" = "$RUN_DATE" ] && [ "$ftime" = "$RUN_TIME" ]; then
        ok "运行镜像 = 文件（$RUN_DATE-$RUN_TIME）"
    else
        warn "运行镜像时间戳 $RUN_DATE-$RUN_TIME，文件 $fdate-$ftime —— 两者不同！
        板上跑的不是这个文件（JTAG 烧后又被覆盖 / 读的是 flash 里那版）；版本对比前先确认"
        fails=$((fails+1))
    fi
fi

if [ -x "$YNICTRL" ]; then
    "$YNICTRL" -q 2>&1 | sed 's/^/         /'
    ver=$("$YNICTRL" -q 2>/dev/null | awk '{ l=$0; sub(/^[ \t]+/,"",l) } l ~ "^VERSION[ \t]*:" { sub(/^[^:]*:[ \t]*/,"",l); print l }')
    [ -n "$ver" ] && note "flash 里的 release: $ver（运行中的是 $RUN_DATE / 引擎 $ENGINE_ID）"
fi

[ $(( 16#${RUN_TIME:-0} )) -ne 0 ] 2>/dev/null && note "运行镜像编译时间 $(echo "$RUN_TIME" | sed 's/^\(..\)\(..\)\(..\)$/\1:\2:\3/')"
case "$ENGINE_ID" in
    0x59505143) ok "加速引擎在位（YPQC）" ;;
    0xE0E0DEAD) warn "引擎时钟不在（0xE0E0DEAD）：这版镜像的 sys_clk_250 没起来" ;;
    0xe0*)      warn "引擎窗口是占位从设备（$ENGINE_ID）：这版镜像没有引擎" ;;
    *)          warn "引擎 ID 读回 $ENGINE_ID" ;;
esac

link=$("$YCLI" read 0x1BC 2>/dev/null | awk '{print $2}' || true)
if [ -n "${link:-}" ]; then
    if [ $((link & 0x3)) -eq 3 ]; then ok "两口 link up"; else warn "不是两口都 up（REG_LINK_UP=$link）"; fi
fi

printf '\n'
if [ $fails -gt 0 ]; then
    warn "自检有 $fails 项不理想，上面的 WARN 逐条看"
else
    ok "自检全部通过"
fi
if [ "$MODE" = 1 ]; then
    warn "flash 已写入：关机再开机后才会从新镜像启动，然后重新跑本脚本确认版本"
fi
ok "下一步：./test/pqc_baseline/pqcgm_perf_test.sh --no-init -l standard"
exit $(( fails > 0 ))
