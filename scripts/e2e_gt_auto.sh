#!/bin/sh
# gt-auto × fbsdk × fcounter 全链路自动化验收
#
# 阶段一（单市场回归）：沪 / 深各起一个 counter-app 进程（嵌套节单节配置），
#                       各跑本市场用例——单市场部署形态的回归保障；
# 阶段二（双市场）：    单 counter-app 进程 + 两根网关线程同时接 SSE/SZSE，
#                       沪深用例先后打同一活进程——账本统一、按市场路由的验收。
#
# 拓扑：
#   gt-auto fbsdk 模拟器(真实 Go SDK, cgo) --> fcounter ingress
#   fcounter counter-gw-sse/szse ---------> gt-auto 交易所侧（会话自动应答）
#
# 用例（本仓 e2e/gtauto/ 维护——柜台的发布验收标准，2026-10 自 fcounter 仓迁入）：
#   沪：SDK 发单 -> 交易所收单校验 -> 交易所回受理确认+成交 -> SDK 逐字段校验；撤单拒绝
#   深：同构（SZSE 二进制协议，字段映射独立）
#
# 前置：本仓与 ../fcounter、../fbsdk 同级检出；gt-auto 二进制三选一（见下）；
#       Rust + Go 工具链；私有仓 git 凭证（fcounter 构建经 git tag 拉取 fcp / fbsdk）。
# gt-auto 二进制来源三选一（优先级从高到低，脚本自动择一）：
#   GT_AUTO_BIN   显式指定的预编译二进制
#   GT_AUTO_DIR   gt-auto 检出（默认 ../gt-auto），现场构建
#   PATH          已安装的 gt-auto-fcounter（scripts/install_gt_auto.sh 安装）
# 环境变量：FCOUNTER_DIR / FBSDK_DIR / GT_AUTO_DIR / GT_AUTO_BIN（见上）、
#           E2E_KEEP=1 保留临时工作目录（失败排查/CI 上传报告用）。
set -eu
cd "$(dirname "$0")/.."

FCOUNTER_DIR=${FCOUNTER_DIR:-../fcounter}
FBSDK_DIR=${FBSDK_DIR:-../fbsdk}
GT_AUTO_DIR_SET=${GT_AUTO_DIR+set}
GT_AUTO_DIR=${GT_AUTO_DIR:-../gt-auto}
GT_AUTO_BIN=${GT_AUTO_BIN:-}
# 统一解析为绝对路径：后续子壳会 cd 进各仓，相对路径会从错误基准解析；
# 缺失检出在此 fail-fast 并给出可操作的提示
for d in "$FCOUNTER_DIR" "$FBSDK_DIR"; do
    [ -d "$d" ] || { echo "缺少同级检出：${d}（可用 FCOUNTER_DIR / FBSDK_DIR 覆盖）" >&2; exit 1; }
done
FCOUNTER_DIR=$(cd "$FCOUNTER_DIR" && pwd)
FBSDK_DIR=$(cd "$FBSDK_DIR" && pwd)

if [ -n "$GT_AUTO_BIN" ]; then
    :  # 显式指定，直接使用
elif [ -d "$GT_AUTO_DIR" ]; then
    BUILD_GT_AUTO=1
    GT_AUTO_DIR=$(cd "$GT_AUTO_DIR" && pwd)
elif [ -n "$GT_AUTO_DIR_SET" ]; then
    echo "GT_AUTO_DIR 指定的检出不存在：$GT_AUTO_DIR" >&2; exit 1
else
    GT_AUTO_BIN=$(command -v gt-auto-fcounter 2>/dev/null || true)
    [ -n "$GT_AUTO_BIN" ] || { echo "找不到 gt-auto：无同级检出（默认 ${GT_AUTO_DIR}，可用 GT_AUTO_DIR 覆盖），PATH 中也无 gt-auto-fcounter——先 scripts/install_gt_auto.sh 安装，或以 GT_AUTO_BIN 指定二进制" >&2; exit 1; }
fi

E2E_DIR=$PWD  # 用例由本仓维护（e2e/gtauto/）；子壳 cd 后 PWD 会变
WORK=$(mktemp -d /tmp/fcounter-gtauto.XXXXXX)
trap 'kill ${APP_PID:-0} 2>/dev/null || true; [ -n "${E2E_KEEP:-}" ] || rm -rf "$WORK"' EXIT

echo "=== 1/4 构建 fcounter-app ==="
(cd "$FCOUNTER_DIR" && cargo build --release -p counter-app)

echo "=== 2/4 构建 fbsdk-ffi cdylib ==="
(cd "$FBSDK_DIR" && cargo build -p fbsdk-ffi --release)

# 陈旧 install_name 守卫（仅 macOS；Linux 的 ELF NEEDED 用 SONAME 不受影响）：
# cdylib 把构建时的绝对路径烘焙进 install_name，检出目录若在构建后移动过，
# cargo 缓存产物仍指向旧路径，cgo 链接出的二进制运行期 dyld 必炸且报错点
# 离病因极远——对拍后强制重链。
DYLIB="$FBSDK_DIR/target/release/libfbsdk_ffi.dylib"
if [ "$(uname)" = "Darwin" ] && [ -f "$DYLIB" ]; then
    INSTALL_NAME=$(otool -D "$DYLIB" 2>/dev/null | sed -n '2p')
    case "$INSTALL_NAME" in
        "$FBSDK_DIR"/target/release/deps/*) ;;  # 指向本检出，正常
        "")
        ;;
        *)
            echo "cdylib install_name 指向旧检出路径（${INSTALL_NAME}），强制重链"
            (cd "$FBSDK_DIR" && cargo clean -p fbsdk-ffi --release && cargo build -p fbsdk-ffi --release)
            ;;
    esac
fi

if [ -n "${BUILD_GT_AUTO:-}" ]; then
    echo "=== 3/4 构建 gt-auto（-tags fbsdk，检出：${GT_AUTO_DIR}）==="
    # cgo 链接需 fbsdk-ffi cdylib 的路径（模块缓存内不含 Rust 产物）。
    # -rpath 随检出路径进入链接输入：检出搬过位置时 go 构建缓存必然失效重链，
    # 否则陈旧二进制会一直引用旧 install_name（go 缓存不感知 dylib 变化）。
    (cd "$GT_AUTO_DIR" && CGO_ENABLED=1 \
        CGO_LDFLAGS="-L$FBSDK_DIR/target/release -Wl,-rpath,$FBSDK_DIR/target/release" \
        go build -tags fbsdk -o bin/gt-auto-fcounter ./cmd/gt-auto)
    GT_AUTO_BIN="$GT_AUTO_DIR/bin/gt-auto-fcounter"
else
    echo "=== 3/4 使用预编译 gt-auto：${GT_AUTO_BIN}（跳过构建）==="
fi

# start_counter <tag> <conf 文件>：后台拉起并等待就绪；日志按 tag 分文件（互不覆盖）
start_counter() {
    tag=$1
    "$FCOUNTER_DIR/target/release/counter-app" --config "$2" \
        >"$WORK/counter-$tag.out" 2>"$WORK/counter-$tag.err" &
    APP_PID=$!
    for _ in $(seq 1 50); do
        grep -q "M4 启动" "$WORK/counter-$tag.out" 2>/dev/null && return 0
        if ! kill -0 "$APP_PID" 2>/dev/null; then
            echo "counter 启动即退出（fail-fast），stderr 末尾：" >&2
            tail -n 5 "$WORK/counter-$tag.err" >&2
            return 1
        fi
        sleep 0.1
    done
    echo "counter 5s 内未就绪" >&2
    return 1
}

# stop_counter <tag>：SIGTERM 优雅停机，以「走到运行总结」为准断言。
# 超时未退出即判失败并强杀——不用 KILL 兜底掩盖停机挂死。单市场配置曾因 core 等不到
# 未配置市场的排空旗而挂死，正是被旧的「TERM → 2s → KILL」掩盖的。
stop_counter() {
    kill "$APP_PID" 2>/dev/null || true
    i=0
    while kill -0 "$APP_PID" 2>/dev/null && [ "$i" -lt 100 ]; do
        sleep 0.1
        i=$((i + 1))
    done
    if kill -0 "$APP_PID" 2>/dev/null; then
        kill -9 "$APP_PID" 2>/dev/null || true
        wait "$APP_PID" 2>/dev/null || true
        echo "counter[$1] SIGTERM 后 10s 未退出（停机挂死），已强杀" >&2
        return 1
    fi
    wait "$APP_PID" 2>/dev/null || true
    if ! grep -q "M4 运行总结" "$WORK/counter-$1.err" 2>/dev/null; then
        echo "counter[$1] 已退出但未走到运行总结，不是优雅停机" >&2
        return 1
    fi
}

# run_gt <toml> <case csv> <报告名>：对活进程执行一套用例
run_gt() {
    "$GT_AUTO_BIN" \
        --casePath "$E2E_DIR/e2e/gtauto/$2" \
        --config   "$E2E_DIR/e2e/gtauto/$1" \
        --report   "$WORK/$3"
}

# run_market <tag> <exch> <gt 端口>：单市场回归（阶段一）
run_market() {
    tag=$1; exch=$2; gt_port=$3
    echo "--- [$tag] 单市场回归（gw=${exch}，独立进程）---"
    # 标的与资金对齐 fin-test-dataset/stock：沪 600000 浦发（ACC001 1000 万）、
    # 深 300750 宁德（ACC002 500 万）
    case $exch in
        szse) SECURITY=300750; INIT_CASH=50000000000;  GW_ACCOUNT=ACC002; BINDING="1:2:ACC002" ;;
        *)    SECURITY=600000; INIT_CASH=100000000000; GW_ACCOUNT=ACC001; BINDING="1:1:ACC001" ;;
    esac
    cat > "$WORK/counter-$tag.conf" <<CFG
[app]
duration_ms = 0
[ingress]
bind = 127.0.0.1:19401
bindings = $BINDING
[gw.$exch]
addr = 127.0.0.1:$gt_port
account = $GW_ACCOUNT
biz_pbu = 00001
heart_bt_int = 30
[core]
initial_cash = $INIT_CASH
securities = $SECURITY:100:100:9999999999:1:0
[wal]
path = $WORK/counter-$tag.wal
CFG

    start_counter "$tag" "$WORK/counter-$tag.conf" || return 1
    RC=0
    case $exch in
        szse) run_gt gw-auto-fcounter-szse.toml fcounter_szse_test_case.csv "report-$tag.json" || RC=$? ;;
        *)    run_gt gw-auto-fcounter.toml      fcounter_test_case.csv     "report-$tag.json" || RC=$? ;;
    esac
    stop_counter "$tag" || RC=1

    if [ "$RC" != "0" ]; then
        echo "[$tag] 失败；柜台日志：$WORK/counter-$tag.err；报告：$WORK/report-$tag.json" >&2
        return 1
    fi
    echo "[$tag] 验收通过"
}

# run_dual：双市场（阶段二）——单进程 + 两根网关线程，沪深用例合并为单轮执行。
# 注意：必须单轮——gt-auto 两轮之间 tgw 监听重启会让柜台网关断线，in-flight
# 申报会随断线丢失（重连后的交易所同步是 README 明示的未实现缺口）。
run_dual() {
    echo "--- [dual] 双市场（单进程 + gw-sse/gw-szse）---"
    cat > "$WORK/counter-dual.conf" <<CFG
[app]
duration_ms = 0
[ingress]
bind = 127.0.0.1:19401
bindings = 1:1:ACC001,2:2:ACC002
[gw.sse]
addr = 127.0.0.1:19301
account = ACC001
biz_pbu = 00001
heart_bt_int = 30
[gw.szse]
addr = 127.0.0.1:19302
account = ACC002
biz_pbu = 00001
heart_bt_int = 30
[core]
initial_cash = 150000000000
securities = 600000:100:100:9999999999:1:0,300750:100:100:9999999999:1:0
[wal]
path = $WORK/counter-dual.wal
CFG

    start_counter dual "$WORK/counter-dual.conf" || return 1
    RC=0
    run_gt gw-auto-fcounter-dual.toml fcounter_dual_test_case.csv "report-dual.json" || RC=1
    stop_counter dual || RC=1

    if [ "$RC" != "0" ]; then
        echo "[dual] 失败；柜台日志：$WORK/counter-dual.err；报告：$WORK/report-dual.json" >&2
        return 1
    fi
    echo "[dual] 验收通过（单进程沪深同时在线，4 用例单轮交错执行）"
}

echo "=== 4/4 验收（阶段一单市场回归 + 阶段二双市场）==="
TOTAL=0
run_market sse  sse  19301 || TOTAL=1
run_market szse szse 19302 || TOTAL=1
run_dual || TOTAL=1

if [ "$TOTAL" = "0" ]; then
    echo "GT-AUTO 全链路验收（单市场回归 + 双市场）：PASS"
else
    echo "GT-AUTO 全链路验收：FAIL" >&2
fi
exit "$TOTAL"
