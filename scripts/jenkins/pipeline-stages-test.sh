#!/bin/bash
# pipeline-stages-test.sh — pipeline-stages.sh 镜像 pin 防线守卫测试（issue #41）
# ============================================
# 事故判例（noda-apps #1828/#1829，noda-infra#41）：buildx_load_verified 成功
# 构建+加载镜像且 inspect 通过后，Build→Deploy 约 21 分钟空窗期内 Docker
# Desktop（containerd snapshotter，VM 磁盘压力谷底 26G）默认 GC 清除了无容器
# 引用的镜像（带 tag 也删）→ Deploy Pre-prod compose --force-recreate 先删在跑
# preprod 容器再 pull 报 No such image → preprod 双容器下线。
# 修复：inspect 通过后立即 docker create 停泊容器（img-pin-<tag清洗后>）钉住
# 引用——GC/prune 不回收有容器引用的镜像；入口清理陈旧 pin（>PIN_MAX_AGE_H）；
# 本班收尾 pipeline_cleanup → img_pin_cleanup 移除本班 pin；pin 容器带独立
# 标签 noda.img-pin=1，cleanup_stopped_containers 的 container prune 排除之
# （防 pin 被 24h 停泊容器清扫误删，与 docker_host_hygiene 共存性见 issue #41）。
#
# 本测试不碰真 Docker：PATH 前置 fake docker stub（只响应 buildx/image inspect/
# container inspect/create/ps/rm，其余 exit 127 防误触真 daemon），动作按序记入
# actions.log 供断言。行为用例在子 bash 中跑（pipeline-stages.sh 带
# set -euo pipefail，须以生产姿态在子进程验证）。
# 模式沿用 test-image-retention.sh（#39 先例）。
#
# 用法: bash scripts/jenkins/pipeline-stages-test.sh
# ============================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
PS="$PROJECT_ROOT/scripts/pipeline-stages.sh"
CLEANUP_SH="$PROJECT_ROOT/scripts/lib/cleanup.sh"

PASS=0
FAIL=0
TMP="$(mktemp -d /tmp/noda-pinstage-test.XXXXXX)"
trap '[ "${TMPDEBUG:-0}" = "1" ] || rm -rf "$TMP"' EXIT

STUB_DIR="$TMP/stub"
ACTIONS_LOG="$TMP/actions.log"          # 全部 docker 动作按序记录
CONTAINERS_FIXTURE="$TMP/containers.txt" # docker ps -a 视图（name\tCreatedAt）
INSPECT_OK="$TMP/inspect_ok.txt"         # docker image inspect 能找到的 tag
STDERR_LOG="$TMP/stderr.log"

# ts_ago_min N - 输出 N 分钟前的 docker CreatedAt 形时间戳（解析与被测函数同源）
ts_ago_min()
{
    local mins="$1"
    date -u -v-"${mins}"M '+%Y-%m-%d %H:%M:%S %z' 2>/dev/null \
        || date -u -d "${mins} minutes ago" '+%Y-%m-%d %H:%M:%S %z' 2>/dev/null
}

# fake docker stub——被测函数运行时的 PATH 首位
mkdir -p "${STUB_DIR}"
cat > "${STUB_DIR}/docker" <<EOF
#!/bin/bash
# fake docker: 只放行 pin 防线所需的子命令，其余拒绝（防误触真 daemon）
LOG="${ACTIONS_LOG}"
case "\$1" in
    buildx)   # buildx build --load ...
        if [ "\${TEST_BUILD_FAIL:-0}" = "1" ]; then echo "fake: buildx build 失败" >&2; exit 1; fi
        exit 0 ;;
    image)    # image inspect TAG
        grep -qx "\$3" "${INSPECT_OK}" 2>/dev/null
        exit \$?
        ;;
    container) # container inspect NAME
        cut -f1 "${CONTAINERS_FIXTURE}" 2>/dev/null | grep -qx "\$3"
        exit \$?
        ;;
    create)   # create --name NAME --label LABEL TAG
        local_name=""
        tag=""
        shift
        while [ \$# -gt 0 ]; do
            case "\$1" in
                --name) local_name="\$2"; shift 2 ;;
                --label) shift 2 ;;
                *) tag="\$1"; shift ;;
            esac
        done
        if [ "\${TEST_CREATE_FAIL:-0}" = "1" ]; then echo "fake: create 失败" >&2; exit 1; fi
        printf 'create\t%s\t%s\n' "\$local_name" "\$tag" >> "\$LOG"
        printf '%s\t%s\n' "\$local_name" "$(date '+%Y-%m-%d %H:%M:%S %z')" >> "${CONTAINERS_FIXTURE}"
        exit 0 ;;
    ps)       # ps -a --filter name=img-pin- --format ...
        cat "${CONTAINERS_FIXTURE}" 2>/dev/null
        ;;
    rm)       # rm -f NAME...
        shift
        for a in "\$@"; do
            [ "\$a" = "-f" ] && continue
            printf 'rm\t%s\n' "\$a" >> "\$LOG"
            grep -v "^\${a}"$'\t' "${CONTAINERS_FIXTURE}" > "${CONTAINERS_FIXTURE}.t" 2>/dev/null \
                && mv "${CONTAINERS_FIXTURE}.t" "${CONTAINERS_FIXTURE}"
        done
        ;;
    *)
        echo "fake docker: 拒绝未预期的调用: \$*" >&2
        exit 127 ;;
esac
exit 0
EOF
chmod +x "${STUB_DIR}/docker"

: > "${ACTIONS_LOG}"
: > "${CONTAINERS_FIXTURE}"
: > "${INSPECT_OK}"

# reset_case - 每个 case 前重置 fixture / 动作日志 / stub 开关
reset_case()
{
    : > "${ACTIONS_LOG}"
    : > "${CONTAINERS_FIXTURE}"
    : > "${INSPECT_OK}"
    : > "${STDERR_LOG}"
}

# add_container NAME AGE_MIN - 追加一个已存在停泊容器到 ps 视图
add_container()
{
    printf '%s\t%s\n' "$1" "$(ts_ago_min "$2")" >> "${CONTAINERS_FIXTURE}"
}

# run_case BODY... - 子 bash 中以生产姿态跑被测函数
#（先 source pipeline-stages.sh 再前置 stub PATH——log.sh/image-cleanup.sh
#  source 时会重插系统路径，stub 必须在其后）
run_case()
{
    local body="$1"
    cat > "${TMP}/case-body.sh" <<EOF
export SKIP_LOAD_SECRETS=1
source '${PS}'
export PATH='${STUB_DIR}':\$PATH
${body}
EOF
    bash "${TMP}/case-body.sh" 2>>"${STDERR_LOG}"
}

# ---- 断言助手 ----
pass()
{
    echo "  PASS: $1"
    PASS=$((PASS + 1))
}
fail()
{
    echo "  FAIL: $1"
    [ $# -gt 1 ] && echo "    $2"
    FAIL=$((FAIL + 1))
}
expect_eq()
{
    if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "期望 [$2] 实际 [$3]"; fi
}
expect_lines()   # expect_eq 的多行版本（sort 后比对）
{
    local a b
    a=$(printf '%s\n' "$2" | sort)
    b=$(printf '%s\n' "$3" | sort)
    if [ "$a" = "$b" ]; then pass "$1"; else fail "$1" "期望 [$(echo "$a" | tr '\n' ' ')] 实际 [$(echo "$b" | tr '\n' ' ')]"; fi
}
expect_actions()  # expect_actions 名字 动作行... —— actions.log 全文按序比对
{
    local actual
    actual=$(cat "${ACTIONS_LOG}" 2>/dev/null)
    expect_lines "$1" "$2" "${actual}"
}
expect_rc()
{
    if [ "$2" -eq "$3" ]; then pass "$1"; else fail "$1" "期望 rc=$3 实际 rc=$2"; fi
}
expect_stderr_has()
{
    if grep -q "$2" "${STDERR_LOG}" 2>/dev/null; then pass "$1"; else fail "$1" "stderr 未含 [$2]"; fi
}

# needle 守卫（沿用 batch-release-test.sh 风格）
need()
{
    if eval "$2" >/dev/null 2>&1; then pass "$1"; else fail "$1"; fi
}

echo "=== pipeline-stages 镜像 pin 防线测试（issue #41）==="

# -------------------------------------------
# needle 守卫
# -------------------------------------------
echo "[Needle] 静态守卫"
need "bash 语法 pipeline-stages.sh" "bash -n $PS"
need "bash 语法 cleanup.sh" "bash -n $CLEANUP_SH"
need "buildx_load_verified 在 inspect 成功路径建 pin（_img_pin_create）" "grep -c '_img_pin_create \"\$tag\"' $PS | grep -qx 2"
need "buildx_load_verified 入口清理陈旧 pin（_img_pin_stale_clean）" "grep -q '_img_pin_stale_clean' $PS"
need "pipeline_cleanup 收尾移除本班 pin（img_pin_cleanup）" "grep -q 'img_pin_cleanup' $PS"
need "pin 容器带独立标签 noda.img-pin=1" "grep -q 'noda.img-pin=1' $PS"
need "cleanup_stopped_containers 的 container prune 排除 pin 标签（共存性 #41）" "grep -q 'label!=noda.img-pin=1' $CLEANUP_SH"

# -------------------------------------------
# Case A: inspect 成功 → 为该 tag 创建恰好一个停泊容器
# -------------------------------------------
echo "[Case A] inspect 成功建 pin + 重入幂等"
reset_case
printf 'noda-api:abc1234\n' >> "${INSPECT_OK}"
run_case '
    buildx_load_verified "noda-api:abc1234" --cache-from x -t noda-api:abc1234 .
    rc1=$?
    buildx_load_verified "noda-api:abc1234" --cache-from x -t noda-api:abc1234 .
    rc2=$?
    printf "%s %s\n" "$rc1" "$rc2"
' > "${TMP}/out.txt"
expect_rc "两次调用均成功" "$(cat "${TMP}/out.txt" | awk '{print $1}')" 0
expect_rc "重入调用亦成功" "$(cat "${TMP}/out.txt" | awk '{print $2}')" 0
expect_eq "恰好一个 pin（重入不重复建）" 1 "$(grep -c '^create' "${ACTIONS_LOG}")"
expect_actions "pin 名与钉住 tag 正确（img-pin-<tag清洗后>）" "$(printf 'create\timg-pin-noda-api-abc1234\tnoda-api:abc1234')"

# -------------------------------------------
# Case B: inspect 失败 → 不建 pin，保持原失败语义
# -------------------------------------------
echo "[Case B] inspect 失败不建 pin 且 fail-fast"
reset_case
printf 'noda-api:other\n' >> "${INSPECT_OK}"
run_case '
    if buildx_load_verified "noda-api:ghost1" --dummy .; then
        echo UNEXPECTED-SUCCESS
    else
        echo EXPECTED-FAIL
    fi
' > "${TMP}/out.txt"
# buildx_load_verified 的 log_info（重试提示）走 stdout，与分支标记混在同一输出：
# 断言改为含 EXPECTED-FAIL 且绝无 UNEXPECTED-SUCCESS
if grep -q "EXPECTED-FAIL" "${TMP}/out.txt" && ! grep -q "UNEXPECTED-SUCCESS" "${TMP}/out.txt"; then
    pass "失败语义不变（rc=1 分支）"
else
    fail "失败语义不变（rc=1 分支）" "out=[$(cat "${TMP}/out.txt")]"
fi
expect_eq "零 create（inspect 失败不 pin）" 0 "$(grep -c '^create' "${ACTIONS_LOG}")"
expect_stderr_has "失败走 log_error 口径" "ghost1"

# -------------------------------------------
# Case C: 入口先删陈旧 pin（>PIN_MAX_AGE_H，默认 8h）再建新 pin
# -------------------------------------------
echo "[Case C] 入口清理陈旧 pin（先删旧再建新）"
reset_case
add_container "img-pin-noda-api-oldsha01" 600    # 10h 前：陈旧，应删
add_container "img-pin-noda-api-freshone" 3      # 3min 前：新鲜，保留
printf 'noda-api:newsha\n' >> "${INSPECT_OK}"
run_case '
    buildx_load_verified "noda-api:newsha" --dummy .
' > /dev/null
expect_actions "陈旧 pin 被删、新鲜 pin 保留、新 pin 最后建" "$(printf 'rm\timg-pin-noda-api-oldsha01\ncreate\timg-pin-noda-api-newsha\tnoda-api:newsha')"

echo "[Case C2] PIN_MAX_AGE_H 覆盖生效"
reset_case
add_container "img-pin-noda-api-midage01" 180    # 3h 前：默认 8h 期内保留
printf 'noda-api:sha2\n' >> "${INSPECT_OK}"
run_case '
    export PIN_MAX_AGE_H=2
    buildx_load_verified "noda-api:sha2" --dummy .
' > /dev/null
expect_actions "PIN_MAX_AGE_H=2 时 3h 旧 pin 视为陈旧被删" "$(printf 'rm\timg-pin-noda-api-midage01\ncreate\timg-pin-noda-api-sha2\tnoda-api:sha2')"

echo "[Case C3] PIN_MAX_AGE_H=0 关闭陈旧清理"
reset_case
add_container "img-pin-noda-api-veteran1" 2880
printf 'noda-api:sha3\n' >> "${INSPECT_OK}"
run_case '
    export PIN_MAX_AGE_H=0
    buildx_load_verified "noda-api:sha3" --dummy .
' > /dev/null
expect_actions "PIN_MAX_AGE_H=0 时陈旧 pin 不删" "$(printf 'create\timg-pin-noda-api-sha3\tnoda-api:sha3')"

# -------------------------------------------
# Case D: 部署后清理链移除本班 pin（不碰他班 pin）
# -------------------------------------------
echo "[Case D] img_pin_cleanup 移除本班 pin"
reset_case
add_container "img-pin-noda-api-mine1234" 60
add_container "img-pin-noda-static-mine1234" 60
add_container "img-pin-noda-api-foreign99" 60    # 并行他班 pin：绝不误删
run_case '
    export GIT_SHA=mine1234
    img_pin_cleanup
' > /dev/null
expect_actions "本班 api+static pin 移除，他班 pin 保留" "$(printf 'rm\timg-pin-noda-api-mine1234\nrm\timg-pin-noda-static-mine1234')"

echo "[Case D2] 无 GIT_SHA 时 img_pin_cleanup 空转"
reset_case
add_container "img-pin-noda-api-anyone1" 60
run_case '
    unset GIT_SHA
    img_pin_cleanup
    echo done
' > "${TMP}/out.txt"
expect_eq "无 GIT_SHA 空转不报错" "done" "$(cat "${TMP}/out.txt")"
expect_eq "零 rm" 0 "$(grep -c '^rm' "${ACTIONS_LOG}")"

# -------------------------------------------
# Case E: docker create 失败 → log_warn 不阻断主流程
# -------------------------------------------
echo "[Case E] pin 创建失败不阻断"
reset_case
printf 'noda-api:flaky\n' >> "${INSPECT_OK}"
run_case '
    export TEST_CREATE_FAIL=1
    buildx_load_verified "noda-api:flaky" --dummy .
    echo "rc=$?"
' > "${TMP}/out.txt"
expect_eq "主流程不受 pin 失败影响（rc=0）" "rc=0" "$(cat "${TMP}/out.txt")"
expect_stderr_has "失败走 log_warn（保护措施降级告警）" "pin"

# -------------------------------------------
# Case F: set -euo pipefail 生产姿态兼容（pipeline-stages.sh 顶部语义）
# -------------------------------------------
echo "[Case F] errexit+pipefail 生产姿态"
reset_case
add_container "img-pin-noda-api-stale9z" 540
printf 'noda-api:prodsha\n' >> "${INSPECT_OK}"
run_case '
    set -euo pipefail
    buildx_load_verified "noda-api:prodsha" --dummy .
    img_pin_cleanup
    echo survived
' > "${TMP}/out.txt"
expect_eq "set -euo pipefail 下全链不炸" "survived" "$(cat "${TMP}/out.txt")"

echo "=== 结果: ${PASS} passed, ${FAIL} failed ==="
if [ "${FAIL}" -gt 0 ]; then
    exit 1
fi
exit 0
