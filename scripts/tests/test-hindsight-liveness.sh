#!/bin/bash
# ============================================
# hindsight-liveness 僵态自查自愈测试（issue #42 AC2）
# ============================================
# 事故判例（#42，2026-12-17）：Docker Desktop daemon 的 containerd meta.db 只读
# 拒写，hindsight 卡「marked for removal」僵态无人盯——本脚本验证看门狗的
# 检测/防抖/自愈/防误重建/冷却/恢复全路径。
#
# 本测试不碰真 Docker / 真 hindsight：PATH 前置 fake docker stub（只响应
# inspect 子命令，状态读 fixture；其余 exit 127 防误触真 daemon）；recreate
# 与 tg 助手用桩（调用记入日志供断言）。HOME 重定向到临时目录隔离状态文件。
# 可独立运行；全部通过退出 0，任一失败退出 1。
#
# 用法: bash scripts/tests/test-hindsight-liveness.sh
# ============================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
TARGET="$PROJECT_ROOT/scripts/hindsight-liveness.sh"

PASS=0
FAIL=0
TMPDIR_TEST="$(mktemp -d /tmp/noda-hindsight-liveness-test.XXXXXX)"
trap 'rm -rf "$TMPDIR_TEST"' EXIT

FIXTURE_FILE="${TMPDIR_TEST}/status.txt"   # 内容=inspect 应返回的状态；内容为 __ERROR__ 则 inspect 报错
FLIP_FILE="${TMPDIR_TEST}/flip-on"         # 在位=第 2 次起 inspect 恒回 running（Case 11 用）
INSPECT_LOG="${TMPDIR_TEST}/inspect.log"
RECREATE_LOG="${TMPDIR_TEST}/recreate.log"
TG_LOG="${TMPDIR_TEST}/tg.log"
RECREATE_RC_FILE="${TMPDIR_TEST}/recreate.rc"   # 桩退出码（可调）
HOME_TEST="${TMPDIR_TEST}/home"

mkdir -p "$HOME_TEST"

# fake docker stub——只允许 inspect，其余一律拒绝（防误触真 daemon）
# FLIP_FILE 在位时：第 2 次起的 inspect 恒回 running（模拟 rebuild/restart 后恢复，
# 供 Case 11 走「自愈成功闭环」分支；第 1 次 inspect 仍读 fixture 供触发判异常）
cat > "${TMPDIR_TEST}/docker" <<EOF
#!/bin/bash
# fake docker: 只允许 inspect（其余 exit 127 防误触真 daemon）
if [ "\$1" != "inspect" ]; then
    echo "fake docker: 拒绝未预期的调用: \$*" >&2
    exit 127
fi
echo "\$*" >> "${INSPECT_LOG}"
N=\$(cat "${TMPDIR_TEST}/inspect.count" 2>/dev/null || echo 0)
echo \$((N + 1)) > "${TMPDIR_TEST}/inspect.count"
if [ "\$(cat "${FIXTURE_FILE}")" = "__ERROR__" ]; then
    echo "Error: No such container: fake" >&2
    exit 1
fi
if [ -f "${FLIP_FILE}" ] && [ "\$N" -ge 1 ]; then
    echo "running"
else
    cat "${FIXTURE_FILE}"
fi
exit 0
EOF
chmod +x "${TMPDIR_TEST}/docker"

# fake hindsight-recreate.sh 桩——记录调用与动作参数
cat > "${TMPDIR_TEST}/recreate" <<EOF
#!/bin/bash
echo "\$(date '+%s') args=\$*" >> "${RECREATE_LOG}"
exit "\$(cat "${RECREATE_RC_FILE}" 2>/dev/null || echo 0)"
EOF
chmod +x "${TMPDIR_TEST}/recreate"

# fake tg-notify.sh 桩——记录消息文本
cat > "${TMPDIR_TEST}/tg" <<EOF
#!/bin/bash
echo "=== TG ===" >> "${TG_LOG}"
cat <<< "\$1" >> "${TG_LOG}"
exit 0
EOF
chmod +x "${TMPDIR_TEST}/tg"

# reset_case - 每个 case 前重置 fixture / 日志 / 状态目录
reset_case()
{
    echo "running" > "$FIXTURE_FILE"
    echo 0 > "$RECREATE_RC_FILE"
    rm -f "$FLIP_FILE"
    : > "$INSPECT_LOG"
    : > "$RECREATE_LOG"
    : > "$TG_LOG"
    rm -rf "$HOME_TEST"
    mkdir -p "$HOME_TEST"
}

# run_case - 以受控环境跑一轮看门狗（docker 桩走 HINDSIGHT_LIVENESS_DOCKER 钩子——
# 被测脚本自身前置系统 PATH，PATH 前置法抢不过真 docker）
run_case()
{
    HOME="$HOME_TEST" \
    HINDSIGHT_LIVENESS_CONTAINER="${FAKE_CONTAINER:-hindsight}" \
    HINDSIGHT_LIVENESS_THRESHOLD="${FAKE_THRESHOLD:-2}" \
    HINDSIGHT_LIVENESS_RECREATE="${TMPDIR_TEST}/recreate" \
    HINDSIGHT_LIVENESS_TG="${TMPDIR_TEST}/tg" \
    HINDSIGHT_LIVENESS_DOCKER="${TMPDIR_TEST}/docker" \
    HINDSIGHT_LIVENESS_NO_ACT="${FAKE_NO_ACT:-}" \
    HINDSIGHT_LIVENESS_NO_TG="${FAKE_NO_TG:-}" \
    HINDSIGHT_LIVENESS_VERIFY_WAIT=1 \
    HINDSIGHT_LIVENESS_HEALTH_URL="http://127.0.0.1:9/health" \
    bash "$TARGET"
}

assert_eq()  # assert_eq <描述> <期望> <实际>
{
    if [ "$2" = "$3" ]; then
        PASS=$((PASS + 1))
        echo "  ✓ $1"
    else
        FAIL=$((FAIL + 1))
        echo "  ✗ $1（期望 [$2] 实际 [$3]）"
    fi
}

assert_contains()  # assert_contains <描述> <子串> <文件>
{
    if grep -q "$2" "$3" 2>/dev/null; then
        PASS=$((PASS + 1))
        echo "  ✓ $1"
    else
        FAIL=$((FAIL + 1))
        echo "  ✗ $1（文件 [$3] 未包含 [$2]）"
    fi
}


echo "=== Case 1: 健康态（running）→ exit 0，零动作零告警 ==="
reset_case
OUT=$(run_case); RC=$?
assert_eq "exit 0" "0" "$RC"
assert_eq "rebuild 未调用" "0" "$(wc -l < "$RECREATE_LOG" | tr -d ' ')"
assert_eq "TG 未发送" "0" "$(grep -c '=== TG ===' "$TG_LOG")"

echo "=== Case 2: 异常 1 次（阈值 2）→ 防抖不动 ==="
reset_case
echo "exited" > "$FIXTURE_FILE"
OUT=$(run_case); RC=$?
assert_eq "exit 1（异常态）" "1" "$RC"
assert_eq "rebuild 未调用（防抖）" "0" "$(wc -l < "$RECREATE_LOG" | tr -d ' ')"
assert_eq "TG 未发送（防抖）" "0" "$(grep -c '=== TG ===' "$TG_LOG")"
assert_eq "计数落盘=1" "1" "$(cat "$HOME_TEST/.config/hindsight/liveness-count")"

echo "=== Case 3: 异常连续 2 次 → 触发告警 + rebuild + 复检失败二次告警 ==="
reset_case
echo "exited" > "$FIXTURE_FILE"
OUT=$(run_case); RC=$?   # 第 1 次：防抖
OUT=$(run_case); RC=$?   # 第 2 次：触发
assert_eq "exit 1（自愈未闭环——桩复检必败）" "1" "$RC"
assert_eq "rebuild 恰被调用一次" "1" "$(wc -l < "$RECREATE_LOG" | tr -d ' ')"
assert_contains "rebuild 以 rebuild 动作调用" "args=rebuild" "$RECREATE_LOG"
assert_contains "一次告警" "僵态检测" "$TG_LOG"
assert_contains "二次失败告警" "自愈未闭环" "$TG_LOG"

echo "=== Case 4: inspect 报错（容器丢失/marked-for-removal 形态）→ 视为异常 ==="
reset_case
echo "__ERROR__" > "$FIXTURE_FILE"
run_case >/dev/null 2>&1 || true
run_case >/dev/null 2>&1 || true
assert_eq "inspect 报错同样触发 rebuild" "1" "$(wc -l < "$RECREATE_LOG" | tr -d ' ')"

echo "=== Case 5: 覆盖容器名（金丝雀）→ 告警但不 rebuild（防误重建守卫） ==="
reset_case
echo "created" > "$FIXTURE_FILE"
FAKE_CONTAINER=hindsight-liveness-canary FAKE_THRESHOLD=1 run_case >/dev/null 2>&1 || true
assert_eq "rebuild 未被调用（守卫）" "0" "$(wc -l < "$RECREATE_LOG" | tr -d ' ')"
assert_contains "金丝雀告警仍发出" "僵态检测" "$TG_LOG"
assert_contains "告警注明守卫跳过" "防误重建" "$TG_LOG"

echo "=== Case 6: 冷却期内 → 不重复 rebuild ==="
reset_case
echo "exited" > "$FIXTURE_FILE"
echo 1 > "$RECREATE_RC_FILE"   # 桩 rebuild 失败 → 进入冷却
run_case >/dev/null 2>&1 || true
run_case >/dev/null 2>&1 || true   # 触发第一次 rebuild（失败）
N1=$(wc -l < "$RECREATE_LOG" | tr -d ' ')
run_case >/dev/null 2>&1 || true   # 冷却期内 → 不再 rebuild
N2=$(wc -l < "$RECREATE_LOG" | tr -d ' ')
assert_eq "第一次触发后 rebuild=1" "1" "$N1"
assert_eq "冷却期内 rebuild 不增长" "1" "$N2"

echo "=== Case 7: 告警后人工恢复（running）→ 恢复通知 ==="
reset_case
echo "exited" > "$FIXTURE_FILE"
echo 0 > "$RECREATE_RC_FILE"
run_case >/dev/null 2>&1 || true   # 防抖
run_case >/dev/null 2>&1 || true   # 触发：rebuild 桩退出 0，但复检仍 exited → 未闭环告警，ACTED 置位
echo "running" > "$FIXTURE_FILE"
OUT=$(run_case); RC=$?             # 恢复轮
assert_eq "恢复轮 exit 0" "0" "$RC"
assert_contains "恢复通知发出" "已恢复" "$TG_LOG"
state_residue=""
for sf in liveness-count liveness-acted liveness-cooldown; do
    [ -e "$HOME_TEST/.config/hindsight/$sf" ] && state_residue="$state_residue $sf"
done
assert_eq "故障期状态文件清空（recreate.log 是常驻运行日志，不属故障态）" "" "$state_residue"

echo "=== Case 8: 防抖中途恢复 → 计数清零不告警 ==="
reset_case
echo "exited" > "$FIXTURE_FILE"
run_case >/dev/null 2>&1 || true   # 异常 1 次
echo "running" > "$FIXTURE_FILE"
run_case >/dev/null 2>&1 || true   # 恢复
assert_eq "恢复轮 exit 0" "0" "$?"
assert_eq "TG 未发送" "0" "$(grep -c '=== TG ===' "$TG_LOG")"
echo "exited" > "$FIXTURE_FILE"
run_case >/dev/null 2>&1 || true
assert_eq "清零后重新计数（仍未触发）" "0" "$(wc -l < "$RECREATE_LOG" | tr -d ' ')"

echo "=== Case 9: NO_ACT=1 → 只告警不动手 ==="
reset_case
echo "exited" > "$FIXTURE_FILE"
FAKE_THRESHOLD=1 FAKE_NO_ACT=1 run_case >/dev/null 2>&1 || true
assert_eq "rebuild 未被调用（NO_ACT）" "0" "$(wc -l < "$RECREATE_LOG" | tr -d ' ')"
assert_contains "告警仍发出" "僵态检测" "$TG_LOG"

echo "=== Case 10: NO_TG=1 → 动手但不轰炸 ==="
reset_case
echo "exited" > "$FIXTURE_FILE"
FAKE_THRESHOLD=1 FAKE_NO_TG=1 run_case >/dev/null 2>&1 || true
assert_eq "rebuild 照常调用" "1" "$(wc -l < "$RECREATE_LOG" | tr -d ' ')"
assert_eq "TG 静默" "0" "$(grep -c '=== TG ===' "$TG_LOG")"

echo "=== Case 11: 自愈成功闭环（rebuild 后复检 running+/health）→ 成功通知 + 状态清空 ==="
reset_case
echo "exited" > "$FIXTURE_FILE"
echo 0 > "$RECREATE_RC_FILE"
: > "${TMPDIR_TEST}/inspect.count"
FLIP_FILE="${TMPDIR_TEST}/flip-on"
: > "$FLIP_FILE"
# 本地一次性健康端点（任意路径返回 200）
HEALTH_PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
python3 - "$HEALTH_PORT" <<'PYEOF' >/dev/null 2>&1 &
import http.server, socketserver
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.end_headers(); self.wfile.write(b"ok")
    def log_message(self, *a): pass
with socketserver.TCPServer(("127.0.0.1", int(__import__("sys").argv[1])), H) as s:
    s.serve_forever()
PYEOF
SERVER_PID=$!
sleep 1
OUT=$(HOME="$HOME_TEST" \
    HINDSIGHT_LIVENESS_CONTAINER=hindsight \
    HINDSIGHT_LIVENESS_THRESHOLD=1 \
    HINDSIGHT_LIVENESS_RECREATE="${TMPDIR_TEST}/recreate" \
    HINDSIGHT_LIVENESS_TG="${TMPDIR_TEST}/tg" \
    HINDSIGHT_LIVENESS_DOCKER="${TMPDIR_TEST}/docker" \
    HINDSIGHT_LIVENESS_VERIFY_WAIT=1 \
    HINDSIGHT_LIVENESS_HEALTH_URL="http://127.0.0.1:${HEALTH_PORT}/" \
    bash "$TARGET"); RC=$?
kill $SERVER_PID 2>/dev/null || true
assert_eq "自愈闭环轮 exit 0" "0" "$RC"
assert_eq "rebuild 被调用" "1" "$(wc -l < "$RECREATE_LOG" | tr -d ' ')"
assert_contains "成功通知发出" "自愈成功" "$TG_LOG"
state_residue=""
for sf in liveness-count liveness-acted liveness-cooldown; do
    [ -e "$HOME_TEST/.config/hindsight/$sf" ] && state_residue="$state_residue $sf"
done
assert_eq "状态文件全清（count/acted/cooldown）" "" "$state_residue"

echo ""
echo "============================================"
echo "结果: PASS=$PASS FAIL=$FAIL"
echo "============================================"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
