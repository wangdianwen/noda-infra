#!/bin/bash
# ============================================
# jenkins-ws-deep-clean.sh — failed/aborted 班次 ws 深清，操作员工具（#29 AC②）
# ============================================
# 定位：disk-guard.sh 已把同一套深清（clean_failed_slot_products）作为 hourly
# LaunchAgent（com.noda.disk-guard）恒跑段自动执行；本脚本是操作员手动入口
# （巡检、发版前盘面收敛、事后复核用），不另挂 LaunchAgent。
#
# 逻辑零复制：直接 source disk-guard.sh 的库段（main() 之前的全部函数与变量，
# 与 tests/disk-guard-slots.test.sh 同款手法），天然继承：
#   - 三重门（槽位终态 FAILURE/ABORTED + pgrep 判活 + 30min 静默/.noda-locks
#     6.5h 竞态防护；API 不可达 fail-closed）——只清「非在役」；
#   - 回收清单（node_modules/.turbo/.swc/web/.next/web/out/e2e 产物、git
#     tmp_pack 中断拉取残留、中断克隆整目录恢复）；.git 克隆本体/源码/public/
#     .noda-* 台账（ws 根）/@tmp 红线不碰；
#   - 2026-12-16 builds API 惰性桩回归修复（tree= 字段查询 + 塌缩防线）。
#
# 与 disk-guard 调用方式的差异（本脚本的三点增值）：
#   1. 默认 dry-run（disk-guard 生产路径默认实跑）；--apply 才动手
#   2. 前后 df 对比 + 释放量汇总 + fail-closed 显式退出码
#   3. shared/ 红线启动断言（ws 根命中 shared/ 即退出码 2 拒跑；库段另有
#      per-ws/per-target 双层守卫，见 disk-guard.sh shared_guard_ok）
#
# 用法：
#   jenkins-ws-deep-clean.sh              # dry-run（默认）：只评估并打印将删清单
#   jenkins-ws-deep-clean.sh --apply      # 实际执行
#   jenkins-ws-deep-clean.sh --help
# 退出码：0 正常完成（含全部槽位被门跳过的情形）；1 fail-closed（Jenkins
# API 不可达/解析失败，本轮未做任何回收评估——幂等，可随时重跑）；2 用法错误。
# 环境变量：与 disk-guard.sh 共用（NODA_GUARD_JENKINS_WS_ROOT / NODA_GUARD_WS_SLOTS /
# NODA_GUARD_SLOT_MODULI / NODA_GUARD_JENKINS_ADMIN_ENV 等）。
# ============================================

set -uo pipefail

SELF="$(cd "$(dirname "${BASH_SOURCE:-$0}")" && pwd)"
GUARD="$SELF/disk-guard.sh"
[ -f "$GUARD" ] || { echo "缺少 disk-guard.sh: $GUARD" >&2; exit 2; }

APPLY=""
for a in "$@"; do
    case "$a" in
        --apply)   APPLY=1 ;;
        --dry-run) APPLY="" ;;
        -h|--help) grep -E '^# ' "$0" | sed 's/^# \{0,1\}//' | head -40; exit 0 ;;
        *)         echo "未知参数: ${a}（用法见 --help）" >&2; exit 2 ;;
    esac
done

# 载入库段（不触发 disk-guard 的 main()）
LIB="$(mktemp /tmp/noda-ws-deepclean-lib.XXXXXX)"
trap 'rm -f "$LIB"' EXIT
awk '/^main\(\)$/{exit} {print}' "$GUARD" > "$LIB"
# shellcheck disable=SC1090
. "$LIB"

# 模式语义在本脚本内重定义：默认 dry-run，--apply 才实跑（覆盖库段自带的
# $1=--dry-run 解析——source 时 positional 参数是本脚本的参数）
DRY_RUN=""
[ -z "$APPLY" ] && DRY_RUN="1"

# shared/ 红线启动断言（#29 红线，2026-12-16）：ws 根字符串与物理解析均不得
# 命中 shared/（STG_STATIC_ROOT 在役）。库段的 per-ws 守卫（shared_guard_ok/
# do_rm_checked）是第二层；这里是入口层——配置错的 ws 根直接拒跑。
if ! shared_guard_ok "$JENKINS_WS_ROOT"; then
    log "⛔ shared 红线守卫：ws 根 ${JENKINS_WS_ROOT} 解析命中 shared/，拒绝执行"
    exit 2
fi

MODE="APPLY（实跑）"
[ -n "$DRY_RUN" ] && MODE="DRY-RUN（默认，不动手）"

before=$(free_gb); [ -n "$before" ] || before=0
log "=================================================================="
log "failed-ws 深清开始（模式: ${MODE}）清前可用 ${before}G"

OUT=$(clean_failed_slot_products)
printf '%s\n' "$OUT"

after=$(free_gb); [ -n "$after" ] || after=0

# 汇总：各槽位「深清完成，回收约 NMB」行求和；fail-closed 检测
freed_total=0
nmb=$(printf '%s\n' "$OUT" | grep -o '回收约 [0-9][0-9]*MB' | grep -o '[0-9][0-9]*' | awk '{s+=$1} END{print s+0}')
[ -n "$nmb" ] && freed_total="$nmb"

if printf '%s\n' "$OUT" | grep -q "API 不可达，fail-closed"; then
    log "fail-closed：Jenkins builds API 不可达/解析失败，本轮未评估任何槽位（可稍后重跑）"
    log "清后可用: ${after}G（清理未执行）"
    exit 1
fi

log "=================================================================="
if [ -n "$DRY_RUN" ]; then
    log "深清评估结束（${MODE}）: 预计释放约 ${freed_total}MB（未动手；加 --apply 实跑） | 当前可用 ${after}G"
else
    log "深清结束（${MODE}）: 释放约 ${freed_total}MB | 清前 ${before}G → 清后 ${after}G"
    [ "$after" -gt "$before" ] && log "（注：清后 df 还受并发写入影响，差额非全等于释放量）"
fi
exit 0
