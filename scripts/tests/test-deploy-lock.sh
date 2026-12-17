#!/bin/bash
# ============================================
# 部署锁 acquire/release 行为测试（2026-12-15 可观测性修复配套）
# ============================================
# 背景：acquire_deploy_lock 的正常互斥等待路径原本全程静默 sleep 5，排队中的班
# console 零输出、列表页却显示绿色 Building，被误读成锁失效（当日 noda-apps
# #1839/#1840/#1841 三班并排实证）。修复 = 等待心跳（NODA_LOCK_HEARTBEAT_SEC，
# 默认 30s，带持有者）+ Jenkinsfile.apps 拆独立 Queue Gate stage。
#
# 本测试不碰真 r4s/SSH：remote_exec 在测试进程内重定义为 eval（沿用
# test-image-retention.sh 模式），锁操作在本机 /tmp 真实执行 mkdir/rm/find，
# 语义与 BusyBox 一致；属主已死判定用本地假 Jenkins HTTP 接口
# （沿用 disk-guard-slots.test.sh 模式）。等待类用例用小间隔旋钮加速，
# 全程 ~30s。可独立运行；全部通过退出 0，任一失败退出 1。
#
# 用法: bash scripts/tests/test-deploy-lock.sh
# ============================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

PASS=0
FAIL=0
TMPDIR_TEST="$(mktemp -d /tmp/noda-lock-test.XXXXXX)"
LOCK_BASE="t$$"
# 真实锁路径=acquire_deploy_lock 拼装规则 /tmp/noda-deploy-<name>.lock
LOCK_DIR="/tmp/noda-deploy-${LOCK_BASE}-lock.lock"
cleanup() {
    kill "${FAKE_JK_PID:-0}" 2>/dev/null
    rm -rf "${TMPDIR_TEST}" "${LOCK_DIR}"
}
trap cleanup EXIT

# 加载被测库
# shellcheck source=../lib/log.sh
source "${PROJECT_ROOT}/scripts/lib/log.sh"
# shellcheck source=../lib/remote-ops.sh
source "${PROJECT_ROOT}/scripts/lib/remote-ops.sh"

# remote_exec stub——锁命令串 eval 回本机执行（真实 mkdir/cat/find/rm 语义）。
# 必须套子壳：锁命令串里含「mkdir 失败 || exit 1」，真 SSH 语境里 exit 只是会话
# 退出码信号；裸 eval 会让它直接杀死本测试进程（Case 2-7 全体秒死的根因）
remote_exec()
{
    ( eval "$1" )
}

# 假 Jenkins HTTP 接口（属主已死判定专用）：/job/t/1/api/json 返回 building:false。
# http.server 按 URL 路径直映射文件——api 是目录、json 是文件，两级都要建
FAKE_JK_DIR="${TMPDIR_TEST}/fake-jenkins"
FAKE_JK_PORT=$((20000 + RANDOM % 20000))
mkdir -p "${FAKE_JK_DIR}/job/t/1/api"
printf '{"building":false}' > "${FAKE_JK_DIR}/job/t/1/api/json"
python3 -m http.server "${FAKE_JK_PORT}" --bind 127.0.0.1 --directory "${FAKE_JK_DIR}" \
    >/dev/null 2>&1 &
FAKE_JK_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
    curl -sf "http://127.0.0.1:${FAKE_JK_PORT}/job/t/1/api/json" >/dev/null 2>&1 && break
    sleep 0.2
done

# backdate_min <路径> <分钟> - 把文件/目录 mtime 回拨 N 分钟（孤儿/滞留用例）
backdate_min()
{
    local p="$1" m="$2"
    touch -t "$(date -v-"${m}"M +%Y%m%d%H%M.%S 2>/dev/null ||
        date -d "${m} minutes ago" +%Y%m%d%H%M.%S)" "$p"
}

t_pass() { PASS=$((PASS + 1)); echo "  PASS: $1"; }
t_fail() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }

# expect_contains <描述> <文件> <needle>
expect_contains()
{
    if grep -qF "$3" "$2" 2>/dev/null; then t_pass "$1"; else t_fail "$1（缺: $3）"; fi
}
expect_not_contains()
{
    if grep -qF "$3" "$2" 2>/dev/null; then t_fail "$1（不应出现: $3）"; else t_pass "$1"; fi
}
expect_exit()
{
    if [ "$2" -eq "$3" ]; then t_pass "$1"; else t_fail "$1（期望退出 $3 实得 $2）"; fi
}

# hb_count - 数心跳行（grep -c 无匹配也输出 0，去掉 || echo 双零污染）
hb_count()
{
    grep -c "⏳ 部署锁" "${TMPDIR_TEST}/out.txt" 2>/dev/null || true
}

echo "== 部署锁行为测试（LOCK_BASE=${LOCK_BASE}）=="

# --------------------------------------------
# Case 1: 锁空闲 → 立即获取，owner 落盘，registry 登记
# --------------------------------------------
echo "-- Case 1: 空闲锁立即获取"
REG="${TMPDIR_TEST}/reg1"
rm -rf "${LOCK_DIR}"
: > "${REG}"
(
    set -euo pipefail
    export R4S_HOST="root@fake-test" BUILD_URL="http://jk.test/job/x/1/" NODA_LOCK_REGISTRY="${REG}"
    acquire_deploy_lock 10 "${LOCK_BASE}-lock"
) >"${TMPDIR_TEST}/out.txt" 2>&1
rc=$?
expect_exit "空闲锁获取退出码 0" "$rc" 0
expect_contains "owner 文件写入本构建 URL" "${LOCK_DIR}/owner" "http://jk.test/job/x/1/"
expect_contains "registry 登记锁名" "${REG}" "${LOCK_BASE}-lock"

# --------------------------------------------
# Case 2: 同构建重取 → 幂等通过
# --------------------------------------------
echo "-- Case 2: 同构建重取幂等"
(
    set -euo pipefail
    export R4S_HOST="root@fake-test" BUILD_URL="http://jk.test/job/x/1/" NODA_LOCK_REGISTRY="${REG}"
    acquire_deploy_lock 10 "${LOCK_BASE}-lock"
) >"${TMPDIR_TEST}/out.txt" 2>&1
rc=$?
expect_exit "重取幂等退出码 0" "$rc" 0
expect_contains "幂等日志出现" "${TMPDIR_TEST}/out.txt" "重取幂等通过"

# --------------------------------------------
# Case 3: 锁被占（属主活着）→ 心跳可见 + 不抢占 + 后到接棒成功
#   小间隔旋钮加速：每 5s 一拍；12s 后后台释放；BUILD_URL 不设 → 属主判活
#   检查不可达按「活着」处理，纯等待路径
# --------------------------------------------
echo "-- Case 3: 等待心跳 + 接棒"
REG3="${TMPDIR_TEST}/reg3"
: > "${REG3}"
( sleep 12; rm -rf "${LOCK_DIR}" ) &
RELEASER_PID=$!
(
    set -euo pipefail
    unset BUILD_URL || true
    export R4S_HOST="root@fake-test" NODA_LOCK_REGISTRY="${REG3}" NODA_LOCK_HEARTBEAT_SEC=5
    acquire_deploy_lock 60 "${LOCK_BASE}-lock"
) >"${TMPDIR_TEST}/out.txt" 2>&1
rc=$?
wait "${RELEASER_PID}" 2>/dev/null
expect_exit "属主活着不抢占、释放后接棒退出码 0" "$rc" 0
HB_COUNT=$(hb_count)
if [ "${HB_COUNT}" -ge 3 ]; then t_pass "心跳≥3 拍（实得 ${HB_COUNT}）"; else t_fail "心跳不足 3 拍（实得 ${HB_COUNT}）"; fi
expect_contains "心跳带持有者" "${TMPDIR_TEST}/out.txt" "持有者 http://jk.test/job/x/1/"
expect_not_contains "等待期间无强制抢占" "${TMPDIR_TEST}/out.txt" "强制抢占"

# --------------------------------------------
# Case 4: 锁被占且永不释放 → 超时 fail-fast；大间隔下仅 elapsed=0 首拍
# --------------------------------------------
echo "-- Case 4: 超时熔断"
rm -rf "${LOCK_DIR}"
mkdir "${LOCK_DIR}"
echo "http://jk.test/job/x/1/" > "${LOCK_DIR}/owner"
(
    set -euo pipefail
    unset BUILD_URL || true
    export R4S_HOST="root@fake-test" NODA_LOCK_HEARTBEAT_SEC=30
    acquire_deploy_lock 12 "${LOCK_BASE}-lock"
) >"${TMPDIR_TEST}/out.txt" 2>&1
rc=$?
expect_exit "超时退出码 1" "$rc" 1
expect_contains "超时错误日志" "${TMPDIR_TEST}/out.txt" "无法获取部署锁"
HB_COUNT=$(hb_count)
if [ "${HB_COUNT}" -eq 1 ]; then t_pass "30s 间隔下 12s 窗口仅首拍 1 条"; else t_fail "心跳条数异常（实得 ${HB_COUNT}，期望 1）"; fi

# --------------------------------------------
# Case 5: 属主构建已结束（假 Jenkins building:false）→ 强制抢占成功
# --------------------------------------------
echo "-- Case 5: 属主已死抢占"
rm -rf "${LOCK_DIR}"
mkdir "${LOCK_DIR}"
echo "http://127.0.0.1:${FAKE_JK_PORT}/job/t/1/" > "${LOCK_DIR}/owner"
(
    set -euo pipefail
    export R4S_HOST="root@fake-test" BUILD_URL="http://jk.test/job/x/9/"
    acquire_deploy_lock 10 "${LOCK_BASE}-lock"
) >"${TMPDIR_TEST}/out.txt" 2>&1
rc=$?
expect_exit "属主已死抢占后获取退出码 0" "$rc" 0
expect_contains "抢占日志" "${TMPDIR_TEST}/out.txt" "属主构建已结束"
expect_contains "抢占后 owner 换为本构建" "${LOCK_DIR}/owner" "http://jk.test/job/x/9/"

# --------------------------------------------
# Case 6: 无属主孤儿（无 owner 文件）滞留超 3 分钟 → 抢占成功
# --------------------------------------------
echo "-- Case 6: 无属主孤儿锁抢占"
rm -rf "${LOCK_DIR}"
mkdir "${LOCK_DIR}"
backdate_min "${LOCK_DIR}" 5
(
    set -euo pipefail
    export R4S_HOST="root@fake-test" BUILD_URL="http://jk.test/job/x/9/"
    acquire_deploy_lock 10 "${LOCK_BASE}-lock"
) >"${TMPDIR_TEST}/out.txt" 2>&1
rc=$?
expect_exit "孤儿锁抢占后获取退出码 0" "$rc" 0
expect_contains "孤儿锁抢占日志" "${TMPDIR_TEST}/out.txt" "无属主且滞留超 3 分钟"

# --------------------------------------------
# Case 7: 有属主但滞留超 30 分钟（BUILD_URL 不设→判活不可达，走 stale 兜底）→ 抢占
# --------------------------------------------
echo "-- Case 7: 30 分钟滞留泄漏抢占"
rm -rf "${LOCK_DIR}"
mkdir "${LOCK_DIR}"
echo "http://jk.test/job/x/1/" > "${LOCK_DIR}/owner"
backdate_min "${LOCK_DIR}" 35
(
    set -euo pipefail
    unset BUILD_URL || true
    export R4S_HOST="root@fake-test"
    acquire_deploy_lock 10 "${LOCK_BASE}-lock"
) >"${TMPDIR_TEST}/out.txt" 2>&1
rc=$?
expect_exit "滞留锁抢占后获取退出码 0" "$rc" 0
expect_contains "滞留锁抢占日志" "${TMPDIR_TEST}/out.txt" "已滞留超 30 分钟"

# --------------------------------------------
# Case 8: release → 锁目录删除 + registry 摘除
# --------------------------------------------
echo "-- Case 8: release 清理"
REG8="${TMPDIR_TEST}/reg8"
: > "${REG8}"
(
    set -euo pipefail
    export R4S_HOST="root@fake-test" BUILD_URL="http://jk.test/job/x/2/" NODA_LOCK_REGISTRY="${REG8}"
    rm -rf "${LOCK_DIR}"
    acquire_deploy_lock 10 "${LOCK_BASE}-lock" >/dev/null
    release_deploy_lock "${LOCK_BASE}-lock"
) >"${TMPDIR_TEST}/out.txt" 2>&1
rc=$?
expect_exit "release 退出码 0" "$rc" 0
if [ -d "${LOCK_DIR}" ]; then t_fail "锁目录应已删除"; else t_pass "锁目录已删除"; fi
if [ -s "${REG8}" ]; then t_fail "registry 应已摘空"; else t_pass "registry 已摘空"; fi

# --------------------------------------------
# Case 9: needle 守卫——心跳机制与 Queue Gate stage 结构在位
# --------------------------------------------
echo "-- Case 9: needle 守卫"
PS="${PROJECT_ROOT}/scripts/lib/remote-ops.sh"
JF="${PROJECT_ROOT}/jenkins/Jenkinsfile.apps"
need() { if eval "$2" >/dev/null 2>&1; then t_pass "$1"; else t_fail "$1"; fi; }
need "bash 语法 remote-ops.sh" "bash -n ${PS}"
need "bash 语法 pipeline-stages.sh" "bash -n ${PROJECT_ROOT}/scripts/pipeline-stages.sh"
need "心跳默认 30s 旋钮在位" "grep -c 'NODA_LOCK_HEARTBEAT_SEC:-30' ${PS} | grep -qx 1"
need "心跳行带持有者字段" "grep -c '持有者 \${owner:-未知}' ${PS} | grep -qx 1"
need "Jenkinsfile 含独立 Queue Gate stage" "grep -c \"stage('Queue Gate · 同产品排队')\" ${JF} | grep -qx 1"
need "Queue Gate stage 35m 超时" "awk '/stage\\('\"'\"'Queue Gate · 同产品排队'\"'\"'\\)/,/stage\\('\"'\"'Build'\"'\"'\\)/' ${JF} | grep -c 'timeout(time: 35' | grep -qx 1"
need "displayName 位于 Queue Gate stage（在 pipeline_queue_gate 首次调用之前）" "[ \$(grep -n 'currentBuild.displayName' ${JF} | head -1 | cut -d: -f1) -lt \$(grep -n 'pipeline_queue_gate' ${JF} | head -1 | cut -d: -f1) ]"
need "pipeline_queue_gate 三个调用点原样保留" "grep -c 'pipeline_queue_gate \"\$PRODUCT\"' ${JF} | grep -qx 3"
need "60m 超时保留（Build + Deploy Prod 两处）" "grep -c 'timeout(time: 60, unit: .MINUTES.)' ${JF} | grep -qx 2"
need "审批前释放逻辑未被触碰（2 处调用）" "grep -c 'pipeline_release_build_lock \"\$PRODUCT\"' ${JF} | grep -qx 2"
need "static-publish 审批前释放未被触碰" "grep -c 'pipeline_release_static_publish_lock' ${JF} | grep -qx 2"

# --------------------------------------------
# Case 10: 队列门禁锁按层拆分（2026-12-17 判例：build-nearby 单锁双层面，
# static 班整程 20-30min 持锁、api 班 900s 等锁窗口数学上必死——同日 3 班
# 锁超时全部落在 static 构建窗口实证）。拆分后 api/static 各持
# build-<product>-<layer>；LAYER=all 与不传层（infra 管线 SERVICE 班）保留
# 产品级 build-<product> 旧名——5 产品 LAYER=all 班与 infra 班零变化。
# 拆锁安全性：真实变更点由下游资源锁序列化（static: static-publish→
# publish-<product>；api: apps-preprod/apps-prod；deploy_prod 内嵌套取锁
# 顺序全局一致），门禁锁只管「同产品同层不叠班」
# --------------------------------------------
echo "-- Case 10: 队列门禁锁按层拆分"
need "_gate_lock_name 助手在位（锁名单点计算）" "grep -q '_gate_lock_name' ${PROJECT_ROOT}/scripts/pipeline-stages.sh"
need "gate 三处调用全部传 LAYER" "grep -c 'pipeline_queue_gate \"\$PRODUCT\" \"\$LAYER\"' ${JF} | grep -qx 3"
need "release 两处调用全部传 LAYER" "grep -c 'pipeline_release_build_lock \"\$PRODUCT\" \"\$LAYER\"' ${JF} | grep -qx 2"

# 子壳生产姿态跑 gate（pipeline-stages.sh 带 set -euo pipefail；remote_exec
# stub 回本机 eval 沿用 Case 2-8 模式；stub 必须压过 source 链带回的真定义；
# SKIP_LOAD_SECRETS=1——pipeline-stages.sh source 时 load_secrets 会真拉 Doppler）
run_gate() # prod layer wait registry
{
    local prod="$1" layer="$2" wait="$3" reg="$4"
    PROJECT_ROOT="$PROJECT_ROOT" SKIP_LOAD_SECRETS=1 GATE_WAIT_SECONDS="$wait" NODA_LOCK_REGISTRY="$reg" \
    bash -c '
        source "$PROJECT_ROOT/scripts/lib/log.sh"
        source "$PROJECT_ROOT/scripts/lib/remote-ops.sh"
        source "$PROJECT_ROOT/scripts/pipeline-stages.sh"
        setup_remote() { R4S_HOST="gate-test-local"; }
        remote_exec() { ( eval "$1" ); }
        pipeline_queue_gate '"$prod"' '"$layer"'
    ' >/dev/null 2>&1
}
run_release() # prod layer registry
{
    local prod="$1" layer="$2" reg="$3"
    PROJECT_ROOT="$PROJECT_ROOT" SKIP_LOAD_SECRETS=1 NODA_LOCK_REGISTRY="$reg" \
    bash -c '
        source "$PROJECT_ROOT/scripts/lib/log.sh"
        source "$PROJECT_ROOT/scripts/lib/remote-ops.sh"
        source "$PROJECT_ROOT/scripts/pipeline-stages.sh"
        setup_remote() { R4S_HOST="gate-test-local"; }
        remote_exec() { ( eval "$1" ); }
        pipeline_release_build_lock '"$prod"' '"$layer"'
    ' >/dev/null 2>&1
}
GATE_PROD="zztest${LOCK_BASE}"   # 不可能与真实班次锁撞名
GATE_API_LOCK="/tmp/noda-deploy-build-${GATE_PROD}-api.lock"
GATE_STATIC_LOCK="/tmp/noda-deploy-build-${GATE_PROD}-static.lock"
GATE_ALL_LOCK="/tmp/noda-deploy-build-${GATE_PROD}.lock"

# 10.1 拆锁核心语义：api 锁被占（owner 无 BUILD_URL 判活不可达→视为活锁），
# static 班不受阻塞秒过——这是本次改造要买回的东西
mkdir -p "$GATE_API_LOCK"; echo noda-local > "$GATE_API_LOCK/owner"
if run_gate "$GATE_PROD" static 2 "${TMPDIR_TEST}/gate-reg-1"; then
  t_pass "10.1 static 班不被在途 api 锁阻塞（跨层并行）"
else
  t_fail "10.1 static 班不被在途 api 锁阻塞（跨层并行）"
fi
if [ -d "$GATE_STATIC_LOCK" ]; then
  t_pass "10.1b static 锁落在 build-<p>-static 名下"
else
  t_fail "10.1b static 锁落在 build-<p>-static 名下"
fi

# 10.1c 对称面：static 锁被占时 api 班秒过（验收①的正方向：static 班
# 20-30min 构建持锁期间，api 班不再 900s 等锁必死）。先摘掉 10.1 预创建
# 的 api 锁目录——api gate 要拿的是真锁
rm -rf "$GATE_API_LOCK"
if run_gate "$GATE_PROD" api 2 "${TMPDIR_TEST}/gate-reg-1c"; then
  t_pass "10.1c api 班不被在途 static 锁阻塞（跨层并行对称面）"
else
  t_fail "10.1c api 班不被在途 static 锁阻塞（跨层并行对称面）"
fi
if [ -d "$GATE_API_LOCK" ]; then
  t_pass "10.1d api 锁落在 build-<p>-api 名下"
else
  t_fail "10.1d api 锁落在 build-<p>-api 名下"
fi

# 10.2 同层互斥保持：static 锁在手（10.1 所得），第二个 static 班等待超时失败
if run_gate "$GATE_PROD" static 2 "${TMPDIR_TEST}/gate-reg-2"; then
  t_fail "10.2 同层第二班应等待超时失败"
else
  t_pass "10.2 同层互斥保持（GATE_WAIT_SECONDS 超时）"
fi

# 10.3 不传层 = 产品级旧锁名（infra SERVICE 班 / LAYER=all 班零变化），
# 且与已占的 api/static 层锁互不干扰
if run_gate "$GATE_PROD" "" 2 "${TMPDIR_TEST}/gate-reg-3"; then
  t_pass "10.3 不传层默认产品级锁 build-<p>"
else
  t_fail "10.3 不传层默认产品级锁 build-<p>"
fi
if [ -d "$GATE_ALL_LOCK" ]; then
  t_pass "10.3b 产品级锁路径无 -layer 后缀"
else
  t_fail "10.3b 产品级锁路径无 -layer 后缀"
fi

# 10.4 registry 幂等：同构建同层重取秒过（不撞自己的 mkdir，#6 判例语义）
GATE_REG_API="${TMPDIR_TEST}/gate-reg-api"
printf 'build-%s-api\n' "$GATE_PROD" > "$GATE_REG_API"
if run_gate "$GATE_PROD" api 2 "$GATE_REG_API"; then
  t_pass "10.4 registry 幂等（同构建重取跨过 mkdir 自撞）"
else
  t_fail "10.4 registry 幂等（同构建重取跨过 mkdir 自撞）"
fi

# 10.5 按层释放：只拆本层锁 + registry 只摘本层条目（产品级条目保留）
mkdir -p "$GATE_API_LOCK"; echo noda-local > "$GATE_API_LOCK/owner"
GATE_REG_REL="${TMPDIR_TEST}/gate-reg-rel"
printf 'build-%s-api\nbuild-%s\n' "$GATE_PROD" "$GATE_PROD" > "$GATE_REG_REL"
run_release "$GATE_PROD" api "$GATE_REG_REL"
if [ ! -d "$GATE_API_LOCK" ]; then
  t_pass "10.5 按层释放拆除 build-<p>-api 锁目录"
else
  t_fail "10.5 按层释放拆除 build-<p>-api 锁目录"
fi
if ! grep -Fxq "build-${GATE_PROD}-api" "$GATE_REG_REL" && grep -Fxq "build-${GATE_PROD}" "$GATE_REG_REL"; then
  t_pass "10.5b registry 只摘本层条目（产品级条目保留）"
else
  t_fail "10.5b registry 只摘本层条目（产品级条目保留）"
fi

# 10.6 未知层拒绝（防手滑传错参静默拿错锁）
if run_gate "$GATE_PROD" banana 2 "${TMPDIR_TEST}/gate-reg-6"; then
  t_fail "10.6 未知层应拒绝"
else
  t_pass "10.6 未知层拒绝"
fi
if [ ! -d "/tmp/noda-deploy-build-${GATE_PROD}-banana.lock" ]; then
  t_pass "10.6b 未知层不产生锁目录"
else
  t_fail "10.6b 未知层不产生锁目录"
fi

rm -rf "$GATE_API_LOCK" "$GATE_STATIC_LOCK" "$GATE_ALL_LOCK" "${TMPDIR_TEST}"/gate-reg-*

echo "== 结果: PASS=${PASS} FAIL=${FAIL} =="
[ "${FAIL}" -eq 0 ]
