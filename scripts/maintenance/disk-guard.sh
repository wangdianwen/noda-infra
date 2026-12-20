#!/bin/bash
# ============================================
# disk-guard.sh — Mac mini 磁盘阈值守卫（每日 cron 承载调度）
# ============================================
# 背景（2026-11-01）：mini 228G 盘约每 5 天灌满一次。主导项 = Jenkins 每次构建
# 落地 8-15G 的 nearby/web/out 静态导出（已在 Jenkinsfile.apps post always 根治），
# 其余为 noda-buildcache / zcode 日志 / Docker 安装残留 / 各类更新缓存等再生项。
# 本脚本是兜底层：阈值驱动，不再依赖人肉发现磁盘满。
#
# 分级（对 /System/Volumes/Data 的 avail；目标 65G，2026-12-13 用户拍板 #32）：
#   FREE >= 75G        仅记录 + 心跳（目标 +10G 缓冲）
#   65G <= FREE < 75G  安全缓存清单 + 泳道清道夫
#   FREE <  65G        上述 + Jenkins 空闲工作区 + 完工产物 + dev 构建产物
#   failed 槽位深清 / 溢出工作区回收：恒跑（自带在途门）
#   （水位告警 2026-12-13 起由两级水位告警取代旧 <20G 单级，见下）
#
# issue #29 扩展（2026-12-13，ENOSPC 三连遗留）：
#   AC① 水位两级告警：avail <15G 预警 / <8G 告警，TG 走既有 website-gate 通道，
#       同级 6h 冷却 + 升级即报 + 恢复通知；取代旧「清理后 <20G 单级告警」。
#       清理前/后各评估一次（升级即时可见）
#   AC② failed 槽位深清：终态 FAILURE/ABORTED 的 ws-N 回收可再生残留
#       （node_modules/web/.next/web/out/e2e 截图等），三重门（终态/判活/静默+锁）
#   调度已从每日 07:10 改为每小时（deployed plist 2026-12-01 起实际为
#   StartInterval 3600，仓内 plist 本次同步收编，心跳描述 hourly）
#
# 2026-12-16 追补（builds API 惰性桩回归 + 中断克隆残留）：
#   - 本控制器 api/json 全量查询开始返回 Run 惰性桩（仅 _class/number/url，
#     无 building/result），槽位终态判定全变 UNKNOWN、in_flight 集恒空，
#     三类 Jenkins 清理全被 fail-closed 跳过（当日 01:20 日志实证）。
#     fetch_jenkins_builds_cache 改以 tree= 字段查询为主（强制实体化、字段
#     齐全）+ 塌缩防线（与全量桩列表 max(number) 交叉核对，#1841 判例）。
#   - failed 槽位深清增补中断克隆残留回收：git tmp_pack_* 临时 pack（ws-1
#     #1853 拉取中断遗留 1.3G 判例）+ 「tmp_pack 存在且检出无有效 HEAD」
#     的死克隆整体回收（下班次自动重克隆；有效克隆与源码红线不碰）。
#   - 操作员手动入口：scripts/maintenance/jenkins-ws-deep-clean.sh（默认
#     dry-run，复用本脚本库段同款三重门；调度仍由本脚本 hourly 恒跑承载）
#
# 红线（永不触碰，2026-10-25/27 清理纪要与保留规则）：
#   - docker volume prune（dangling 卷 jenkins-gocache/jenkins-gomodcache 是
#     Jenkins 构建缓存，勿删）
#   - docker image prune -a（未使用非 dangling 镜像含 noda-rollback 回滚候选）
#   - ~/Library/Caches/go-build、~/go/pkg/mod、ms-playwright、huggingface
#     （hindsight 本地 embedding 模型）、Chrome/微信缓存、.ollama、.zcode/cli/db
#   - Jenkins 所有 @tmp 目录（r4s:5001 反向隧道密钥在 ws-1@tmp）
#   - 有活跃 durable 任务或 24h 内有文件活动的 ws
#
# 用法：disk-guard.sh [--dry-run]
# 心跳：脚本恒 exit 0，由 cron 行按退出码 hb ok/fail（同 container-update-check）。
# 日志：~/Library/Logs/noda-disk-guard.log（超 5MB 自动截尾）
# ============================================

set -uo pipefail

DRY_RUN=""
[ "${1:-}" = "--dry-run" ] && DRY_RUN="1"

LOG_FILE="${HOME}/Library/Logs/noda-disk-guard.log"
# NODA_GUARD_JENKINS_WS_ROOT 可覆盖（fixture 测试用，生产留空走默认路径）
JENKINS_WS_ROOT="${NODA_GUARD_JENKINS_WS_ROOT:-${HOME}/.jenkins/noda-apps}"
JENKINS_URL="${JENKINS_URL:-http://localhost:8080}"
# Jenkins API 凭据（2026-12-16 tree= 字段查询优先走管理员凭据；文件 gitignore
# 不入库，缺失时匿名查询——本控制器匿名 tree= 实测同样返回完整字段）
JENKINS_ADMIN_ENV="${NODA_GUARD_JENKINS_ADMIN_ENV:-$(cd "$(dirname "${BASH_SOURCE:-$0}")" 2>/dev/null && pwd)/../jenkins/config/jenkins-admin.env}"
JENKINS_ADMIN_USER=""; JENKINS_ADMIN_PASSWORD=""
if [ -f "$JENKINS_ADMIN_ENV" ]; then
    # shellcheck disable=SC1090
    . "$JENKINS_ADMIN_ENV" 2>/dev/null || true
fi

PROJECT_HOME="${HOME}/Project"

# ---- issue #29 AC① 水位两级阈值（env 可覆盖，供实测触发用；生产默认 15/8）----
WATERMARK_WARN_GB="${NODA_WATERMARK_WARN_GB:-15}"
WATERMARK_CRIT_GB="${NODA_WATERMARK_CRIT_GB:-8}"
WATERMARK_STATE_FILE="${HOME}/Library/Logs/noda-disk-watermark.state"
WATERMARK_COOLDOWN_SEC="${NODA_WATERMARK_COOLDOWN_SEC:-21600}"   # 同级 6h 冷却
# Jenkins builds 查询缓存（每轮取一次，供槽位终态判定复用）
JENKINS_BUILDS_CACHE=""
# Jenkins 家目录配额（2026-12-15 盘面战役）：~/.jenkins 总量硬顶，超限逐级回收。
# 硬顶不可低于单班构建峰值（nearby 静态班 .next 14G + out 6.8G 必须容得下），
# 默认 32G；NODA_GUARD_JENKINS_QUOTA_MB 直接给 MB（测试用），或 QUOTA_GB 给 GB。
JENKINS_HOME_DIR="${NODA_GUARD_JENKINS_HOME:-${HOME}/.jenkins}"
NODA_GUARD_JENKINS_QUOTA_MB="${NODA_GUARD_JENKINS_QUOTA_MB:-}"
# 槽位轮换取模数——必须与 jenkins/Jenkinsfile.apps 的 customWorkspace
# （BUILD_NUMBER % N）一致：本脚本靠「班次号 % N = 槽位」判定哪个槽位在途，
# 不一致会把在途工作区当空闲清理（#1743 同类事故）。2026-12-13 由 4 收敛为 2（#32）。
WS_SLOTS="${NODA_GUARD_WS_SLOTS:-2}"
# 槽位取模在 Jenkinsfile.apps 历史上只出现过 2 和 4（2026-12-13 由 4 收敛为 2）。
# 在途保护与槽位状态判定同时按 {WS_SLOTS} ∪ SLOT_MODULI 计算：任何一端被单独
# 改动（回滚了 Jenkinsfile 没回滚守卫、或反之、或推送后首个班次才读到新文件），
# 在途班次实际所在的槽位仍在保护名单里。失同步的后果因此从「误清在途产物」
# （#1743 同类事故）降为「多保护一个不存在的槽位」。改 Jenkinsfile 取模数时
# 把新值加进这里，并同步 WS_SLOTS。
SLOT_MODULI="${NODA_GUARD_SLOT_MODULI:-2 4}"

log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

# 简单日志截尾，防自身膨胀
rotate_log()
{
    [ -f "$LOG_FILE" ] || return 0
    local size
    size=$(stat -f%z "$LOG_FILE" 2>/dev/null || echo 0)
    if [ "$size" -gt 5242880 ]; then
        tail -n 2000 "$LOG_FILE" > "$LOG_FILE.tmp" && mv "$LOG_FILE.tmp" "$LOG_FILE"
    fi
}

free_gb()
{
    df -g /System/Volumes/Data 2>/dev/null | awk 'NR==2{print $4}'
}

do_rm()
{
    if [ -n "$DRY_RUN" ]; then
        log "  [dry-run] 将删除: $*"
    else
        rm -rf "$@" 2>/dev/null || true
    fi
}

# -------- shared/ 红线守卫（issue #29 红线，2026-12-16） --------
# ~/.jenkins/*/shared/ 是现役 preprod 静态挂载点（STG_STATIC_ROOT），一旦被清
# stg 后端标记自愈失守（noda-apps #1859-#1861 三连败判例）。规则：任何候选回收
# 路径含 shared 路径组件即拒绝——字符串层与物理层（symlink 经 pwd -P 解析）
# 双查，防「目录名干净、实体在 shared」的绕行。
shared_guard_ok()   # $1=候选路径；0=安全 / 1=命中 shared（拒绝）
{
    local p="$1" phys
    case "$p" in
        */shared | */shared/*) return 1 ;;
    esac
    if [ -d "$p" ]; then
        phys=$(cd "$p" 2>/dev/null && pwd -P) || return 0
    elif [ -e "$p" ]; then
        phys=$(cd "$(dirname "$p")" 2>/dev/null && pwd -P) || return 0
    else
        return 0
    fi
    case "$phys" in
        */shared | */shared/*) return 1 ;;
    esac
    return 0
}

do_rm_checked()   # shared 红线守卫版 do_rm：任一路径命中 shared 即整批拒绝
{                 # 返回 0=放行（含 dry-run 打印）/ 1=拒绝（调用方勿计释放量）
    local p
    for p in "$@"; do
        if ! shared_guard_ok "$p"; then
            log "  ⛔ shared 红线守卫拦截，拒绝删除: $p"
            return 1
        fi
    done
    do_rm "$@"
}

# docker 在跑 build 就绝不动缓存（同 lib/cleanup.sh 的并发保护口径）
docker_build_running()
{
    pgrep -f "docker build" >/dev/null 2>&1 || pgrep -f "docker.*buildx" >/dev/null 2>&1
}

# Jenkins API GET（$1=URL → stdout=响应体；失败输出空）。统一带 -g（禁 curl
# URL 通配展开——tree= 查询含 []{}，不加 -g 直接报 bad range，2026-12-16 实证）；
# 凭据可用时带 Basic Auth（匿名亦可用的控制器上等价）
jenkins_api_get()
{
    if [ -n "$JENKINS_ADMIN_USER" ] && [ -n "$JENKINS_ADMIN_PASSWORD" ]; then
        curl -fsgS --max-time 5 -u "$JENKINS_ADMIN_USER:$JENKINS_ADMIN_PASSWORD" "$1" 2>/dev/null
    else
        curl -fsgS --max-time 5 "$1" 2>/dev/null
    fi
}

# （2026-12-17 清理：原 jenkins_build_in_flight 全局在途检查已随 23a1bf3 槽位级
# 重构退化为死代码——活跃路径 fetch_jenkins_builds_cache + in_flight_slots 用的
# 是 12-16 修复后的字段级 tree= 查询；遗留函数停留在 12-15「全量可靠」误诊口径，
# 留着只会误导后来人，故删。）

# -------- 安全缓存清单（level 2 起跑） --------
clean_safe_caches()
{
    log "-- 安全缓存清单 --"
    do_rm "$HOME/.cache/noda-buildcache"
    do_rm "$HOME/Library/Caches/@zcodedesktop-updater"
    do_rm "$HOME/Library/Caches/pip"
    do_rm "$HOME/Library/Caches/node-gyp"
    do_rm "$HOME/Library/Application Support/com.docker.install/in_progress"
    find "$HOME/.zcode/cli/log" -type f -name '*.jsonl' -mtime +2 -delete 2>/dev/null || true
    find "$HOME/.zcode/cli/artifacts" -maxdepth 1 -type d -mtime +7 \
        -not -path "$HOME/.zcode/cli/artifacts" -exec rm -rf {} + 2>/dev/null || true

    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        if docker_build_running; then
            log "  检测到进行中的 docker build，跳过镜像/构建缓存 prune"
        else
            if [ -n "$DRY_RUN" ]; then
                log "  [dry-run] 将执行: docker image prune -f / docker builder prune -f"
            else
                docker image prune -f >/dev/null 2>&1 || true
                docker builder prune -f >/dev/null 2>&1 || true
            fi
        fi
    fi
}

# -------- Jenkins 空闲工作区（level 1） --------
# 判定空闲：无进程引用该 ws 路径，且 24h 内无文件活动。@tmp 一律不碰。
clean_jenkins_workspaces()
{
    [ -d "$JENKINS_WS_ROOT" ] || return 0
    log "-- Jenkins 空闲工作区（>24h 无活动且无进程引用）--"
    local ws
    for ws in "$JENKINS_WS_ROOT"/ws-*; do
        [ -d "$ws" ] || continue
        case "$(basename "$ws")" in *@tmp*) continue ;; esac
        # 有进程引用（durable 任务/构建脚本）→ 跳过
        if pgrep -f "jenkins/noda-apps/$(basename "$ws")" >/dev/null 2>&1; then
            log "  跳过 $(basename "$ws")（有进程引用）"
            continue
        fi
        # 24h 内有文件活动 → 跳过（-mmin 可移植；BSD find 的 -newermt 相对表达
        # 式会静默报错导致检查失效，2026-11-01 dry-run 实证）
        if find "$ws" -type f -mmin -1440 -print -quit 2>/dev/null | grep -q .; then
            log "  跳过 $(basename "$ws")（24h 内有活动）"
            continue
        fi
        log "  清理空闲工作区: $(basename "$ws")"
        do_rm "$ws"
    done
}

# -------- lane worktree janitor (level 1, 2026-11-29; storm aftermath reclaim) --------
clean_lane_worktrees()
{
    log "-- lane worktree janitor (proofs: clean + merged-into-main + no-process + 2h-no-source-activity) --"
    local repo="$PROJECT_HOME/noda-apps"
    [ -d "$repo/.git" ] || return 0
    local d n b base i
    local -a lanes=()
    for base in "$PROJECT_HOME/noda-wt" "$repo/.worktrees"; do
        [ -d "$base" ] || continue
        for d in "$base"/*/; do [ -d "$d" ] && lanes+=("$d"); done
    done
    # 与主仓平级的泳道 noda-apps-wt-*（2026-12-13 #1786 判例：三个泳道在 18:16-18:44
    # 各装了约 3G 的 node_modules，班次间隙的余量因此从约 35G 掉到 30G；守卫此前不认
    # 这个命名，既不清它们的构建产物，也不清已并入的空置泳道）。判据不变。
    for d in "$PROJECT_HOME"/noda-apps-wt-*/; do [ -d "$d" ] && lanes+=("$d"); done
    # 按下标遍历：bash 3.2 在 set -u 下展开空数组会报未定义
    for ((i = 0; i < ${#lanes[@]}; i++)); do
        d="${lanes[$i]}"
        n=$(basename "$d")
        if ! git -C "$repo" worktree list --porcelain 2>/dev/null | grep -qF "${d%/}"; then
            log "  skip $n (not a registered worktree)"
            continue
        fi
        b=$(git -C "$d" branch --show-current 2>/dev/null)
        if [ -z "$b" ]; then log "  skip $n (no branch)"; continue; fi
        if [ "$(git -C "$d" status --porcelain 2>/dev/null | wc -l | tr -d ' ')" != "0" ]; then
            log "  skip $n (dirty: uncommitted changes)"
            continue
        fi
        if [ "$(git -C "$repo" diff "main...$b" --stat 2>/dev/null | wc -l | tr -d ' ')" != "0" ]; then
            log "  skip $n (branch ahead of main: unmerged content)"
            continue
        fi
        if pgrep -f "${d%/}" >/dev/null 2>&1; then
            log "  skip $n (process referencing it)"
            continue
        fi
        if find "$d" -type f -mmin -120 -not -path "*/node_modules/*" \
            -not -path "*/.next/*" -not -path "*/out/*" -print -quit 2>/dev/null | grep -q .; then
            log "  skip $n (source activity within 2h)"
            continue
        fi
        # dry-run 必须真的不动手：此前 git worktree remove 不受 DRY_RUN 约束（只有兜底的
        # do_rm 看这个开关），--dry-run 检查时会真的移除已并入的空置泳道。
        # 2026-12-13 由 tests/disk-guard-slots.test.sh 场景 K 抓到。
        if [ -n "$DRY_RUN" ]; then
            log "  [dry-run] 将移除已并入的空置泳道: ${n}（分支 ${b} 保留）"
            continue
        fi
        log "  cleanup merged idle lane: $n (branch $b kept in repo)"
        git -C "$repo" worktree remove --force "${d%/}" >/dev/null 2>&1 || do_rm "$d"
    done
    git -C "$repo" worktree prune >/dev/null 2>&1 || true
}

# -------- 在途班次所占槽位集合 --------
# 输出空格分隔的槽位号（班次号对 WS_SLOTS 与 SLOT_MODULI 逐个取模的并集，无在途
# 则为空）。调用前须先 fetch_jenkins_builds_cache。解析失败返回非零——调用方必须整函数跳过
# （fail-closed）：空结果若被当成「无在途班次」，所有槽位都会失去保护，
# 在途工作区的产物会被当空闲清理（#1743 同类事故）。
in_flight_slots()
{
    python3 -c "
import json,sys
d=json.loads(sys.argv[1]); mods=[int(m) for m in sys.argv[2].split()]
print(' '.join(str(x) for x in sorted({b['number']%m for m in mods for b in d['builds'] if b['building']})))" \
        "$JENKINS_BUILDS_CACHE" "${WS_SLOTS} ${SLOT_MODULI}" 2>/dev/null
}

# -------- 完工班次产物清理（2026-12-10 增） --------
# Jenkinsfile 卫生步骤在下一班 Build 开头才清上一班产物；轮换槽位若长期
# 不被再次调度，产物（单班实测 nearby/web/.next 14G + out 4.4G）可滞留数日。
# 本函数对「无进程引用」的槽位即时清理产物（保留 node_modules/checkout/
# @tmp 密钥目录），与卫生步骤语义一致、时机提前。
#
# #1743 判例补丁（2026-12-10）：两层防审批门竞态——
#   ① 全局：Jenkins API building=true（含审批门等待态）→ 整函数跳过；
#   ② 单槽：.noda-locks-<build> 部署锁登记文件构建早期即创建、班次结束清理，
#      6.5h 内新鲜 = 班次仍可能停在审批门（GATE_WAIT_TOTAL=6h 上限 + 余量）。
clean_finished_build_products()
{
    # 精确版（2026-12-13）：旧逻辑「任何班次 in-flight 就跳过全部槽位」过度保守
    # （实证：ws-2 单槽 32G 滞留而其余槽位终态班次产物无人敢清）。改为按槽位
    # 精确判定——在途班次的槽位 = 班次号 % WS_SLOTS（Jenkinsfile customWorkspace），
    # 仅保护这些槽位；其余槽位若最新班次为终态（SUCCESS/FAILURE/ABORTED），
    # 其产物已推桶/已废弃，可清。pgrep 判活弃用：终态班次的 durable 残留
    # 进程与 ws-1@tmp 隧道 ssh 会造成永久假阳性。API 不可达仍 fail-closed。
    log "-- finished build products (per-slot API precision) --"
    [ -d "$JENKINS_WS_ROOT" ] || return 0
    local protected slot_list ws n t
    # 复用 #29 引入的 builds 缓存拉取（URL 已编码；失败= fail-closed 不清任何槽位）
    if ! fetch_jenkins_builds_cache; then
        log "  跳过（Jenkins API 不可达，fail-closed）"
        return 0
    fi
    slot_list=$(in_flight_slots) || {
        log "  skip (builds parse failed, fail-closed)"
        return 0
    }
    protected=" $slot_list "
    for ws in "$JENKINS_WS_ROOT"/ws-*; do
        [ -d "$ws" ] || continue
        n=$(basename "$ws")
        case "$n" in *@tmp*) continue ;; esac
        # 只处理主槽位 ws-<数字>。溢出工作区 ws-N@K 不走本函数：按目录名取槽位
        # 得到的是「N@K」，永远不在保护名单里，停在审批门的溢出班次产物会被当
        # 空闲清掉（#1743 同类事故）。溢出目录归 clean_overflow_workspaces。
        [[ "$n" =~ ^ws-[0-9]+$ ]] || continue
        slot=${n#ws-}
        case "$protected" in *" $slot "*) log "  skip ${n}（班次 in-flight 占用中）"; continue ;; esac
        for t in "$ws"/noda-apps/*/web/.next "$ws"/noda-apps/*/web/out \
                 "$ws"/noda-apps/e2e/playwright-report "$ws"/noda-apps/e2e/test-results \
                 "$ws"/noda-apps/e2e/coverage; do
            [ -d "$t" ] || continue
            log "  cleanup $n: ${t#$JENKINS_WS_ROOT/}"
            do_rm_checked "$t"
        done
    done
}


# -------- failed/aborted 班次槽位深清（issue #29 AC②，2026-12-13） --------
# #28 缺口补位：clean_finished_build_products 受全局 in-flight 门约束——长班次/
# 审批门等待窗口内（最长 6.5h），失败槽位的残留完全无人回收（2026-12-13 #1777
# ws-1 内 20G 失败残留判例）。本函数改按「槽位级」判定，与全局 in-flight 解耦。
# 轮换口径 BUILD_NUMBER % WS_SLOTS 定槽位归属（4 槽时期经 Jenkins 控制台日志对
# #1776-#1780 逐班实证，2026-12-13 起收敛为 2 槽），Jenkins builds API 一次拉取全场 build 终态缓存复用。
# 三重门（AND，任一不过=该槽位本轮不清）：
#   ① 终态：该槽位最新 build ∈ {FAILURE, ABORTED}；API 不可达=fail-closed
#      全函数跳过（同 #1743 判例口径：误清直接打挂发版，宁错过勿误删）
#   ② 判活：无进程引用该槽 ws-N/noda-apps 路径（精确到 noda-apps 子路径——
#      r4s:5001 反向隧道长驻进程命令行含 ws-N@tmp 密钥路径，不算对 ws 本体的
#      引用，2026-12-13 实证）
#   ③ 静默：30min 无文件活动 + .noda-locks-* 无 6.5h 内新鲜登记（审批门竞态
#      防护，同 clean_finished_build_products）
# 回收清单（可再生）：根 node_modules、.turbo/.swc、web/.next、web/out、
# e2e/{node_modules,gui-test-screenshots,playwright-report,test-results,coverage}、
# git 拉取临时 pack tmp_pack_*（2026-12-16 增）；检出目录「中断克隆签名」
# （tmp_pack 残留 + 无有效 HEAD）时整目录回收、下班次自动重克隆（2026-12-16 增，
# ws-1 #1853 判例：拉取中断遗留 1.3G tmp_pack + 半成品 .git，残留 HEAD 会让
# 下班次检出二次失败）。
# 红线（不删）：.git 克隆本体、源码与 public 资产、.noda-* 台账/锁（在 ws 根，
# 不在检出目录内）、.superpowers、@tmp（r4s 隧道密钥）、shared/（stg 静态根
# 在役，显式守卫：ws 级物理解析拒绝 + 全部删除动作走 do_rm_checked 双查，
# 2026-12-16 #29 红线）。SUCCESS 等其他终态不清（ws-3 #1779 SUCCESS 判例：
# AND 门宁严勿宽，留给完工清理由 #28 承担）。
fetch_jenkins_builds_cache()
{
    # 2026-12-16 判例（取代 12-15 口径——两者同根因，当时误诊为 tree= 塌缩）：
    # 本控制器 api/json 全量查询返回 Run 惰性桩（仅 _class/number/url，无
    # building/result；当日全量响应从 ~24KB 缩到 4.8KB）——12-15 观察到的
    # 「tree= 塌缩/丢条目」与「全量可靠」实为 build 惰性加载状态的摆动：
    # build 记录刚被加载进内存时全量查询有字段，控制器重启/久置后只剩桩。
    # tree= 字段查询会强制实体化 build 对象、字段齐全（当日实测 building/
    # result 正常）。查询策略：
    #   ① 主查询 tree=builds[number,building,result]{0,30}——响应必须含
    #      "building": 字段（桩没有，塌缩残缺也应没有），否则弃用；
    #   ② 塌缩防线（#1841 判例）：与全量列表（桩也可靠提供 number）的
    #      max(number) 交叉核对——tree 窗口最新班次号必须与全量一致，不一致
    #      =丢条目 → fail-closed（在途班被折叠掉 = 槽位失去保护 = mid-build
    #      被清的事故通道）；全量不可达无法核对时同样 fail-closed；
    #   ③ tree= 无 building 字段时退回全量 api/json（仅当全量含 "building":
    #      字段才可信——即 12-15 前的热行为）；
    #   ④ 全部失败 → return 1，调用方整函数跳过（fail-closed，宁错过勿误删）
    local full tree max_full max_tree
    full=$(jenkins_api_get "$JENKINS_URL/job/noda-apps/api/json") || full=""
    tree=$(jenkins_api_get \
        "$JENKINS_URL/job/noda-apps/api/json?tree=builds[number,building,result]{0,30}") || tree=""
    if [ -n "$tree" ] && printf '%s' "$tree" | grep -q '"building":'; then
        max_tree=$(printf '%s' "$tree" | grep -o '"number":[0-9][0-9]*' | grep -o '[0-9][0-9]*' | sort -n | tail -1)
        max_full=$(printf '%s' "$full" | grep -o '"number":[0-9][0-9]*' | grep -o '[0-9][0-9]*' | sort -n | tail -1)
        if [ -n "$max_tree" ] && [ "$max_tree" = "$max_full" ]; then
            JENKINS_BUILDS_CACHE="$tree"
            return 0
        fi
        log "  builds 查询异常（tree 最新班次 ${max_tree:-无} ≠ 全量 ${max_full:-无}），fail-closed"
        return 1
    fi
    if [ -n "$full" ] && printf '%s' "$full" | grep -q '"building":' \
        && printf '%s' "$full" | grep -q '"number":[0-9]'; then
        JENKINS_BUILDS_CACHE="$full"
        return 0
    fi
    return 1
}

# 槽位最新班次状态（$1=槽位号；stdout: BUILDING|终态|UNKNOWN，无匹配班次则无输出）。
# 取模口径与 in_flight_slots 相同（WS_SLOTS 与 SLOT_MODULI 并集，见文件头说明）。
# 匹配的班次里只要有一个在跑即 BUILDING，否则取班次号最大的那个的终态——不依赖
# API 的返回顺序。
jenkins_slot_latest_state()
{
    local slot="$1"
    [ -n "$JENKINS_BUILDS_CACHE" ] || { echo UNKNOWN; return; }
    printf '%s' "$JENKINS_BUILDS_CACHE" | sed 's/},{/}\n{/g' | awk -v slot="$slot" -v mods="${WS_SLOTS} ${SLOT_MODULI}" '
        BEGIN { nm = split(mods, M, " ") }
        {
            if (match($0, /"number":[0-9]+/)) {
                n = substr($0, RSTART + 9, RLENGTH - 9) + 0
                hit = 0
                for (i = 1; i <= nm; i++) if (n % M[i] == slot) hit = 1
                if (!hit) next
                if ($0 ~ /"building":true/) { print "BUILDING"; found = 1; exit }
                if (n > best) {
                    best = n
                    if (match($0, /"result":"[A-Z]+"/)) res = substr($0, RSTART + 10, RLENGTH - 11)
                    else res = "UNKNOWN"
                }
            }
        }
        END { if (!found && best > 0) print res }'
}

clean_failed_slot_products()
{
    log "-- failed/aborted 槽位深清（终态 FAILURE/ABORTED 的 ws，#29 策略）--"
    [ -d "$JENKINS_WS_ROOT" ] || return 0
    if ! fetch_jenkins_builds_cache; then
        log "  跳过（Jenkins builds API 不可达，fail-closed）"
        return 0
    fi
    local ws slot state fresh_lock lockreg t target sz freed_mb
    for ws in "$JENKINS_WS_ROOT"/ws-*/; do
        [ -d "$ws" ] || continue
        ws="${ws%/}"
        case "$(basename "$ws")" in
            *@tmp*|*@2*) continue ;;
        esac
        [[ "$(basename "$ws")" =~ ^ws-[0-9]+$ ]] || continue
        # shared/ 红线守卫（#29）：ws 目录名合法但实体可能解析进 shared/（symlink
        # 或异常布局）——在终态门之前物理层拒绝，宁错过勿误删
        if ! shared_guard_ok "$ws"; then
            log "  拒绝 $(basename "$ws")（shared 红线守卫：路径解析命中 shared/）"
            continue
        fi
        slot="${ws##*/ws-}"; slot="${slot%/}"
        state=$(jenkins_slot_latest_state "$slot")
        case "$state" in
            FAILURE|ABORTED) ;;
            BUILDING)
                log "  跳过 $(basename "$ws")（槽位最新 build 在跑）"
                continue ;;
            *)
                log "  跳过 $(basename "$ws")（槽位最新终态=${state}，非失败终态不清）"
                continue ;;
        esac
        if pgrep -f "jenkins/noda-apps/$(basename "$ws")/noda-apps" >/dev/null 2>&1; then
            log "  跳过 $(basename "$ws")（有进程引用 noda-apps 路径）"
            continue
        fi
        if find "$ws" -type f -mmin -30 -print -quit 2>/dev/null | grep -q .; then
            log "  跳过 $(basename "$ws")（30min 内有文件活动）"
            continue
        fi
        fresh_lock=""
        for lockreg in "$ws"/.noda-locks-*; do
            [ -e "$lockreg" ] || continue
            if [ -z "$(find "$lockreg" -mmin +390 -print 2>/dev/null)" ]; then
                fresh_lock=1
                break
            fi
        done
        if [ -n "$fresh_lock" ]; then
            log "  跳过 $(basename "$ws")（.noda-locks 6.5h 内活跃，班次或停审批门）"
            continue
        fi
        freed_mb=0
        # 中断克隆恢复（2026-12-16 增）：检出目录同时满足 ①含 git 拉取临时
        # pack（tmp_pack_*，中断克隆的签名残留）②无有效 HEAD（半成品克隆）
        # → 整目录按可再生残留回收（下班次自动重克隆）。双信号缺一不可——
        # 有效克隆（HEAD 可解析）即使有 tmp_pack 也只清临时件本身（见下方
        # 清扫），源码永不因本分支被删。.noda-* 台账在 ws 根，不受影响。
        local co="$ws/noda-apps" dead_clone=""
        if [ -d "$co" ] && command -v git >/dev/null 2>&1 \
            && [ -n "$(find "$co" -maxdepth 5 -type f -name 'tmp_pack_*' -print -quit 2>/dev/null)" ] \
            && ! git -C "$co" rev-parse --verify -q HEAD >/dev/null 2>&1; then
            sz=$(du -sk "$co" 2>/dev/null | awk '{print $1}')
            log "  深清 $(basename "$ws")（槽位终态 ${state}）: ${co#"$JENKINS_WS_ROOT"/} 整目录（中断克隆：tmp_pack 残留+无有效 HEAD，$(( ${sz:-0} / 1024 ))MB，下班次重克隆）"
            if do_rm_checked "$co"; then
                freed_mb=$(( freed_mb + ${sz:-0} / 1024 ))
                dead_clone=1
            fi
        fi
        for t in "$ws"/noda-apps/node_modules \
                 "$ws"/noda-apps/.turbo "$ws"/noda-apps/.swc \
                 "$ws"/noda-apps/*/web/.next "$ws"/noda-apps/*/web/out \
                 "$ws"/noda-apps/e2e/node_modules \
                 "$ws"/noda-apps/e2e/gui-test-screenshots \
                 "$ws"/noda-apps/e2e/playwright-report \
                 "$ws"/noda-apps/e2e/test-results \
                 "$ws"/noda-apps/e2e/coverage; do
            [ -e "$t" ] || continue
            sz=$(du -sk "$t" 2>/dev/null | awk '{print $1}')
            log "  深清 $(basename "$ws")（槽位终态 ${state}）: ${t#"$JENKINS_WS_ROOT"/}（$(( ${sz:-0} / 1024 ))MB）"
            if do_rm_checked "$t"; then
                freed_mb=$(( freed_mb + ${sz:-0} / 1024 ))
            fi
        done
        # git 拉取临时 pack 清扫（2026-12-16 增）：tmp_pack_* 是可再生的拉取
        # 中间态（与 node_modules 同类），.git 红线保的是克隆本体；仅回收
        # 30min 前的陈旧件（活拉取的 mtime 新鲜，会被本槽位的静默门挡在前面）
        if [ -z "$dead_clone" ]; then
            # shellcheck disable=SC2044  # tmp_pack_<随机> 为 git 生成名不含空白；freed_mb 需同壳累加（launchd 走 sh，无进程替换）
            for pack in $(find "$ws" -maxdepth 6 -type f -name 'tmp_pack_*' -mmin +30 2>/dev/null); do
                sz=$(du -sk "$pack" 2>/dev/null | awk '{print $1}')
                log "  深清 $(basename "$ws")（槽位终态 ${state}）: ${pack#"$JENKINS_WS_ROOT"/}（$(( ${sz:-0} / 1024 ))MB，git 中断拉取残留）"
                if do_rm_checked "$pack"; then
                    freed_mb=$(( freed_mb + ${sz:-0} / 1024 ))
                fi
            done
        fi
        if [ "$freed_mb" -gt 0 ]; then
            log "  $(basename "$ws") 深清完成，回收约 ${freed_mb}MB"
        else
            log "  $(basename "$ws") 无可回收残留（终态 ${state}）"
        fi
    done
}

# -------- 溢出工作区回收（noda-infra#32，2026-12-13） --------
# 背景：Jenkins 的 WorkspaceList.allocate 对被占用的 customWorkspace 不等待、也
# 不共用目录，而是让后到的构建落到 <槽位>@2、@3…（本机 Jenkins 2.580.1 core
# 字节码核实：allocate(FilePath) 见路径被别的构建持有即 withSuffix("@N")）。
# 槽位收敛为 2 后，班次号同奇偶的两个班次同时在途即触发（如 #N 停审批门、
# #N+2 开跑）。溢出工作区是一次性的：Jenkins 用完不删，基座约 4G 却没有复用
# 价值，本脚本的槽位判定也不认它。流水线 post cleanup 自清为主，本函数兜底
# 回收被硬杀的残留，恒跑。
# 门：目录名 @ 前的槽位号无任何在途班次才回收——溢出目录只承载同奇偶班次，
# 但「哪个在途班次落在溢出目录」从 API 得不到，故该槽位只要有在途班次就整体
# 不动；builds 解析失败同样整函数跳过（fail-closed）。
# 三层防线（2026-12-15，#1841 mid-build 被清判例）：①live 集弃用会塌缩的 tree=
# 查询；②pgrep 进程引用（@tmp 内进程命令行含目录名）；③mtime 宽限——API 判定
# 与 pgrep 对 argv 无路径的子进程（go test/pnpm 子进程）全盲，目录树或 @tmp
# durable 日志在宽限窗口内有任何写入即保留。
# 红线：ws-N@K@tmp 不碰（与其它 @tmp 一样有 r4s 隧道密钥）。mtime 检查只读
# 不改。
clean_overflow_workspaces()
{
    [ -d "$JENKINS_WS_ROOT" ] || return 0
    local ws n cands="" live
    for ws in "$JENKINS_WS_ROOT"/ws-*/; do
        [ -d "$ws" ] || continue
        n=$(basename "${ws%/}")
        [[ "$n" =~ ^ws-[0-9]+@[2-9][0-9]*$ ]] && cands="$cands$ws"$'\n'
    done
    [ -n "$cands" ] || return 0
    log "-- 溢出工作区回收（ws-N@K，一次性目录）--"
    if ! fetch_jenkins_builds_cache; then
        log "  跳过（Jenkins builds API 不可达，fail-closed）"
        return 0
    fi
    live=$(in_flight_slots) || {
        log "  skip (builds parse failed, fail-closed)"
        return 0
    }
    # 宽限参考文件：mtime 回拨到宽限窗口起点。-newer 做 mtime 比较跨 find 实现
    # 通用（BSD find 与 bfs 的 -newermt 日期格式互不兼容，见下方说明）；核心
    # 红线目录（@tmp）只读不碰
    local _grace_min="${OVERFLOW_WS_GRACE_MIN:-15}"
    local _ovf_marker="/tmp/.noda-ovf-grace-$$"
    if ! { : > "$_ovf_marker" && touch -t "$(date -v-"$_grace_min"M +%Y%m%d%H%M 2>/dev/null ||
        date -d "$_grace_min minutes ago" +%Y%m%d%H%M)" "$_ovf_marker"; }; then
        log "  跳过（宽限参考文件创建失败，fail-closed）"
        return 0
    fi
    for ws in $cands; do
        ws="${ws%/}"; n=$(basename "$ws")
        slot="${n#ws-}"; slot="${slot%%@*}"
        case " $live " in *" $slot "*)
            log "  保留 ${n}（槽位 ws-${slot} 有在途班次，无法排除它正占用）"; continue ;;
        esac
        # @tmp 内的隧道/durable 进程命令行同样含本目录名——一并视为占用（保守）
        if pgrep -f "jenkins/noda-apps/${n}" >/dev/null 2>&1; then
            log "  保留 ${n}（有进程引用）"; continue
        fi
        # mtime 宽限（2026-12-15，#1841 判例）：live 集来自 Jenkins API、pgrep 依赖
        # 命令行含路径——go test/pnpm 等子进程 argv 只有命令无路径，两层判定都会
        # 盲。目录树（含 @tmp 的 durable 日志，任一 sh 步骤期间持续追加）在宽限窗
        # 口内有任何写入即视为在途，宁可保守（OVERFLOW_WS_GRACE_MIN 可调，默认 15）。
        # 用参考文件 -newer 比较而非 -newermt：BSD find 只认 YYYYMMDDHHMM、bfs 只认
        # ISO，参考文件法跨实现通用
        if [ -n "$(find "$ws" "${ws}@tmp" -type f -newer "$_ovf_marker" -print -quit 2>/dev/null)" ]; then
            log "  保留 ${n}（${_grace_min}min 内有文件写入，疑似在途班次）"
            continue
        fi
        log "  回收溢出工作区 ${n}（所在槽位 ws-${slot} 无在途班次）"
        do_rm_checked "$ws"
    done
    rm -f "$_ovf_marker"
    return 0
}

restore_docker()
{
    if docker info >/dev/null 2>&1; then return 0; fi
    local free
    free=$(free_gb)
    if [ "${free:-0}" -ge 6 ]; then
        log "Docker daemon 未运行且空闲 ${free}G ≥6G，拉起 Docker Desktop 恢复服务"
        if [ -n "$DRY_RUN" ]; then
            log "  [dry-run] 将执行: open -a Docker"
        else
            open -a Docker 2>/dev/null || true
        fi
    else
        log "Docker daemon 未运行，但空闲仅 ${free}G <6G，暂不拉起（防满盘再崩，待清理后下轮恢复）"
    fi
}

# -------- dev 仓构建产物（level 1） --------
# 主检构建合法，保留 12h 宽限（活跃开发不打断）。
# 泳道 worktree 禁止构建（noda-apps CLAUDE.md「worktree 内禁止构建」硬规则 + 仓内
# enforce-no-worktree-build.mjs 机械闸），其 .next/out 属违规残留：>1h 无新构建活动
# 且 pgrep 无进程引用即回收（2026-12-20 判例：4 泳道违规全量构建，6 泳道 ~40G 压满盘）。
# 2026-11-29 增：覆盖两处泳道根的 nearby/web（原仅主仓 + wt107-*）。
clean_dev_build_outputs()
{
    log "-- dev 构建产物（主检 >12h；泳道违规产物 >1h 且无进程引用）--"
    local web out mmin age_kind lane_root
    local -a webs=("$PROJECT_HOME/noda-apps/nearby/web")
    local d
    for d in "$PROJECT_HOME/noda-apps/.worktrees"/*/nearby/web \
             "$PROJECT_HOME/noda-wt"/*/nearby/web \
             "$PROJECT_HOME"/noda-apps-wt-*/nearby/web \
             "$PROJECT_HOME"/wt107-*/nearby/web; do
        [ -d "$d" ] && webs+=("$d")
    done
    for web in "${webs[@]}"; do
        [ -d "$web" ] || continue
        case "$web" in
            "$PROJECT_HOME/noda-apps/nearby/web")
                mmin=720; age_kind="12h"; lane_root="" ;;
            *)
                mmin=60; age_kind="泳道违规产物 1h"; lane_root="${web%/nearby/web}" ;;
        esac
        if [ -n "$lane_root" ] && pgrep -f "$lane_root" >/dev/null 2>&1; then
            log "  跳过 ${web}（泳道有进程引用，不判违规产物）"
            continue
        fi
        for out in "$web/.next" "$web/out"; do
            [ -e "$out" ] || continue
            if find "$out" -type f -mmin -"$mmin" -print -quit 2>/dev/null | grep -q .; then
                log "  跳过 ${out}（${age_kind} 内有构建活动）"
                continue
            fi
            if [ "$mmin" = 60 ]; then
                log "  清理（泳道违规产物，>1h 无活动）: $out"
            else
                log "  清理: $out"
            fi
            do_rm "$out"
        done
    done
}

# -------- 水位两级告警（issue #29 AC①，2026-12-13） --------
# level: 0 健康 / 1 预警（avail < WARN_GB）/ 2 告警（avail < CRIT_GB）。
# 通知走既有 TG 通道（website-gate tg.env）。状态机（state 文件记 last_level/
# last_sent）：级别升级立即报；同级按 WATERMARK_COOLDOWN_SEC 冷却；恢复健康发
# 恢复通知并清状态。取代旧「清理后 <20G 单级告警」（阈值语义以 #29 AC① 为准：
# <15Gi 预警 / <8Gi 告警）。dry-run 只打印不实发、不写状态。
watermark_level()
{
    local free="$1"
    if [ "${free:-0}" -lt "$WATERMARK_CRIT_GB" ]; then echo 2
    elif [ "${free:-0}" -lt "$WATERMARK_WARN_GB" ]; then echo 1
    else echo 0
    fi
}

watermark_alert()   # $1=free_gb  $2=phase 标签（清理前/清理后）
{
    local free="$1" phase="$2" level last_level last_sent now need
    level=$(watermark_level "$free")
    now=$(date +%s)
    last_level=0; last_sent=0
    if [ -f "$WATERMARK_STATE_FILE" ]; then
        # shellcheck disable=SC1090
        . "$WATERMARK_STATE_FILE" 2>/dev/null || true
        case "${last_level:-0}" in 0|1|2) ;; *) last_level=0 ;; esac
        case "${last_sent:-0}" in *[!0-9]*|"") last_sent=0 ;; esac
    fi
    if [ "$level" -eq 0 ]; then
        if [ "${last_level:-0}" -ne 0 ]; then
            log "水位恢复: 可用 ${free}G (>= ${WATERMARK_WARN_GB}G)，发送恢复通知"
            tg_alert "✅ Mac mini 磁盘水位恢复: 可用 ${free}G（预警阈值 ${WATERMARK_WARN_GB}G）。[$phase]"
            [ -n "$DRY_RUN" ] || rm -f "$WATERMARK_STATE_FILE"
        fi
        return 0
    fi
    need=0
    if [ ! -f "$WATERMARK_STATE_FILE" ]; then
        need=1    # 首次（无状态文件）
    elif [ "$level" -gt "$last_level" ]; then
        need=1    # 升级即时
    elif [ "$level" -eq "$last_level" ] && [ $((now - last_sent)) -ge "$WATERMARK_COOLDOWN_SEC" ]; then
        need=1    # 同级冷却期满
    fi
    if [ "$need" -eq 0 ]; then
        log "水位 level $level 持续（可用 ${free}G），同级冷却中（$((WATERMARK_COOLDOWN_SEC / 3600))h）"
        return 0
    fi
    if [ "$level" -eq 2 ]; then
        log "🚨 水位告警(level 2): 可用 ${free}G < ${WATERMARK_CRIT_GB}G"
        tg_alert "🚨 Mac mini 磁盘告急: 仅剩 ${free}G（告警阈值 ${WATERMARK_CRIT_GB}G）。[$phase] disk-guard 深清已执行仍不足，请人工介入检查大项（Docker.raw / seaweedfs / Jenkins ws / 系统数据）。"
    else
        log "⚠️ 水位预警(level 1): 可用 ${free}G < ${WATERMARK_WARN_GB}G"
        tg_alert "⚠️ Mac mini 磁盘水位预警: 可用 ${free}G（预警阈值 ${WATERMARK_WARN_GB}G）。[$phase] disk-guard 将按水位执行深度清理。"
    fi
    if [ -n "$DRY_RUN" ]; then
        log "  [dry-run] 不写告警状态文件"
    else
        mkdir -p "$(dirname "$WATERMARK_STATE_FILE")"
        printf 'last_level=%s\nlast_sent=%s\n' "$level" "$now" > "$WATERMARK_STATE_FILE"
    fi
    return 0
}

# -------- TG 告警（同 deploy/container-update-check.sh 的 mac 分支） --------
tg_alert()
{
    local ENVF="$HOME/project/website-gate/credentials/tg.env"
    [ -f "$ENVF" ] || { log "tg.env 缺失，告警未发: $ENVF"; return 0; }
    # shellcheck disable=SC1090
    . "$ENVF"
    if [ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${TELEGRAM_CHAT_ID:-}" ]; then
        if [ -n "$DRY_RUN" ]; then
            log "  [dry-run] 将发 TG 告警: $1"
        else
            curl -fsS -m 20 "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
                --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
                --data-urlencode "text=$1" -o /dev/null \
                && log "  TG 告警已发" || log "  TG 告警发送失败"
        fi
    fi
    return 0
}

# -------- Jenkins 家目录配额守卫（2026-12-15，noda-apps 盘面战役） --------
# 背景：~/.jenkins 达 47G（槽位稳态 ~4G/槽 + 在途班产物峰值 + noda-infra 双槽
# 克隆 8G + doc-refresh 克隆 4G + shared 功能数据 9.4G），Data 卷余量被压到
# 静态班 40G 门槛之下反复拦班。配额语义：超限逐级回收——主流程既有的溢出槽/
# 完工槽产物清理为第①级，本函数补第②级「闲置 job 的 noda-apps 克隆整体回收」
# （下次构建 git 插件自动重检出，代价仅为重克隆几分钟）。
# 红线：在途槽/在途克隆（mtime 宽限护住）、shared/（功能数据）、ws-N@K@tmp
# （隧道密钥）、noda-apps 槽位的 node_modules 常驻（2026-10-01 决策——apps
# 槽位克隆本函数永不整体删除，只有①级按既有清单清产物）。
jenkins_home_used_kb()
{
    local kb
    kb=$(du -sk "$JENKINS_HOME_DIR" 2>/dev/null | awk '{print $1}')
    [ -n "$kb" ] || return 1
    echo "$kb"
}

wipe_idle_clones()
{
    local grace_min="${OVERFLOW_WS_GRACE_MIN:-15}"
    local marker="/tmp/.noda-quota-grace-$$"
    if ! { : > "$marker" && touch -t "$(date -v-"$grace_min"M +%Y%m%d%H%M 2>/dev/null ||
        date -d "$grace_min minutes ago" +%Y%m%d%H%M)" "$marker"; }; then
        log "  跳过克隆回收（宽限参考文件创建失败，fail-closed）"
        return 0
    fi
    local clone freed=0 before
    for clone in "$JENKINS_HOME_DIR"/noda-infra/ws-*/noda-apps \
                 "$JENKINS_HOME_DIR"/workspace/*/noda-apps; do
        [ -d "$clone" ] || continue
        if [ -n "$(find "$clone" -type f -newer "$marker" -print -quit 2>/dev/null)" ]; then
            log "  保留 ${clone#"$JENKINS_HOME_DIR"/}（${grace_min}min 内有文件写入，疑似在途）"
            continue
        fi
        before=$(du -sm "$clone" 2>/dev/null | awk '{print $1}')
        log "  配额回收闲置克隆 ${clone#"$JENKINS_HOME_DIR"/}（约 ${before:-?}M，下次构建自动重检出）"
        do_rm_checked "$clone"
        freed=$((freed + ${before:-0}))
    done
    rm -f "$marker"
    [ "$freed" -gt 0 ] && log "  克隆回收合计释放约 ${freed}M"
    return 0
}

enforce_jenkins_quota()
{
    local quota_mb="${NODA_GUARD_JENKINS_QUOTA_MB:-$(( ${NODA_GUARD_JENKINS_QUOTA_GB:-32} * 1024 ))}"
    [ -d "$JENKINS_HOME_DIR" ] || return 0
    local used_kb used_mb
    used_kb=$(jenkins_home_used_kb) || { log "  跳过配额检查（du 测量失败，fail-closed）"; return 0; }
    used_mb=$(( used_kb / 1024 ))
    if [ "$used_kb" -le "$(( quota_mb * 1024 ))" ]; then
        log "Jenkins 家目录配额达标: ~${used_mb}M / ${quota_mb}M"
        return 0
    fi
    log "Jenkins 家目录超配额: ~${used_mb}M > ${quota_mb}M，逐级回收"
    # ①既有清理的溢出槽级已在主流程恒跑；这里补完工槽产物级（健康水位下不跑，
    #   配额超限即升级；自带三重门幂等可重入）
    clean_finished_build_products
    used_kb=$(jenkins_home_used_kb) || return 0
    # ②闲置 job 克隆回收
    if [ "$used_kb" -gt "$(( quota_mb * 1024 ))" ]; then
        wipe_idle_clones
        used_kb=$(jenkins_home_used_kb) || return 0
    fi
    used_mb=$(( used_kb / 1024 ))
    if [ "$used_kb" -gt "$(( quota_mb * 1024 ))" ]; then
        log "⚠️ 配额回收后仍超: ~${used_mb}M > ${quota_mb}M——剩余为 shared 功能数据/在途班/node_modules 常驻等红线项，需人工决策（重启清 swap / shallow clone 评估）"
    else
        log "配额回收完成: ~${used_mb}M / ${quota_mb}M"
    fi
    return 0
}

main()
{
    rotate_log
    local free clean_caches clean_deep
    free=$(free_gb)
    [ -n "$free" ] || free=0
    log "=================================================================="
    log "disk-guard 开始: 可用 ${free}G (dry-run=${DRY_RUN:-no})"

    # Docker 恢复恒定执行（与水位无关——服务离线是独立于磁盘的损失，
    # 但函数内部有 ≥6G 才拉起的满盘保护）
    restore_docker

    # AC① 水位两级告警：清理前评估（升级即时可见；恢复也在此检测）
    watermark_alert "$free" "清理前"

    # 双开关（目标：任何时候可用 >=65G，2026-12-13 用户拍板 noda-infra#32）：
    #   >=75G 健康（目标 +10G 缓冲）不动；65-75G 清安全缓存 + 泳道清道夫；
    #   <65G 已越线，追加深度清单（空闲 ws + dev 产物，含泳道根）
    if [ "$free" -ge 75 ]; then
        clean_caches=0; clean_deep=0
        log "水位健康（>=75G），无需清理"
    elif [ "$free" -ge 65 ]; then
        clean_caches=1; clean_deep=0
        log "水位偏低（65-75G），执行安全缓存清单 + 泳道清道夫"
    else
        clean_caches=1; clean_deep=1
        log "水位告急（<65G），执行深度清单（缓存 + 泳道清道夫 + 空闲工作区 + dev 构建产物）"
    fi

    [ "$clean_caches" -eq 1 ] && clean_safe_caches
    [ "$clean_caches" -eq 1 ] && clean_lane_worktrees
    # AC② failed 槽位深清：恒跑（自带三重门，健康水位也保持失败残留不滞留）
    clean_failed_slot_products
    # 溢出工作区回收：恒跑（一次性目录，自带在途门）
    clean_overflow_workspaces
    [ "$clean_deep" -eq 1 ] && clean_jenkins_workspaces
    [ "$clean_deep" -eq 1 ] && clean_finished_build_products
    [ "$clean_deep" -eq 1 ] && clean_dev_build_outputs
    # Jenkins 家目录配额守卫（2026-12-15）：~/.jenkins 硬顶（默认 32G），超限
    # 升级完工槽产物清理 + 闲置 job 克隆回收。放在既有清理之后——它测的是
    # 「清理后仍超配额」的残量并补第②级动作
    enforce_jenkins_quota

    if [ "$clean_caches" -eq 1 ]; then
        free=$(free_gb)
        log "清理后可用: ${free}G"
        # AC①：清理后复评（残留风险；升级如 1→2 立即报，同级受冷却约束）。
        # 取代旧「清理后 <20G 单级告警」（2026-12-13 #29 AC① 两级阈值起）。
        watermark_alert "$free" "清理后"
    fi

    log "disk-guard 结束"
    return 0
}

main "$@"
exit 0
