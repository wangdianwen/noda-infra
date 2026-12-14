#!/bin/bash
# ============================================
# docker_image_retention 宽限期保护测试（issue #39）
# ============================================
# 事故判例（noda-apps #1800）：并行构建窗口里，另一构建的 retention 把本构建
# 刚 buildx --load 的镜像按「保留最新 N 个、其余 rmi -f」删掉 → compose 拉镜像
# 403 → preprod 502×30 → 整构建 FAILURE。修复：删除候选中「创建于最近
# IMAGE_RETENTION_GRACE_MIN（默认 30）分钟内」的镜像一律跳过。
#
# 本测试不碰真 Docker：PATH 前置 fake docker stub（只响应 images/rmi 两个子命令，
# 其余命令 exit 127 防误触真 daemon），rmi 调用记入日志文件供断言。
# 可独立运行；全部通过退出 0，任一失败退出 1。
#
# 用法: bash scripts/tests/test-image-retention.sh
# ============================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

PASS=0
FAIL=0
TMPDIR_TEST="$(mktemp -d /tmp/noda-retention-test.XXXXXX)"
trap 'rm -rf "$TMPDIR_TEST"' EXIT

FIXTURE_FILE="${TMPDIR_TEST}/images.txt"
RMI_LOG="${TMPDIR_TEST}/rmi.log"

# ts_ago_min N - 输出 N 分钟前的 docker CreatedAt 字符串（解析与被测函数同源）
ts_ago_min()
{
    local mins="$1"
    date -u -v-"${mins}"M '+%Y-%m-%d %H:%M:%S %z' 2>/dev/null \
        || date -u -d "${mins} minutes ago" '+%Y-%m-%d %H:%M:%S %z' 2>/dev/null
}

# fake docker stub——被测函数运行时的 PATH 首位
cat > "${TMPDIR_TEST}/docker" <<EOF
#!/bin/bash
# fake docker: 只允许 images / rmi，其余一律拒绝（防误触真 daemon）
case "\$1" in
    images)
        cat "${FIXTURE_FILE}"
        ;;
    rmi)
        shift
        for a in "\$@"; do
            [ "\$a" = "-f" ] && continue
            echo "\$a" >> "${RMI_LOG}"
        done
        exit 0
        ;;
    *)
        echo "fake docker: 拒绝未预期的调用: \$*" >&2
        exit 127
        ;;
esac
EOF
chmod +x "${TMPDIR_TEST}/docker"

# 加载被测库（log.sh → image-cleanup.sh），再前置 fake docker PATH
# （image-cleanup.sh source 时会把自己的系统路径插到 PATH 首位，须在其后再插）
# shellcheck source=../lib/log.sh
source "${PROJECT_ROOT}/scripts/lib/log.sh"
# shellcheck source=../lib/image-cleanup.sh
source "${PROJECT_ROOT}/scripts/lib/image-cleanup.sh"
export PATH="${TMPDIR_TEST}:${PATH}"

# remote_exec stub——remote 模式下被测函数经它执行 docker 命令串（走同一 fake docker）
remote_exec()
{
    eval "$1"
}

# 库级默认值快照（image-cleanup.sh source 时已定义），供 reset_case 恢复
IMAGE_KEEP_DEFAULT="${IMAGE_KEEP}"
IMAGE_RETENTION_GRACE_MIN_DEFAULT="${IMAGE_RETENTION_GRACE_MIN:-30}"

# reset_case - 每个 case 前重置 fixture / rmi 日志 / 环境变量
# 注意：不能 unset——被测函数在 set -u 环境下展开 ${2:-${IMAGE_KEEP}}，
# unset 会触发 unbound variable 直接终止脚本（生产里 source 库时已落默认值，
# 这里同样恢复默认值，语义与真实调用环境一致）
reset_case()
{
    : > "${FIXTURE_FILE}"
    : > "${RMI_LOG}"
    export IMAGE_KEEP="${IMAGE_KEEP_DEFAULT}"
    export IMAGE_RETENTION_GRACE_MIN="${IMAGE_RETENTION_GRACE_MIN_DEFAULT}"
}

# add_image ID AGE_MIN [CREATED_AT_OVERRIDE] - 追加一行 fixture
add_image()
{
    local id="$1" age="$2" ts="${3:-}"
    [ -n "${ts}" ] || ts=$(ts_ago_min "${age}")
    printf '%s %s\n' "${ts}" "${id}" >> "${FIXTURE_FILE}"
}

# deleted_ids - 输出 rmi 日志内容（排序后，供比对）
deleted_ids()
{
    sort "${RMI_LOG}" 2>/dev/null
}

# assert_case 名字 期望删除ID列表... - 比对 rmi 日志
assert_case()
{
    local name="$1"; shift
    local expected
    expected=$(printf '%s\n' "$@" | sort 2>/dev/null)
    local actual
    actual=$(deleted_ids)
    if [ "${expected}" = "${actual}" ]; then
        echo "  PASS: ${name}"
        PASS=$((PASS + 1))
        return 0
    else
        echo "  FAIL: ${name}"
        echo "    期望删除: [$(echo "${expected}" | tr '\n' ' ')]"
        echo "    实际删除: [$(echo "${actual}" | tr '\n' ' ')]"
        FAIL=$((FAIL + 1))
        return 1
    fi
}

echo "=== docker_image_retention 宽限期保护测试（issue #39）==="

# -------------------------------------------
# Case 1: 宽限期核心场景——并行在途构建刚产的镜像（排名第 3 新）不被删
# own=1min / peerA=3min / peerB=4min(宽限期内候选) / old=2h(期外候选)
# keep=2 → 候选 = peerB + old；peerB 受保护，old 照删（#1800 判例复刻）
# -------------------------------------------
echo "[Case 1] 宽限期内的删除候选被跳过（并行在途构建保护）"
reset_case
add_image aaaaaaaaaaaa 1
add_image bbbbbbbbbbbb 3
add_image cccccccccccc 4
add_image dddddddddddd 120
docker_image_retention noda-api >/dev/null 2>&1
rc=$?
assert_case "仅删除期外旧镜像 dddddddddddd，宽限期内 cccccccccccc 受保护" dddddddddddd
if [ "${rc}" -eq 0 ]; then echo "  PASS: 退出码 0"; PASS=$((PASS + 1)); else echo "  FAIL: 退出码 ${rc}"; FAIL=$((FAIL + 1)); fi

# -------------------------------------------
# Case 2: 期外候选照删——retention 本职不受影响
# fresh=1min / mid=2h / old=3h，keep=2 → 候选 old(3h) 删
# -------------------------------------------
echo "[Case 2] 宽限期外的旧镜像照常回收"
reset_case
add_image eeeeeeeeeeee 1
add_image ffffffffffff 120
add_image 000000000000 180
docker_image_retention noda-api >/dev/null 2>&1
assert_case "仅删除最旧 000000000000" 000000000000

# -------------------------------------------
# Case 3: IMAGE_KEEP 边界——total <= keep 时不删任何镜像
# -------------------------------------------
echo "[Case 3] 镜像数 <= IMAGE_KEEP 时零删除"
reset_case
add_image 111111111111 5
add_image 222222222222 2
docker_image_retention noda-api >/dev/null 2>&1
assert_case "2 个镜像 keep=2，无删除"

# -------------------------------------------
# Case 4: 全部候选都在宽限期内 → 本轮零删除
# fresh=1min / fresh=2min / fresh=3min，keep=2 → 唯一候选(3min)受保护
# -------------------------------------------
echo "[Case 4] 全部候选在宽限期内 → 本轮不删"
reset_case
add_image 333333333333 1
add_image 444444444444 2
add_image 555555555555 3
docker_image_retention noda-api >/dev/null 2>&1
assert_case "候选 555555555555(3min) 受保护，零删除"

# -------------------------------------------
# Case 5: IMAGE_RETENTION_GRACE_MIN=0 → 关闭保护，恢复旧行为
# 同 Case 1 fixture，候选 peerB(4min)+old(2h) 全删
# -------------------------------------------
echo "[Case 5] GRACE=0 关闭保护（旧行为回归）"
reset_case
export IMAGE_RETENTION_GRACE_MIN=0
add_image aaaaaaaaaaaa 1
add_image bbbbbbbbbbbb 3
add_image cccccccccccc 4
add_image dddddddddddd 120
docker_image_retention noda-api >/dev/null 2>&1
assert_case "GRACE=0 时候选全删（旧行为）" cccccccccccc dddddddddddd

# -------------------------------------------
# Case 6: IMAGE_KEEP=1 + 宽限期组合
# fresh=1min / mid=3min(候选,受保护) / old=2h(候选,删除)
# -------------------------------------------
echo "[Case 6] 传参 keep=1 与宽限期组合"
reset_case
add_image 666666666666 1
add_image 777777777777 3
add_image 888888888888 120
docker_image_retention noda-api 1 >/dev/null 2>&1
assert_case "keep=1：删 888888888888，保护 777777777777" 888888888888

# -------------------------------------------
# Case 7: remote 模式同等宽限语义（r4s 侧经 remote_exec 执行）
# -------------------------------------------
echo "[Case 7] remote 模式宽限期保护"
reset_case
add_image 999999999999 1
add_image aaaaaaaaaaaa 3
add_image bbbbbbbbbbbb 4
add_image cccccccccccc 120
docker_image_retention noda-api 2 remote >/dev/null 2>&1
assert_case "remote：仅删除期外 cccccccccccc" cccccccccccc

# -------------------------------------------
# Case 8: CreatedAt 解析失败 → 保守不删（宁可漏删不可误删）
# fresh=1min / garbage(解析失败) / old=2h，keep=1 → 候选 garbage+old
# 注：garbage 行字典序排在 ISO 日期之后，逆序后成第 2 候选
# -------------------------------------------
echo "[Case 8] CreatedAt 解析失败 → 保守跳过"
reset_case
add_image dddddddddddd 1
add_image eeeeeeeeeeee 0 "not-a-date xxxxxxxx"
add_image ffffffffffff 120
docker_image_retention noda-api 1 >/dev/null 2>&1
assert_case "解析失败的 eeeeeeeeeeee 不删，仅删期外 ffffffffffff" ffffffffffff

# -------------------------------------------
# Case 9: IMAGE_KEEP 环境变量生效 + 宽限期并存
# IMAGE_KEEP=3：fresh=1min / fresh=3min / mid=2h / old=3h
# → 候选 old(3h) 删；keep=3 覆盖 mid(2h) 不进候选
# -------------------------------------------
echo "[Case 9] IMAGE_KEEP 环境变量与宽限期并存"
reset_case
export IMAGE_KEEP=3
add_image aaaaaaaaaaaa 1
add_image bbbbbbbbbbbb 3
add_image cccccccccccc 120
add_image dddddddddddd 180
docker_image_retention noda-api >/dev/null 2>&1
assert_case "IMAGE_KEEP=3：仅删 dddddddddddd" dddddddddddd

# -------------------------------------------
# Case 10: GRACE 覆盖窗口够大时近期镜像全保（口径演示：30min 默认 vs 自定义 1min）
# fresh=1min / fresh=3min / old=10min，IMAGE_RETENTION_GRACE_MIN=1 keep=1
# → 候选 3min、10min 均超 1min 窗口 → 全删（证明窗口值真实生效）
# -------------------------------------------
echo "[Case 10] 自定义宽限窗口（1min）真实生效"
reset_case
export IMAGE_RETENTION_GRACE_MIN=1
add_image aaaaaaaaaaaa 1
add_image bbbbbbbbbbbb 3
add_image cccccccccccc 10
docker_image_retention noda-api 1 >/dev/null 2>&1
assert_case "GRACE=1min：候选 3min/10min 均超窗，全删" bbbbbbbbbbbb cccccccccccc

# -------------------------------------------
# Case 11: 生产语境兼容——pipeline-stages.sh 以 set -euo pipefail 运行，
# 函数内部任何非零中间命令不得炸掉整个 shell
# -------------------------------------------
echo "[Case 11] set -euo pipefail 生产语境兼容"
reset_case
add_image aaaaaaaaaaaa 1
add_image bbbbbbbbbbbb 3
add_image cccccccccccc 4
add_image dddddddddddd 120
(
    set -euo pipefail
    docker_image_retention noda-api >/dev/null 2>&1
)
rc=$?
if [ "${rc}" -eq 0 ]; then
    echo "  PASS: errexit+pipefail 环境下调用不炸（退出码 0）"
    PASS=$((PASS + 1))
else
    echo "  FAIL: errexit+pipefail 环境下异常退出（退出码 ${rc}）"
    FAIL=$((FAIL + 1))
fi
assert_case "同场景删除行为一致：仅删期外 dddddddddddd" dddddddddddd

echo "=== 结果: ${PASS} passed, ${FAIL} failed ==="
if [ "${FAIL}" -gt 0 ]; then
    exit 1
fi
exit 0
