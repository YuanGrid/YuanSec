#!/bin/bash
# YuanSec（PQC + 国密）一版一测：初始化 → 驱动 / 引擎自检 → 原语性能对比 → 结果归档。
#
# 每个 FPGA 镜像版本（烧完、重启或 JTAG 加载 SRAM 之后）跑一遍本脚本，把结果落成
# results/<运行号>/（summary.md + results.csv + env.txt），形成可横向对比的性能序列。
# 与 YuanRDMA 的 roce_perf_test.sh / roce_func_test.sh 分工相同：
#   那个项目量网络（perftest / RDMA CM / NCCL），本项目量密码学（PQC 的 ML-KEM、国密的 SM2 / SM4）。
# 网口部分的 iperf3 与跨网卡 HTTPS（ssl_pqc / ssl_gm）在本脚本里；test/pqc_baseline/run_baseline.sh
# 那套 127.0.0.1 loopback 的 TLS 握手/新建只作对照（-t tls），量的是 TLS 栈本身，不过网卡。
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
#   ./pqcgm_perf_test.sh -t iperf               # 只测网口 iperf3
#   ./pqcgm_perf_test.sh -t ssl_pqc,ssl_gm      # 只测网口 HTTPS（PQC / 国密）
#   ./pqcgm_perf_test.sh -t all                 # 全测（等同于不写 -t）
#   ./pqcgm_perf_test.sh -R K1,K2,K3 -n 1,4     # 握手组合 / 服务端核数（默认按 -l）
#   ./pqcgm_perf_test.sh --force                # 机器不空闲也跑（结果标记不可信）
#
# 测试项（-t，逗号分隔，默认 net,engine,algo,sym,ssl_pqc,ssl_gm）：
#   iperf       网口 iperf3：两端各 15 个绑核进程，TCP A->B / B->A + UDP 标定 + RSS 队列分布
#               + 诊断计数器。**流量真的走 CMAC 出去再回来**，不用 host loopback。
#               结果同时给出 PCIe 占用率（Gen3 x16 闭环每个字节过两遍）
#   ssl_pqc     网口 HTTPS，PQC 场景（X25519MLKEM768 + ML-DSA-65 证书，TLS 1.3 AES-128-GCM）
#   ssl_gm      网口 HTTPS，国密场景（curveSM2 + SM2 证书，TLS_SM4_GCM_SM3）
#   ssl         上面两个都跑（简写）
#   engine      /dev/yuanpqc：回环正确性（64B / 512B / 4KB / 8KB）+ PIO 时延 p50 / p99 + 吞吐
#   algo        algorithm_benchmark：ML-KEM 512/768/1024、SM2、ECDH-SM2、X25519、ECDSA-P256
#   sym         openssl speed：SM4-GCM / AES-128-GCM / AES-256-GCM 吞吐
#   net         网卡状态：两口 link、PCIe 速率与宽度、温度（Sysmon）、引擎 ID
#   dpdk        DPDK testpmd 收发自环（需要 code/dpdk 编出 PMD 并绑定网口；未编好时只报告跳过）
#   tls         TLS 握手时延 + HTTPS 新建（run_baseline.sh 的 127.0.0.1 loopback 版，测 TLS 栈本身）
#
# 环境变量（网口测试）：
#   NIC_A / NIC_B         客户端 / 服务端网口（默认 ens4f0 / ens4f1）
#   NIC_PROCS             每侧进程数 = 核数（默认 15）
#   NIC_CLI_CPU0          客户端起始核（默认 2）；NIC_SRV_CPU0 服务端起始核（默认 17）
#   NIC_TIME              TCP 每个方向秒数（默认 30，quick 5）
#   NIC_HTTPS_TIME        HTTPS 秒数（默认 30，quick 5）；NIC_HTTPS_CONNS 总长连接数（默认 240）
#   NIC_MTU               固定 1500，不要改 jumbo
#   NIC_RSS_CONNS         RSS 分布采样用的短连接数（默认 6000）。RSS 按五元组哈希，
#                         十几条长流测不出分布，不够多会算出几十万倍的假失衡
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
TESTS=net,nic,ssl_pqc,ssl_gm,engine,algo,sym   # 固定基线：网卡 + HTTPS + 引擎 + 原语 + 对称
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

# 测试项别名：all = 全部；ssl = ssl_pqc + ssl_gm；iperf = 网口吞吐（内部名 nic）
case ",$TESTS," in
    *,all,*)   TESTS=net,nic,ssl_pqc,ssl_gm,dpdk,engine,algo,sym ;;
esac
# 逐项展开别名（ssl -> ssl_pqc,ssl_gm；iperf -> nic），再按原顺序去重
_new_tests=""
for _t in ${TESTS//,/ }; do
    case "$_t" in
        ssl)    _new_tests+=" ssl_pqc ssl_gm" ;;
        iperf)  _new_tests+=" nic" ;;
        *)      _new_tests+=" $_t" ;;
    esac
done
TESTS=$(printf '%s\n' $_new_tests | awk '!seen[$0]++' | paste -sd, -)
unset _new_tests _t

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

# ---------------------------------------------------------------- 4. 网口直连吞吐（固定基线：15 核 x 15 进程）
#
# 拓扑：卡的 QSFP0 / QSFP1 用一根光纤直连（板上自环），主机侧 ens4f0 / ens4f1 各放进一个
# netns。流量真的走 CMAC 出去再回来，不用 host loopback 或 veth 代替——那样测的是 CPU 和
# 内核协议栈，跟卡没关系。
#
# 固定基线布局（private/docs/基线测试记录.md 2026-12-09 节）：
#   CPU 0-1        留给系统 / 本脚本
#   CPU 2-16       客户端 yuansec_a，15 个独立 iperf3 进程，一核一个
#   CPU 17-31      服务端 yuansec_b，15 个独立 iperf3 进程，一核一个
#   PF0 的 MSI-X   绑 2-16；PF1 的 MSI-X 绑 17-31
# iperf3 是单线程的：`-P 15` 是同进程开 15 条流、只占一个核，多流不会更快。必须 15 个进程。
#
# 100G 打不满的原因是**接收侧 PCIe**：PCIe 是 Gen3 x16，可用带宽
#   8 GT/s x 16 lane x 128/130 = 126.03 Gbps
# 闭环测试每个字节过 PCIe 两遍（H2C 写一遍、C2H 读一遍），
#   PCIe 占用率 = 2 x 单向吞吐 / 126.03
# 单向 ~60 Gbps 就是 96%，已经吃满。要量真实线速必须把 QSFP 接到外部打流仪/对端服务器。
#
# 判定：两个方向都要有非零吞吐；某一向为 0 = RX adapter 卡死的典型症状（yuancli reset）。
NIC_A=${NIC_A:-ens4f0}          # 客户端侧（192.168.100.1）
NIC_B=${NIC_B:-ens4f1}          # 服务端侧（192.168.100.2）
NS_A=${NS_A:-yuansec_a}
NS_B=${NS_B:-yuansec_b}
IP_A=${IP_A:-192.168.100.1}
IP_B=${IP_B:-192.168.100.2}
IPERF_PORT=${IPERF_PORT:-5201}
NIC_MTU=${NIC_MTU:-1500}        # 固定 1500，不用 jumbo
NIC_PROCS=${NIC_PROCS:-15}      # 每侧进程数 = 核数
NIC_CLI_CPU0=${NIC_CLI_CPU0:-2}
NIC_SRV_CPU0=${NIC_SRV_CPU0:-17}
NIC_TIME=${NIC_TIME:-30}
NIC_PCIe_BW=$(awk 'BEGIN{printf "%.2f", 8.0*16*128/130}')   # 126.03

# 打印即将执行的命令，再执行（条理清楚，日志可复现）
show_cmd() { printf '   \033[36m$ %s\033[0m\n' "$*" | tee -a "$RUN/run.log"; }
run_cmd()  { show_cmd "$@"; "$@"; }

# PCIe 占用率：2 x 单向吞吐 / 满带宽
pcie_pct() { awk -v e="${1:-0}" -v b="$NIC_PCIe_BW" 'BEGIN{ if (b>0) printf "%.1f", 200.0*e/b; else print "0.0" }'; }

_nic_kill_iperf() {   # _nic_kill_iperf <ns>
    ip netns pids "$1" 2>/dev/null | xargs -r -n1 sh -c \
        'grep -q iperf3 /proc/$0/cmdline 2>/dev/null && kill -9 $0' 2>/dev/null
    sleep 0.3
    return 0
}

_nic_cleanup() {
    local ns
    for ns in "$NS_A" "$NS_B"; do _nic_kill_iperf "$ns"; done
    # 网口必须先收回主 namespace，否则 netns del 会把它们一起带走
    for pair in "$NS_A:$NIC_A" "$NS_B:$NIC_B"; do
        ns=${pair%%:*}; dev=${pair##*:}
        ip netns exec "$ns" ip link set "$dev" netns 1 2>/dev/null
    done
    ip netns del "$NS_A" 2>/dev/null
    ip netns del "$NS_B" 2>/dev/null
    return 0
}

# 把一个 PF 的全部 MSI-X 中断绑到 [cpu_lo, cpu_hi]
_nic_bind_irq() {   # _nic_bind_irq <pci_bdf> <cpu_lo> <cpu_hi>
    local bdf="$1" range="$2-$3" n=0 irq
    [ -d "/sys/bus/pci/devices/$bdf/msi_irqs" ] || { echo 0; return 1; }
    for irq in /sys/bus/pci/devices/"$bdf"/msi_irqs/*; do
        [ -e "$irq" ] || continue
        echo "$range" > "/proc/irq/$(basename "$irq")/smp_affinity_list" 2>/dev/null && n=$((n+1))
    done
    echo "$n"
}

# 采样一个 PF 各队列的中断计数（只要前 8 个队列向量，后面是 onic-user / onic-error）
# 向量号必须按数值排序：目录里是 429..437 这类名字，换台机器可能变成 1000 以上，
# 字典序会把 1000 排在 437 前面，队列顺序就错位了。
_nic_irq_snapshot() {   # _nic_irq_snapshot <pci_bdf> <输出文件>
    local bdf="$1" out="$2" irq cnt k=0
    : > "$out"
    for irq in $(ls /sys/bus/pci/devices/"$bdf"/msi_irqs 2>/dev/null | sort -n); do
        [ -e "/sys/bus/pci/devices/$bdf/msi_irqs/$irq" ] || continue
        cnt=$(awk -v n="$irq:" '$1==n { s=0; for(i=2;i<=NF-2;i++) s+=$i; print s; exit }' /proc/interrupts)
        if [ "$k" -lt 8 ]; then
            printf 'queue%s %s\n' "$k" "${cnt:-0}" >> "$out"
        fi
        k=$((k+1))
    done
    return 0
}

# RSS 分布探针：用大量**短 TCP 连接**打散哈希输入。
#
# 为什么不用 iperf：RSS 是按五元组做 Toeplitz 哈希再查 indir 表的，输入是"流"不是"包"。
# 只开 15 条长流时，8 个队列里往往有两三个队列一条流都没分到，中断增量表现为
# 几万倍到几十万倍的"失衡"——那反映的是流数不够（样本问题），不是 RSS 坏了。
# 用几千条源端口各不相同的短连接，哈希输入分散，才能看出真实分布（实测 1.07~1.09x）。
#
# server 和 client 都是内联 Python（只依赖标准库），跑在各自的 netns 里；
# client 收尾时发一条 quit 连接让 server 退出，不用靠超时。
_nic_rss_probe() {   # _nic_rss_probe <cli_ns> <cli_cpu> <srv_ns> <srv_cpu> <srv_ip> <连接数>
    local cli_ns="$1" cli_cpu="$2" srv_ns="$3" srv_cpu="$4" srv_ip="$5" conns="$6"
    local port=${NIC_RSS_PORT:-9000} srv="$RUN/raw/rss_srv.py" cli="$RUN/raw/rss_cli.py"
    local spid ok n k

    cat > "$srv" <<'PY'
import socket, sys
port = int(sys.argv[1])
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", port)); s.listen(4096); s.settimeout(20.0)
n = 0
while True:
    try:
        c, _ = s.accept()
    except socket.timeout:
        break
    try:
        d = c.recv(64)
        if d.startswith(b"quit"):
            c.close(); break
        c.send(b"x" * 512)
    except Exception:
        pass
    finally:
        try: c.close()
        except Exception: pass
    n += 1
print(n)
PY
    cat > "$cli" <<'PY'
import socket, sys, threading
n, host, port, par = int(sys.argv[1]), sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
sem = threading.Semaphore(par); lk = threading.Lock(); ok = [0]
def one():
    try:
        c = socket.create_connection((host, port), timeout=5)
        c.send(b"hello"); c.recv(4096); c.close()
        with lk: ok[0] += 1
    except Exception:
        pass
    finally:
        sem.release()
ths = []
for _ in range(n):
    sem.acquire()
    t = threading.Thread(target=one, daemon=True); t.start(); ths.append(t)
for t in ths:
    t.join()
try:
    c = socket.create_connection((host, port), timeout=5)
    c.send(b"quit"); c.close()
except Exception:
    pass
print(ok[0])
PY

    command -v python3 >/dev/null 2>&1 || { warn "没有 python3，RSS 采样跳过"; return 1; }

    ip netns exec "$srv_ns" taskset -c "$srv_cpu" python3 "$srv" "$port" \
        > "$RUN/raw/rss_srv.out" 2>&1 &
    spid=$!
    for k in $(seq 1 100); do
        ip netns exec "$srv_ns" ss -tln 2>/dev/null | grep -q ":$port " && break
        sleep 0.05
    done
    if ! ip netns exec "$srv_ns" ss -tln 2>/dev/null | grep -q ":$port "; then
        warn "RSS 探针的服务端没起来（端口 $port）"
        kill "$spid" 2>/dev/null
        return 1
    fi

    ok=$(ip netns exec "$cli_ns" taskset -c "$cli_cpu" python3 "$cli" "$conns" "$srv_ip" "$port" 64 2>/dev/null)
    wait "$spid" 2>/dev/null
    n=$(cat "$RUN/raw/rss_srv.out" 2>/dev/null | tail -1)

    printf 'conns_req=%s conns_cli=%s conns_srv=%s\n' "$conns" "${ok:-0}" "${n:-0}" > "$RUN/raw/rss_conns.txt"
    [ "${ok:-0}" -gt 0 ] || { warn "RSS 探针一条连接都没建成"; return 1; }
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
    [ -e "/sys/class/net/$NIC_A" ] || { fail "$NIC_A 不在主 namespace（上次没清干净？）"; return 1; }

    # BDF 必须在网口移进 netns 之前解析，之后主 namespace 就看不到了
    NIC_A_BDF=$(basename "$(readlink -f "/sys/class/net/$NIC_A/device")")
    NIC_B_BDF=$(basename "$(readlink -f "/sys/class/net/$NIC_B/device")")
    mac_a=$(cat "/sys/class/net/$NIC_A/address")
    mac_b=$(cat "/sys/class/net/$NIC_B/address")

    run_cmd ip netns add "$NS_A"                      || return 1
    run_cmd ip netns add "$NS_B"                      || return 1
    run_cmd ip link set "$NIC_A" netns "$NS_A"        || return 1
    run_cmd ip link set "$NIC_B" netns "$NS_B"        || return 1
    run_cmd ip netns exec "$NS_A" ip addr add "$IP_A/24" dev "$NIC_A"
    run_cmd ip netns exec "$NS_B" ip addr add "$IP_B/24" dev "$NIC_B"
    run_cmd ip netns exec "$NS_A" ip link set "$NIC_A" up
    run_cmd ip netns exec "$NS_B" ip link set "$NIC_B" up
    run_cmd ip netns exec "$NS_A" ip link set lo up
    run_cmd ip netns exec "$NS_B" ip link set lo up
    run_cmd ip netns exec "$NS_A" ip link set "$NIC_A" mtu "$NIC_MTU"
    run_cmd ip netns exec "$NS_B" ip link set "$NIC_B" mtu "$NIC_MTU"
    # 静态 ARP：直连没有 DHCP，也避免第一次 ping 触发 ARP 影响小包延迟
    run_cmd ip netns exec "$NS_A" ip neigh replace "$IP_B" lladdr "$mac_b" nud permanent dev "$NIC_A"
    run_cmd ip netns exec "$NS_B" ip neigh replace "$IP_A" lladdr "$mac_a" nud permanent dev "$NIC_B"

    # 中断亲和：PF0 → 客户端核组，PF1 → 服务端核组
    local na nb
    na=$(_nic_bind_irq "$NIC_A_BDF" "$NIC_CLI_CPU0" "$((NIC_CLI_CPU0+NIC_PROCS-1))")
    nb=$(_nic_bind_irq "$NIC_B_BDF" "$NIC_SRV_CPU0" "$((NIC_SRV_CPU0+NIC_PROCS-1))")
    show_cmd "_nic_bind_irq $NIC_A_BDF $NIC_CLI_CPU0-$((NIC_CLI_CPU0+NIC_PROCS-1))   # $na 个向量"
    show_cmd "_nic_bind_irq $NIC_B_BDF $NIC_SRV_CPU0-$((NIC_SRV_CPU0+NIC_PROCS-1))   # $nb 个向量"
    [ "${na:-0}" -gt 0 ] && [ "${nb:-0}" -gt 0 ] && ok "中断亲和：PF0 → $NIC_CLI_CPU0-$((NIC_CLI_CPU0+NIC_PROCS-1))（$na 个），PF1 → $NIC_SRV_CPU0-$((NIC_SRV_CPU0+NIC_PROCS-1))（$nb 个）" \
        || warn "中断亲和没设上（PF0 $na 个，PF1 $nb 个）"
    return 0
}

_nic_start_servers() {   # _nic_start_servers <ns> <cpu0> <base_port>
    local ns="$1" cpu0="$2" base="$3" i
    for i in $(seq 0 $((NIC_PROCS-1))); do
        ip netns exec "$ns" taskset -c $((cpu0+i)) iperf3 -s -p $((base+i)) -1 -D 2>/dev/null
    done
}

_nic_wait_servers() {    # _nic_wait_servers <ns> <base_port> -> 起来的端口数
    local ns="$1" base="$2" i k up=0
    for i in $(seq 0 $((NIC_PROCS-1))); do
        for k in $(seq 1 30); do
            if ip netns exec "$ns" ss -tln 2>/dev/null | grep -q ":$((base+i)) "; then
                up=$((up+1)); break
            fi
            sleep 0.1
        done
    done
    echo $up
}

# 跑一轮多进程 iperf3，结果写到 raw/iperf_<tag>.summary（key=value）
_nic_run_multi() {   # _nic_run_multi <cli_ns> <cli_cpu0> <srv_ns> <srv_cpu0> <srv_ip> <tag> <秒> [udp_Gbps]
    local cli_ns="$1" cli_cpu0="$2" srv_ns="$3" srv_cpu0="$4" srv_ip="$5" tag="$6" secs="$7" udp_rate="${8:-}"
    local base=$IPERF_PORT i up d="$RUN/raw/iperf_$tag"
    local -a args=()

    mkdir -p "$d"; rm -f "$d"/*.json "$d"/*.err "$RUN/raw/iperf_$tag.summary"
    _nic_start_servers "$srv_ns" "$srv_cpu0" "$base"
    up=$(_nic_wait_servers "$srv_ns" "$base")
    if [ "$up" != "$NIC_PROCS" ]; then
        fail "$tag  服务端只起来 $up/$NIC_PROCS 个（端口 $base..$((base+NIC_PROCS-1))）"
        _nic_kill_iperf "$srv_ns"
        return 1
    fi

    if [ -n "$udp_rate" ]; then
        local per; per=$(awk -v b="$udp_rate" -v n="$NIC_PROCS" 'BEGIN{printf "%.3f", b/n}')
        args=(-u -b "${per}G" -l 1400)
        show_cmd "ip netns exec $cli_ns iperf3 -c $srv_ip -p $base..$((base+NIC_PROCS-1)) -u -b ${per}G -l 1400 -t $secs   # x$NIC_PROCS 进程，taskset $cli_cpu0..$((cli_cpu0+NIC_PROCS-1))"
    else
        show_cmd "ip netns exec $cli_ns iperf3 -c $srv_ip -p $base..$((base+NIC_PROCS-1)) -t $secs   # x$NIC_PROCS 进程，taskset $cli_cpu0..$((cli_cpu0+NIC_PROCS-1))"
    fi

    for i in $(seq 0 $((NIC_PROCS-1))); do
        (
            ip netns exec "$cli_ns" taskset -c $((cli_cpu0+i)) \
                iperf3 -c "$srv_ip" -p $((base+i)) -t "$secs" "${args[@]}" -J \
                > "$d/s$i.json" 2>"$d/s$i.err"
        ) &
    done
    wait

    python3 - "$d" "$NIC_PROCS" "$tag" "$secs" "${udp_rate:+UDP}${udp_rate:-TCP}" \
        > "$RUN/raw/iperf_$tag.summary" 2>&1 <<'PY'
import json, os, sys
d, n, tag, secs, proto = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5]
sent = recv = retr = lost = pkts = 0.0
bad = 0; good = 0
for i in range(n):
    try:
        e = json.load(open(os.path.join(d, "s%d.json" % i)))["end"]
    except Exception:
        bad += 1
        continue
    good += 1
    s = e.get("sum_sent") or e.get("sum")
    r = e.get("sum_received") or e.get("sum")
    if s: sent += s["bits_per_second"] / 1e9
    if r: recv += r["bits_per_second"] / 1e9
    if e.get("sum_sent"): retr += e["sum_sent"].get("retransmits", 0)
    if e.get("sum"):
        lost += e["sum"].get("lost_packets", 0); pkts += e["sum"].get("packets", 0)
print("tag=%s" % tag)
print("proto=%s" % proto)
print("secs=%s" % secs)
print("sent=%.2f" % sent)
print("recv=%.2f" % recv)
print("retr=%d" % retr)
print("lost=%d" % lost)
print("pkts=%d" % pkts)
print("bad=%d" % bad)
print("good=%d" % good)
PY
    return 0
}

# 读 summary 并打印成对齐的性能块
_nic_report() {   # _nic_report <tag> <标题>
    local tag="$1" title="$2"
    local f="$RUN/raw/iperf_$tag.summary"
    [ -s "$f" ] || { warn "$tag 没有结果文件"; return 1; }
    local sent recv retr lost pkts bad good proto secs
    sent=$(sed -n 's/^sent=//p' "$f"); recv=$(sed -n 's/^recv=//p' "$f")
    retr=$(sed -n 's/^retr=//p' "$f"); lost=$(sed -n 's/^lost=//p' "$f")
    pkts=$(sed -n 's/^pkts=//p' "$f"); bad=$(sed -n 's/^bad=//p' "$f")
    good=$(sed -n 's/^good=//p' "$f"); proto=$(sed -n 's/^proto=//p' "$f")
    secs=$(sed -n 's/^secs=//p' "$f")
    sent=${sent:-0}; recv=${recv:-0}; retr=${retr:-0}; bad=${bad:-0}

    local p_s p_r extra=""
    p_s=$(pcie_pct "$sent"); p_r=$(pcie_pct "$recv")
    [ "$bad" != 0 ] && extra="$extra  ⚠ $bad 个进程无结果"
    if [ "$proto" = UDP ] && [ "${pkts:-0}" != 0 ]; then
        extra="$extra  丢包 $(awk -v l="$lost" -v p="$pkts" 'BEGIN{printf "%.3f%%", 100.0*l/p}')"
    fi

    printf '   \033[1m%s\033[0m（%s，%s 进程，%s s）\n' "$title" "$proto" "$good" "$secs" | tee -a "$RUN/run.log"
    printf '     发送  %8s Gbps   \033[33mPCIe %5s%%\033[0m\n' "$sent" "$p_s" | tee -a "$RUN/run.log"
    printf '     接收  %8s Gbps   \033[33mPCIe %5s%%\033[0m%s\n' "$recv" "$p_r" "$extra" | tee -a "$RUN/run.log"
    [ "${retr:-0}" != 0 ] && printf '     重传  %8s 次\n' "$retr" | tee -a "$RUN/run.log"

    csv nic "$tag" "${proto,,}_sent_gbps" "$sent" Gbps "15 进程绑核，PCIe $(pcie_pct "$sent")%"
    csv nic "$tag" "${proto,,}_recv_gbps" "$recv" Gbps "15 进程绑核，PCIe $(pcie_pct "$recv")%"
    [ "${retr:-0}" != 0 ] && csv nic "$tag" retransmits "$retr" 次 ""
    [ "$proto" = UDP ] && csv nic "$tag" udp_lost_pct \
        "$(awk -v l="$lost" -v p="$pkts" 'BEGIN{printf "%.3f", p?100.0*l/p:0}')" % ""
    return 0
}

step_nic() {
    say "4. 网口直连吞吐（15 进程绑核，$NIC_A <-> $NIC_B，MTU $NIC_MTU）"
    [ "$LEVEL" = quick ] && NIC_TIME=5
    note "PCIe Gen3 x16 满带宽 $NIC_PCIe_BW Gbps；闭环每个字节过 PCIe 两遍，占用率 = 2 x 单向吞吐 / $NIC_PCIe_BW"
    note "CPU 0-1 留给系统；客户端 $NIC_CLI_CPU0-$((NIC_CLI_CPU0+NIC_PROCS-1))，服务端 $NIC_SRV_CPU0-$((NIC_SRV_CPU0+NIC_PROCS-1))，每侧 $NIC_PROCS 个 iperf3 进程"

    _nic_setup || { _nic_cleanup; return 0; }
    trap '_nic_cleanup' EXIT

    # 1) 连通性
    #
    # 判据是"不是全丢"，不是"0% 丢失"。原因：netns 刚起来时第一个包要等 ARP / CMAC 训练，
    # -i 0.05 又只给 50 ms 间隔，5 个包里丢 1 个（20%）是正常现象，而全丢才是真故障。
    # 2026-12-09 实测：丢 20% 的那一轮随后 TCP 跑满 56 Gbps。全丢才按适配器卡死处理。
    # 另外先用 3 个包暖一次链路，把训练期的包消耗掉，再采正式样本。
    say "4.1 连通性"
    local lost got
    run_cmd ip netns exec "$NS_A" ping -c 3 -i 0.2 -W1 -q "$IP_B" > "$RUN/raw/ping_warm.txt" 2>&1
    run_cmd ip netns exec "$NS_A" ping -c 5 -i 0.2 -W1 -q "$IP_B" > "$RUN/raw/ping_a2b.txt" 2>&1
    got=$(sed -n 's/.*, \([0-9]*\) received.*/\1/p' "$RUN/raw/ping_a2b.txt")
    lost=$(sed -n 's/.* \([0-9]*\)% packet loss.*/\1/p' "$RUN/raw/ping_a2b.txt")
    if [ "${got:-0}" -gt 0 ]; then
        [ "${lost:-0}" = 0 ] && ok "A->B ping 通" || warn "A->B ping 有丢包 ${lost}%（收到 $got/5，不影响后续吞吐判据）"
    else
        fail "A->B ping 全丢：先看 yuancli read 0x178/0x198，可能需要 yuancli reset"
    fi
    run_cmd ip netns exec "$NS_B" ping -c 3 -i 0.2 -W1 -q "$IP_A" > "$RUN/raw/ping_warm_b.txt" 2>&1
    run_cmd ip netns exec "$NS_B" ping -c 5 -i 0.2 -W1 -q "$IP_A" > "$RUN/raw/ping_b2a.txt" 2>&1
    got=$(sed -n 's/.*, \([0-9]*\) received.*/\1/p' "$RUN/raw/ping_b2a.txt")
    lost=$(sed -n 's/.* \([0-9]*\)% packet loss.*/\1/p' "$RUN/raw/ping_b2a.txt")
    if [ "${got:-0}" -gt 0 ]; then
        [ "${lost:-0}" = 0 ] && ok "B->A ping 通" || warn "B->A ping 有丢包 ${lost}%（收到 $got/5）"
    else
        fail "B->A ping 全丢：这一向就是 RX adapter 卡死的典型方向"
    fi

    # 2) TCP 单向 A->B
    say "4.2 TCP 单向 A->B（$NIC_TIME s）"
    if _nic_run_multi "$NS_A" "$NIC_CLI_CPU0" "$NS_B" "$NIC_SRV_CPU0" "$IP_B" tcp_a2b "$NIC_TIME"; then
        _nic_report tcp_a2b "TCP A->B" && ok "TCP A->B 完成" || fail "TCP A->B 没解析到结果"
    else
        fail "TCP A->B 失败（看 raw/iperf_tcp_a2b/）"
    fi
    _nic_kill_iperf "$NS_B"

    # 3) TCP 单向 B->A
    say "4.3 TCP 单向 B->A（$NIC_TIME s）"
    if _nic_run_multi "$NS_B" "$NIC_CLI_CPU0" "$NS_A" "$NIC_SRV_CPU0" "$IP_A" tcp_b2a "$NIC_TIME"; then
        _nic_report tcp_b2a "TCP B->A" && ok "TCP B->A 完成" || fail "TCP B->A 没解析到结果"
    else
        fail "TCP B->A 失败（看 raw/iperf_tcp_b2a/）"
    fi
    _nic_kill_iperf "$NS_A"

    # 4) UDP 单向标定（10 Gbps，低速率必须 0 丢包；再高丢包来自内核 socket 缓冲，不是网卡）
    if [ "$LEVEL" != quick ]; then
        say "4.4 UDP 单向 A->B 标定（10 Gbps）"
        if _nic_run_multi "$NS_A" "$NIC_CLI_CPU0" "$NS_B" "$NIC_SRV_CPU0" "$IP_B" udp_a2b 10 10; then
            _nic_report udp_a2b "UDP A->B" && ok "UDP 标定完成" || warn "UDP 标定没解析到结果"
        fi
        _nic_kill_iperf "$NS_B"
    fi

    # 5) RSS 队列分布：用几千条短连接打散哈希输入，看接收侧 8 个队列的中断增量
    say "4.5 RSS 队列分布（接收侧 $NIC_B）"
    # 见 _nic_rss_probe 的注释：这里必须用"多流"，不能用 iperf 的十几条长流，
    # 否则样本不足会算出几十万倍的假失衡。
    _nic_irq_snapshot "$NIC_B_BDF" "$RUN/raw/rss_before.txt"
    if _nic_rss_probe "$NS_A" "$NIC_CLI_CPU0" "$NS_B" "$NIC_SRV_CPU0" "$IP_B" "${NIC_RSS_CONNS:-6000}"; then
        _nic_irq_snapshot "$NIC_B_BDF" "$RUN/raw/rss_after.txt"
        local mn mx ratio
        join <(awk '{print $1, $2}' "$RUN/raw/rss_before.txt") \
             <(awk '{print $1, $2}' "$RUN/raw/rss_after.txt") 2>/dev/null | \
            awk '{print $1, $3-$2}' > "$RUN/raw/rss_delta.txt"
        note "$(awk '{printf "%s=%s ", $1, $2}' "$RUN/raw/rss_delta.txt")"
        note "短连接 $(cut -d= -f2 "$RUN/raw/rss_conns.txt" | paste -sd/ -)（请求/客户端计数/服务端计数）"
        mn=$(awk '{print $2}' "$RUN/raw/rss_delta.txt" | sort -n | head -1)
        mx=$(awk '{print $2}' "$RUN/raw/rss_delta.txt" | sort -n | tail -1)
        local total
        total=$(awk '{s+=$2} END{print s+0}' "$RUN/raw/rss_delta.txt")
        if [ "${mn:-0}" -gt 0 ]; then
            ratio=$(awk -v a="$mx" -v b="$mn" 'BEGIN{printf "%.2f", a/b}')
            ok "8 个队列全部有流量（总 ${total}），最大/最小 = ${ratio}x"
            csv nic rss "max_min_ratio" "$ratio" x "8 队列中断增量（短连接采样）"
        else
            warn "有队列中断增量为 0，RSS 没把流量分到全部队列"
            csv nic rss "max_min_ratio" "$(awk -v a="${mx:-0}" -v b="${mn:-0}" 'BEGIN{printf "%.2f", b>0?a/b:0}')" x "存在 0 增量队列"
        fi
    else
        warn "RSS 采样流量没跑起来"
    fi
    _nic_kill_iperf "$NS_B"

    # 6) 诊断计数器：qid 写读是否相等、qid_fifo 有没有溢出
    say "4.6 诊断计数器"
    if [ -x "$ROOT/deploy/yuancli" ]; then
        "$ROOT/deploy/yuancli" counters 2>/dev/null \
            | grep -E '0x000(280|288|290|298|2a0|2a8|2b0|2b8|2c0|2c8|2d0|2d8|2e0|2e8|2f0|308|318|0f8)' \
            > "$RUN/raw/counters.txt"
        show_cmd "yuancli counters | grep qid/诊断寄存器"
        local wr rd ovf
        wr=$(awk '/qid 写入/{print $NF; exit}' "$RUN/raw/counters.txt")
        rd=$(awk '/qid 读出/{print $NF; exit}' "$RUN/raw/counters.txt")
        ovf=$(awk '/qid溢出/{s+=$NF} END{print s+0}' "$RUN/raw/counters.txt")
        if [ -n "$wr" ] && [ "$wr" = "$rd" ]; then
            ok "PF0 qid 写/读相等（$wr），包和 qid 一一对应"
        elif [ -n "$wr" ]; then
            warn "PF0 qid 写 $wr != 读 $rd，可能有包卡在 buf_fifo"
        fi
        if [ "${ovf:-0}" != 0 ]; then
            fail "qid_fifo 溢出 ${ovf}（致命，只能复位）"
        else
            ok "qid_fifo 溢出 0"
        fi
        csv nic diag "qid_overflow" "${ovf:-0}" 次 ""
    fi

    _nic_cleanup
    trap - EXIT
    return 0
}

# ---------------------------------------------------------------- 4b. 网口 HTTPS（PQC / 国密，真走网卡）
#
# 拓扑与 4 节相同：nginx 在服务端 netns，wrk 在客户端 netns，流量经 QSFP 光纤出去再回来。
# 与 test/pqc_baseline/run_baseline.sh 的区别：那个走 127.0.0.1 loopback，量的是 TLS 栈；
# 这里过网卡和 PCIe，量的是端到端。
#
# 证书和曲线按 run_baseline.sh 的 COMBOS 来：
#   pqc  = K3  X25519MLKEM768 + ML-DSA-65 证书 + TLS_AES_128_GCM_SHA256
#   gm   = K4  curveSM2      + SM2 证书      + TLS_SM4_GCM_SM3
#
# 客户端每个核一个单线程 wrk 进程（与 iperf3 同理：wrk 多线程共用一个 SSL_CTX 反而更慢），
# 每进程 -c (NIC_HTTPS_CONNS / NIC_PROCS) 条长连接，取 1 MiB 静态文件。
NIC_HTTPS_PORT=${NIC_HTTPS_PORT:-443}
NIC_HTTPS_TIME=${NIC_HTTPS_TIME:-30}
NIC_HTTPS_CONNS=${NIC_HTTPS_CONNS:-240}   # 每服务端核 16 条，与 run_baseline.sh 的 TPUT_CONNS 一致

_https_pick_tools() {
    if [ -x "$NGINX" ] && [ -x "$WRK" ] && [ -x "$OPENSSL" ]; then return 0; fi
    # 退回用户包里的工具
    local pkg=$ROOT/deploy/YuanNIC_User_Package
    if [ -x "$pkg/bin/nginx" ] && [ -x "$pkg/bin/wrk" ] && [ -x "$pkg/bin/openssl" ]; then
        NGINX=$pkg/bin/nginx; WRK=$pkg/bin/wrk; OPENSSL=$pkg/bin/openssl
        OPENSSL_MODULES=$pkg/lib/ossl-modules; export OPENSSL_MODULES
        export LD_LIBRARY_PATH=$pkg/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
        return 0
    fi
    return 1
}

_https_make_certs() {
    local d=$1 cn=$2 group=$3 sig=$4
    local plain=$TONGSUO/ssl/openssl.cnf
    local -a k=()
    case "$sig" in
        mldsa65) k=(-newkey mldsa65) ;;
        sm2)     k=(-newkey sm2) ;;
        *)       k=(-newkey rsa:2048) ;;
    esac
    mkdir -p "$d"
    # 证书生成用默认配置：不要加载服务端场景的 provider，否则 fpga 场景里 ML-DSA 私钥
    # 由 yuanpqc 生成后，ASN1 签名走 provider 会失败（"digest and key type not supported"）。
    # CA 必须带 CA:TRUE，否则客户端校验失败（invalid CA certificate）
    OPENSSL_CONF=$plain "$OPENSSL" req -x509 "${k[@]}" -nodes -days 3650 \
        -keyout "$d/ca.key" -out "$d/ca.pem" -subj "/O=YuanGrid/CN=YuanGrid Test CA" \
        -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign" \
        >> "$RUN/raw/https_cert.log" 2>&1 || return 1
    case "$sig" in
        mldsa65) k=(-newkey mldsa65) ;;
        sm2)     k=(-newkey sm2) ;;
        *)       k=(-newkey rsa:2048) ;;
    esac
    OPENSSL_CONF=$plain "$OPENSSL" req "${k[@]}" -nodes \
        -keyout "$d/server.key" -out "$d/server.csr" -subj "/O=YuanGrid/CN=$cn" \
        >> "$RUN/raw/https_cert.log" 2>&1 || return 1
    printf 'subjectAltName=IP:%s\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' "$cn" > "$d/ext.cnf"
    # 用 CA 签服务端证书时的摘要必须和签名算法匹配：SM2 用 SM3（`-sm3`），其余用 SHA-256。
    # 原来这里两种都写死 sha256，SM2 证书会变成"SM2 公钥 + SHA-256 签名"，虽然能装上，
    # 但不是国密套件期望的形态。铜锁的 req 已经默认 SM3，只有这条 x509 -req 需要显式指定。
    local dgst=sha256
    [ "$sig" = sm2 ] && dgst=sm3
    OPENSSL_CONF=$plain "$OPENSSL" x509 -req -in "$d/server.csr" -CA "$d/ca.pem" -CAkey "$d/ca.key" \
        -CAcreateserial -days 3650 -out "$d/server.pem" -extfile "$d/ext.cnf" "-$dgst" \
        >> "$RUN/raw/https_cert.log" 2>&1 || return 1
    return 0
}

_https_start_nginx() {   # _https_start_nginx <证书目录> <曲线>
    local cert=$1 group=$2 d=$RUN/raw/https_nginx affinity="" c
    mkdir -p "$d/tmp"
    for c in $(seq "$NIC_SRV_CPU0" $((NIC_SRV_CPU0+NIC_PROCS-1))); do
        affinity+=" 1$(printf '%*s' "$c" '' | tr ' ' 0)"
    done
    cat > "$d/nginx.conf" <<EOF
user root;
worker_processes $NIC_PROCS;
worker_cpu_affinity$affinity;
worker_rlimit_nofile 262144;
pid $d/nginx.pid;
error_log $d/nginx_error.log warn;
env OPENSSL_CONF;
events { worker_connections 65536; multi_accept on; }
http {
    access_log off;
    sendfile off;
    keepalive_requests 10000000;
    keepalive_timeout 120s;
    client_body_temp_path $d/tmp;
    default_type application/octet-stream;
    ssl_protocols TLSv1.3;
    ssl_certificate $cert/server.pem;
    ssl_certificate_key $cert/server.key;
    ssl_ecdh_curve $group;
    ssl_session_cache off;
    ssl_session_tickets off;
    server {
        listen $IP_B:$NIC_HTTPS_PORT ssl reuseport;
        root $RUN/raw/https_www;
    }
    server {
        listen $IP_B:$((NIC_HTTPS_PORT+1)) ssl;
        access_log $d/access_verify.log;
        root $RUN/raw/https_www;
    }
    server {
        listen 127.0.0.1:$((NIC_HTTPS_PORT+2));
        location = /status { stub_status; }
    }
}
EOF
    : > "$d/access_verify.log"
    mkdir -p "$RUN/raw/https_www"
    head -c 1048576 /dev/urandom > "$RUN/raw/https_www/1m.bin"
    # nginx 必须进服务端 netns 才能绑这个网口的地址
    # prefix：包内布局的 prefix 在 <pkg>/nginx；build_tools 编的在 <install>/nginx 下
    # prefix：优先用 nginx -V 里编译时的 --prefix（build_tools 和用户包都用它），
    # 拿不到再退回 $NGINX_PREFIX 或二进制所在目录
    local prefix=${NGINX_PREFIX:-}
    if [ -z "$prefix" ]; then
        prefix=$("$NGINX" -V 2>&1 | tr ' ' '\n' | sed -n 's/^--prefix=//p' | head -1)
    fi
    [ -n "$prefix" ] && [ -d "$prefix" ] || prefix=$(dirname "$NGINX")
    mkdir -p "$prefix/logs" "$prefix"/{client_body_temp,proxy_temp,fastcgi_temp,uwsgi_temp,scgi_temp}
    ip netns exec "$NS_B" env \
        LD_LIBRARY_PATH="${LD_LIBRARY_PATH:-}" PATH="$PATH" \
        OPENSSL_CONF="${SERVER_CONF:-}" OPENSSL_MODULES="${OPENSSL_MODULES:-}" \
        "$NGINX" -p "$prefix" -c "$d/nginx.conf" \
        > "$d/nginx_start.log" 2>&1
    local k
    # 判据只看 pid 文件 + 端口是否在 listen。不能用主 namespace 的 curl 探 127.0.0.1：
    # nginx 在服务端 netns 里，主 namespace 的 loopback 是另一个（2026-12-09 踩过，
    # 会白等 5 s 再误判启动失败）。
    for k in $(seq 1 50); do
        [ -s "$d/nginx.pid" ] || { sleep 0.1; continue; }
        ip netns exec "$NS_B" ss -tln 2>/dev/null | grep -q ":$NIC_HTTPS_PORT " && break
        sleep 0.1
    done
    [ -s "$d/nginx.pid" ] || { fail "nginx 启动失败：$(head -3 "$d/nginx_start.log")"; return 1; }
    ip netns exec "$NS_B" ss -tln 2>/dev/null | grep -q ":$NIC_HTTPS_PORT " \
        || { fail "nginx 没监听 $NIC_HTTPS_PORT：$(head -3 "$d/nginx_error.log")"; return 1; }
    return 0
}

_https_stop_nginx() {
    local d=$RUN/raw/https_nginx
    [ -s "$d/nginx.pid" ] && kill "$(cat "$d/nginx.pid")" 2>/dev/null
    sleep 0.5
    return 0
}

_https_run_wrk() {   # _https_run_wrk <标签> <客户端 conf> <URL> <秒>
    local tag=$1 conf=$2 url=$3 secs=$4 i d="$RUN/raw/wrk_$1"
    local per=$(( NIC_HTTPS_CONNS / NIC_PROCS ))
    mkdir -p "$d"; rm -f "$d"/*.txt
    show_cmd "x$NIC_PROCS: ip netns exec $NS_A wrk -t 1 -c $per -d ${secs}s $url   # taskset $NIC_CLI_CPU0..$((NIC_CLI_CPU0+NIC_PROCS-1))"
    for i in $(seq 0 $((NIC_PROCS-1))); do
        (
            ip netns exec "$NS_A" env OPENSSL_CONF="$conf" \
                taskset -c $((NIC_CLI_CPU0+i)) \
                "$WRK" -t 1 -c "$per" -d "${secs}s" --timeout 10s --latency \
                -s "$BASELINE/wrk_report.lua" "$url" > "$d/w$i.txt" 2>&1
        ) &
    done
    wait
    python3 - "$d" "$NIC_PROCS" <<'PY' > "$RUN/raw/wrk_$tag.summary"
import glob, os, re, sys
d, n = sys.argv[1], int(sys.argv[2])
rps = 0.0; reqs = 0; err = 0; good = 0
for i in range(n):
    p = os.path.join(d, "w%d.txt" % i)
    try:
        t = open(p, errors="replace").read()
    except Exception:
        continue
    good += 1
    m = re.search(r"Requests/sec:\s+([\d.]+)", t)
    if m: rps += float(m.group(1))
    m = re.search(r"^\s*(\d+)\s+requests in", t, re.M)
    if m: reqs += int(m.group(1))
    m = re.search(r"Non-2xx or 3xx responses:\s+(\d+)", t)
    if m: err += int(m.group(1))
print("rps=%.0f" % rps)
print("reqs=%d" % reqs)
print("err=%d" % err)
print("procs=%d" % good)
PY
    return 0
}

step_https() {
    say "4b. 网口 HTTPS（$NIC_A <-> $NIC_B，流量真走网卡）"
    [ "$LEVEL" = quick ] && NIC_HTTPS_TIME=5

    if ! _https_pick_tools; then
        warn "没有可用的 nginx / wrk / openssl，跳过网口 HTTPS"
        return 0
    fi
    # 服务端场景文件：sw / fpga / avx512
    local sc=sw
    # engine 模式默认 fpga 场景；TLS_SCENE=fpga_qat 时换 QAT 经典算法 + FPGA PQC 的目标形态
    [ "$MODE" = engine ] && sc="${TLS_SCENE:-fpga}"
    SERVER_CONF=$BASELINE/scenario/$sc.cnf
    [ -f "$SERVER_CONF" ] || SERVER_CONF=$BASELINE/work/install/scenario/$sc.cnf
    if [ ! -f "$SERVER_CONF" ]; then
        warn "找不到场景文件 $sc.cnf，跳过后端 HTTPS"; return 0
    fi
    # 场景文件里的 @INSTALL@ 必须替换成本机安装路径，否则 provider 模块加载失败、
    # 握手会静默退回默认 provider（软件结果）。
    local conf=$RUN/raw/openssl_https_$sc.cnf f
    sed "s#@INSTALL@#$INSTALL#g" "$SERVER_CONF" > "$conf"
    for f in $(sed -n 's/^# requires: *//p' "$SERVER_CONF"); do
        f=${f//@INSTALL@/$INSTALL}
        if [ ! -e "$f" ]; then
            warn "场景 $sc 缺少前置 $f，跳过网口 HTTPS"; return 0
        fi
    done
    SERVER_CONF=$conf
    export OPENSSL_CONF=$SERVER_CONF
    if grep -q '^# expect:.*yuanpqc' "$BASELINE/scenario/$sc.cnf" 2>/dev/null; then
        OPENSSL_CONF=$SERVER_CONF "$OPENSSL" list -providers 2>/dev/null | grep -q yuanpqc \
            || { warn "场景 $sc 没加载上 yuanpqc provider，跳过网口 HTTPS"; return 0; }
    fi

    _nic_setup >/dev/null 2>&1 || { warn "网口没准备好，跳过 HTTPS"; return 0; }
    trap '_nic_cleanup; _https_stop_nginx' EXIT

    local pk
    for pk in "$@"; do
        local group sig tag title
        case "$pk" in
            pqc) group=X25519MLKEM768; sig=mldsa65; tag=ssl_pqc; title="PQC（X25519MLKEM768 + ML-DSA-65）" ;;
            gm)  group=curveSM2;      sig=sm2;     tag=ssl_gm;  title="国密（curveSM2 + SM2）" ;;
            *) continue ;;
        esac
        say "4b.$pk $title"
        local cert=$RUN/raw/certs_$pk
        if ! _https_make_certs "$cert" "$IP_B" "$group" "$sig"; then
            fail "$pk 证书生成失败（看 raw/https_cert.log）"
            continue
        fi
        ok "证书就绪（$sig）"

        # 客户端配置：钉死组和套件
        local suite=TLS_AES_128_GCM_SHA256
        [ "$pk" = gm ] && suite=TLS_SM4_GCM_SM3
        local cconf=$RUN/raw/client_$pk.cnf
        cat > "$cconf" <<EOF
openssl_conf = openssl_init
[openssl_init]
ssl_conf = ssl_sect
[ssl_sect]
system_default = system_default_sect
[system_default_sect]
MinProtocol = TLSv1.3
Groups = $group
Ciphersuites = $suite
EOF
        _https_start_nginx "$cert" "$group" || { _https_stop_nginx; continue; }

        # 连通性 + 协商确认。
        # **必须用铜锁的 openssl s_client，不能用系统的 curl**：PQC 场景的证书是 ML-DSA-65，
        # 曲线是 X25519MLKEM768，系统 curl 链的是 OpenSSL 3.0.2（Ubuntu 22.04 自带），
        # 既不认这个签名算法也不认这个组，服务端直接回 handshake failure (552)。
        # 这不是固件问题，是探测工具的 TLS 栈太老。s_client 走客户端 netns 和同一个
        # OPENSSL_CONF（钉死组和套件），成功判据是 "Verify return code: 0" 且协商到 TLSv1.3。
        local probe=$RUN/raw/https_probe_$pk.txt
        if ip netns exec "$NS_A" env OPENSSL_CONF="$cconf" \
               timeout 20 "$OPENSSL" s_client -connect "$IP_B:$NIC_HTTPS_PORT" \
               -CAfile "$cert/ca.pem" -servername "$IP_B" </dev/null > "$probe" 2>&1 \
           && grep -q 'Verify return code: 0' "$probe"; then
            ok "HTTPS 连通（TLS 1.3 + $group，$(sed -n 's/^Peer signature type: //p' "$probe" | head -1) 证书）"
        else
            fail "$pk HTTPS 连不上（看 raw/https_probe_$pk.txt）"
            _https_stop_nginx; continue
        fi

        _https_run_wrk "$tag" "$cconf" "https://$IP_B:$NIC_HTTPS_PORT/1m.bin" "$NIC_HTTPS_TIME"
        local rps reqs err procs
        rps=$(sed -n 's/^rps=//p' "$RUN/raw/wrk_$tag.summary")
        reqs=$(sed -n 's/^reqs=//p' "$RUN/raw/wrk_$tag.summary")
        err=$(sed -n 's/^err=//p' "$RUN/raw/wrk_$tag.summary")
        procs=$(sed -n 's/^procs=//p' "$RUN/raw/wrk_$tag.summary")
        local gbps
        gbps=$(awk -v r="${rps:-0}" 'BEGIN{printf "%.2f", r*1048576*8/1e9}')
        printf '   \033[1m%s\033[0m（%s 进程，%s s，%s 连接/进程）\n' "$title" "${procs:-0}" "$NIC_HTTPS_TIME" "$((NIC_HTTPS_CONNS/NIC_PROCS))" | tee -a "$RUN/run.log"
        printf '     %8s req/s   约 %s Gbps   PCIe %s%%   非 2xx/3xx %s\n' \
            "${rps:-0}" "$gbps" "$(pcie_pct "$gbps")" "${err:-0}" | tee -a "$RUN/run.log"
        if [ "${err:-1}" = 0 ] && [ "${reqs:-0}" -gt 0 ]; then
            ok "$pk HTTPS 正常（$reqs 请求，0 错误）"
        else
            fail "$pk HTTPS 有错误（非 2xx/3xx ${err:-?}）"
        fi
        csv ssl "$tag" requests_per_sec "${rps:-0}" req/s "$title"
        csv ssl "$tag" gbps "$gbps" Gbps "1 MiB 响应，PCIe $(pcie_pct "$gbps")%"
        csv ssl "$tag" errors "${err:-0}" 个 ""

        _https_stop_nginx
    done

    _nic_cleanup
    _https_stop_nginx
    trap - EXIT
    return 0
}

# ---------------------------------------------------------------- 4c. DPDK testpmd
#
# 用 DPDK 自带的 dpdk-devbind.py / dpdk-hugepages.py 管大页和绑卡，不手写 sysfs。
# **前提**：code/dpdk/net_qdma 的 QDMA PMD 已编进 DPDK（见 code/dpdk/AGENTS.md）。
#
# **顺序要求**：`yuannic.ko` probe 时调 `onic_enable_cmac()`，做的是**一次性寄存器写**
# （CMAC 复位、RS-FEC、CONF_RX_1/TX_1、流控门限），写完就保持、不依赖驱动常驻。
# 所以必须先 modprobe yuannic 让链路起来，再 rmmod 才能绑 vfio —— 否则 CMAC 从未被使能。
#
# 绑 vfio 会把网口从内核驱动上摘掉（断网），所以只在 --bind-dpdk 时做；
# 结束时无论成败都绑回 yuannic 并重新 modprobe。
DPDK_HOME=${DPDK_HOME:-$ROOT/output/github/install/dpdk}
DPDK_TESTPMD=${DPDK_TESTPMD:-$DPDK_HOME/bin/dpdk-testpmd}
DPDK_DEVBIND=${DPDK_DEVBIND:-$DPDK_HOME/bin/dpdk-devbind.py}
DPDK_HUGEPAGES=${DPDK_HUGEPAGES:-$DPDK_HOME/bin/dpdk-hugepages.py}
DPDK_DEVICES=${DPDK_DEVICES:-}          # 例如 "0000:40:00.0 0000:40:00.1"，为空则按 NIC_A/NIC_B 自动推
DPDK_TIME=${DPDK_TIME:-30}
DPDK_CORES=${DPDK_CORES:-8}
DPDK_HUGE=${DPDK_HUGE:-1G}

_dpdk_pmd_available() {
    local libdir; libdir=$(dirname "$DPDK_TESTPMD")/../lib
    ls "$libdir"/librte_net_qdma.so* >/dev/null 2>&1
}

_dpdk_guess_devices() {
    local d out=""
    for d in "$NIC_A" "$NIC_B"; do
        local p; p=$(readlink -f "/sys/class/net/$d/device" 2>/dev/null)
        [ -n "$p" ] && out+=" $(basename "$p")"
    done
    echo "${out# }"
}

_dpdk_driver_of() {   # 当前驱动名；未绑定时为空
    basename "$(readlink -f "/sys/bus/pci/devices/$1/driver" 2>/dev/null)" 2>/dev/null
}

# 绑 vfio 前的准备：确认 CMAC 已使能（由 yuannic.ko 做过）、摘掉内核驱动
_dpdk_prepare() {
    local all_vfio=1 d drv
    for d in $DPDK_DEVICES; do
        drv=$(_dpdk_driver_of "$d")
        [ "$drv" = vfio-pci ] || all_vfio=0
    done
    if [ "$all_vfio" = 1 ]; then
        ok "设备已在 vfio-pci 上"
        return 0
    fi

    if [ ! -d /sys/bus/pci/drivers/yuannic ]; then
        fail "yuannic 驱动没加载：必须先 probe 一次让 CMAC 使能（modprobe yuannic），否则绑 vfio 后链路起不来"
        return 1
    fi
    if ! lsmod | grep -q '^yuannic'; then
        warn "yuannic 没加载，CMAC 可能没被使能过"
    fi

    run_cmd modprobe vfio-pci 2>/dev/null || true
    run_cmd "$DPDK_DEVBIND" --bind=vfio-pci $DPDK_DEVICES
    for d in $DPDK_DEVICES; do
        drv=$(_dpdk_driver_of "$d")
        [ "$drv" = vfio-pci ] && ok "$d 已绑 vfio-pci" || { fail "$d 绑定失败（当前 $drv）"; return 1; }
    done
    return 0
}

# 无论成败都恢复：绑回 yuannic 并重新 probe（重新 probe 会再复位一次 CMAC，链路重新起来）
_dpdk_restore() {
    local d drv need=0
    for d in $DPDK_DEVICES; do
        drv=$(_dpdk_driver_of "$d")
        [ "$drv" = vfio-pci ] && need=1
    done
    [ "$need" = 0 ] && return 0
    echo "   恢复：把设备绑回 yuannic" | tee -a "$RUN/run.log"
    modprobe yuannic 2>/dev/null
    "$DPDK_DEVBIND" --bind=yuannic $DPDK_DEVICES 2>&1 | sed 's/^/   /' | tee -a "$RUN/run.log"
    modprobe -r yuannic 2>/dev/null; modprobe yuannic 2>/dev/null
    sleep 2
    return 0
}

step_dpdk() {
    say "4c. DPDK testpmd 收发（两个 PF 之间 MAC 转发）"
    [ "$LEVEL" = quick ] && DPDK_TIME=5

    if [ ! -x "$DPDK_TESTPMD" ]; then
        warn "没有 $DPDK_TESTPMD（先 make -C code/github dpdk），跳过"
        csv dpdk setup status skipped "无 testpmd"
        return 0
    fi
    if ! _dpdk_pmd_available; then
        warn "DPDK 里没有 librte_net_qdma（QDMA PMD 没编进去），跳过"
        note "编法见 code/dpdk/AGENTS.md：把 code/dpdk/net_qdma 注入 DPDK 构建副本"
        csv dpdk setup status skipped "无 qdma PMD"
        return 0
    fi
    ok "DPDK 带 QDMA PMD（$("$DPDK_TESTPMD" --version 2>/dev/null | grep -o 'DPDK [0-9.]*' | head -1)）"

    [ -z "$DPDK_DEVICES" ] && DPDK_DEVICES=$(_dpdk_guess_devices)
    if [ -z "$DPDK_DEVICES" ]; then
        warn "推不出设备 BDF（网口已进 netns？），跳过"
        csv dpdk setup status skipped "无设备"
        return 0
    fi
    note "设备：$DPDK_DEVICES"

    # 大页
    say "4c.1 大页"
    show_cmd "$DPDK_HUGEPAGES -p $DPDK_HUGE"
    "$DPDK_HUGEPAGES" -p "$DPDK_HUGE" >> "$RUN/raw/dpdk_hugepages.log" 2>&1
    local hp
    hp=$(awk '/HugePages_Total/{print $2}' /proc/meminfo)
    if [ "${hp:-0}" -lt 256 ]; then
        fail "大页只有 ${hp:-0} 个，testpmd 起不来"
        csv dpdk setup status fail "大页不足"
        return 0
    fi
    ok "大页 ${hp} 个 2 MB 页"

    # 绑卡
    say "4c.2 绑 vfio-pci"
    if [ "$DPDK_BIND" != 1 ]; then
        warn "没加 --bind-dpdk（绑 vfio 会断网口），只检查不执行"
        local d drv
        for d in $DPDK_DEVICES; do
            drv=$(_dpdk_driver_of "$d")
            note "$d 当前驱动：${drv:-<无>}"
        done
        note "要真跑：$0 -t dpdk --bind-dpdk"
        csv dpdk setup status skipped "未 opt-in"
        return 0
    fi
    trap '_dpdk_restore' EXIT
    if ! _dpdk_prepare; then
        csv dpdk setup status fail "绑 vfio 失败"
        _dpdk_restore; trap - EXIT
        return 0
    fi

    # 跑 testpmd
    say "4c.3 testpmd 转发 $DPDK_TIME s"
    local eal_dev="" d
    for d in $DPDK_DEVICES; do eal_dev+=" -a $d"; done
    local cores="$NIC_CLI_CPU0-$((NIC_CLI_CPU0+DPDK_CORES-1))"
    local log=$RUN/raw/testpmd.log
    show_cmd "$DPDK_TESTPMD -l $cores$eal_dev -- -i --forward-mode=mac --txd=1024 --rxd=1024"
    {
        echo "start"
        echo "clear port stats all"
        sleep "$DPDK_TIME"
        echo "show port stats all"
        echo "quit"
    } | timeout $((DPDK_TIME + 60)) "$DPDK_TESTPMD" -l "$cores" $eal_dev -- \
        -i --forward-mode=mac --txd=1024 --rxd=1024 > "$log" 2>&1

    if ! grep -q 'Rx-packets' "$log"; then
        fail "testpmd 没跑起来（看 raw/testpmd.log）"
        grep -E 'EAL:|ERROR|Error|failed' "$log" | head -5 | sed 's/^/         /' | tee -a "$RUN/run.log"
        csv dpdk run status fail "见 raw/testpmd.log"
        _dpdk_restore; trap - EXIT
        return 0
    fi

    local rx tx rxb
    rx=$(grep -m1 'Rx-packets:' "$log" | awk '{print $2}')
    tx=$(grep -m1 'Tx-packets:' "$log" | awk '{print $2}')
    rxb=$(grep -m1 'Rx-bytes:' "$log" | awk '{print $2}')
    printf '   \033[1mDPDK testpmd\033[0m（%s，%s s，MAC 转发）\n' "${DPDK_DEVICES// /  <-> }" "$DPDK_TIME" | tee -a "$RUN/run.log"
    printf '     Rx %s 包   Tx %s 包   Rx %s 字节\n' "${rx:-?}" "${tx:-?}" "${rxb:-?}" | tee -a "$RUN/run.log"

    local gbps=""
    if [ -n "${rxb:-}" ] && [ "${rxb:-0}" -gt 0 ] && [ "${DPDK_TIME:-0}" -gt 0 ]; then
        gbps=$(awk -v b="$rxb" -v t="$DPDK_TIME" 'BEGIN{printf "%.2f", b*8/t/1e9}')
        printf '     单向约 %s Gbps   PCIe %s%%（闭环每个字节过两遍）\n' "$gbps" "$(pcie_pct "$gbps")" | tee -a "$RUN/run.log"
    fi

    if [ "${rx:-0}" -gt 0 ] && [ "${tx:-0}" -gt 0 ]; then
        ok "testpmd 转发正常（Rx $rx / Tx $tx 包）"
        csv dpdk run packets_rx "$rx" 包 ""
        csv dpdk run packets_tx "$tx" 包 ""
        [ -n "$gbps" ] && csv dpdk run gbps "$gbps" Gbps "MAC 转发，PCIe $(pcie_pct "$gbps")%"
        csv dpdk run status ok ""
    else
        fail "testpmd 跑起来了但没收到包（Rx ${rx:-0} Tx ${tx:-0}）：CMAC 可能没使能、链路没起"
        csv dpdk run status fail "Rx/Tx 为 0"
    fi

    _dpdk_restore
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
    local l lat thr one row
    for l in $PORTPF; do
        one=$RUN/raw/engine_check_${l}.txt
        if ! "$ENGINE_CHECK" -d "$dev" -l "$l" -n "$ENG_ITERS" > "$one" 2>&1; then
            cat "$one" >> "$out"
            warn "engine_check -l $l 失败"
            continue
        fi
        cat "$one" >> "$out"
        # 汇总表行：后端 批量 长度档 次数 错误 wall p50 wall p99 wall max CPU/次 CPU% 吞吐 带宽MB/s
        row=$(awk '$1 == "ioctl" && $2 == 1 && $4 ~ /^[0-9]+$/ { print $6, $7, $8, $11, $12; exit }' "$one")
        lat=$(echo "$row" | awk '{print $1, $2, $3}')
        thr=$(echo "$row" | awk '{print $4, $5}')
        [ -n "$lat" ] && csv engine "loop${l}" "p50_us" "$(echo $lat | awk '{print $1}')" us "-" \
            && csv engine "loop${l}" "p99_us" "$(echo $lat | awk '{print $2}')" us "-" \
            && csv engine "loop${l}" "max_us" "$(echo $lat | awk '{print $3}')" us "-"
        [ -n "$thr" ] && csv engine "loop${l}" "req_per_s" "$(echo $thr | awk '{print $1}')" "1/s" "-" \
            && csv engine "loop${l}" "MB_per_s" "$(echo $thr | awk '{print $2}')" "MB/s" "-"
        note "loop ${l}B：p50 $(echo $lat | awk '{print $1}') µs  p99 $(echo $lat | awk '{print $2}') µs  $(echo $thr | awk '{print $1}') 次/秒"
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
    # openssl speed 的一行：<算法> <数值><后缀>。后缀 k/M/G 是 **字节/秒** 的量级
    # （108421.12k = 108.4 MB/s，不是 108421 MB/s），必须换算，否则差三个数量级。
    while read -r name rest; do
        [ -n "$name" ] || continue
        local raw v
        raw=$(echo "$rest" | grep -oE '[0-9]+\.?[0-9]*[kMG]?' | tail -1)
        case "$raw" in
            *k) v=$(awk -v x="${raw%k}" 'BEGIN{printf "%.1f", x/1000}') ;;        # kB/s → MB/s
            *M) v=$(awk -v x="${raw%M}" 'BEGIN{printf "%.1f", x}') ;;            # MB/s
            *G) v=$(awk -v x="${raw%G}" 'BEGIN{printf "%.1f", x*1000}') ;;       # GB/s → MB/s
            *)  v=$(awk -v x="$raw"   'BEGIN{printf "%.1f", x/1000000}') ;;      # B/s  → MB/s
        esac
        [ -n "$v" ] && csv sym "$name" "MB_per_s" "$v" "MB/s" "16KB 块"
    done < "$out"
    return 0
}

# ---------------------------------------------------------------- 7. TLS（复用 run_baseline.sh）
step_tls() {
    say "8. TLS 握手 / HTTPS 新建（run_baseline.sh）"
    if [ ! -x "$BASELINE/run_baseline.sh" ]; then warn "没有 run_baseline.sh，跳过"; return 0; fi
    local sc=sw
    # engine 模式默认 fpga 场景；TLS_SCENE=fpga_qat 时换 QAT 经典算法 + FPGA PQC 的目标形态
    [ "$MODE" = engine ] && sc="${TLS_SCENE:-fpga}"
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
    local https_sel=()
    [[ ,$TESTS, == *,ssl_pqc,* ]] && https_sel+=(pqc)
    [[ ,$TESTS, == *,ssl_gm,* ]]  && https_sel+=(gm)
    [ ${#https_sel[@]} -gt 0 ] && step_https "${https_sel[@]}"
    [[ ,$TESTS, == *,dpdk,* ]]   && step_dpdk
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
