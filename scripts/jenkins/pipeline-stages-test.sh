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

# fake rsync stub（noda-infra#50）：绿目录差量并行传输用例专用。记录调用参数与
# files-from 清单内容（供分片并集/互斥断言），支持按清单名选择性失败。
mkdir -p "${STUB_DIR}"
RSYNC_LOG="$TMP/rsync-actions.log"          # rsync 调用记录（按序）
RSYNC_SHARD_UNION="$TMP/rsync-shard-union.txt"  # 全部分片清单内容并集
cat > "${STUB_DIR}/rsync" <<'EOF'
#!/bin/bash
# fake rsync: 只记录，不碰真 rsync。关注三点：files-from 清单、--whole-file、调用末参（dst）
ff=""
for a in "$@"; do
    case "$a" in --files-from=*) ff="${a#--files-from=}" ;; esac
done
last=""
for last in "$@"; do :; done
whole=no; case "$*" in *--whole-file*) whole=yes;; esac
sshx=no; case "$*" in *" -e "*) sshx=yes;; esac
echo "rsync ff=$ff whole=$whole ssh=$sshx dst=$last" >> "${RSYNC_LOG:-/dev/null}"
if [ -n "$ff" ]; then
    cat "$ff" >> "${RSYNC_SHARD_UNION:-/dev/null}" 2>/dev/null
    if [ -n "${TEST_RSYNC_FAIL_IF:-}" ] && grep -q "${TEST_RSYNC_FAIL_IF}" <<< "$ff"; then
        echo "fake: rsync 分片失败 ($ff)" >&2
        exit 1
    fi
fi
exit 0
EOF
chmod +x "${STUB_DIR}/rsync"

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
        # #42：TEST_CREATE_STDERR 携带自定义失败报错（探针失败形态分类用例）
        if [ -n "\${TEST_CREATE_STDERR:-}" ]; then printf '%s\n' "\${TEST_CREATE_STDERR}" >&2; exit 1; fi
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
    : > "${RSYNC_LOG}"
    : > "${RSYNC_SHARD_UNION}"
    unset TEST_RSYNC_FAIL_IF STATIC_RSYNC_PARALLEL STATIC_RSYNC_STAGGER 2>/dev/null || true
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

# #42 needle：daemon 写探针 + 溢出工作区清理幂等（定义与接线静态守卫）
JENKINSFILE_APPS="$PROJECT_ROOT/jenkins/Jenkinsfile.apps"
need "daemon_write_probe 函数已定义" "grep -q '^daemon_write_probe()' $PS"
need "pipeline_cleanup_overflow_workspace 函数已定义" "grep -q '^pipeline_cleanup_overflow_workspace()' $PS"
need "探针在 Build 前接线（Jenkinsfile.apps disk 门禁之后调用）" "grep -A6 'pipeline_host_disk_gate' $JENKINSFILE_APPS | grep -q 'daemon_write_probe'"
need "收尾清理步改走幂等函数（Jenkinsfile.apps 调 pipeline_cleanup_overflow_workspace）" "grep -q 'pipeline_cleanup_overflow_workspace' $JENKINSFILE_APPS"
need "收尾清理步旧的内联 find rm 已移除（防回归 #1910 原形态）" "! grep -q 'maxdepth 1 -exec rm -rf' $JENKINSFILE_APPS"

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

# ===========================================
# issue #42：daemon 写路径探针 + 溢出工作区清理幂等
# ===========================================
# 事故判例（2026-12-16/17，wangdianwen/noda-infra#42）：Docker Desktop 的
# containerd meta.db 一度只读拒写，docker info（只读探活）仍通过而容器
# create/rm 全断；班次 Build/Test/门禁/archiveArtifacts 全走完才死，浪费
# ~40min。修复①：daemon_write_probe 在昂贵构建前用一次性容器（create+rm）
# 验证 daemon 写路径，只读形态快速失败并给出「Docker Desktop daemon 只读/
# 需重启」指引；候选镜像全缺失时 fail-open（门禁自身故障不拦发版，对齐
# pipeline_host_disk_gate 口径）。
# 修复②：Jenkins noda-apps #1910 判例——收尾「清空 ws-0@2」的
# find ... -exec rm -rf 与 disk-guard 对该目录的并发回收相撞返回 exit 1，
# 已全绿的班次被收尾步打成 FAILURE。修复：pipeline_cleanup_overflow_workspace
# 幂等化——目标不存在 → log_warn 按成功；删除中条目消失（ENOENT 类）→
# 容忍；其余真实错误 → 仍报错。
# -------------------------------------------

echo "=== issue #42 daemon 写探针 ==="

# -------------------------------------------
# Case 42-P1: 探针成功 → 恰好一对 create+rm，rc=0
# -------------------------------------------
echo "[Case 42-P1] 探针成功（create+rm 一次性容器）"
reset_case
printf 'busybox\n' >> "${INSPECT_OK}"
run_case '
    export BUILD_NUMBER=42
    if daemon_write_probe; then echo "rc=0"; else echo "rc=$?"; fi
' > "${TMP}/out.txt"
expect_eq "探针成功 rc=0" "rc=0" "$(cat "${TMP}/out.txt" | tail -1)"
expect_eq "恰好一次 create（探针容器）" 1 "$(grep -c $'^create\tdaemon-write-probe-42-' "${ACTIONS_LOG}")"
expect_eq "恰好一次 rm（探针容器不留尸）" 1 "$(grep -c $'^rm\tdaemon-write-probe-42-' "${ACTIONS_LOG}")"
expect_eq "探针容器钉的是候选镜像 busybox" "busybox" "$(awk -F'\t' '$1=="create"{print $3}' "${ACTIONS_LOG}")"
if [ "$(awk -F'\t' '$1=="create"{print $2}' "${ACTIONS_LOG}")" = "$(awk -F'\t' '$1=="rm"{print $2}' "${ACTIONS_LOG}")" ]; then
    pass "create 与 rm 是同一个探针容器"
else
    fail "create 与 rm 是同一个探针容器"
fi

# -------------------------------------------
# Case 42-P2: create 失败（只读形态）→ 快速失败 + 只读指引
# -------------------------------------------
echo "[Case 42-P2] create 只读形态 → 快速失败 + Docker Desktop 重启指引"
reset_case
printf 'busybox\n' >> "${INSPECT_OK}"
run_case '
    export TEST_CREATE_STDERR="Error response from daemon: mkdir /var/lib/docker/overlay2: read-only file system"
    if daemon_write_probe; then echo UNEXPECTED-SUCCESS; else echo "EXPECTED-FAIL rc=$?"; fi
' > "${TMP}/out.txt"
if grep -q "EXPECTED-FAIL" "${TMP}/out.txt" && ! grep -q "UNEXPECTED-SUCCESS" "${TMP}/out.txt"; then
    pass "只读形态快速失败（rc=1）"
else
    fail "只读形态快速失败（rc=1）" "out=[$(cat "${TMP}/out.txt")]"
fi
expect_stderr_has "报错含 Docker Desktop daemon 只读指引" "Docker Desktop daemon 只读"
expect_stderr_has "报错含重启指引" "重启"
expect_stderr_has "create 原始报错透传（诊断输出）" "read-only file system"

# -------------------------------------------
# Case 42-P2b: create 失败（daemon 不可达形态）→ 区分文案
# -------------------------------------------
echo "[Case 42-P2b] create daemon 不可达形态 → 区分指引"
reset_case
printf 'busybox\n' >> "${INSPECT_OK}"
run_case '
    export TEST_CREATE_STDERR="Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?"
    if daemon_write_probe; then echo UNEXPECTED-SUCCESS; else echo EXPECTED-FAIL; fi
' > "${TMP}/out.txt"
if grep -q "EXPECTED-FAIL" "${TMP}/out.txt" && ! grep -q "UNEXPECTED-SUCCESS" "${TMP}/out.txt"; then
    pass "不可达形态同样快速失败"
else
    fail "不可达形态同样快速失败" "out=[$(cat "${TMP}/out.txt")]"
fi
expect_stderr_has "不可达形态给出专属指引（与只读形态区分）" "Docker daemon 不可达"

# -------------------------------------------
# Case 42-P2c: create 失败（非只读形态）→ 临时故障文案 + 原始报错透传
# -------------------------------------------
echo "[Case 42-P2c] create 非只读形态 → 临时故障指引 + 原始报错"
reset_case
printf 'busybox\n' >> "${INSPECT_OK}"
run_case '
    export TEST_CREATE_STDERR="fake: create 失败"
    if daemon_write_probe; then echo UNEXPECTED-SUCCESS; else echo EXPECTED-FAIL; fi
' > "${TMP}/out.txt"
if grep -q "EXPECTED-FAIL" "${TMP}/out.txt" && ! grep -q "UNEXPECTED-SUCCESS" "${TMP}/out.txt"; then
    pass "非只读形态仍快速失败（写路径未验证不硬跑）"
else
    fail "非只读形态仍快速失败（写路径未验证不硬跑）" "out=[$(cat "${TMP}/out.txt")]"
fi
expect_stderr_has "非只读形态标注疑似临时故障" "临时故障"
expect_stderr_has "原始报错透传" "fake: create 失败"

# -------------------------------------------
# Case 42-P3: 候选镜像全不在本机 → fail-open 跳过（门禁自身故障不拦发版）
# -------------------------------------------
echo "[Case 42-P3] 候选镜像全缺失 → fail-open 跳过"
reset_case
run_case '
    daemon_write_probe
    echo "rc=$?"
' > "${TMP}/out.txt"
expect_eq "fail-open rc=0（不拦班次）" "rc=0" "$(cat "${TMP}/out.txt" | tail -1)"
expect_eq "零 create（无镜像不探）" 0 "$(grep -c '^create' "${ACTIONS_LOG}")"

echo "=== issue #42 溢出工作区清理幂等 ==="

WS42="$TMP/ws-42@2"    # 清理用例共用的工作区路径基座

# mk_ws42 DIR - 造一个溢出工作区样态：文件 + 子目录 + 子目录内文件 + 符号链接
mk_ws42()
{
    local ws="$1"
    mkdir -p "$ws/sub"
    printf 'f' > "$ws/file.txt"
    printf 'f' > "$ws/sub/inner.txt"
    ln -s "$ws/file.txt" "$ws/link-to-file"
}

# -------------------------------------------
# Case 42-C1: 目标目录已被并发回收（不存在）→ log_warn 按成功处理
# -------------------------------------------
echo "[Case 42-C1] 目录不存在（disk-guard 并发回收竞态）→ 容忍"
run_case '
    if pipeline_cleanup_overflow_workspace "'"${WS42}"'-gone"; then echo "rc=0"; else echo "rc=$?"; fi
' > "${TMP}/out.txt"
expect_eq "目录不存在按成功（rc=0，不把已绿班次打成 FAILURE）" "rc=0" "$(cat "${TMP}/out.txt" | tail -1)"
if grep -q "并发回收" "${TMP}/out.txt"; then
    pass "log_warn 留痕（含并发回收说明）"
else
    fail "log_warn 留痕（含并发回收说明）" "out=[$(cat "${TMP}/out.txt")]"
fi

# -------------------------------------------
# Case 42-C2: 正常清空内容——目录本身保留、条目清空、符号链接只删链接
# -------------------------------------------
echo "[Case 42-C2] 正常清空（目录保留/内容清空/链接不跟进）"
rm -rf "${WS42}-normal"; mk_ws42 "${WS42}-normal"
run_case '
    if pipeline_cleanup_overflow_workspace "'"${WS42}"'-normal"; then echo "rc=0"; else echo "rc=$?"; fi
' > "${TMP}/out.txt"
expect_eq "正常清空 rc=0" "rc=0" "$(cat "${TMP}/out.txt" | tail -1)"
if [ -d "${WS42}-normal" ]; then
    pass "目录本身保留（红线：Jenkins 槽位登记不删目录）"
else
    fail "目录本身保留（红线：Jenkins 槽位登记不删目录）"
fi
expect_eq "内容全部清空" "" "$(ls -A "${WS42}-normal" 2>/dev/null)"

# -------------------------------------------
# Case 42-C3: ENOENT 竞态分类器——全 ENOENT 容忍 / 混入真实错误不容忍
# -------------------------------------------
echo "[Case 42-C3] ENOENT 竞态分类（_cleanup_ws_err_tolerable）"
printf 'find: /x/ws-0@2: No such file or directory\nrm: /x/ws-0@2/a: No such file or directory\n' > "${TMP}/err-enoent.txt"
printf 'find: /x/ws-0@2: No such file or directory\nrm: /x/ws-0@2/b: Operation not permitted\n' > "${TMP}/err-mixed.txt"
run_case '
    if _cleanup_ws_err_tolerable "'"${TMP}"'/err-enoent.txt"; then echo "enoent=TOL"; else echo "enoent=NOTOL"; fi
    if _cleanup_ws_err_tolerable "'"${TMP}"'/err-mixed.txt"; then echo "mixed=TOL"; else echo "mixed=NOTOL"; fi
    : > "'"${TMP}"'/err-empty.txt"
    if _cleanup_ws_err_tolerable "'"${TMP}"'/err-empty.txt"; then echo "empty=TOL"; else echo "empty=NOTOL"; fi
' > "${TMP}/out.txt"
expect_eq "纯 ENOENT（条目已被并发回收）容忍" "enoent=TOL" "$(grep -o 'enoent=[A-Z]*' "${TMP}/out.txt")"
expect_eq "混入真实错误不容忍" "mixed=NOTOL" "$(grep -o 'mixed=[A-Z]*' "${TMP}/out.txt")"
expect_eq "空报错不容忍（未知失败如实上抛）" "empty=NOTOL" "$(grep -o 'empty=[A-Z]*' "${TMP}/out.txt")"

# -------------------------------------------
# Case 42-C4: 真实错误（条目不可删）→ 仍报错（只容忍「不存在」类）
# -------------------------------------------
echo "[Case 42-C4] 真实错误（Operation not permitted）→ 仍报错"
rm -rf "${WS42}-realerr"; mk_ws42 "${WS42}-realerr"
chflags uchg "${WS42}-realerr/sub/inner.txt"   # macOS immutable：确定性不可删条目
run_case '
    if pipeline_cleanup_overflow_workspace "'"${WS42}"'-realerr"; then echo UNEXPECTED-SUCCESS; else echo "EXPECTED-FAIL rc=$?"; fi
' > "${TMP}/out.txt"
if grep -q "EXPECTED-FAIL" "${TMP}/out.txt" && ! grep -q "UNEXPECTED-SUCCESS" "${TMP}/out.txt"; then
    pass "真实错误仍报错（rc=1，不用成功语义吞掉）"
else
    fail "真实错误仍报错（rc=1，不用成功语义吞掉）" "out=[$(cat "${TMP}/out.txt")]"
fi
expect_stderr_has "失败报错含原始 rm 报错（诊断输出）" "Operation not permitted"
if [ -f "${WS42}-realerr/sub/inner.txt" ]; then
    pass "不可删条目仍在（如实反映清理未完成）"
else
    fail "不可删条目仍在（如实反映清理未完成）"
fi
chflags nouchg "${WS42}-realerr/sub/inner.txt" 2>/dev/null; rm -rf "${WS42}-realerr"

# -------------------------------------------
# newest-wins strict 语境（2026-12-19 业主定「只发布一版最新代码」）
# lenient 撤销回归：同层更新班 live 即让位，不等其交付；api↔static 不互斥；
# .deploying 保护窗收窄到执行段（Jenkinsfile 侧 needle）。
# 行为用例用假 curl 桩探活（不碰真 Jenkins），HOME 重定向到临时 state 目录，
# 哨兵文件用 903xxx 假班号避免撞真班 /tmp 标记。
# -------------------------------------------
echo "[Needle] newest-wins strict 静态守卫"
need "Jenkinsfile.apps 不再导出 lenient（审批窗时代语义防回潮）" "! grep -q 'NODA_SUPERSEDE_MODE=lenient' $JENKINSFILE_APPS"
need "Deploy Prod 入口显式 strict（默认值之上的自文档化）" "grep -q 'NODA_SUPERSEDE_MODE=strict' $JENKINSFILE_APPS"
need ".deploying 标记在资源门禁之后才写（保护窗只覆盖执行段）" "grep -A8 'pipeline_resource_gate' $JENKINSFILE_APPS | grep -q 'pipeline_supersede_mark_deploying'"

echo "[Case S] newest-wins 扫描：strict 让位语义"
SUP_HOME="$TMP/sup-home"
SUP_BUILDING="$TMP/sup-building.list"   # 假 Jenkins 判活的班号列表
export SUP_BUILDING
SUP_STATE="$SUP_HOME/.jenkins/noda-apps-state/nearby"
mkdir -p "$SUP_HOME/bin" "$SUP_STATE"
cat > "$SUP_HOME/bin/curl" <<'EOF'
#!/bin/bash
# supersede 测试假 curl：只应答 building 探活；stop POST 不会发生
#（fixture 无凭据，_supersede_resolve_auth 失败先于 POST）
url=""
for a in "$@"; do case "$a" in http*) url="$a";; esac; done
case "$url" in
  *"/api/json?tree=building"*)
    n=$(printf '%s' "$url" | sed -n 's#.*/job/noda-apps/\([0-9]*\)/api.*#\1#p')
    if [ -n "$n" ] && grep -qx "$n" "$SUP_BUILDING" 2>/dev/null; then
      printf '{"building":true}'
    else
      printf '{"building":false}'
    fi ;;
  *) echo "fake curl: 拒绝未预期的调用: $*" >&2; exit 127 ;;
esac
EOF
chmod +x "$SUP_HOME/bin/curl"

reset_sup()
{
    : > "$SUP_BUILDING"
    rm -rf "$SUP_STATE"
    mkdir -p "$SUP_STATE"
}

# S1 strict 回归核心：同层更新班 live（未交付）→ 让位 rc=2 + 哨兵带超越班号
reset_sup
printf '903002\n' > "$SUP_BUILDING"
printf '903002.api.live' > "$SUP_STATE/903002.api.live"
run_case '
export HOME='"$SUP_HOME"'
export PATH='"$SUP_HOME"'/bin:$PATH
export BUILD_NUMBER=903001 PRODUCT=nearby LAYER=api
rm -f /tmp/noda-superseded-903001.flag
pipeline_supersede_scan
exit $?
'
expect_rc "S1 strict：同层更新班 live 未交付 → 让位 rc=2（不等交付）" "$?" 2
expect_eq "S1 哨兵写超越班号" "$(cat /tmp/noda-superseded-903001.flag 2>/dev/null)" "903002"
rm -f /tmp/noda-superseded-903001.flag

# S2 跨层不互斥：更新班是 static、本班 api → 各发布各的产物，不让位
reset_sup
printf '903102\n' > "$SUP_BUILDING"
printf '903102.static.live' > "$SUP_STATE/903102.static.live"
run_case '
export HOME='"$SUP_HOME"'
export PATH='"$SUP_HOME"'/bin:$PATH
export BUILD_NUMBER=903101 PRODUCT=nearby LAYER=api
rm -f /tmp/noda-superseded-903101.flag
pipeline_supersede_scan
exit $?
'
expect_rc "S2 跨层（api vs static）不互斥 → rc=0 并行照旧" "$?" 0
expect_eq "S2 无让位哨兵" "$(cat /tmp/noda-superseded-903101.flag 2>/dev/null)" ""

# S3 已交付超越：更新班 .done=SUCCESS → 让位（任何语境都让）
reset_sup
printf 'SUCCESS' > "$SUP_STATE/903202.api.done"
run_case '
export HOME='"$SUP_HOME"'
export PATH='"$SUP_HOME"'/bin:$PATH
export BUILD_NUMBER=903201 PRODUCT=nearby LAYER=api
rm -f /tmp/noda-superseded-903201.flag
pipeline_supersede_scan
exit $?
'
expect_rc "S3 更新班已 SUCCESS 交付 → 让位 rc=2" "$?" 2
rm -f /tmp/noda-superseded-903201.flag

# S4 本班即最新：更旧同层班 live → 不让位（主动中止旧班走凭据路径，
# fixture 无凭据降级跳过，rc 保持 0）
reset_sup
printf '903300\n' > "$SUP_BUILDING"
printf '903300.api.live' > "$SUP_STATE/903300.api.live"
run_case '
export HOME='"$SUP_HOME"'
export PATH='"$SUP_HOME"'/bin:$PATH
export BUILD_NUMBER=903301 PRODUCT=nearby LAYER=api
rm -f /tmp/noda-superseded-903301.flag
pipeline_supersede_scan
exit $?
'
expect_rc "S4 本班即最新（更旧班 live）→ rc=0 继续交付" "$?" 0
rm -f /tmp/noda-superseded-903301.flag

# ===========================================
# noda-infra#50：绿目录差量并行传输（rsync 分片）
# ===========================================
# 基线：单进程 rsync --files-from 逐文件 ~18 对象/秒（#2037：13,121 对象 725s），
# Deploy 段超 300s 门。修复：changed 清单按 _RSHARD_MIN=250 下限分片 +
# STATIC_RSYNC_PARALLEL（默认 8）进程并发同推同一 green 目录（文件集互斥），
# --whole-file 跳过 delta 基线读；分片失败不阻断（对齐 || true 语义，对账门收敛）；
# STATIC_RSYNC_PARALLEL=1 回退历史单进程路径（回滚锚）。
# 蓝绿语义红线：rsync 默认 temp+rename 断开硬链接——并行路径禁 --inplace。
# -------------------------------------------

echo "=== noda-infra#50 绿目录差量并行传输 ==="

# mk_changed N - 生成 N 行互不相同的清单（f0001.txt 形态）
mk_changed()
{
    local n="$1" out="$2" i fmt
    fmt="%0${#n}d"
    : > "$out"
    for ((i = 1; i <= n; i++)); do
        printf "f$(printf "$fmt" "$i").txt\n" >> "$out"
    done
}

echo "[Needle] 并行传输静态守卫"
need "_rsync_changed_parallel 函数已定义" "grep -q '^_rsync_changed_parallel()' $PS"
need "prod fs 差量路径已接线（_work/changed → 并行助手）" "grep -q '_rsync_changed_parallel \"\$_work/changed\"' $PS"
need "stg fs 差量路径已接线（_swork/changed → 并行助手）" "grep -q '_rsync_changed_parallel \"\$_swork/changed\"' $PS"
need "并发旋钮 STATIC_RSYNC_PARALLEL 存在（默认 8）" "grep -q '_RSYNC_PARALLEL_DEFAULT=8' $PS"
need "并行路径带 --whole-file（跳过 delta 基线读）" "grep -q -- '--files-from=\"\$_sh\" --whole-file' $PS"
need "蓝绿隔离红线：并行助手无 --inplace（temp+rename 断硬链接）" "! sed -n '/^_rsync_changed_parallel()/,/^}/p' $PS | grep -q -- '--inplace'"
need "回滚锚：=1 单进程回退分支保留" "grep -q '绿目录差量传输（单进程）' $PS"
need "差量传输链无 ControlMaster=auto（#2059 判例：mux 单连接串行化 45 对象/秒防回潮）" "! grep -q 'ControlMaster=auto' $PS"
need "错峰发射旋钮 STATIC_RSYNC_STAGGER（dropbear 未认证窗口 #2056 判例）" "grep -q '_RSYNC_STAGGER_DEFAULT=1' $PS"
need "分片失败 fail-closed（#2056 内容盲区判例：不带伤切换）" "grep -q '发布中止（蓝绿不切换，内容盲区判例 #2056）' $PS"

# mk_sh_case_env - 造一个被测函数可直接调用的临时环境
# 输出: CHANGED 文件路径（$1 行）
mk_sh_case_env()
{
    local n="$1"
    mk_changed "$n" "$TMP/p-changed.txt"
}

echo "[Case P1] 600 对象默认并发 → 多分片、并集=原清单、两两互斥、rc=0"
reset_case
mk_sh_case_env 600
run_case '
    export RSYNC_LOG='"${RSYNC_LOG}"' RSYNC_SHARD_UNION='"${RSYNC_SHARD_UNION}"'
    export STATIC_RSYNC_STAGGER=0
    export PATH='"${STUB_DIR}"':$PATH
    _rsync_changed_parallel "'"${TMP}"'/p-changed.txt" /src /dst ""
    echo "rc=$?"
' > "${TMP}/out.txt"
expect_rc "并行分片全成功" "$(tail -1 "${TMP}/out.txt" | awk -F= '{print $2}')" 0
P1_N="$(grep -c '^rsync ' "${RSYNC_LOG}")"
if [ "${P1_N}" -ge 2 ] && [ "${P1_N}" -le 8 ]; then
    pass "分片数合理（2..8，实际 ${P1_N}）"
else
    fail "分片数合理（2..8，实际 ${P1_N}）"
fi
expect_eq "分片并集 == 原清单（无丢行）" "$(sort "${TMP}/p-changed.txt")" "$(sort "${RSYNC_SHARD_UNION}")"
expect_eq "分片两两互斥（无重复行）" "" "$(sort "${RSYNC_SHARD_UNION}" | uniq -d)"
expect_eq "并行分片带 --whole-file（全部调用）" "yes" "$(awk '{print $3}' "${RSYNC_LOG}" | sed 's/^whole=//' | sort -u | tr -d '\n')"
expect_eq "并行分片同推同一目标目录（单 dst）" "$(awk '{print $NF}' "${RSYNC_LOG}" | sort -u | wc -l | tr -d ' ')" "1"

echo "[Case P2] STATIC_RSYNC_PARALLEL=1 → 单进程回退（legacy 语义：无 --whole-file）"
reset_case
mk_sh_case_env 600
run_case '
    export RSYNC_LOG='"${RSYNC_LOG}"' RSYNC_SHARD_UNION='"${RSYNC_SHARD_UNION}"'
    export STATIC_RSYNC_PARALLEL=1
    export PATH='"${STUB_DIR}"':$PATH
    _rsync_changed_parallel "'"${TMP}"'/p-changed.txt" /src /dst ""
    echo "rc=$?"
' > "${TMP}/out.txt"
expect_rc "单进程回退 rc=0" "$(tail -1 "${TMP}/out.txt" | awk -F= '{print $2}')" 0
expect_eq "恰好 1 次 rsync 调用" "1" "$(grep -c '^rsync ' "${RSYNC_LOG}")"
expect_eq "files-from 直指原清单（非分片）" "${TMP}/p-changed.txt" "$(sed -n 's/^rsync ff=\([^ ]*\).*/\1/p' "${RSYNC_LOG}")"
expect_eq "legacy 路径不带 --whole-file" "no" "$(awk '{print $3}' "${RSYNC_LOG}" | sed 's/^whole=//')"
expect_eq "回退路径并集 == 原清单" "$(sort "${TMP}/p-changed.txt")" "$(sort "${RSYNC_SHARD_UNION}")"

echo "[Case P3] 200 对象（≤250 下限）→ 收敛单进程（不空起多进程）"
reset_case
mk_sh_case_env 200
run_case '
    export RSYNC_LOG='"${RSYNC_LOG}"' RSYNC_SHARD_UNION='"${RSYNC_SHARD_UNION}"'
    export PATH='"${STUB_DIR}"':$PATH
    _rsync_changed_parallel "'"${TMP}"'/p-changed.txt" /src /dst ""
    echo "rc=$?"
' > "${TMP}/out.txt"
expect_rc "小清单 rc=0" "$(tail -1 "${TMP}/out.txt" | awk -F= '{print $2}')" 0
expect_eq "小清单恰好 1 次调用" "1" "$(grep -c '^rsync ' "${RSYNC_LOG}")"

echo "[Case P4] 分片失败 fail-closed（#2056 内容盲区判例：rc=1 中止发布不切换）"
reset_case
mk_sh_case_env 600
run_case '
    export RSYNC_LOG='"${RSYNC_LOG}"' RSYNC_SHARD_UNION='"${RSYNC_SHARD_UNION}"'
    export STATIC_RSYNC_STAGGER=0
    export TEST_RSYNC_FAIL_IF=shard.ab
    export PATH='"${STUB_DIR}"':$PATH
    if _rsync_changed_parallel "'"${TMP}"'/p-changed.txt" /src /dst ""; then
        echo "rc=0"
    else
        echo "rc=1"
    fi
' > "${TMP}/out.txt" 2>>"${STDERR_LOG}"
expect_rc "单分片失败整体 rc=1（fail-closed，调用方 set -e 中止发布）" "$(tail -1 "${TMP}/out.txt" | awk -F= '{print $2}')" 1
# log_warn/log_error 走 stdout（log.sh 口径）——失败留痕在 out.txt 断言
if grep -qE "并行分片.*失败" "${TMP}/out.txt"; then
    pass "失败分片留痕（分片失败告警）"
else
    fail "失败分片留痕（分片失败告警）" "out=[$(cat "${TMP}/out.txt")]"
fi
expect_stderr_has "中止语义留痕（log_error→stderr，不切换，内容盲区判例）" "发布中止（蓝绿不切换"
P4_N="$(grep -c '^rsync ' "${RSYNC_LOG}")"
if [ "${P4_N}" -ge 2 ]; then
    pass "失败前后各分片均已尝试（${P4_N} 次调用）"
else
    fail "失败前后各分片均已尝试（${P4_N} 次调用）"
fi

echo "[Case P5] prod fs 口径：ssh 命令串透传（-e 参数出现在全部调用中）"
reset_case
mk_sh_case_env 600
run_case '
    export RSYNC_LOG='"${RSYNC_LOG}"' RSYNC_SHARD_UNION='"${RSYNC_SHARD_UNION}"'
    export STATIC_RSYNC_STAGGER=0
    export PATH='"${STUB_DIR}"':$PATH
    _rsync_changed_parallel "'"${TMP}"'/p-changed.txt" /src /dst "ssh -i /tmp/k"
    echo "rc=$?"
' > "${TMP}/out.txt"
expect_rc "带 ssh 口径 rc=0" "$(tail -1 "${TMP}/out.txt" | awk -F= '{print $2}')" 0
P5_N="$(grep -c '^rsync ' "${RSYNC_LOG}")"
expect_eq "ssh 命令串透传至全部 ${P5_N} 次调用" "${P5_N}" "$(grep -c 'ssh=yes' "${RSYNC_LOG}")"

echo "=== 结果: ${PASS} passed, ${FAIL} failed ==="
if [ "${FAIL}" -gt 0 ]; then
    exit 1
fi
exit 0
