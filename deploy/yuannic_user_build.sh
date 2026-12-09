#!/bin/bash
# YuanNIC-NM100-A 用户包构建：内核驱动 + ynictrl + yuancli + PQC provider
#                          + 铜锁 / nginx / wrk / IPsec MB / crypto_mb / QAT_SW
#                          + iperf3 + 手册 + PQC 基线测试脚本
# 最后打包成 YuanNIC_User_Package-<版本>-<YYYYMMDD>.tgz
#
# 产物全部收集到 YuanNIC_User_Package/，不向系统路径安装任何文件，靠 env.sh 切换运行环境：
#   YuanNIC_User_Package/bin/               ynictrl + yuancli + iperf3 + openssl(铜锁) + wrk + nginx
#   YuanNIC_User_Package/lib/               libcrypto / libssl（铜锁 3.5.4）+ 各 provider 依赖库
#   YuanNIC_User_Package/lib/ossl-modules/  yuanpqc.so（FPGA PQC）+ qatprovider.so（QAT_SW，可选）
#   YuanNIC_User_Package/include/           铜锁头文件（自己编程序时用）
#   YuanNIC_User_Package/ko/                yuannic.ko
#   YuanNIC_User_Package/nginx/             nginx 的 prefix（conf / html / logs），bin/nginx.sh 启动时指向这里
#   YuanNIC_User_Package/tools/             基线测试脚本、iperf3 跑流脚本
#   YuanNIC_User_Package/doc/               手册、寄存器表、烧写和多重引导文档
#   YuanNIC_User_Package/firmware/          最新一版烧写镜像（.bin，见 firmware/<版本>/MANIFEST.md）
#   YuanNIC_User_Package/env.sh             使用前 source
#
# 用法：
#   ./yuannic_user_build.sh --version 26.12.02 --build 0015
#   ./yuannic_user_build.sh                  # 不给版本时记为 dev
#   ./yuannic_user_build.sh --clean          # 清掉中间目录重新编
#   ./yuannic_user_build.sh --no-tgz         # 只生成目录，不打包
#   ./yuannic_user_build.sh --no-build       # 不编译，只用已有 output/github/install 打包
#
# 环境变量：
#   YUANNIC_VERSION / YUANNIC_BUILD   同 --version / --build（命令行优先）
#   YUANNIC_INSTALL                   第三方安装树（默认 output/github/install）
#   YUANNIC_PKG_OUT                   产物目录（默认 deploy/YuanNIC_User_Package）
#   YUANNIC_BUILD_WORK                编译中间目录（默认 /home/yuansec_build/yuannic_user_build）
#   JOBS                              并行度（默认 nproc）
#
# 注意：铜锁、nginx、wrk、QAT_SW 编出来带的是构建时的绝对 rpath（指向 output/github/install/tongsuo/lib），
# 包里不带这个路径。env.sh 设置 LD_LIBRARY_PATH 后，glibc 解析 DT_RUNPATH 之前会先查它，
# 所以包能正常工作；但把包里的程序单独拷出去用会找不到库。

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
DO_CLEAN=0
DO_TGZ=1
DO_BUILD=1

die() { echo "错误：$*" >&2; exit 1; }
log() { echo ""; echo "=== $* ==="; }

while [ $# -gt 0 ]; do
    case "$1" in
        --version) PKG_VERSION="$2"; shift 2 ;;
        --build)   PKG_BUILD="$2"; shift 2 ;;
        --clean)   DO_CLEAN=1; shift ;;
        --no-tgz)  DO_TGZ=0; shift ;;
        --no-build) DO_BUILD=0; shift ;;
        -h|--help) sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "不认识的参数 $1（--help 看用法）" ;;
    esac
done

PKG_VERSION="${PKG_VERSION#[Vv]}"
[ -n "$PKG_VERSION" ] || PKG_VERSION=dev
PKG_VERSION="${PKG_VERSION//\//-}"

BUILD_DATE=$(date '+%Y%m%d')
BUILD_TIME=$(date '+%Y-%m-%d %H:%M:%S')
PKG_BUILD_LABEL="${PKG_BUILD:+B$PKG_BUILD}"
PKG_TAG="V${PKG_VERSION}${PKG_BUILD_LABEL}"
PKG_NAME="YuanNIC_User_Package-${PKG_TAG}-${BUILD_DATE}"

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

if [ ! -d "$INSTALL/tongsuo/lib" ]; then
    if [ "$DO_BUILD" = 1 ]; then
        log "0b. 编译第三方组件（铜锁 / nginx / wrk / IPsec MB / crypto_mb / QAT_SW）"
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
log "1. 编译内核驱动和 ynictrl"

if [ "$DO_BUILD" = 1 ]; then
    make -C "$ROOT/code/kernel" clean >/dev/null 2>&1 || true
    make -C "$ROOT/code/kernel" -j"$JOBS" || die "yuannic.ko 编译失败"
    make -C "$ROOT/code/ynictrl" clean >/dev/null 2>&1 || true
    make -C "$ROOT/code/ynictrl" -j"$JOBS" || die "ynictrl 编译失败"
    make -C "$ROOT/code/pqc" PREFIX="$INSTALL" install || die "yuanpqc provider 编译失败"
fi

KO=$(find "$ROOT/code/kernel" -name 'yuannic.ko' -printf '%T@ %p\n' 2>/dev/null | sort -n | tail -1 | cut -d' ' -f2-)
YNICTRL="$ROOT/code/ynictrl/ynictrl"
YUANPQC="$INSTALL/yuanpqc/lib/ossl-modules/yuanpqc.so"

[ -n "$KO" ] || die "找不到 yuannic.ko，先编译（或去掉 --no-build）"
[ -x "$YNICTRL" ] || die "找不到 $YNICTRL，先编译（或去掉 --no-build）"

# ---------------------------------------------------------------------------
log "2. 收集产物到 $OUT"

[ "$DO_CLEAN" = 1 ] && rm -rf "$OUT"
rm -rf "$OUT"
mkdir -p "$OUT"/{bin,lib/ossl-modules,include,ko,tools,doc,firmware,etc}
mkdir -p "$OUT"/nginx/{conf,html,logs,fastcgi_temp,proxy_temp,scgi_temp,uwsgi_temp,client_body_temp}

# --- bin ---
install -D -m 755 "$YNICTRL"                 "$OUT/bin/ynictrl"
install -D -m 755 "$ROOT/deploy/yuancli"     "$OUT/bin/yuancli"
install -D -m 755 "$INSTALL/tongsuo/bin/openssl"  "$OUT/bin/openssl"
ln -sf openssl "$OUT/bin/tongsuo"
install -D -m 755 "$INSTALL/wrk/bin/wrk"     "$OUT/bin/wrk"
install -D -m 755 "$INSTALL/nginx/sbin/nginx" "$OUT/bin/nginx"
if [ -x /usr/bin/iperf3 ]; then
    install -D -m 755 /usr/bin/iperf3 "$OUT/bin/iperf3"
    # iperf3 连的是系统 libiperf.so.0，一起带上，免得目标机没装 iperf3 包
    for so in /lib/x86_64-linux-gnu/libiperf.so.0* /usr/lib/x86_64-linux-gnu/libiperf.so.0*; do
        [ -e "$so" ] && install -D -m 644 "$so" "$OUT/lib/$(basename "$so")"
    done
else
    echo "WARNING: 没找到 iperf3，用户包里不带 iperf3（sudo apt install iperf3 后重跑）"
fi

# --- lib（铜锁 + 组件运行库）---
cp -a "$INSTALL/tongsuo/lib/." "$OUT/lib/"
rm -rf "$OUT/lib/pkgconfig" "$OUT/lib/cmake" "$OUT/lib/engines-3"
install -D -m 755 "$YUANPQC" "$OUT/lib/ossl-modules/yuanpqc.so"
# QAT_SW 依赖 crypto_mb / ipsec_mb 的库，转储到 lib/（不是 ossl-modules）
for lib in "$INSTALL"/crypto_mb/lib/*.so* "$INSTALL"/ipsec_mb/lib/*.so*; do
    [ -e "$lib" ] && cp -a "$lib" "$OUT/lib/"
done
for mod in "$INSTALL"/qat_sw/lib/ossl-modules/*.so; do
    [ -e "$mod" ] && install -D -m 755 "$mod" "$OUT/lib/ossl-modules/$(basename "$mod")"
done

# --- include ---
cp -a "$INSTALL/tongsuo/include/openssl" "$OUT/include/"

# --- ko ---
install -D -m 644 "$KO" "$OUT/ko/$(basename "$KO")"

# --- nginx：只拿配置和 html，程序已经放进 bin/ ---
# 目录按 nginx 自己的布局放（conf/ html/ logs/），-p 指到包的 nginx/ 就能原样跑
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
# yuanpqc 只提供 PQC 算法（ML-KEM / ML-DSA），其它算法走铜锁默认 provider。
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

for f in board_manual.pdf register_reference.xlsx flash_partition.xlsx \
         multiboot_design.docx ibert测试指南.docx rate_control.docx product_whitepaper.docx; do
    [ -e "$ROOT/docs/$f" ] && cp -a "$ROOT/docs/$f" "$OUT/doc/"
done
[ -d "$ROOT/docs/image" ] && cp -a "$ROOT/docs/image" "$OUT/doc/"
cp -a "$ROOT/code/ynictrl/usage_guide.md" "$OUT/doc/ynictrl-使用指南.md"

# ---------------------------------------------------------------------------
log "5. 收集测试脚本"

for f in run_baseline.sh build_tools.sh compare_results.py report_results.py wrk_report.lua; do
    [ -e "$ROOT/test/pqc_baseline/$f" ] && install -D -m 755 "$ROOT/test/pqc_baseline/$f" "$OUT/tools/$f"
done
[ -d "$ROOT/test/pqc_baseline/scenario" ] && cp -a "$ROOT/test/pqc_baseline/scenario" "$OUT/tools/"
[ -d "$ROOT/test/pqc_baseline/patches" ]  && cp -a "$ROOT/test/pqc_baseline/patches"  "$OUT/tools/"

# ---------------------------------------------------------------------------
log "6. 收集固件镜像"

FW_DIR=$(ls -d "$ROOT"/firmware/*-B* 2>/dev/null | sort | tail -1)
if [ -n "$FW_DIR" ]; then
    # 只放 release 的 .bin：整片镜像（-A-）含 base 区 0x0-0xC7FFFF，交给用户有误烧风险；
    # base 比特流（-B-）同样不给。用户在线上只能写 release 区。
    for f in "$FW_DIR"/YN2X100GVU3PA-R*.bin "$FW_DIR"/MANIFEST.md; do
        [ -e "$f" ] && cp -a "$f" "$OUT/firmware/"
    done
    if ! ls "$OUT/firmware"/YN2X100GVU3PA-R*.bin >/dev/null 2>&1; then
        echo "WARNING: $(basename "$FW_DIR") 里没有 release 的 .bin，包里不带固件"
    fi
    echo "固件取自 $(basename "$FW_DIR")（只带 release 镜像）"
else
    echo "WARNING: firmware/ 下没有镜像，包里不带固件"
fi

# ---------------------------------------------------------------------------
log "7. 生成 VERSION / README.md / doc/user-guide.md"

cat > "$OUT/VERSION" <<VEREOF
YuanNIC_User_Package
product      : YuanNIC-NM100-A（YN2X100GVU3PA，VU3P 2x100G）
version      : $PKG_VERSION
build        : ${PKG_BUILD:--}
package      : $PKG_NAME.tgz
build_time   : $BUILD_TIME
build_host   : $(hostname)
kernel       : $(uname -r)
git_head     : $(git -C "$ROOT" rev-parse --short=8 HEAD 2>/dev/null || echo unknown)
git_dirty    : $(git -C "$ROOT" status --porcelain 2>/dev/null | wc -l) files modified
tongsuo      : $(cd "$INSTALL/tongsuo" && ./bin/openssl version 2>/dev/null || echo unknown)
nginx        : $("$INSTALL/nginx/sbin/nginx" -v 2>&1 | head -1 || echo unknown)
wrk          : $("$INSTALL/wrk/bin/wrk" -v 2>&1 | head -1 || echo unknown)
yuanpqc      : OpenSSL provider（ML-KEM / ML-DSA）
VEREOF

cat > "$OUT/README.md" <<READMEEOF
# YuanNIC-NM100-A 用户包

版本 $PKG_TAG，构建日期 $BUILD_DATE（详见 \`VERSION\`）。

YuanNIC-NM100-A 是苏州垣易科技有限公司（YuanGrid）的双口 100G FPGA 网卡（型号 \`YN2X100GVU3PA\`）。
本包给它提供内核驱动、固件烧写工具、寄存器调试工具、PQC / 国密软件栈和一套性能测试工具。
所有文件都留在包内目录，靠 \`env.sh\` 切换环境，不修改系统路径。

## 目录

\`\`\`
YuanNIC_User_Package/
├── README.md          本文件
├── VERSION            构建信息（版本、时间、内核、git commit、各组件版本）
├── env.sh             使用前 source
├── bin/               ynictrl / yuancli / iperf3 / openssl（铜锁）/ wrk / nginx
├── lib/               铜锁 libcrypto / libssl，crypto_mb、ipsec_mb 运行库
│   └── ossl-modules/  yuanpqc.so（FPGA PQC provider）、qatprovider.so（QAT_SW，可选）
├── include/           铜锁头文件
├── ko/                yuannic.ko（网卡驱动 + /dev/yuannic 控制设备）
├── nginx/             nginx 的 prefix：conf/、html/、logs/；用 bin/nginx.sh 启动
├── tools/             PQC / TLS 基线测试脚本和场景配置
├── doc/               板卡手册、寄存器表、flash 分区、多重引导、ynictrl 使用指南
└── firmware/          固件镜像（release \`.bin\`，用 ynictrl 在线升级）
\`\`\`

## 快速开始

\`\`\`bash
tar xzf $PKG_NAME.tgz && cd YuanNIC_User_Package
source ./env.sh

# 1) 加载驱动
sudo insmod ko/yuannic.ko
dmesg | tail -20                       # 期望看到 yuannic 的初始化日志
lspci -d 10ee: | grep -i "903f\\|913f"  # 能看到网卡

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
| \`yuancli\` | BAR2 寄存器读写和现场调试：\`status\` / \`read\` / \`write\` / \`dump\` / \`scan\` / \`counters\` / \`watch\` / \`decode\` |
| \`iperf3\` | 基础吞吐测试（TCP / UDP） |
| \`wrk\` | HTTP 压测，配 \`nginx\` 做 TLS 握手 / 吞吐基线 |
| \`openssl\` | 铜锁 8.5.0（OpenSSL 3.5.4），带 SM2 / SM3 / SM4；\`openssl list -providers\` 能看到 \`yuanpqc\` |
| \`nginx\` | TLS 服务端，配合 \`tools/\` 下的基线脚本 |

## 注意

- \`yuannic.ko\` 需要与当前内核版本匹配的目标机头文件才能装；跨内核使用要在目标机上重新编译。
- 包里的程序带的是构建时的 rpath，**必须 \`source env.sh\` 之后再用**；单独拷出去会找不到 \`libcrypto.so.3\`。
- 升级固件只写 release 区（0x00C80000 起），**不会擦除 base 区 0x0–0xC7FFFF**，升级失败可以回退。
- KVM / DPDK 场景的性能数据请在目标机上实测，本包不含 DPDK 库。
READMEEOF

cat > "$OUT/doc/user-guide.md" <<'GUIDEEOF'
# YuanNIC-NM100-A 使用说明

## 1. 解压与加载环境

```bash
tar xzf YuanNIC_User_Package-*.tgz
cd YuanNIC_User_Package
source ./env.sh
```

`env.sh` 只改当前 shell 的 `PATH` / `LD_LIBRARY_PATH` / `OPENSSL_MODULES`，不修改系统任何文件。
新开一个终端要重新 source。

## 2. 加载驱动

```bash
sudo insmod ko/yuannic.ko
```

驱动同时注册网卡（`ip link` 里能看到两个 100G 网口）和控制字符设备 `/dev/yuannic`
（`ynictrl` 和 `yuancli` 靠它访问 BAR2）。

```bash
ls /dev/yuannic
lspci -d 10ee: | grep -i 903f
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

0x00000-0x0FFFF 是 shell 控制区，写操作要加 `-f`。详见 `yuancli --help`。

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
GUIDEEOF

# ---------------------------------------------------------------------------
log "8. 自检"

fail=0
for exe in bin/ynictrl bin/yuancli bin/openssl bin/wrk bin/nginx "lib/ossl-modules/yuanpqc.so" ko/yuannic.ko; do
    if [ -e "$OUT/$exe" ]; then
        echo "  ok   $exe"
    else
        echo "  缺失 $exe"; fail=1
    fi
done

# 动态库能否解析（用包内 LD_LIBRARY_PATH）
for exe in bin/openssl bin/wrk bin/nginx; do
    [ -x "$OUT/$exe" ] || continue
    if LD_LIBRARY_PATH="$OUT/lib" ldd "$OUT/$exe" 2>&1 | grep -q "not found"; then
        echo "  警告 $exe 有未解析的动态库："
        LD_LIBRARY_PATH="$OUT/lib" ldd "$OUT/$exe" | grep "not found" | sed 's/^/    /'
    fi
done

if [ "$fail" = 1 ]; then
    die "自检失败，包不完整"
fi

# ---------------------------------------------------------------------------
if [ "$DO_TGZ" = 1 ]; then
    log "9. 打包"
    TGZ="$(dirname "$OUT")/$PKG_NAME.tgz"
    rm -f "$TGZ"
    tar czf "$TGZ" -C "$(dirname "$OUT")" "$(basename "$OUT")" || die "打包失败"
    echo "$TGZ"
    echo "大小：$(du -h "$TGZ" | cut -f1)"
fi

log "完成"
echo "产物目录：$OUT"
