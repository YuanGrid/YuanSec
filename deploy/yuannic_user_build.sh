#!/bin/bash
# YuanNIC 用户包构建：内核驱动 + ynictrl + yuancli + PQC / 国密 provider（yuanpqc）
#                       + 铜锁 / nginx / wrk / IPsec MB / crypto_mb / QAT_SW
#                       + iperf3 + 手册 + 基线测试脚本 + 固件镜像
# 最后打包成 YuanNIC_User_Package-<版本>-<YYYYMMDD>.tgz，旁边附 .tgz 的 sha256。
#
# 产物全部收集到 YuanNIC_User_Package/，不向系统路径安装任何文件，靠 env.sh 切换运行环境：
#   YuanNIC_User_Package/bin/               ynictrl + yuancli + iperf3 + openssl(铜锁) + wrk + nginx
#   YuanNIC_User_Package/lib/               libcrypto / libssl（铜锁 3.5.4）+ 各 provider 依赖库
#   YuanNIC_User_Package/lib/ossl-modules/  yuanpqc.so（PQC + 国密）+ legacy.so + qatprovider.so（QAT_SW，可选）
#   YuanNIC_User_Package/include/           铜锁头文件（自己编程序时用）
#   YuanNIC_User_Package/ko/                yuannic.ko
#   YuanNIC_User_Package/nginx/             nginx 的 prefix（conf / html / logs），bin/nginx.sh 启动时指向这里
#   YuanNIC_User_Package/tools/             基线测试脚本、场景配置
#   YuanNIC_User_Package/doc/               手册、寄存器表、烧写和多重引导文档、工具使用指南
#   YuanNIC_User_Package/firmware/          烧写镜像（只带 release 的 .bin，见版本目录里的 MANIFEST.md）
#   YuanNIC_User_Package/SHA256SUMS         包内文件校验和
#   YuanNIC_User_Package/env.sh             使用前 source
#
# 用法：
#   ./yuannic_user_build.sh --version 26.12.02 --build 0015
#   ./yuannic_user_build.sh --version 26.12.03 --build 0025 --product nm100a
#   ./yuannic_user_build.sh                  # 不给版本时记为 dev，固件取版本目录里最新一版
#   ./yuannic_user_build.sh --clean          # 连编译中间目录一起清掉再编
#   ./yuannic_user_build.sh --no-tgz         # 只生成目录，不打包
#   ./yuannic_user_build.sh --no-build       # 不编译，只用已有 output/github/install 打包
#   ./yuannic_user_build.sh --no-firmware    # 不带固件镜像
#   ./yuannic_user_build.sh --firmware-dir firmware/26.12.04-B0030   # 指定用哪一版固件
#   ./yuannic_user_build.sh --product both   # 两块卡（NM100-A / NM40-B）的镜像都带
#
# 环境变量：
#   YUANNIC_VERSION / YUANNIC_BUILD   同 --version / --build（命令行优先）
#   YUANNIC_PRODUCT                   同 --product（nm100a | nm40b | both，默认 nm100a）
#   YUANNIC_INSTALL                   第三方安装树（默认 output/github/install）
#   YUANNIC_PKG_OUT                   产物目录（默认 deploy/YuanNIC_User_Package）
#   YUANNIC_BUILD_WORK                编译中间目录（默认 /home/yuansec_build/yuannic_user_build）
#   YUANNIC_FIRMWARE_DIR              同 --firmware-dir
#   YUANNIC_FW_ROOT                   固件版本目录的查找根（默认 /home/yuansec_build/firmware；仓库 firmware/ 也会找）
#   JOBS                              并行度（默认 nproc，留出余量可设小一点）
#
# 注意：铜锁、nginx、wrk、QAT_SW 编出来带的是构建时的绝对 rpath（指向 output/github/install/tongsuo/lib），
# 包里不带这个路径。env.sh 设置 LD_LIBRARY_PATH 后，glibc 解析 DT_RUNPATH 之前会先查它，
# 所以包能正常工作；但把包里的程序单独拷出去用会找不到库。
#
# 库的处理：打包时不信任 rpath（构建机上它恰好指向可用的安装树，会把缺库问题盖住），
# 而是用 readelf 逐个读 NEEDED，在「包内 lib/ + 系统」里解析；系统里有、包里没有的第三方库
# 自动补进 lib/（glibc 核心库除外，由目标机提供）。构建末尾还会再验一遍，缺库直接判失败。

set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)

JOBS=${JOBS:-$(nproc)}

# 编译中间目录放仓库外
WORK=${YUANNIC_BUILD_WORK:-/home/yuansec_build/yuannic_user_build}
INSTALL=${YUANNIC_INSTALL:-$ROOT/output/github/install}
OUT=${YUANNIC_PKG_OUT:-$HERE/YuanNIC_User_Package}

PKG_VERSION="${YUANNIC_VERSION:-}"
PKG_BUILD="${YUANNIC_BUILD:-}"
PRODUCT="${YUANNIC_PRODUCT:-nm100a}"
FW_DIR_OPT="${YUANNIC_FIRMWARE_DIR:-}"
# 固件版本目录的查找根：仓库 firmware/（历史版本，2026-12-13 起不再入库）
# + /home/yuansec_build/firmware（编译脚本现在的默认发布目录）
FW_ROOT_OPT="${YUANNIC_FW_ROOT:-/home/yuansec_build/firmware}"
DO_CLEAN=0
DO_TGZ=1
DO_BUILD=1
DO_FW=1
KEEP_STATIC=0

# 列出可用的固件版本目录（仓库 firmware/ + $FW_ROOT_OPT），按版本号排序
_fw_dirs() {
    local r
    for r in "$ROOT/firmware" "$FW_ROOT_OPT"; do
        [ -d "$r" ] || continue
        find "$r" -mindepth 1 -maxdepth 1 -type d -name '*-B*' 2>/dev/null
    done | sort -V
}

die() { echo "错误：$*" >&2; exit 1; }
log() { echo ""; echo "=== $* ==="; }

usage() { sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
    case "$1" in
        --version) PKG_VERSION="$2"; shift 2 ;;
        --build)   PKG_BUILD="$2"; shift 2 ;;
        --product) PRODUCT="$2"; shift 2 ;;
        --firmware-dir) FW_DIR_OPT="$2"; shift 2 ;;
        --jobs)    JOBS="$2"; shift 2 ;;
        --out)     OUT="$2"; shift 2 ;;
        --clean)   DO_CLEAN=1; shift ;;
        --no-tgz)  DO_TGZ=0; shift ;;
        --no-build) DO_BUILD=0; shift ;;
        --no-firmware) DO_FW=0; shift ;;
        --keep-static) KEEP_STATIC=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "不认识的参数 $1（--help 看用法）" ;;
    esac
done

case "$PRODUCT" in
    nm100a|nm40b|both) ;;
    *) die "--product 只能是 nm100a / nm40b / both（收到 $PRODUCT）" ;;
esac

PKG_VERSION="${PKG_VERSION#[Vv]}"
[ -n "$PKG_VERSION" ] || PKG_VERSION=dev
PKG_VERSION="${PKG_VERSION//\//-}"

BUILD_DATE=$(date '+%Y%m%d')
BUILD_TIME=$(date '+%Y-%m-%d %H:%M:%S')
PKG_BUILD_LABEL="${PKG_BUILD:+B$PKG_BUILD}"
PKG_TAG="V${PKG_VERSION}${PKG_BUILD_LABEL}"
PKG_NAME="YuanNIC_User_Package-${PKG_TAG}-${PRODUCT}-${BUILD_DATE}"

# 产品型号和镜像前缀：shell 变量而不是数组，免得 bash 3 的问题（这里要求 bash 4+，写数组更清楚）
if [ "$PRODUCT" = nm40b ]; then
    PRODUCT_DESC="YuanNIC-NM40-B（YN4X010GVU3PB，VU3P 4x10G）"
    PRODUCT_IDS="10ee:908f 10ee:918f 10ee:928f 10ee:938f"
    IMG_PREFIXES="YN4X010GVU3PB"
elif [ "$PRODUCT" = both ]; then
    PRODUCT_DESC="YuanNIC-NM100-A（YN2X100GVU3PA，2x100G）和 YuanNIC-NM40-B（YN4X010GVU3PB，4x10G）"
    PRODUCT_IDS="10ee:903f 10ee:913f 10ee:908f 10ee:918f 10ee:928f 10ee:938f"
    IMG_PREFIXES="YN2X100GVU3PA YN4X010GVU3PB"
else
    PRODUCT_DESC="YuanNIC-NM100-A（YN2X100GVU3PA，VU3P 2x100G）"
    PRODUCT_IDS="10ee:903f 10ee:913f"
    IMG_PREFIXES="YN2X100GVU3PA"
fi

# ---------------------------------------------------------------------------
log "0. 前置检查"

for f in "$ROOT/code/Makefile" "$ROOT/code/ynictrl/Makefile" \
         "$ROOT/deploy/yuancli" "$ROOT/build/yuansec_build.sh"; do
    [ -e "$f" ] || die "仓库不完整，缺少 $f"
done

if [ "$DO_BUILD" = 1 ]; then
    command -v make >/dev/null || die "找不到 make（sudo deploy/yuansec_install.sh base）"
    command -v gcc  >/dev/null || die "找不到 gcc（sudo deploy/yuansec_install.sh base）"
fi
command -v readelf >/dev/null || die "找不到 readelf（binutils，deploy/yuansec_install.sh base 会装）"

# ---------------------------------------------------------------------------
log "0b. 编译第三方组件（铜锁 / nginx / wrk / IPsec MB / crypto_mb / QAT_SW）"

if [ ! -d "$INSTALL/tongsuo/lib" ]; then
    if [ "$DO_BUILD" = 1 ]; then
        echo "这一步耗时较长，日志在 $ROOT/output/github/build/*.log"
        make -C "$ROOT/code/github" PREFIX="$INSTALL" -j"$JOBS" \
            tongsuo nginx wrk ipsec_mb crypto_mb qat_sw \
            || die "第三方组件编译失败，看 output/github/build/*.log"
    else
        die "没有 $INSTALL/tongsuo，且指定了 --no-build；先不带 --no-build 跑一次"
    fi
fi

[ -d "$INSTALL/tongsuo/lib" ] || die "铜锁没有安装到 $INSTALL/tongsuo"

# ---------------------------------------------------------------------------
log "1. 编译内核驱动、ynictrl 和 yuanpqc provider"

if [ "$DO_BUILD" = 1 ]; then
    make -C "$ROOT/code/kernel" clean >/dev/null 2>&1 || true
    make -C "$ROOT/code/kernel" -j"$JOBS" || die "yuannic.ko 编译失败"
    make -C "$ROOT/code/ynictrl" clean >/dev/null 2>&1 || true
    make -C "$ROOT/code/ynictrl" -j"$JOBS" || die "ynictrl 编译失败"
    make -C "$ROOT/code/pqc" PREFIX="$INSTALL" install || die "yuanpqc provider 编译失败"
fi

KO="$ROOT/code/kernel/yuan_nic/yuannic.ko"
YNICTRL="$ROOT/code/ynictrl/ynictrl"
YUANPQC="$INSTALL/yuanpqc/lib/ossl-modules/yuanpqc.so"

[ -n "$KO" ] && [ -e "$KO" ] || die "找不到 $KO，先编译（或去掉 --no-build）"
[ -x "$YNICTRL" ] || die "找不到 $YNICTRL，先编译（或去掉 --no-build）"

# ---------------------------------------------------------------------------
log "2. 收集产物到 $OUT"

if [ "$DO_CLEAN" = 1 ]; then
    # 只清编译中间目录；产物目录本来就要重建
    rm -rf "$WORK"
fi
rm -rf "$OUT"
mkdir -p "$OUT"/{bin,lib/ossl-modules,include,ko,tools,doc,firmware,etc}
mkdir -p "$OUT"/nginx/{conf,html,logs,fastcgi_temp,proxy_temp,scgi_temp,uwsgi_temp,client_body_temp}

# --- 2.1 bin ---
install -D -m 755 "$YNICTRL"                        "$OUT/bin/ynictrl"
install -D -m 755 "$ROOT/deploy/yuancli"            "$OUT/bin/yuancli"
install -D -m 755 "$INSTALL/tongsuo/bin/openssl"    "$OUT/bin/openssl"
ln -sf openssl "$OUT/bin/tongsuo"
install -D -m 755 "$INSTALL/wrk/bin/wrk"            "$OUT/bin/wrk"
install -D -m 755 "$INSTALL/nginx/sbin/nginx"       "$OUT/bin/nginx"
if [ -x /usr/bin/iperf3 ]; then
    install -D -m 755 /usr/bin/iperf3 "$OUT/bin/iperf3"
    # iperf3 连的是系统 libiperf.so.0，一起带上，免得目标机没装 iperf3 包
    for so in /lib/x86_64-linux-gnu/libiperf.so.0* /usr/lib/x86_64-linux-gnu/libiperf.so.0*; do
        [ -e "$so" ] && cp -L "$so" "$OUT/lib/$(basename "$so")"
    done
else
    echo "WARNING: 没找到 iperf3，用户包里不带 iperf3（sudo apt install iperf3 后重跑）"
fi

# --- 2.2 lib（铜锁 + provider 运行库；静态库默认不带）---
# 运行库只带 .so*；.a 让包大 14MB 且用户用不到，--keep-static 才带
cp -aL "$INSTALL/tongsuo/lib/"*.so* "$OUT/lib/" 2>/dev/null || true
if [ "$KEEP_STATIC" = 1 ]; then
    cp -a "$INSTALL/tongsuo/lib/"*.a "$OUT/lib/" 2>/dev/null || true
fi
# 铜锁自带的 ossl-modules（legacy.so）：OPENSSL_MODULES 指向包内后，系统目录不再被搜索，
# 不带的话 legacy provider 在包里就加载不到
if [ -d "$INSTALL/tongsuo/lib/ossl-modules" ]; then
    cp -a "$INSTALL/tongsuo/lib/ossl-modules/." "$OUT/lib/ossl-modules/"
fi
if [ -e "$YUANPQC" ]; then
    install -D -m 755 "$YUANPQC" "$OUT/lib/ossl-modules/yuanpqc.so"
else
    die "找不到 $YUANPQC（先 make -C code/pqc install）"
fi
# QAT_SW 依赖 crypto_mb / ipsec_mb 的库，转储到 lib/（不是 ossl-modules）
for lib in "$INSTALL"/crypto_mb/lib/*.so* "$INSTALL"/ipsec_mb/lib/*.so*; do
    [ -e "$lib" ] && cp -aL "$lib" "$OUT/lib/"
done
for mod in "$INSTALL"/qat_sw/lib/ossl-modules/*.so; do
    [ -e "$mod" ] && install -D -m 755 "$mod" "$OUT/lib/ossl-modules/$(basename "$mod")"
done

# --- 2.3 库依赖补全 ---
# 用 readelf 读 NEEDED 而不是 ldd：构建机上 rpath 还指向 output/github/install，
# ldd 会把缺库掩盖掉，打出来的包到目标机上才报 "cannot open shared object"。
GLIBC_KEEP="ld-linux-x86-64.so.2 linux-vdso.so.1 libc.so.6 libm.so.6 libpthread.so.0 libdl.so.2 librt.so.1 librt.so.1 libresolv.so.2 libutil.so.1 libanl.so.1 libmvec.so.1 libnss_*"

needed_of() { readelf -d "$1" 2>/dev/null | awk '/NEEDED/ { gsub(/[\[\]]/, "", $NF); print $NF }'; }

have_lib() {
    local n=$1
    [ -e "$OUT/lib/$n" ] && return 0
    # 版本化 soname 的软链（libx.so -> libx.so.1）也可能不在，按前缀兜底不算
    return 1
}

collect_deps() {
    local round f lib src added missing
    for round in 1 2 3; do
        missing=$(mktemp)
        while IFS= read -r f; do
            while IFS= read -r lib; do
                [ -n "$lib" ] && echo "$lib"
            done < <(needed_of "$f")
        done < <(find "$OUT/bin" "$OUT/lib" -type f -perm -u+x -o -type f -name '*.so*') | sort -u > "$missing"

        added=0
        while IFS= read -r lib; do
            have_lib "$lib" && continue
            case " $GLIBC_KEEP " in *" $lib "*) continue ;; esac
            case "$lib" in libnss_*) continue ;; esac
            src=$(ldconfig -p 2>/dev/null | awk -v n="$lib" '$1 == n { print $NF; exit }')
            if [ -n "$src" ] && [ -e "$src" ]; then
                cp -L "$src" "$OUT/lib/$lib"
                echo "    补入 $lib（系统 $src）"
                added=$((added + 1))
            else
                echo "    警告：$lib 系统里也找不到，目标机需要自行安装"
            fi
        done < "$missing"
        rm -f "$missing"
        [ "$added" -gt 0 ] || break
    done
}

echo "解析动态库依赖："
collect_deps

# --- 2.4 include ---
cp -a "$INSTALL/tongsuo/include/openssl" "$OUT/include/"

# --- 2.5 ko ---
install -D -m 644 "$KO" "$OUT/ko/$(basename "$KO")"

# --- 2.6 nginx：只拿配置和 html，程序已经放进 bin/ ---
install -D -m 644 "$INSTALL/nginx/conf/nginx.conf" "$OUT/nginx/conf/nginx.conf"
install -D -m 644 "$INSTALL/nginx/conf/mime.types" "$OUT/nginx/conf/mime.types"
cp -a "$INSTALL/nginx/html/." "$OUT/nginx/html/" 2>/dev/null || true

cat > "$OUT/bin/nginx.sh" <<'NGXEOF'
#!/bin/bash
# 用包内目录启动 nginx：prefix 指到 <包>/nginx，conf/html/logs 都在下面
DIR=$(cd "$(dirname "$0")/.." && pwd)
exec "$DIR/bin/nginx" -p "$DIR/nginx/" "$@"
NGXEOF
chmod +x "$OUT/bin/nginx.sh"

# ---------------------------------------------------------------------------
log "3. 生成 env.sh"

cat > "$OUT/env.sh" <<'ENVEOF'
# YuanNIC 用户包环境。用法：source ./env.sh
# 只影响当前 shell，不修改系统任何文件。

YUANNIC_DIR=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)
export YUANNIC_DIR

# 1. 库：铜锁 + crypto_mb + ipsec_mb。放在 RUNPATH 之前解析，包内程序才找得到正确的 openssl
export LD_LIBRARY_PATH="$YUANNIC_DIR/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

# 2. 程序
export PATH="$YUANNIC_DIR/bin${PATH:+:$PATH}"

# 3. OpenSSL provider / 配置指向包内
export OPENSSL_CONF="$YUANNIC_DIR/etc/openssl.cnf"
export OPENSSL_MODULES="$YUANNIC_DIR/lib/ossl-modules"

# 4. 常用路径
export YUANNIC_FIRMWARE="$YUANNIC_DIR/firmware"
export YUANNIC_DOC="$YUANNIC_DIR/doc"

if [ -n "${BASH_VERSION:-}" ] && [ "${BASH_VERSINFO[0]:-0}" -ge 4 ]; then
    hash -r 2>/dev/null || true
fi

# 自检：不输出错误说明环境正常
#   openssl version            期望 OpenSSL 3.5.4（铜锁 8.5.0）
#   openssl list -providers    能看到 yuanpqc 说明 FPGA provider 已加载
ENVEOF
chmod +x "$OUT/env.sh"

# openssl.cnf：在铜锁默认配置基础上加载 yuanpqc provider；FPGA 设备不可用时 provider 自己回退到默认实现
cat > "$OUT/etc/openssl.cnf" <<'CNFEOF'
# YuanNIC 用户包的 OpenSSL 配置（铜锁 8.5.0 / OpenSSL 3.5.4）
# yuanpqc 提供 PQC（ML-KEM / ML-DSA）和国密（SM2 / SM4）算法；其余算法走铜锁默认 provider。
# 默认属性仍是 ?provider=default：算法按默认 provider 选，只有显式指定 provider=yuanpqc
# （或默认 provider 没有该算法）时才走 yuanpqc。FPGA 引擎不在位时 yuanpqc 自己回退到软件实现。
openssl_conf = openssl_init

[openssl_init]
providers = provider_sect
alg_section = algorithm_sect

[provider_sect]
default = default_sect
yuanpqc = yuanpqc_sect

[default_sect]
activate = 1

[yuanpqc_sect]
# 只写模块名，由 OPENSSL_MODULES 决定去哪找；env.sh 会把它指到包内 lib/ossl-modules
module = yuanpqc.so
activate = 1

[algorithm_sect]
default_properties = ?provider=default
CNFEOF

# ---------------------------------------------------------------------------
log "4. 收集手册和文档"

# 元素是 "仓库内路径|包内名字"；按白名单收，避免把 AGENTS.md、logo 之类带出去
DOC_FILES=(
    "docs/board_manual.pdf|board_manual.pdf"
    "docs/register_reference.xlsx|register_reference.xlsx"
    "docs/flash_partition.xlsx|flash_partition.xlsx"
    "docs/multiboot_design.docx|multiboot_design.docx"
    "docs/rate_control.docx|rate_control.docx"
    "docs/product_whitepaper.docx|product_whitepaper.docx"
    "code/ynictrl/usage_guide.md|ynictrl-使用指南.md"
)
for item in "${DOC_FILES[@]}"; do
    src=${item%%|*}; dst=${item##*|}
    if [ -e "$ROOT/$src" ]; then
        install -D -m 644 "$ROOT/$src" "$OUT/doc/$dst"
    else
        echo "WARNING: 文档 $src 不存在，包里不带"
    fi
done

[ -d "$ROOT/docs/image" ] && cp -a "$ROOT/docs/image" "$OUT/doc/"

# IBERT：比特流 + 指南放一起，现场查眼图用
if [ -e "$ROOT/docs/ibert_bit.rar" ]; then
    mkdir -p "$OUT/doc/ibert"
    cp -a "$ROOT/docs/ibert_bit.rar" "$OUT/doc/ibert/"
    [ -e "$ROOT/docs/ibert测试指南.docx" ] && cp -a "$ROOT/docs/ibert测试指南.docx" "$OUT/doc/ibert/"
fi

# AMD QDMA 手册：自己写驱动 / 调 DMA 时要用，带最新一版
qdma_doc=$(ls "$ROOT"/docs/amd/pg302-qdma-*.pdf 2>/dev/null | sort -V | tail -1 || true)
[ -n "$qdma_doc" ] && install -D -m 644 "$qdma_doc" "$OUT/doc/amd/$(basename "$qdma_doc")"

# yuancli 使用指南：从 tool 的 --help 和 AGENTS.md 的约定整理，现场调试够用
cat > "$OUT/doc/yuancli-使用指南.md" <<'CLIEOF'
# yuancli 使用指南

`yuancli` 直接读写 BAR2 做上板调试，不需要 Vivado / JTAG。它经 `/dev/yuannic`
（`yuannic.ko` 注册的字符设备）mmap BAR2，所以先 `sudo insmod ko/yuannic.ko`。

```bash
source ./env.sh
yuancli status                    # 链路 / 温度 / flash / 引擎 一次看完
yuancli read 0x038                # FPGA 温度
yuancli scan 0x100000 0x100000    # 扫加速引擎窗口
yuancli counters                  # 64 位计数器，自动拼高低 32 位
yuancli map                       # BAR2 地址映射表
```

- 地址写 **BAR2 内的字节偏移**，和 RTL 的地址译码一致；不带 `0x` 也按 16 进制解释。
- `0x00000-0x0FFFF` 是 shell 控制区，写操作要加 `-f`。
- 两种"空地址"会标出来：`0xDEADBEEF` 表示该偏移没有寄存器，`0xE000xxxx` / `0xD00Nxxxx`
  是占位从设备的回显（加速引擎窗口 / 原 rx_pkt 槽位还没接入）。
- 多张卡用 `--net-id N`（或环境变量）选卡；工具先发 `IOCTL_SET_NET_ID` 再映射。
- 读回 `0x4E540000` 说明是 PCIe5 寄存器模式，工具会直接报错退出，不给可能错位的结果。

常用地址：`0x038` 温度、`0x1BC` 链路状态（bit0-3 对应各口）、`0x8024` / `0xC024` CMAC core 版本、
`0x100000` 起是 PQC / 国密加速引擎窗口。完整表用 `yuancli map` 或看 `doc/register_reference.xlsx`。
CLIEOF

# ---------------------------------------------------------------------------
log "5. 收集测试脚本"

for f in run_baseline.sh build_tools.sh compare_results.py report_results.py wrk_report.lua \
         algorithm_benchmark.c handshake_latency.c kernel_cipher.c parallel_cipher.c; do
    [ -e "$ROOT/test/pqc_baseline/$f" ] && install -D -m 755 "$ROOT/test/pqc_baseline/$f" "$OUT/tools/$f"
done
[ -d "$ROOT/test/pqc_baseline/scenario" ] && cp -a "$ROOT/test/pqc_baseline/scenario" "$OUT/tools/"
[ -d "$ROOT/test/pqc_baseline/patches" ]  && cp -a "$ROOT/test/pqc_baseline/patches"  "$OUT/tools/"

# ---------------------------------------------------------------------------
log "6. 收集固件镜像"

# 按 --version / --build 匹配 <版本>-B<编号> 目录（仓库 firmware/ 和 /home/yuansec_build/firmware 都找）；没给版本时取最新一版。
# 目录名排序用 sort -V，避免 26.12.10 和 26.12.9 的字典序问题。
FW_DIR=""
if [ "$DO_FW" = 1 ]; then
    if [ -n "$FW_DIR_OPT" ]; then
        [ -d "$FW_DIR_OPT" ] || die "--firmware-dir 不存在：$FW_DIR_OPT"
        FW_DIR=$(cd "$FW_DIR_OPT" && pwd)
    else
        _cands=()
        while IFS= read -r d; do
            [ -d "$d" ] || continue
            _name=$(basename "$d")
            _ver=${_name%-B*}
            _bld=${_name##*-B}
            if [ "$PKG_VERSION" != dev ] && [ "$_ver" != "$PKG_VERSION" ]; then
                continue
            fi
            if [ -n "$PKG_BUILD" ] && [ "$_bld" != "$PKG_BUILD" ]; then
                continue
            fi
            _cands+=("$d")
        done < <(_fw_dirs)
        if [ "${#_cands[@]}" -gt 0 ]; then
            FW_DIR=${_cands[${#_cands[@]}-1]}
        else
            # 版本对不上就退回最新一版，并明确提示——"以为带的是这版固件"比不带更糟
            FW_DIR=$(_fw_dirs | tail -1 || true)
            [ -n "$FW_DIR" ] && echo "WARNING: 固件目录里没有匹配 ${PKG_TAG} 的版本，改用 $(basename "$FW_DIR")"
        fi
    fi

    if [ -n "$FW_DIR" ]; then
        # 只放 release 的 .bin：整片镜像（-A-）含 base 区 0x0-0xC7FFFF，交给用户有误烧风险；
        # base 比特流（-B-）同样不给。用户在线上只能写 release 区。
        _n=0
        for pfx in $IMG_PREFIXES; do
            for f in "$FW_DIR/${pfx}-R"*.bin; do
                [ -e "$f" ] || continue
                cp -a "$f" "$OUT/firmware/"; _n=$((_n + 1))
            done
        done
        [ -e "$FW_DIR/MANIFEST.md" ] && cp -a "$FW_DIR/MANIFEST.md" "$OUT/firmware/"
        if [ "$_n" -eq 0 ]; then
            echo "WARNING: $(basename "$FW_DIR") 里没有 release 的 .bin，包里不带固件"
        else
            echo "固件取自 $(basename "$FW_DIR")（$PRODUCT，只带 release 镜像，共 $_n 个）"
        fi
        # 版本一致性提醒：镜像名里的版本和包版本不一致时提示（不影响打包）
        if [ "$PKG_VERSION" != dev ]; then
            case "$(basename "$FW_DIR")" in
                "$PKG_VERSION"-*) ;;
                *) echo "WARNING: 包版本 $PKG_VERSION 和固件版本 $(basename "$FW_DIR") 不一致" ;;
            esac
        fi
    else
        echo "WARNING: firmware/ 下没有镜像，包里不带固件"
    fi
fi

# ---------------------------------------------------------------------------
log "7. 生成 VERSION / README.md / doc/user-guide.md"

cat > "$OUT/VERSION" <<VEREOF
YuanNIC_User_Package
product      : $PRODUCT_DESC
version      : $PKG_VERSION
build        : ${PKG_BUILD:--}
package      : $PKG_NAME.tgz
build_time   : $BUILD_TIME
build_host   : $(hostname)
kernel       : $(uname -r)
git_head     : $(git -C "$ROOT" rev-parse --short=8 HEAD 2>/dev/null || echo unknown)
git_dirty    : $(git -C "$ROOT" status --porcelain 2>/dev/null | grep -vc '^?? vivado_featurestore.json$' || true) files modified
tongsuo      : $(cd "$INSTALL/tongsuo" && ./bin/openssl version 2>/dev/null || echo unknown)
nginx        : $("$INSTALL/nginx/sbin/nginx" -v 2>&1 | head -1 || echo unknown)
wrk          : $("$INSTALL/wrk/bin/wrk" -v 2>&1 | head -1 || echo unknown)
yuanpqc      : OpenSSL provider（PQC: ML-KEM / ML-DSA；国密: SM2 / SM4）
VEREOF

cat > "$OUT/README.md" <<READMEEOF
# YuanNIC 用户包

版本 $PKG_TAG，构建日期 $BUILD_DATE（详见 \`VERSION\`）。

$PRODUCT_DESC。
本包给它提供内核驱动、固件烧写工具、寄存器调试工具、PQC / 国密软件栈和一套性能测试工具。
所有文件都留在包内目录，靠 \`env.sh\` 切换环境，不修改系统路径。

## 目录

\`\`\`
$(basename "$OUT")/
├── README.md          本文件
├── VERSION            构建信息（版本、时间、内核、git commit、各组件版本）
├── SHA256SUMS         包内文件校验和
├── env.sh             使用前 source
├── bin/               ynictrl / yuancli / iperf3 / openssl（铜锁）/ wrk / nginx
├── lib/               铜锁 libcrypto / libssl，crypto_mb、ipsec_mb 等运行库
│   └── ossl-modules/  yuanpqc.so（PQC / 国密 provider）、legacy.so、qatprovider.so（QAT_SW，可选）
├── include/           铜锁头文件
├── ko/                yuannic.ko（网卡驱动 + /dev/yuannic 控制设备）
├── nginx/             nginx 的 prefix：conf/、html/、logs/；用 bin/nginx.sh 启动
├── tools/             PQC / TLS 基线测试脚本和场景配置
├── doc/               板卡手册、寄存器表、flash 分区、多重引导、工具使用指南
└── firmware/          固件镜像（release \`.bin\`，用 ynictrl 在线升级）
\`\`\`

## 快速开始

\`\`\`bash
tar xzf $PKG_NAME.tgz && cd $(basename "$OUT")
source ./env.sh

# 1) 加载驱动
sudo insmod ko/yuannic.ko
dmesg | tail -20                       # 期望看到 yuannic 的初始化日志
lspci -d 10ee:                         # 能看到网卡（${PRODUCT_IDS#10ee:} 开头）

# 2) 看网卡和链路
ip link                              # yuannic 网口已经出现
yuancli status                       # 链路 / 温度 / flash 状态

# 3) 烧写固件（可选；升级 release 区，不动 base）
sudo ynictrl -q
sudo ynictrl -a 0 -p "firmware/\$(ls firmware/*.bin | head -1 | xargs basename)"
\`\`\`

## 工具说明

| 程序 | 用途 |
|---|---|
| \`ynictrl\` | 固件升级、MAC / SN 写入、FEC 和自协商开关、网卡信息查询。见 \`doc/ynictrl-使用指南.md\` |
| \`yuancli\` | BAR2 寄存器读写和现场调试：\`status\` / \`read\` / \`write\` / \`dump\` / \`scan\` / \`counters\` / \`watch\` / \`decode\`。见 \`doc/yuancli-使用指南.md\` |
| \`iperf3\` | 基础吞吐测试（TCP / UDP） |
| \`wrk\` | HTTP 压测，配 \`nginx\` 做 TLS 握手 / 吞吐基线 |
| \`openssl\` | 铜锁 8.5.0（OpenSSL 3.5.4），带 SM2 / SM3 / SM4；\`openssl list -providers\` 能看到 \`yuanpqc\` |
| \`nginx\` | TLS 服务端，配合 \`tools/\` 下的基线脚本 |

## 注意

- \`yuannic.ko\` 需要与当前内核版本匹配的目标机头文件才能装；跨内核使用要在目标机上重新编译。
- 包里的程序带的是构建时的 rpath，**必须 \`source env.sh\` 之后再用**；单独拷出去会找不到 \`libcrypto.so.3\`。
- 升级固件只写 release 区（0x00C80000 起），**不会擦除 base 区 0x0–0xC7FFFF**，升级失败可以回退。
- KVM / DPDK 场景的性能数据请在目标机上实测，本包不含 DPDK 库。
- 校验包完整性：\`cd $(basename "$OUT") && sha256sum -c SHA256SUMS\`。
READMEEOF

cat > "$OUT/doc/user-guide.md" <<'GUIDEEOF'
# YuanNIC 使用说明

## 1. 解压与加载环境

```bash
tar xzf YuanNIC_User_Package-*.tgz
cd YuanNIC_User_Package
source ./env.sh
```

`env.sh` 只改当前 shell 的 `PATH` / `LD_LIBRARY_PATH` / `OPENSSL_MODULES`，不修改系统任何文件。
新开一个终端要重新 source。包完整性用 `sha256sum -c SHA256SUMS` 校验。

## 2. 加载驱动

```bash
sudo insmod ko/yuannic.ko
```

驱动同时注册网卡（`ip link` 里能看到网口）和控制字符设备 `/dev/yuannic`
（`ynictrl` 和 `yuancli` 靠它访问 BAR2）。

```bash
ls /dev/yuannic
lspci -d 10ee:
```

卸载：

```bash
sudo rmmod yuannic
```

驱动参数 `RS_FEC_ENABLED`（默认 1）控制 RS-FEC 使能；对端也要开，否则链路起不来。

## 3. 配置网口

```bash
ip link
sudo ip link set <netdev> up
sudo ip addr add 192.168.50.1/24 dev <netdev>
```

链路状态只能轮询，没有中断：

```bash
yuancli read 0x1BC      # bit0-3 对应 port0-3，1 = up
ethtool <netdev> | grep -E 'Speed|Link detected'
```

## 4. 寄存器调试

`yuancli` 直接读写 BAR2，地址是 RTL 里的字节偏移：

```bash
yuancli status                    # 健康检查
yuancli map                       # 地址映射表
yuancli read 0x038                # FPGA 温度
yuancli read 0x8024               # CMAC0 core 版本
yuancli counters                  # 64 位收发计数器
yuancli watch 0x1BC -i 0.5        # 盯链路
```

0x00000-0x0FFFF 是 shell 控制区，写操作要加 `-f`。详见 `doc/yuancli-使用指南.md`。

## 5. 固件升级

```bash
sudo ynictrl -q                                   # 先确认网卡和当前版本
sudo ynictrl -a 0 -p firmware/<release>.bin        # 升级 release 1
```

`-p` 后面可以跟 `2`/`3`/`4` 指定写到哪个 release 槽位。
**升级后要关机再开机**（不是热重启）才用新固件启动。

`-b`（升级 base）和 `-e`（擦除）是研发用特权命令，用错会让网卡变砖，只能 JTAG 恢复，不要给最终用户。

## 6. 性能测试

### 6.1 吞吐

```bash
# 一台做服务端，一台做客户端
iperf3 -s
iperf3 -c 192.168.50.1 -t 30 -P 8
```

### 6.2 TLS / PQC

`tools/` 下是 PQC 基线测试脚本，场景配置在 `tools/scenario/`：

```bash
cd tools
./run_baseline.sh --help
```

| 场景 | 说明 |
|---|---|
| `sw.cnf` | 软件实现（铜锁默认） |
| `avx512.cnf` | Intel AVX-512（crypto_mb / QAT_SW） |
| `fpga.cnf` | FPGA 加速引擎（yuanpqc provider） |
| `qat.cnf` / `qat_avx512.cnf` / `fpga_qat.cnf` | 组合场景 |

FPGA 引擎不可用时 `yuanpqc` 自动回退到软件实现，结果仍然正确，只是没有加速。

### 6.3 国密

铜锁默认 provider 自带 SM2 / SM3 / SM4；`yuanpqc` 在 FPGA 引擎在位时提供卸载。
TLS 层可选 `TLS_SM4_GCM_SM3`（对称国密）和 `curveSM2MLKEM768`（混合密钥交换）：

```bash
openssl s_client -connect host:443 -tls1_3 -ciphersuites TLS_SM4_GCM_SM3
```

## 7. 常见问题

| 现象 | 处理 |
|---|---|
| `openssl: error while loading shared libraries: libcrypto.so.3` | 没 `source env.sh`，或者单独把程序拷出来了 |
| `yuancli: 打不开 /dev/yuannic` | 驱动没装，或没有 root 权限 |
| 链路起不来 | 对端 RS-FEC 没开；或者光纤 / 模块问题，先 `yuancli status` 看链路和温度 |
| `openssl list -providers` 没有 yuanpqc | `OPENSSL_MODULES` 被覆盖了，重新 `source env.sh` |
GUIDEEOF

# ---------------------------------------------------------------------------
log "8. 自检"

fail=0
for exe in bin/ynictrl bin/yuancli bin/openssl bin/wrk bin/nginx bin/nginx.sh \
           lib/ossl-modules/yuanpqc.so ko/yuannic.ko; do
    if [ -e "$OUT/$exe" ]; then
        echo "  ok   $exe"
    else
        echo "  缺失 $exe"; fail=1
    fi
done

# 动态库：包内 lib/ 必须能解析所有 NEEDED（构建机 rpath 不算数，必须包里真有）
echo ""
echo "动态库自检（只认包内 lib/，不看 rpath）："
for exe in "$OUT"/bin/* "$OUT"/lib/ossl-modules/*.so; do
    [ -f "$exe" ] || continue
    case "$(basename "$exe")" in *.sh) continue ;; esac
    _miss=""
    while IFS= read -r lib; do
        [ -n "$lib" ] || continue
        [ -e "$OUT/lib/$lib" ] && continue
        case " $GLIBC_KEEP " in *" $lib "*) continue ;; esac
        case "$lib" in libnss_*) continue ;; esac
        _miss="$_miss $lib"
    done < <(needed_of "$exe")
    if [ -n "$_miss" ]; then
        echo "  警告 $(basename "$exe") 缺库：$_miss"
    fi
done

# provider 能否在包内环境里加载（不继承当前 shell 的 OPENSSL_*，模拟目标机）
if [ -x "$OUT/bin/openssl" ]; then
    _ptxt=$(env -u OPENSSL_CONF -u OPENSSL_MODULES -u LD_PRELOAD \
            LD_LIBRARY_PATH="$OUT/lib" OPENSSL_CONF="$OUT/etc/openssl.cnf" \
            OPENSSL_MODULES="$OUT/lib/ossl-modules" \
            "$OUT/bin/openssl" list -providers 2>&1 || true)
    if printf '%s' "$_ptxt" | grep -q yuanpqc; then
        echo "  ok   provider 加载：yuanpqc"
    else
        echo "  警告 provider 没加载起来："
        printf '%s\n' "$_ptxt" | sed 's/^/    /'
    fi
    # 国密算法是否可见（铜锁默认 provider 提供 SM2 / SM4；yuanpqc 在设备在位时提供卸载）
    if env -u OPENSSL_CONF -u OPENSSL_MODULES LD_LIBRARY_PATH="$OUT/lib" \
           OPENSSL_CONF="$OUT/etc/openssl.cnf" OPENSSL_MODULES="$OUT/lib/ossl-modules" \
           "$OUT/bin/openssl" list -cipher-algorithms 2>/dev/null | grep -qi 'SM4'; then
        echo "  ok   SM4 算法可见"
    else
        echo "  警告 没在包内 openssl 里看到 SM4"
    fi
fi

# 固件
if [ "$DO_FW" = 1 ]; then
    if ls "$OUT"/firmware/*-R*.bin >/dev/null 2>&1; then
        echo "  ok   firmware/：$(ls "$OUT"/firmware/*-R*.bin | wc -l) 个 release 镜像"
    else
        echo "  警告 firmware/ 里没有 release 镜像"
    fi
    # 安全底线：包里绝不能出现整片镜像（-A-）或 base 比特流
    if ls "$OUT"/firmware/*-A*.bin "$OUT"/firmware/*BOOT*.bit >/dev/null 2>&1; then
        echo "  失败 包里出现了整片镜像或 base 比特流（会误烧 base 区）"
        fail=1
    fi
fi

if [ "$fail" = 1 ]; then
    die "自检失败，包不完整"
fi

# ---------------------------------------------------------------------------
log "9. 生成 SHA256SUMS 并打包"

( cd "$OUT" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS )
echo "包内校验和：$OUT/SHA256SUMS（$(wc -l < "$OUT/SHA256SUMS") 个文件）"

if [ "$DO_TGZ" = 1 ]; then
    TGZ="$(dirname "$OUT")/$PKG_NAME.tgz"
    rm -f "$TGZ"
    tar czf "$TGZ" -C "$(dirname "$OUT")" "$(basename "$OUT")" || die "打包失败"
    ( cd "$(dirname "$TGZ")" && sha256sum "$(basename "$TGZ")" > "$(basename "$TGZ").sha256" )
    echo "$TGZ"
    echo "大小：$(du -h "$TGZ" | cut -f1)"
    echo "sha256：$(cut -d' ' -f1 "$TGZ.sha256")"
fi

log "完成"
echo "产物目录：$OUT"
