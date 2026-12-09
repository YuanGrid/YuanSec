#!/usr/bin/env bash
# yuanpqc TLS 握手测试：nginx（服务端）和 openssl s_client（客户端）都经 openssl.cnf 加载 yuanpqc，
# 用 provider 的计数（stats_file）确认混合组里的 ML-KEM 确实经过 provider。
#
#   1. backend=simulator：X25519MLKEM768 / curveSM2MLKEM768（ECDSA P-256 证书）、X25519MLKEM768（ML-DSA-65 证书）
#      服务端每次握手 encaps 1 次，客户端每次 keygen + decaps 各 1 次；计数来自 nginx worker（fork 之后的子进程）
#   2. backend=device 但设备不存在：握手照常成功，服务端计数全部记在 fallback
#   3. 服务端不加载 yuanpqc（default_properties 仍是 ?provider=yuanpqc）：握手照常成功
#
# 用法：tests/handshake_check.sh（code/pqc 的 make check 会调用）
# 环境变量：PREFIX（默认 output/github/install）、TONGSUO、BUILDDIR（yuanpqc.so 所在目录，默认 output/pqc）、N（每项握手次数，默认 20）、PORT（默认 18543）
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../../.." && pwd)
PREFIX=${PREFIX:-$REPO/output/github/install}
TONGSUO=${TONGSUO:-$PREFIX/tongsuo}
BUILDDIR=${BUILDDIR:-$REPO/output/pqc}
OPENSSL=$TONGSUO/bin/openssl
NGINX=$PREFIX/nginx/sbin/nginx
MODULE=$BUILDDIR/yuanpqc.so
N=${N:-20}
PORT=${PORT:-18543}

for f in "$OPENSSL" "$NGINX" "$MODULE"; do
    [ -x "$f" ] || [ -f "$f" ] || { echo "缺少 $f（先在 code/github 和 code/pqc 运行 make）" >&2; exit 2; }
done
if ss -ltn | grep -qE "127.0.0.1:($PORT|$((PORT + 1))) "; then
    echo "端口 $PORT-$((PORT + 1)) 被占用，用 PORT=... 换一个" >&2
    exit 2
fi

T=$(mktemp -d /tmp/yuanpqc_handshake.XXXXXX)
FAILED=0
NGINX_PID=""

cleanup() {
    stop_server
    rm -rf "$T"
}
trap cleanup EXIT

fail() {
    echo "FAIL $*"
    FAILED=1
}

# write_conf <文件> <模式> <stats 文件>；模式：simulator | missing（设备不存在）| none（不加载 yuanpqc）
write_conf() {
    local file=$1 mode=$2 stats=$3
    {
        echo "openssl_conf = openssl_init"
        echo "[openssl_init]"
        echo "providers = provider_sect"
        echo "alg_section = algorithm_sect"
        echo "[provider_sect]"
        [ "$mode" != none ] && echo "yuanpqc = yuanpqc_sect"
        echo "default = default_sect"
        if [ "$mode" != none ]; then
            echo "[yuanpqc_sect]"
            echo "module = $MODULE"
            echo "activate = 1"
            if [ "$mode" = simulator ]; then
                echo "backend = simulator"
            else
                echo "backend = device"
                echo "device_path = $T/no_such_device"
            fi
            echo "stats_file = $stats"
        fi
        echo "[default_sect]"
        echo "activate = 1"
        echo "[algorithm_sect]"
        echo "default_properties = ?provider=yuanpqc"
    } > "$file"
}

make_certs() {
    local plain=$TONGSUO/ssl/openssl.cnf
    OPENSSL_CONF=$plain "$OPENSSL" req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
        -subj /CN=localhost -keyout "$T/ecdsa.key" -out "$T/ecdsa.pem" 2> /dev/null
    OPENSSL_CONF=$plain "$OPENSSL" req -x509 -newkey ML-DSA-65 -nodes -days 1 \
        -subj /CN=localhost -keyout "$T/mldsa.key" -out "$T/mldsa.pem" 2> /dev/null
}

# start_server <服务端 openssl.cnf>：2 个 worker；PORT 用 ECDSA 证书，PORT+1 用 ML-DSA-65 证书
start_server() {
    mkdir -p "$T/www" "$T/tmp"
    echo ok > "$T/www/index.html"
    cat > "$T/nginx.conf" <<EOF
user root;
worker_processes 2;
pid $T/nginx.pid;
error_log $T/nginx_error.log warn;
env OPENSSL_CONF;
events { worker_connections 256; }
http {
    access_log off;
    client_body_temp_path $T/tmp;
    ssl_protocols TLSv1.3;
    ssl_ecdh_curve X25519MLKEM768:curveSM2MLKEM768;
    ssl_session_cache off;
    ssl_session_tickets off;
    server {
        listen 127.0.0.1:$PORT ssl;
        ssl_certificate $T/ecdsa.pem;
        ssl_certificate_key $T/ecdsa.key;
        root $T/www;
    }
    server {
        listen 127.0.0.1:$((PORT + 1)) ssl;
        ssl_certificate $T/mldsa.pem;
        ssl_certificate_key $T/mldsa.key;
        root $T/www;
    }
}
EOF
    rm -f "$T/nginx.pid"
    OPENSSL_CONF=$1 "$NGINX" -c "$T/nginx.conf" 2> "$T/nginx_start.log" || {
        cat "$T/nginx_start.log"
        return 1
    }
    for _ in $(seq 50); do
        [ -s "$T/nginx.pid" ] && ss -ltn | grep -q "127.0.0.1:$PORT " && break
        sleep 0.1
    done
    NGINX_PID=$(cat "$T/nginx.pid")
}

# 优雅退出：worker 处理完退出时 provider teardown 写 stats_file
stop_server() {
    if [ -n "$NGINX_PID" ] && kill -0 "$NGINX_PID" 2> /dev/null; then
        kill -QUIT "$NGINX_PID"
        for _ in $(seq 100); do kill -0 "$NGINX_PID" 2> /dev/null || break; sleep 0.1; done
        kill -0 "$NGINX_PID" 2> /dev/null && kill -KILL "$NGINX_PID"
    fi
    NGINX_PID=""
}

# handshakes <组> <端口> <客户端 openssl.cnf>：做 N 次完整握手，返回成功协商出该组的次数
handshakes() {
    local group=$1 port=$2 conf=$3 ok=0 i
    for i in $(seq "$N"); do
        if OPENSSL_CONF=$conf "$OPENSSL" s_client -connect "127.0.0.1:$port" -tls1_3 -groups "$group" \
               -brief < /dev/null 2>&1 | grep -q "group: $group\$"; then
            ok=$((ok + 1))
        fi
    done
    echo "$ok"
}

# stat_sum <stats 文件> <字段>：所有进程的计数求和
stat_sum() {
    [ -f "$1" ] || { echo 0; return; }
    awk -v k="$2" '{ for (i = 1; i <= NF; i++) { split($i, a, "="); if (a[1] == k) s += a[2] } } END { print s + 0 }' "$1"
}

expect_eq() {   # expect_eq <说明> <实际> <期望>
    if [ "$2" -eq "$3" ]; then
        echo "  ok   $1 = $2"
    else
        fail "$1 = $2，期望 $3"
    fi
}

make_certs

echo "[1] 服务端、客户端都用 yuanpqc（backend=simulator），每项 $N 次握手"
write_conf "$T/server.cnf" simulator "$T/server_stats.txt"
write_conf "$T/client.cnf" simulator "$T/client_stats.txt"
start_server "$T/server.cnf"
total=0
for item in "X25519MLKEM768 $PORT ECDSA-P256" "curveSM2MLKEM768 $PORT ECDSA-P256" "X25519MLKEM768 $((PORT + 1)) ML-DSA-65"; do
    set -- $item
    got=$(handshakes "$1" "$2" "$T/client.cnf")
    expect_eq "$1 + $3 证书 握手成功" "$got" "$N"
    total=$((total + N))
done
master=$NGINX_PID
stop_server
expect_eq "服务端 encaps" "$(stat_sum "$T/server_stats.txt" encaps)" "$total"
expect_eq "服务端 keygen + decaps" "$(( $(stat_sum "$T/server_stats.txt" keygen) + $(stat_sum "$T/server_stats.txt" decaps) ))" 0
expect_eq "服务端 fallback + failure" "$(( $(stat_sum "$T/server_stats.txt" fallback) + $(stat_sum "$T/server_stats.txt" failure) ))" 0
expect_eq "客户端 keygen" "$(stat_sum "$T/client_stats.txt" keygen)" "$total"
expect_eq "客户端 decaps" "$(stat_sum "$T/client_stats.txt" decaps)" "$total"
if grep -q "^pid=$master " "$T/server_stats.txt" 2> /dev/null; then
    fail "nginx master 自己做了运算（应该只有 worker 做）"
else
    echo "  ok   计数来自 nginx worker：$(cut -d' ' -f1 "$T/server_stats.txt" | tr '\n' ' ')（master pid=$master）"
fi

echo "[2] 服务端 backend=device 但设备不存在：自动回退到默认 provider"
write_conf "$T/server_missing.cnf" missing "$T/missing_stats.txt"
start_server "$T/server_missing.cnf"
expect_eq "X25519MLKEM768 握手成功" "$(handshakes X25519MLKEM768 "$PORT" "$T/client.cnf")" "$N"
stop_server
expect_eq "服务端 fallback" "$(stat_sum "$T/missing_stats.txt" fallback)" "$N"
expect_eq "服务端 encaps（后端）" "$(stat_sum "$T/missing_stats.txt" encaps)" 0

echo "[3] 服务端不加载 yuanpqc（default_properties 仍是 ?provider=yuanpqc）"
write_conf "$T/server_none.cnf" none ""
start_server "$T/server_none.cnf"
expect_eq "X25519MLKEM768 握手成功" "$(handshakes X25519MLKEM768 "$PORT" "$T/client.cnf")" "$N"
expect_eq "curveSM2MLKEM768 握手成功" "$(handshakes curveSM2MLKEM768 "$PORT" "$T/client.cnf")" "$N"
stop_server

if [ $FAILED -eq 0 ]; then
    echo "PASS"
else
    echo "FAIL"
    [ -s "$T/nginx_error.log" ] && tail -5 "$T/nginx_error.log"
fi
exit $FAILED
