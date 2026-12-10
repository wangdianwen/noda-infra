#!/bin/bash
# ============================================
# disk-guard.sh — Mac mini 磁盘阈值守卫（每日 cron 承载调度）
# ============================================
# 背景（2026-11-01）：mini 228G 盘约每 5 天灌满一次。主导项 = Jenkins 每次构建
# 落地 8-15G 的 nearby/web/out 静态导出（已在 Jenkinsfile.apps post always 根治），
# 其余为 noda-buildcache / zcode 日志 / Docker 安装残留 / 各类更新缓存等再生项。
# 本脚本是兜底层：阈值驱动，不再依赖人肉发现磁盘满。
#
# 分级（对 /System/Volumes/Data 的 avail）：
#   FREE >= 60G   level 0  仅记录 + 心跳
#   40G <= FREE < 60G  level 2  安全缓存清单
#   FREE <  40G   level 1  安全清单 + Jenkins 空闲工作区 + dev 构建产物
#   FREE <  20G   追加 TG 告警（website-gate tg.env，与 container-update-check 同款）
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
# cron：10 7 * * *  （见 deploy 变更记录 / crontab -l）
# ============================================

set -uo pipefail

DRY_RUN=""
[ "${1:-}" = "--dry-run" ] && DRY_RUN="1"

LOG_FILE="${HOME}/Library/Logs/noda-disk-guard.log"
# NODA_GUARD_JENKINS_WS_ROOT 可覆盖（fixture 测试用，生产留空走默认路径）
JENKINS_WS_ROOT="${NODA_GUARD_JENKINS_WS_ROOT:-${HOME}/.jenkins/noda-apps}"
JENKINS_URL="${JENKINS_URL:-http://localhost:8080}"
PROJECT_HOME="${HOME}/Project"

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

# docker 在跑 build 就绝不动缓存（同 lib/cleanup.sh 的并发保护口径）
docker_build_running()
{
    pgrep -f "docker build" >/dev/null 2>&1 || pgrep -f "docker.*buildx" >/dev/null 2>&1
}

# Jenkins noda-apps 有 in-flight 班次（含停在 Human Approval 审批门的等待态）→ 真。
# #1743 判例（2026-12-10）：审批门等待中的班次无任何进程引用，pgrep 判活失明，
# 产物被完工班次清理后 Deploy Prod 哨兵缺失 FAILURE。API building=true 覆盖全部
# 等待态；API 不可达时按「可能有班次」处理（fail-closed——晚清一轮无损，误清
# 直接打挂发版）。
jenkins_build_in_flight()
{
    local resp
    resp=$(curl -fsS --max-time 5 \
        "$JENKINS_URL/job/noda-apps/api/json?tree=builds%5Bbuilding%5D%7B0,5%7D" 2>/dev/null) || {
        log "  Jenkins API 不可达，保守按有 in-flight 班次处理"
        return 0
    }
    printf '%s' "$resp" | grep -q '"building":true'
}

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
    local d n b
    for base in "$PROJECT_HOME/noda-wt" "$repo/.worktrees"; do
        [ -d "$base" ] || continue
        for d in "$base"/*/; do
            [ -d "$d" ] || continue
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
            log "  cleanup merged idle lane: $n (branch $b kept in repo)"
            git -C "$repo" worktree remove --force "${d%/}" >/dev/null 2>&1 || do_rm "$d"
        done
    done
    git -C "$repo" worktree prune >/dev/null 2>&1 || true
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
    log "-- finished build products (slots without live process) --"
    [ -d "$JENKINS_WS_ROOT" ] || return 0
    if jenkins_build_in_flight; then
        log "  跳过（Jenkins 有 in-flight 班次，含审批门等待态）"
        return 0
    fi
    local ws t lockreg fresh_lock
    for ws in "$JENKINS_WS_ROOT"/ws-*; do
        [ -d "$ws" ] || continue
        case "$(basename "$ws")" in *@tmp*) continue ;; esac
        if pgrep -f "jenkins/noda-apps/$(basename "$ws")" >/dev/null 2>&1; then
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
            log "  跳过 $(basename "$ws")（.noda-locks 标记 6.5h 内活跃，班次或停在审批门）"
            continue
        fi
        for t in "$ws"/noda-apps/*/web/.next "$ws"/noda-apps/*/web/out \
                 "$ws"/noda-apps/e2e/playwright-report "$ws"/noda-apps/e2e/test-results \
                 "$ws"/noda-apps/e2e/coverage; do
            [ -d "$t" ] || continue
            log "  cleanup $(basename "$ws"): ${t#$JENKINS_WS_ROOT/}"
            do_rm "$t"
        done
    done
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
# 12h 内有产物更新视为活跃开发中，跳过（避免打断当天验证）。
# 2026-11-29 增：覆盖两处泳道根的 nearby/web（原仅主仓 + wt107-*）。
clean_dev_build_outputs()
{
    log "-- dev 构建产物（.next / out，>12h 无更新）--"
    local web out
    local -a webs=("$PROJECT_HOME/noda-apps/nearby/web")
    local d
    for d in "$PROJECT_HOME/noda-apps/.worktrees"/*/nearby/web \
             "$PROJECT_HOME/noda-wt"/*/nearby/web \
             "$PROJECT_HOME"/wt107-*/nearby/web; do
        [ -d "$d" ] && webs+=("$d")
    done
    for web in "${webs[@]}"; do
        [ -d "$web" ] || continue
        for out in "$web/.next" "$web/out"; do
            [ -e "$out" ] || continue
            if find "$out" -type f -mmin -720 -print -quit 2>/dev/null | grep -q .; then
                log "  跳过 ${out}（12h 内有构建活动）"
                continue
            fi
            log "  清理: $out"
            do_rm "$out"
        done
    done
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

    # 双开关：free<60 清安全缓存 + 泳道清道夫；free<40 追加深度清单
    # （空闲 ws + dev 产物，含泳道根）；清理后 <20G 发 TG 告警
    if [ "$free" -ge 75 ]; then
        clean_caches=0; clean_deep=0
        log "水位健康（>=75G），无需清理"
    elif [ "$free" -ge 50 ]; then
        clean_caches=1; clean_deep=0
        log "水位偏低（50-75G），执行安全缓存清单 + 泳道清道夫"
    else
        clean_caches=1; clean_deep=1
        log "水位告急（<50G），执行深度清单（缓存 + 泳道清道夫 + 空闲工作区 + dev 构建产物）"
    fi

    [ "$clean_caches" -eq 1 ] && clean_safe_caches
    [ "$clean_caches" -eq 1 ] && clean_lane_worktrees
    [ "$clean_deep" -eq 1 ] && clean_jenkins_workspaces
    [ "$clean_deep" -eq 1 ] && clean_finished_build_products
    [ "$clean_deep" -eq 1 ] && clean_dev_build_outputs

    if [ "$clean_caches" -eq 1 ]; then
        free=$(free_gb)
        log "清理后可用: ${free}G"
        if [ "${free:-0}" -lt 20 ]; then
            log "清理后仍 <20G，发送 TG 告警"
            tg_alert "⚠️ Mac mini 磁盘告急: 仅剩 ${free}G（阈值 20G）。disk-guard 已执行深度清理仍不足，请人工介入检查大项（Docker.raw / seaweedfs / 系统数据）。"
        fi
    fi

    log "disk-guard 结束"
    return 0
}

main "$@"
exit 0
