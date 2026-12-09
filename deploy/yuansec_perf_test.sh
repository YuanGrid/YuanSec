#!/bin/bash
# YuanSec（PQC + 国密）一版一测：初始化 → 驱动 / 引擎自检 → 原语性能对比 → 结果归档。
#
# 每个 FPGA 镜像版本（烧完、重启或 JTAG 加载 SRAM 之后）跑一遍本脚本，把结果落成
# results/<运行号>/（summary.md + results.csv + env.txt），形成可横向对比的性能序列。
# 与 YuanRDMA 的 roce_perf_test.sh / roce_func_test.sh 分工相同：
#   那个项目量网络（perftest / RDMA CM / NCCL），本项目量密码学（PQC 的 ML-KEM、国密的 SM2 / SM4）。
# TLS 握手 / HTTPS 新建 / 吞吐（test/pqc_baseline/run_baseline.sh 那套 nginx + wrk）**不在本脚本范围**，
# 原语数字稳定、能反映引擎本身；端到端等 ML-DSA / SM4 进了引擎再一起测。
#
# 调用链：
#   deploy/flash_and_init.sh   清理残留 → [可选烧写] → 驱动 → 网口 → 自检（本脚本只调用它，不重复实现）
#   ynictrl -q                 镜像识别（运行中镜像 BANK / 编译日期时间 / flash 里的 VERSION）
#   engine_check               /dev/yuanpqc 回环正确性 + PIO 时延 / 吞吐
#   algorithm_benchmark        provider 视角的原语时延（sw / avx512 / fpga 同一个程序，同一个探针）
#   openssl speed              对称算法吞吐（sm4-gcm / aes-128-gcm）
#
# 两种模式（--mode）：
#   b0019               当前镜像的验收：引擎回环 + 驱动 + 网卡状态 + 软件侧原语（ML-KEM / SM2 / SM4）。
#                       **不跑** fpga 场景：S1 的回环引擎只支持算法 0x7F，yuanpqc provider 对 ML-KEM 请求会失败并回退
#                       （计数会涨，但数字是 CPU 的），拿来当基线是假的。等引擎真算法上板再用 fpga 模式。
#   engine              引擎已支持 ML-KEM：在 b0019 的基础上加场景对比（-s fpga / -s fpga_qat），
#                       并做"ML-KEM-768 由 yuanpqc 执行"的 provider 检查（scenario/fpga.cnf 的 expect）。
#
# 用法：
#   ./pqcgm_perf_test.sh                        # 默认 --mode b0019，结果第一次写基线
#   ./pqcgm_perf_test.sh --mode engine          # 引擎算法上板后的场景对比
#   ./pqcgm_perf_test.sh --no-init              # 不调 flash_and_init.sh（已经初始化过）
#   ./pqcgm_perf_test.sh --init-only            # 只做初始化 + 自检，不测性能
#   ./pqcgm_perf_test.sh --flash B0019          # 先烧 flash 再测（透传给 flash_and_init.sh，掉电保持）
#   ./pqcgm_perf_test.sh --sram B0019           # 先 JTAG 烧 SRAM 再测（透传，掉电回退）
#   ./pqcgm_perf_test.sh --label B0019-first    # 结果标注（默认取 ynictrl 读到的镜像版本）
#   ./pqcgm_perf_test.sh -l quick               # 冒烟（约 2 分钟，结果只用来检查流程）
#   ./pqcgm_perf_test.sh -t engine,algo         # 只跑部分测试项（engine / algo / sym / net / nic）
#   ./pqcgm_perf_test.sh -R K1,K2,K3 -n 1,4     # 握手组合 / 服务端核数（默认按 -l）
#   ./pqcgm_perf_test.sh --force                # 机器不空闲也跑（结果标记不可信）
#
# 测试项（-t，逗号分隔，默认全部）：
#   engine  /dev/yuanpqc：回环正确性（64B / 512B / 4KB / 8KB）+ PIO 时延 p50 / p99 + 吞吐
#   algo    algorithm_benchmark：ML-KEM 512/768/1024、SM2、ECDH-SM2、X25519、ECDSA-P256（每项 provider 实际执行者）
#   sym     openssl speed：SM4-GCM / AES-128-GCM / AES-256-GCM 吞吐
#   net     网卡状态：两口 link、PCIe 速率与宽度、温度（Sysmon）、引擎 ID
#   nic     网口直连吞吐：两个 QSFP 口用一根线直连，各进一个 netns 当客户端/服务端，
#           iperf3 双向 TCP（standard 含双向同时）。**流量真的走 CMAC 出去再回来**，
#           不用 host loopback。某一向 0 吞吐 = 丢包，多半是 RX adapter 卡死（yuancli reset）
#   tls     TLS 握手时延 + HTTPS 新建（复用 run_baseline.sh 的 nginx + wrk；慢，默认不跑）
#
# 判定（写进 summary.md）：
#   OK      结果行齐全、退出码 0、engine_check 全 PASS、link 两口 up、provider 执行者和场景一致
#   FAIL    engine_check 非 0、原语结果缺行、链路 down、场景 expect 不符
#   WARN    没有 FAIL，但有空缺（例如没有 /dev/yuanpqc、某个组合不支持）、机器不空闲、或数值越界
#
# 环境变量：
#   INSTALL    基线测试工具安装目录，默认 <本目录>/work/install（build_tools.sh 产物）
#   OUT        结果目录，默认 <本目录>/results/<运行号>
#   BDF        网卡 PCI 地址，默认自动找 10ee 设备
#   NIC_IP     本机管理/数据地址，仅用于记录
#   ENG_DEV    /dev/yuanpqc 之外的引擎设备路径
#   ENG_ITERS  engine_check 的 -n（默认 1000）
#   ALG_TIME   algorithm_benchmark 每算法秒数（默认 2；quick 1）
#   PORTPF     引擎回环用的多长度扫描（默认 "64 512 4096 8192"，quick 时只跑 64 4096）
#   KEEP_GOING 1 = 单项失败继续跑（默认 0，失败即停并保留现场）
#
# 结果日志（可选）：PQGM_PERF_LOG=<路径> 时把关键结果行追加进去，形成跨版本的横向序列。

set -uo pipefail

# 判断模块是否已加载：读 /proc/modules，不要用 `lsmod | grep -q`——
# pipefail 下 grep 命中即退出，lsmod 收到 SIGPIPE、管道返回 141，会误判成"未加载"
# （YuanRDMA 的 flash_and_init.sh 踩过，20 次里约 17 次误判）。
mod_loaded() { grep -q "^$1 " /proc/modules; }

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)             # 仓库根（脚本就在 <root>/deploy/）
DEPLOY=$ROOT/deploy

# 工具（build_tools.sh 的产物）和结果都在 test/pqc_baseline/ 下，脚本虽然放在 deploy/，默认路径别跟着脚本走
BASELINE=$ROOT/test/pqc_baseline   # 场景文件、run_baseline.sh、构建工具和结果都在这下面
WORK=${WORK:-$BASELINE/work}
INSTALL=${INSTALL:-$WORK/install}
TONGSUO=$INSTALL/tongsuo
OPENSSL=$TONGSUO/bin/openssl
ALG_BENCH=$INSTALL/bin/algorithm_benchmark
WRK=$INSTALL/wrk/bin/wrk
NGINX=$INSTALL/nginx/sbin/nginx
ENGINE_CHECK=${ENGINE_CHECK:-$ROOT/output/pqc/engine_check}
YNICTRL=$ROOT/code/ynictrl/ynictrl
YNICTRL_PKG=$DEPLOY/YuanNIC_User_Package/bin/ynictrl
YCLI=$DEPLOY/yuancli
INIT_SCRIPT=$DEPLOY/flash_and_init.sh

LEVEL=standard
MODE=b0019
TESTS=engine,algo,sym,net,nic
NLIST=1,4
SELECT=""
LABEL=""
FORCE=0
DO_INIT=1
INIT_ONLY=0
FLASH_ARGS=()
ENG_ITERS=1000
ALG_TIME=""
PORTPF=""
KEEP_GOING=${KEEP_GOING:-0}
LOG=${PQGM_PERF_LOG:-}

usage() { sed -n '2,70p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

while [ $# -gt 0 ]; do
    case "$1" in
        -l|--level)   LEVEL="$2"; shift 2 ;;
        --mode)       MODE="$2"; shift 2 ;;
        -t|--tests)   TESTS="$2"; shift 2 ;;
        -n)           NLIST="${2//,/ }"; shift 2 ;;
        -R|--combos)  SELECT="${2//,/ }"; shift 2 ;;
        --label)      LABEL="$2"; shift 2 ;;
        --no-init)    DO_INIT=0; shift ;;
        --init-only)  INIT_ONLY=1; shift ;;
        --flash)      FLASH_ARGS=(--flash "$2"); shift 2 ;;
        --sram)       FLASH_ARGS=(--sram "$2"); shift 2 ;;
        -f|--force)   FORCE=1; shift ;;
        -h|--help)    usage ;;
        *)            echo "未知参数 $1（--help 看用法）" >&2; exit 2 ;;
    esac
done

case "$LEVEL" in
    quick)    ALG_TIME=${ALG_TIME:-1}; ENG_ITERS=${ENG_ITERS:-200}; PORTPF=${PORTPF:-"64 4096"}
              SELECT=${SELECT:-"K1 K2"} ;;
    standard) ALG_TIME=${ALG_TIME:-2}; PORTPF=${PORTPF:-"64 512 4096 8192"}
              SELECT=${SELECT:-"K1 K2 K3 K4"} ;;
    full)     ALG_TIME=${ALG_TIME:-3}; PORTPF=${PORTPF:-"64 512 4096 8192"}
              SELECT=${SELECT:-"K1 K2 K3 K4 K5 K6 K7 K8"} ;;
    *) echo "-l 只能是 quick / standard / full" >&2; exit 2 ;;
esac
case "$MODE" in b0019|engine) ;; *) echo "--mode 只能是 b0019 / engine" >&2; exit 2 ;; esac

# 核布局与 run_baseline.sh / 基线测试方案一致：CPU 0 脚本与系统、CPU 1 时延客户端、
# CPU 2–9 服务端池（每 worker 一核）、CPU 10–11 隔离、CPU 12 起客户端。这里的原语测试用服务端池第一个核。
SERVER_FIRST=2
LAT_CPU=1

RUN_ID=$(date +%Y%m%d_%H%M)_${MODE}_$(echo $NLIST | tr ' ' -)_${LEVEL}
RUN=${OUT:-$ROOT/test/pqc_baseline/results/$RUN_ID}
mkdir -p "$RUN/raw"

# ---------------------------------------------------------------- 输出
RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; BLD=$'\033[1m'; RST=$'\033[0m'
[ -t 1 ] || { RED=; GRN=; YEL=; BLD=; RST=; }
say()  { printf '\n%s== %s%s\n' "$BLD" "$*" "$RST" | tee -a "$RUN/run.log"; }
ok()   { printf '   %sOK%s    %s\n'   "$GRN" "$RST" "$*" | tee -a "$RUN/run.log"; }
warn() { printf '   %sWARN%s  %s\n'   "$YEL" "$RST" "$*" | tee -a "$RUN/run.log"; WARN_LIST+=("$*"); }
fail() { printf '   %sFAIL%s  %s\n'   "$RED" "$RST" "$*" | tee -a "$RUN/run.log"; FAIL_LIST+=("$*"); }
note() { printf '         %s\n' "$*" | tee -a "$RUN/run.log"; }

WARN_LIST=(); FAIL_LIST=()
# 单项失败：记录后停（默认），--keep-going 时继续
stop_on_fail() { [ "$KEEP_GOING" = 1 ] || { write_summary; echo; die_hint; exit 1; }; }
die_hint() { printf '\n未通过，现场保留在 %s（raw/ 里是各工具原始输出）\n' "$RUN"; }

# ---------------------------------------------------------------- CSV / 汇总
CSV=$RUN/results.csv
[ -f "$CSV" ] || echo "test,item,metric,value,unit,note" > "$CSV"
csv() {  # csv <测试项> <条目> <指标> <值> <单位> <说明>
    printf '%s,%s,%s,%s,%s,%s\n' "$1" "$2" "$3" "$4" "$5" "${6:-}" >> "$CSV"
}

# ---------------------------------------------------------------- 前置检查
check_tools() {
    local f
    # 密码学工具只在跑对应测试项时才要求；-t nic 只测网口，不需要 Tongsuo
    if [[ ,$TESTS, == *,algo,* || ,$TESTS, == *,sym,* || ,$TESTS, == *,tls,* ]]; then
        [ -x "$OPENSSL" ] || { fail "缺少 $OPENSSL（先跑 test/pqc_baseline/build_tools.sh）"; return 1; }
        [ -x "$ALG_BENCH" ] || { fail "缺少 $ALG_BENCH"; return 1; }
    fi
    [ -x "$YNICTRL" ] || YNICTRL=$YNICTRL_PKG
    [ -x "$YNICTRL" ] || warn "找不到 ynictrl（镜像识别会缺 VERSION 一行）"
    return 0
}

check_idle() {   # 采样 1 秒全机 CPU；load average 有滞后，不用它判断
    local busy procs
    busy=$( (head -1 /proc/stat; sleep 1; head -1 /proc/stat) |
            awk '{t = 0; for (i = 2; i <= 9; i++) t += $i; idle = $5 + $6}
                 NR == 1 {t0 = t; i0 = idle} NR == 2 {printf "%.1f", 100 * (1 - (idle - i0) / (t - t0))}')
    procs=$(ps -eo comm= | grep -cE '^(vivado|vitis|make|cc1|cc1plus|ld|nginx|wrk)$' || true)
    echo "idle_check_cpu_busy=$busy% busy_processes=$procs" >> "$RUN/meta.txt"
    if awk "BEGIN{exit !($busy > 5)}" || [ "$procs" -gt 0 ]; then
        if [ "$FORCE" = 1 ]; then
            warn "机器不空闲（CPU $busy%，编译/压测进程 $procs 个），按 -f 继续，结果不可信"
            echo "not_idle=1" >> "$RUN/meta.txt"
        else
            fail "机器不空闲（CPU $busy%，编译/压测进程 $procs 个）；等它结束，或者加 -f 强制"
            return 1
        fi
    fi
    return 0
}

find_bdf() {
    [ -n "${BDF:-}" ] && { echo "$BDF"; return; }
    # 行格式（-d 模式多一列 class）：0000:40:00.0 0580: 10ee:903f
    lspci -Dn -d 10ee: 2>/dev/null | awk '/ 10ee:90[0-9a-f][0-9a-f]$/ {print $1; exit}'
}

# 从 ynictrl -q 里取一行字段值：header 下的缩进键。读不到返回空
q_field() { awk -v k="$1" '{ l = $0; sub(/^[ \t]+/, "", l) } l ~ "^" k "[ \t]*:" { sub(/^[^:]*:[ \t]*/, "", l); print l; exit }' "$2"; }

# ---------------------------------------------------------------- 1. 初始化
step_init() {
    if [ "$DO_INIT" = 0 ]; then
        say "1. 初始化（--no-init，跳过）"
        return 0
    fi
    say "1. 初始化（deploy/flash_and_init.sh ${FLASH_ARGS[*]:-不带烧写参数}）"
    if [ ! -x "$INIT_SCRIPT" ]; then
        fail "找不到 $INIT_SCRIPT"
        return 1
    fi
    [ -t 1 ] && printf '   调用 %s ...（输出同时写入 raw/init.log）\n' "$INIT_SCRIPT"
    if "$INIT_SCRIPT" "${FLASH_ARGS[@]}" > "$RUN/raw/init.log" 2>&1; then
        ok "初始化完成（$(grep -c . "$RUN/raw/init.log") 行日志）"
    else
        tail -5 "$RUN/raw/init.log" | sed 's/^/         /'
        fail "flash_and_init.sh 失败，见 raw/init.log"
        return 1
    fi
}

# ---------------------------------------------------------------- 2. 镜像 / 驱动识别
step_identify() {
    say "2. 镜像与驱动"
    local bdf drv sv_l sv_f ko
    bdf=$(find_bdf)
    if [ -z "$bdf" ]; then
        fail "lspci 没找到 10ee 设备（卡不在总线上？先跑 flash_and_init.sh）"
        return 1
    fi
    echo "bdf=$bdf" >> "$RUN/meta.txt"
    ok "网卡 $bdf"

    if [ -x "$YNICTRL" ]; then
        "$YNICTRL" -q > "$RUN/raw/ynictrl.txt" 2>&1
        local bank mode type ver chip
        bank=$(q_field "BANK" "$RUN/raw/ynictrl.txt")
        mode=$(q_field "MODE" "$RUN/raw/ynictrl.txt")
        type=$(q_field "TYPE" "$RUN/raw/ynictrl.txt")
        ver=$(q_field "VERSION" "$RUN/raw/ynictrl.txt")
        chip=$(q_field "CHIPVERSION" "$RUN/raw/ynictrl.txt")
        [ -n "$ver" ] || ver="(flash 里没有记录)"
        printf '        BANK %-8s MODE %-8s\n        TYPE %s\n        VERSION %s\n        CHIPVERSION %s\n' \
            "${bank:--}" "${mode:--}" "${type:--}" "$ver" "${chip:--}" | tee -a "$RUN/run.log"
        [ -n "$LABEL" ] || LABEL="B$(echo "$ver" | sed -nE 's/.*-B([0-9]+)-.*/\1/p')"
        [ -n "$LABEL" ] || LABEL=$(echo "$ver" | cut -d- -f2)
        echo "image_bank=$bank" >> "$RUN/meta.txt"
        echo "image_mode=$mode" >> "$RUN/meta.txt"
        echo "image_type=$type" >> "$RUN/meta.txt"
        echo "image_version=$ver" >> "$RUN/meta.txt"
        echo "image_chipversion=$chip" >> "$RUN/meta.txt"
        case "$bank" in
            Base) warn "正在运行的是 base 镜像（不是 release），性能与功能基线不对应" ;;
        esac
    else
        warn "没有 ynictrl，镜像版本未识别"
    fi
    LABEL=${LABEL:-unknown}

    # 驱动版本：加载中的 srcversion 与 .ko 文件是否一致——"装上旧驱动但没重载" 是本项目的高频坑
    drv=$(cat /sys/module/yuannic/srcversion 2>/dev/null)
    ko=$ROOT/code/kernel/yuan_nic/yuannic.ko
    sv_l=$(modinfo -F srcversion "$ko" 2>/dev/null | awk 'NR==1{print; exit}')
    sv_f=$drv
    if [ -n "$drv" ] && [ -n "$sv_l" ] && [ "$drv" != "$sv_l" ]; then
        warn "加载的 yuannic.ko（srcversion $drv）不是 $ko（$sv_l），驱动改动没生效"
    elif [ -n "$drv" ]; then
        ok "yuannic.ko srcversion $drv（与源码产物一致）"
    else
        fail "yuannic 模块未加载"
        return 1
    fi
    echo "driver_srcversion=$sv_f" >> "$RUN/meta.txt"

    if [ -e /dev/yuanpqc ]; then
        ok "/dev/yuanpqc 存在"
    else
        warn "/dev/yuanpqc 不存在：驱动不带引擎设备（或引擎 ID 读不到），engine 项跳过"
    fi
    if [ -e /dev/yuannic ]; then ok "/dev/yuannic 存在"; else fail "/dev/yuannic 不存在"; return 1; fi
    return 0
}

# ---------------------------------------------------------------- 3. 网卡状态
step_net() {
    say "3. 网卡状态"
    local bdf lnk up temp eng rc=0
    bdf=$(find_bdf)
    lnk=$(lspci -vv -s "$bdf" 2>/dev/null | grep -E 'LnkSta:' | head -1 | sed 's/^[[:space:]]*//')
    if [ -n "$lnk" ]; then
        note "PCIe  $lnk"
        case "$lnk" in
            *"Width x16"*) ok "PCIe 链路 x16" ;;
            *) warn "PCIe 不是 x16：$lnk" ;;
        esac
        csv net pcie link "$(echo "$lnk" | sed -nE 's/.*Speed ([0-9.]+GT\/s).*/\1/p')" GT/s "$(echo "$lnk" | sed -nE 's/.*Width (x[0-9]+).*/\1/p')"
    else
        warn "读不到 PCIe 链路状态"
    fi

    [ -x "$YCLI" ] || { warn "没有 deploy/yuancli，跳过寄存器检查"; return 0; }
    "$YCLI" status > "$RUN/raw/yuancli_status.txt" 2>&1
    sed 's/^/        /' "$RUN/raw/yuancli_status.txt" | tee -a "$RUN/run.log"

    up=$("$YCLI" read 0x1BC 2>/dev/null | awk '{print $2}')
    eng=$("$YCLI" read 0x100000 2>/dev/null | awk '{print $2}')
    temp=$("$YCLI" read 0x038 2>/dev/null | awk '{print $2}')
    echo "link_up_reg=$up" >> "$RUN/meta.txt"
    echo "engine_id_reg=$eng" >> "$RUN/meta.txt"

    # REG_LINK_UP bit0 = QSFP0（cmac_subsystem_1）、bit1 = QSFP1（cmac_subsystem_0），见 shell_top.sv
    if [ $((up & 0x3)) -eq 3 ]; then
        ok "两口 link up（REG_LINK_UP=$up）"
    else
        warn "不是两口都 up（REG_LINK_UP=$up；自环/光模块没插时正常，但打流前必须 up）"
        rc=1
    fi
    csv net link_up "$up" "bits" "bit0=QSFP0 bit1=QSFP1"

    case "$eng" in
        0x59505143) ok "加速引擎在位（ID=0x59505143 \"YPQC\"）" ;;
        0xE0E0DEAD) warn "引擎时钟不在（0xE0E0DEAD，桥超时应答）"
                    [ "$DO_INIT" = 0 ] && note "先跑一次 deploy/flash_and_init.sh 或检查 sys_clk_250" ;;
        *)          warn "引擎窗口读回 $eng（0xE000xxxx = 占位从设备，这版镜像没有引擎）" ;;
    esac
    csv net engine_id "$eng" hex "0x59505143=在位 0xE0E0DEAD=时钟不在 0xE0=占位"

    temp=$((temp))
    if [ "$temp" -gt 0 ] && [ "$temp" -lt 65536 ]; then
        # REG_FPGA_TEMPER 是 Sysmon 的原始 10 位 ADC 码：摄氏度 = 码 × 503.975 / 1024 − 273.15
        # 注意：deploy/yuancli status 把 REG_FPGA_TEMPER 的**原始 10 位 Sysmon 码**当摄氏度打印（633 / 639 这种），
        # 换算后实际约 34 °C。这里按 Sysmon 公式换算，并在此提示，避免把 yuancli 的数字当真。
        awk -v c="$temp" 'BEGIN{printf "        温度    %.1f °C（Sysmon 原始码 %d；yuancli status 直接打印该码，不是摄氏度）\n", c*503.975/1024-273.15, c}' | tee -a "$RUN/run.log"
        csv net temp "$(awk -v c="$temp" 'BEGIN{printf "%.1f", c*503.975/1024-273.15}')" C "Sysmon 码 $temp"
    fi
    return $rc
}

# ---------------------------------------------------------------- 4. 网口直连吞吐（iperf3，两个 netns）
# 拓扑：卡的 QSFP0 / QSFP1 用一根线直连，主机侧 ens4f0 / ens4f1 各放进一个 netns，
# 一个当服务端、一个当客户端。**流量必须真的从 CMAC 出去再回来**，不能用 host loopback 或
# veth 代替——那样测的是 CPU 和内核协议栈，跟卡没关系。
#
# 判定：两个方向都要有结果；某一向收到 0 或 throughput 为 0 → FAIL（这正是 RX adapter
# 卡死的典型症状，见 private/skill/bar2_debug.md）。用 `deploy/yuancli reset` 可以不复位
# QDMA 就把 adapter 解出来。
NIC_A=${NIC_A:-ens4f0}          # 客户端侧（192.168.100.1）
NIC_B=${NIC_B:-ens4f1}          # 服务端侧（192.168.100.2）
NS_A=${NS_A:-yuansec_a}
NS_B=${NS_B:-yuansec_b}
IP_A=${IP_A:-192.168.100.1}
IP_B=${IP_B:-192.168.100.2}
IPERF_PORT=${IPERF_PORT:-5201}

_nic_cleanup() {
    local ns
    for ns in "$NS_A" "$NS_B"; do
        ip netns pids "$ns" 2>/dev/null | xargs -r kill -9 2>/dev/null
    done
    # 网口必须先收回主 namespace，否则 netns del 会把它们一起带走
    for pair in "$NS_A:$NIC_A" "$NS_B:$NIC_B"; do
        ns=${pair%%:*}; dev=${pair##*:}
        ip netns exec "$ns" ip link set "$dev" netns 1 2>/dev/null
    done
    ip netns del "$NS_A" 2>/dev/null
    ip netns del "$NS_B" 2>/dev/null
    return 0
}

_nic_setup() {
    local mac_a mac_b
    if ! command -v iperf3 >/dev/null 2>&1; then
        warn "没有 iperf3（apt install iperf3），跳过网口直连测试"
        return 1
    fi
    for d in "$NIC_A" "$NIC_B"; do
        [ -e "/sys/class/net/$d" ] || { fail "找不到网口 $d"; return 1; }
    done
    _nic_cleanup
    mac_a=$(cat "/sys/class/net/$NIC_A/address")
    mac_b=$(cat "/sys/class/net/$NIC_B/address")
    ip netns add "$NS_A" || return 1
    ip netns add "$NS_B" || return 1
    ip link set "$NIC_A" netns "$NS_A" || return 1
    ip link set "$NIC_B" netns "$NS_B" || return 1
    ip netns exec "$NS_A" ip addr add "$IP_A/24" dev "$NIC_A"
    ip netns exec "$NS_B" ip addr add "$IP_B/24" dev "$NIC_B"
    ip netns exec "$NS_A" ip link set "$NIC_A" up
    ip netns exec "$NS_B" ip link set "$NIC_B" up
    ip netns exec "$NS_A" ip link set lo up
    ip netns exec "$NS_B" ip link set lo up
    # 静态 ARP：直连没有 DHCP，也避免第一次 ping 触发 ARP 影响小包延迟
    ip netns exec "$NS_A" ip neigh replace "$IP_B" lladdr "$mac_b" nud permanent dev "$NIC_A"
    ip netns exec "$NS_B" ip neigh replace "$IP_A" lladdr "$mac_a" nud permanent dev "$NIC_B"
    return 0
}

# 一个方向跑 TCP（默认）+ 可选 UDP。$1=客户端 netns $2=目标 IP $3=方向标签
_nic_run() {
    local cli_ns=$1 srv_ip=$2 tag=$3
    local out="$RUN/raw/iperf_${tag}.json"
    local th rcv

    ip netns exec "$NS_B" ip link set "$NIC_B" mtu "$NIC_MTU"
    ip netns exec "$NS_A" ip link set "$NIC_A" mtu "$NIC_MTU"
    # -1 只接受一个连接然后退出；-D 后台。起来后确认真的在 LISTEN，否则客户端会一直等
    ip netns exec "$NS_B" iperf3 -s -p "$IPERF_PORT" -1 -D 2>/dev/null
    local i
    for i in $(seq 1 20); do
        ip netns exec "$NS_B" ss -tln 2>/dev/null | grep -q ":$IPERF_PORT " && break
        sleep 0.1
    done
    if ! ip netns exec "$NS_B" ss -tln 2>/dev/null | grep -q ":$IPERF_PORT "; then
        fail "$tag  iperf3 服务端没起来（端口 $IPERF_PORT 没在 LISTEN）"
        return 1
    fi

    # 客户端也加超时：服务端异常时不会无限空转
    if timeout $((NIC_TIME + 30)) ip netns exec "$cli_ns" \
            iperf3 -c "$srv_ip" -p "$IPERF_PORT" -t "$NIC_TIME" \
            -P "$NIC_STREAMS" -J > "$out" 2>"$RUN/raw/iperf_${tag}.err"; then
        th=$(python3 -c '
import json,sys
d=json.load(open(sys.argv[1]))
e=d["end"]
if "sum_received" in e: print("%.2f" % (e["sum_received"]["bits_per_second"]/1e9))
elif "sum" in e:        print("%.2f" % (e["sum"]["bits_per_second"]/1e9))
else:                   print("0")
' "$out" 2>/dev/null)
        th=${th:-0}
        csv nic "$tag" "tcp_gbps" "$th" Gbps "MTU $NIC_MTU 流 $NIC_STREAMS ${NIC_TIME}s"
        if awk -v v="$th" 'BEGIN{exit !(v > 0)}'; then
            ok "$tag  TCP ${th} Gbps（MTU $NIC_MTU，$NIC_STREAMS 流）"
        else
            fail "$tag  吞吐为 0：包没从网卡出去/回来，检查链路和 RX adapter（yuancli reset）"
        fi
    else
        tail -3 "$RUN/raw/iperf_${tag}.err" 2>/dev/null | sed 's/^/         /'
        fail "$tag  iperf3 客户端失败或超时"
    fi
    # 服务端可能还挂着（-1 收到连接才退），清掉；只杀 iperf3，别把 netns 里别的进程一起带走
    ip netns pids "$NS_B" 2>/dev/null | xargs -r -n1 sh -c \
        'grep -q iperf3 /proc/$0/cmdline 2>/dev/null && kill -9 $0' 2>/dev/null
    sleep 0.3
}

step_nic() {
    say "4. 网口直连吞吐（iperf3，$NIC_A <-> $NIC_B，两个 netns）"
    NIC_MTU=${NIC_MTU:-1500}
    NIC_TIME=${NIC_TIME:-5}
    NIC_STREAMS=${NIC_STREAMS:-4}
    [ "$LEVEL" = quick ] && { NIC_TIME=2; NIC_STREAMS=1; }

    _nic_setup || { _nic_cleanup; return 0; }
    trap '_nic_cleanup' EXIT

    # 先做连通性检查：不通就说明链路或 RX adapter 有问题，直接报
    local lost
    if ip netns exec "$NS_A" ping -c 5 -i 0.05 -W1 -q "$IP_B" > "$RUN/raw/ping_a2b.txt" 2>&1; then
        ok "A->B ping 通"
    else
        lost=$(sed -n 's/.* \([0-9]*\)% packet loss.*/\1/p' "$RUN/raw/ping_a2b.txt")
        fail "A->B ping 不通（丢 ${lost:-100}%）：先看 yuancli read 0x178/0x198，可能需要 yuancli reset"
    fi
    if ip netns exec "$NS_B" ping -c 5 -i 0.05 -W1 -q "$IP_A" > "$RUN/raw/ping_b2a.txt" 2>&1; then
        ok "B->A ping 通"
    else
        lost=$(sed -n 's/.* \([0-9]*\)% packet loss.*/\1/p' "$RUN/raw/ping_b2a.txt")
        fail "B->A ping 不通（丢 ${lost:-100}%）：这一向就是 RX adapter 卡死的典型方向"
    fi

    _nic_run "$NS_A" "$IP_B" "A_to_B"
    _nic_run "$NS_B" "$IP_A" "B_to_A"

    # 双向同时（全双工），看成对的时候会不会互相拖累
    if [ "$LEVEL" != quick ]; then
        # A 当服务端给 B 打（端口 P+1），B 当服务端给 A 打（端口 P）。两个方向各一个服务端
        ip netns exec "$NS_B" iperf3 -s -p "$IPERF_PORT" -1 -D 2>/dev/null
        ip netns exec "$NS_A" iperf3 -s -p "$((IPERF_PORT+1))" -1 -D 2>/dev/null
        local k ready=0
        for k in $(seq 1 30); do
            if ip netns exec "$NS_B" ss -tln 2>/dev/null | grep -q ":$IPERF_PORT " \
            && ip netns exec "$NS_A" ss -tln 2>/dev/null | grep -q ":$((IPERF_PORT+1)) "; then
                ready=1; break
            fi
            sleep 0.1
        done
        if [ "$ready" != 1 ]; then
            warn "双向同时：服务端没都起来，跳过"
        else
        timeout $((NIC_TIME + 30)) ip netns exec "$NS_A" iperf3 -c "$IP_B" -p "$IPERF_PORT" \
            -t "$NIC_TIME" -P "$NIC_STREAMS" > "$RUN/raw/iperf_full_a2b.txt" 2>&1 &
        local pa=$!
        timeout $((NIC_TIME + 30)) ip netns exec "$NS_B" iperf3 -c "$IP_A" -p "$((IPERF_PORT+1))" \
            -t "$NIC_TIME" -P "$NIC_STREAMS" > "$RUN/raw/iperf_full_b2a.txt" 2>&1 &
        local pb=$!
        wait $pa $pb 2>/dev/null
        local ta tb
        ta=$(sed -n 's/.*receiver\] *\([0-9.]*\) Gbits\/sec.*/\1/p' "$RUN/raw/iperf_full_a2b.txt" | tail -1)
        tb=$(sed -n 's/.*receiver\] *\([0-9.]*\) Gbits\/sec.*/\1/p' "$RUN/raw/iperf_full_b2a.txt" | tail -1)
        if [ -n "$ta" ] && [ -n "$tb" ]; then
            csv nic full_duplex "a2b_gbps" "$ta" Gbps "与 B->A 同时跑"
            csv nic full_duplex "b2a_gbps" "$tb" Gbps "与 A->B 同时跑"
            ok "双向同时  A->B ${ta} Gbps  B->A ${tb} Gbps"
        else
            warn "双向同时测试没有解析到结果（看 raw/iperf_full_*.txt）"
        fi
        fi
    fi

    _nic_cleanup
    trap - EXIT
    return 0
}

# ---------------------------------------------------------------- 5. 引擎（/dev/yuanpqc）
step_engine() {
    say "5. 加速引擎（/dev/yuanpqc PIO 回环）"
    local dev=${ENG_DEV:-/dev/yuanpqc} out=$RUN/raw/engine_check.txt
    if [ ! -e "$dev" ]; then
        warn "没有 $dev，跳过（S1 需要驱动带 crypto_device.c 并重载）"
        return 0
    fi
    if [ ! -x "$ENGINE_CHECK" ]; then
        warn "没有 $ENGINE_CHECK（make -C code/pqc）"
        return 0
    fi
    # /dev/yuanpqc 的 ioctl 用驱动里"选中的网卡"（全局，由 /dev/yuannic 的 IOCTL_SET_NET_ID 设置）。
    # 新加载的模块里它还是 NULL，先跑一次 yuancli（它打开 /dev/yuannic 并选卡）再测引擎。
    # 这是驱动的既有行为，不是脚本绕开设计；以后把选卡挪到 ioctl 参数里就不用这一步了。
    if [ -x "$YCLI" ]; then "$YCLI" read 0x000 >/dev/null 2>&1 || true; fi

    if "$ENGINE_CHECK" -d "$dev" -n "$ENG_ITERS" > "$out" 2>&1; then
        grep -E '回环|PASS' "$out" | head -8 | sed 's/^/        /' | tee -a "$RUN/run.log"
        ok "engine_check 全部通过"
    else
        tail -6 "$out" | sed 's/^/        /'
        fail "engine_check 失败（raw/engine_check.txt）"
        stop_on_fail
        return 1
    fi
    # 时延 / 吞吐按长度取值写进 CSV（engine_check 的 -l 是单次输入长度，这里分别跑小包和大包）
    # 注意：engine_check 每次还会顺带扫一遍 1/64/512/4096/8192 全部长度，所以必须只从
    # 本次运行自己的输出里按长度取第一段，不能在整个累积文件里 tail——那样四个长度都会取到 8192 的数。
    local l lat thr one
    for l in $PORTPF; do
        one=$RUN/raw/engine_check_${l}.txt
        if ! "$ENGINE_CHECK" -d "$dev" -l "$l" -n "$ENG_ITERS" > "$one" 2>&1; then
            cat "$one" >> "$out"
            warn "engine_check -l $l 失败"
            continue
        fi
        cat "$one" >> "$out"
        lat=$(sed -n "s/.*时延（${l} 字节，[0-9]* 次）：min=\([0-9.]*\)µs  p50=\([0-9.]*\)µs  p99=\([0-9.]*\).*/\2 \3 \1/p" "$one" | head -1)
        thr=$(sed -n "s/.*吞吐（${l} 字节）：\([0-9.]*\) 次\/秒  \([0-9.]*\) MB\/s.*/\1 \2/p" "$one" | head -1)
        [ -n "$lat" ] && csv engine "loop${l}" "p50_us" "$(echo $lat | awk '{print $1}')" us "-" \
            && csv engine "loop${l}" "p99_us" "$(echo $lat | awk '{print $2}')" us "-" \
            && csv engine "loop${l}" "min_us" "$(echo $lat | awk '{print $3}')" us "-"
        [ -n "$thr" ] && csv engine "loop${l}" "req_per_s" "$(echo $thr | awk '{print $1}')" "1/s" "-" \
            && csv engine "loop${l}" "MB_per_s" "$(echo $thr | awk '{print $2}')" "MB/s" "-"
        note "$(grep -E "时延（${l} 字节|吞吐（${l} 字节" "$one" | head -2 | sed 's/^ *//')"
    done
    return 0
}

# ---------------------------------------------------------------- 5. 原语（算法层）
# 场景 -> 服务端 OPENSSL_CONF。fpga 场景要求 expect 全部满足（ML-KEM-768 由 yuanpqc 执行）。
step_algo() {
    say "6. 原语时延（algorithm_benchmark，单核 CPU $SERVER_FIRST）"
    local alg out sc=sw t rc=0
    local algs="ML-KEM-512 ML-KEM-768 ML-KEM-1024 SM2 ECDH-SM2 X25519 ECDSA-P256"

    if [ ! -x "$ALG_BENCH" ]; then
        warn "没有 $ALG_BENCH，跳过"
        return 0
    fi

    # 场景列表：b0019 模式只测 software 场景；engine 模式再加 fpga（按 --scene / -R 选择）
    local scenes="sw"
    if [ "$MODE" = engine ]; then
        scenes="${SCENES:-sw fpga}"
    fi

    for sc in $scenes; do
        out=$RUN/raw/algo_$sc.txt
        local conf=$RUN/raw/openssl_$sc.cnf
        if [ -f "$BASELINE/scenario/$sc.cnf" ]; then
            sed "s#@INSTALL@#$INSTALL#g" "$BASELINE/scenario/$sc.cnf" > "$conf"
        else
            warn "没有 scenario/$sc.cnf，用默认配置"
            printf 'openssl_conf = openssl_init\n[openssl_init]\nproviders = provider_sect\n[provider_sect]\ndefault = default_sect\n[default_sect]\nactivate = 1\n' > "$conf"
        fi

        # 场景前置条件与 expect 检查（与 run_baseline.sh 的 prepare_scenario 相同判据）
        local f pair algw want got
        for f in $(sed -n 's/^# requires: *//p' "$BASELINE/scenario/$sc.cnf" 2>/dev/null); do
            f=${f//@INSTALL@/$INSTALL}
            if [ ! -e "$f" ]; then
                warn "场景 $sc 缺少前置 $f，跳过"
                continue 2
            fi
        done
        OPENSSL_CONF=$conf "$OPENSSL" list -providers > "$RUN/raw/providers_$sc.txt" 2>&1 || {
            warn "场景 $sc 加载失败：$(tail -2 "$RUN/raw/providers_$sc.txt")"; continue; }

        for pair in $(sed -n 's/^# expect: *//p' "$BASELINE/scenario/$sc.cnf" 2>/dev/null); do
            algw=${pair%%=*}; want=${pair#*=}
            got=$(OPENSSL_CONF=$conf "$ALG_BENCH" -t 0.05 "$algw" 2>/dev/null |
                  awk -F, '/^RESULT/ && $3 != "keygen" {print $8}' | sort -u | tr '\n' ' ')
            if [ "$got" != "$want " ]; then
                warn "场景 $sc：$algw 应由 $want 执行，实际是 '$got'"
                rc=1
            fi
        done

        OPENSSL_CONF=$conf taskset -c "$SERVER_FIRST" "$ALG_BENCH" -t "$ALG_TIME" $algs > "$out" 2>&1 || {
            fail "algorithm_benchmark（$sc）失败：$(tail -2 "$out")"; stop_on_fail; return 1; }

        # RESULT,算法,线程,操作,次数,总微秒,每次微秒,...,provider —— 取每个 (算法, 操作) 的每次微秒
        # RESULT,算法,操作,线程,每次µs,每秒,字节数,provider（见 algorithm_benchmark.c）
        awk -F, '/^RESULT/ {
                key=$2 " " $3 " " $8
                if (!(key in v)) { v[key] = $5; n++; order[n] = key }
            }
            END { for (i = 1; i <= n; i++) print order[i], v[order[i]] }' "$out" |
        while read -r a op prov us; do
            printf '        %-14s %-8s %10.2f µs  (%s)\n' "$a" "$op" "$us" "$prov" | tee -a "$RUN/run.log"
            csv "algo_$sc" "$a" "$op" "$us" us "$prov"
        done
        ok "原语（$sc）完成"
    done
    return $rc
}

# ---------------------------------------------------------------- 6. 对称算法
step_sym() {
    say "7. 对称算法吞吐（openssl speed，16 KB 块，CPU $SERVER_FIRST）"
    local c out=$RUN/raw/symmetric.txt
    : > "$out"
    if [ ! -x "$OPENSSL" ]; then warn "没有 $OPENSSL，跳过"; return 0; fi
    for c in sm4-gcm aes-128-gcm aes-256-gcm; do
        OPENSSL_CONF=$TONGSUO/ssl/openssl.cnf taskset -c "$SERVER_FIRST" "$OPENSSL" speed -seconds 2 \
            -bytes 16384 -evp "$c" 2>/dev/null | tail -1 >> "$out"
    done
    sed 's/^/        /' "$out" | tee -a "$RUN/run.log"
    # openssl speed 的一行：<算法> <块> <k1..kN 的 MB/s>；取最后一个数字（最大块）
    while read -r name rest; do
        [ -n "$name" ] || continue
        local v
        v=$(echo "$rest" | grep -oE '[0-9]+\.?[0-9]*' | tail -1)
        [ -n "$v" ] && csv sym "$name" "MB_per_s" "$v" "MB/s" "16KB 块"
    done < "$out"
    return 0
}

# ---------------------------------------------------------------- 7. TLS（复用 run_baseline.sh）
step_tls() {
    say "8. TLS 握手 / HTTPS 新建（run_baseline.sh）"
    if [ ! -x "$BASELINE/run_baseline.sh" ]; then warn "没有 run_baseline.sh，跳过"; return 0; fi
    local sc=sw
    [ "$MODE" = engine ] && sc=fpga
    local args=(-s "$sc" -l "$LEVEL" -n "$(echo $NLIST | tr ' ' ,)" -t latency,cps -k "$(echo $SELECT | tr ' ' ,)")
    [ "$FORCE" = 1 ] && args+=(-f)
    note "run_baseline.sh ${args[*]}"
    if "$BASELINE/run_baseline.sh" "${args[@]}" >> "$RUN/raw/tls.log" 2>&1; then
        ok "TLS 测试完成（原始结果见 test/pqc_baseline/results/，这里只记摘要）"
        local last
        last=$(ls -dt "$BASELINE"/results/*/ 2>/dev/null | head -1)
        [ -n "$last" ] && cp -a "$last"/summary.md "$RUN/raw/tls_summary.md" 2>/dev/null \
            && note "摘要已复制到 raw/tls_summary.md"
    else
        warn "run_baseline.sh 失败，见 raw/tls.log"
    fi
    return 0
}

# ---------------------------------------------------------------- 汇总
write_summary() {
    local s=$RUN/summary.md n_fail=${#FAIL_LIST[@]} n_warn=${#WARN_LIST[@]} verdict
    if [ "$n_fail" -gt 0 ]; then verdict="**FAIL**（未通过）"
    elif [ "$n_warn" -gt 0 ]; then verdict="**WARN**（有告警，需人工确认）"
    else verdict="**OK**"; fi

    {
        echo "# YuanSec PQC / 国密 上板测试 $RUN_ID"
        echo
        echo "| 项 | 内容 |"
        echo "|---|---|"
        echo "| 时间 | $(date '+%F %T %Z') |"
        echo "| 模式 / 等级 | $MODE / $LEVEL |"
        echo "| label | $LABEL |"
        echo "| 镜像 | $(grep '^image_version=' "$RUN/meta.txt" 2>/dev/null | cut -d= -f2-)（BANK $(grep '^image_bank=' "$RUN/meta.txt" | cut -d= -f2)）|"
        echo "| 运行镜像时间戳 | $(grep '^image_chipversion=' "$RUN/meta.txt" 2>/dev/null | cut -d= -f2-) |"
        echo "| 驱动 | srcversion $(grep '^driver_srcversion=' "$RUN/meta.txt" | cut -d= -f2) |"
        echo "| 测试项 | $TESTS |"
        echo "| 结论 | $verdict |"
        echo
        echo "## 原语（单核，µs/次）"
        echo
        echo "| 算法 | $([ "$MODE" = engine ] && echo "软件 µs | FPGA µs | provider" || echo "µs | provider") |"
        echo "|---|---|---|$([ "$MODE" = engine ] && echo "---|")"
        if [ -s "$CSV" ]; then
            # 每个算法取 sw 场景的非 keygen 操作（encaps / sign / derive）
            awk -F, -v eng="$MODE" '
                $1 == "algo_sw" && $3 != "keygen" { key = $2 "|" $3; if (!(key in sw)) { sw[key] = $4; pk[key] = $6; order[++n] = key } }
                $1 == "algo_fpga" && $3 != "keygen" { key = $2 "|" $3; fp[key] = $4 }
                END {
                    for (i = 1; i <= n; i++) {
                        k = order[i]; split(k, p, "|")
                        if (eng == "engine" && (k in fp))
                            printf "| %s %s | %.2f | %.2f | %s |\n", p[1], p[2], sw[k], fp[k], pk[k]
                        else
                            printf "| %s %s | %.2f | %s |\n", p[1], p[2], sw[k], pk[k]
                    }
                }' "$CSV"
        fi
        echo
        echo "## 对称算法（16 KB 块，MB/s）"
        echo
        echo "| 算法 | MB/s |"
        echo "|---|---|"
        if [ -s "$CSV" ]; then
            awk -F, '$1 == "sym" {printf "| %s | %s |\n", $2, $4}' "$CSV"
        fi
        echo
        echo "## 加速引擎（PIO 回环，$ENG_ITERS 次）"
        echo
        echo "| 长度 | 指标 | 值 | 单位 |"
        echo "|---|---|---|---|"
        if awk -F, '$1 == "engine" {f=1} END{exit !f}' "$CSV"; then
            awk -F, '$1 == "engine" {printf "| %s | %s | %s | %s |\n", $2, $3, $4, $5}' "$CSV"
        else
            echo "| — | 未测 | — | — |"
        fi
        echo
        echo "## 网卡"
        echo
        echo "| 项 | 指标 | 值 | 单位 | 说明 |"
        echo "|---|---|---|---|---|"
        if [ -s "$CSV" ]; then
            awk -F, '$1 == "net" {printf "| %s | %s | %s | %s | %s |\n", $2, $3, $4, $5, $6}' "$CSV"
        fi
        echo
        if [ "$n_fail" -gt 0 ]; then
            echo "## FAIL"
            echo
            printf -- '- %s\n' "${FAIL_LIST[@]}"
            echo
        fi
        if [ "$n_warn" -gt 0 ]; then
            echo "## WARN"
            echo
            printf -- '- %s\n' "${WARN_LIST[@]}"
            echo
        fi
        echo "## 复现"
        echo
        echo '```bash'
        echo "$0 -l $LEVEL --mode $MODE -t $TESTS $( [ "$DO_INIT" = 0 ] && echo --no-init )"
        echo '```'
    } > "$s"

    [ -n "$LOG" ] && {
        printf '### %s  mode=%s level=%s label=%s image=%s driver=%s verdict=%s\n' \
            "$(date '+%F %T')" "$MODE" "$LEVEL" "$LABEL" \
            "$(grep '^image_version=' "$RUN/meta.txt" | cut -d= -f2-)" \
            "$(grep '^driver_srcversion=' "$RUN/meta.txt" | cut -d= -f2)" "${verdict//\*/}" >> "$LOG"
    }
    echo
    echo "结论：${verdict//\*}"
    echo "结果：$s"
    echo "原始：$RUN/raw/"
}

# ---------------------------------------------------------------- 主流程
# 全部放在函数里、最后一行才调用：bash 按偏移分段读脚本，测试期间改本文件不会读到错位内容
# （run_baseline.sh 2026-12-05 踩过）。
main() {
    taskset -pc 0 $$ > /dev/null 2>&1
    : > "$RUN/meta.txt"
    {
        echo "run_id: $RUN_ID"
        echo "mode: $MODE  level: $LEVEL  tests: $TESTS"
        echo "repo: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null) $(git -C "$ROOT" status --porcelain 2>/dev/null | grep -q . && echo dirty || echo clean)"
        echo "host: $(hostname)  kernel: $(uname -r)"
        echo "cpu: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | xargs)"
        echo "tongsuo: $([ -x "$OPENSSL" ] && "$OPENSSL" version | tr '\n' ' ')"
        echo "engine_check: $ENGINE_CHECK"
        echo "sysctl: $(sysctl -n net.ipv4.tcp_tw_reuse 2>/dev/null) nofile=$(ulimit -n)"
    } > "$RUN/env.txt"

    say "YuanSec PQC / 国密 上板测试 —— 运行号 $RUN_ID"
    note "模式 $MODE，等级 $LEVEL，测试项 $TESTS"

    check_tools || { write_summary; exit 1; }
    check_idle || { write_summary; exit 1; }

    step_init      || { write_summary; die_hint; exit 1; }
    step_identify  || { write_summary; die_hint; exit 1; }

    [[ ,$TESTS, == *,net,* ]]    && step_net
    [[ ,$TESTS, == *,nic,* ]]    && step_nic
    [[ ,$TESTS, == *,engine,* ]] && step_engine
    [[ ,$TESTS, == *,algo,* ]]   && step_algo
    [[ ,$TESTS, == *,sym,* ]]    && step_sym
    [[ ,$TESTS, == *,tls,* ]]    && step_tls

    if [ "$INIT_ONLY" = 1 ]; then
        say "初始化与自检完成（--init-only），不测性能"
    fi
    echo "end_load=$(cut -d' ' -f1 /proc/loadavg)" >> "$RUN/meta.txt"
    write_summary
    [ ${#FAIL_LIST[@]} -gt 0 ] && exit 1
    exit 0
}

main "$@"
