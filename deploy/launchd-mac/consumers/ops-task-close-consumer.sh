#!/usr/bin/env bash
# ops-task-close-consumer.sh —— 任务清单系统自动关单 B 档消费者（issue #290）。
#
# 机制（spec 2026-11-11-ops-task-system-design「自动关单三档·B」）：
#   每 5 分钟（launchd StartInterval=300，本脚本单次执行即退）轮询 prod
#   ops_tasks「达标队列」（status='met' AND auto_close AND closed_at IS NULL
#   AND source_issue IS NOT NULL——0074 partial index idx_ops_tasks_close_queue）：
#     1. 原子认领：UPDATE ... SET closed_at=now() WHERE id=$1 AND closed_at IS
#        NULL RETURNING id（跨 ssh 单往返，天然防双发）；
#     2. gh issue comment（evidence 快照 markdown）+ gh issue close；
#     3. gh 失败 → 回滚认领（closed_at=NULL，下轮重试）+ ERROR 行为日志。
#   零新增凭据：Mac gh CLI 已登录 wangdianwen（keyring）；prod 只读经
#   ssh r4s + docker exec psql（认领/回滚 UPDATE 是本系统自身的关单簿记，
#   属设计内写路径——非人工数据修正）。
#
# 行为日志：~/Library/Logs/noda-ops-task-close/consumer.log（逐条
#   [ts] CLAIM/CLOSED/SKIP/ROLLBACK/ERROR + 任务 key + issue 号）。
# 防重入：mkdir 锁（launchd 重叠触发/手动补跑安全跳过；>10min 陈旧锁清理）。
# 幂等：已认领（closed_at 非空）的行不再入队；gh close 对已关 issue 无害。
set -uo pipefail

# launchd 上下文 PATH 仅系统路径——gh（/opt/homebrew/bin）不可见会让关单
# 步必挂（2026-11-12 B 档端到端实测预判加固）。
export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"

LOG_DIR="$HOME/Library/Logs/noda-ops-task-close"
LOG="$LOG_DIR/consumer.log"
LOCK="$LOG_DIR/consumer.lock"
REPO="wangdianwen/noda-apps"
SSH=r4s

mkdir -p "$LOG_DIR"
log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG"; }

# pgq "SQL"：prod psql 只读/簿记语句单往返执行（stderr 入行为日志）。
pgq() {
  ssh "$SSH" "docker exec noda-infra-postgres-prod psql -U postgres -d noda_prod -At -c \"$1\"" 2>>"$LOG"
}

# 防重入锁
if ! mkdir "$LOCK" 2>/dev/null; then
  if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +10 2>/dev/null)" ]; then
    rmdir "$LOCK" 2>/dev/null
    log "STALE-LOCK cleanup (>10min)"
    if ! mkdir "$LOCK" 2>/dev/null; then log "SKIP previous round still running"; exit 0; fi
  else
    exit 0 # 正常重叠：静默跳过
  fi
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

# ---- #360b issue-state 回填（先于关单队列——队列空也要跑）：ops_tasks
# source_issue_closed 列由本消费者每轮 gh 回填（私有仓无凭据 REST 404 死结，
# adminapi 改纯读列；~19 行×gh view/5min，认证额度 5000/h 富余）。----
sync_rows=()
while IFS= read -r line; do
  sync_rows+=("$line")
done < <(pgq "SELECT id || '|' || source_issue FROM ops_tasks WHERE source_issue IS NOT NULL AND status <> 'retired' ORDER BY id")
for srow in "${sync_rows[@]}"; do
  [ -z "$srow" ] && continue
  sid="${srow%%|*}"; sissue="${srow#*|}"
  sid=$(printf '%s' "$sid" | tr -d '[:space:]')
  sissue=$(printf '%s' "$sissue" | tr -d '[:space:]')
  [ -z "$sid" ] || [ -z "$sissue" ] && continue
  # gh 返回大写 state（CLOSED/OPEN）——归一化小写再比对（2026-11-14 实测判例）
  state=$(gh issue view "$sissue" -R "$REPO" --json state -q .state 2>>"$LOG" | head -n 1 | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
  case "$state" in
    closed) pgq "UPDATE ops_tasks SET source_issue_closed = true WHERE id = $sid" >/dev/null; log "SYNC id=$sid issue=#$sissue closed" ;;
    open)   pgq "UPDATE ops_tasks SET source_issue_closed = false WHERE id = $sid" >/dev/null; log "SYNC id=$sid issue=#$sissue open" ;;
    *)      log "SYNC-ERR id=$sid issue=#$sissue lookup failed" ;;
  esac
done

# 取达标队列（id|key|issue|evidence json；LIMIT 5/轮防雪崩）。
# bash 3.2 兼容：mapfile 是 bash 4+ 内建，macOS /bin/bash（3.2）首跑即崩
# （mapfile: command not found → set -u 连锁 unbound，2026-11-12 launchd 实测），
# 改 while-read 收集——行为等价（-t 去换行、空行保留由 [ -z ] 跳过）。
queue=()
while IFS= read -r line; do
  queue+=("$line")
done < <(pgq "SELECT id || '|' || key || '|' || source_issue || '|' || COALESCE(evidence::text, '{}') FROM ops_tasks WHERE status = 'met' AND auto_close AND closed_at IS NULL AND source_issue IS NOT NULL ORDER BY id LIMIT 5")
if [ ${#queue[@]} -eq 0 ]; then exit 0; fi

for row in "${queue[@]}"; do
  [ -z "$row" ] && continue
  id="${row%%|*}"; rest="${row#*|}"
  key="${rest%%|*}"; rest="${rest#*|}"
  issue="${rest%%|*}"; evidence="${rest#*|}"
  # ssh/docker 链可能带回 CR/空白——比对前一律净化（2026-11-12 实测：
  # UPDATE 已落库（closed_at 置位）但返回值比对失败走 SKIP，行被永久占位）
  id=$(printf '%s' "$id" | tr -d '[:space:]')
  key=$(printf '%s' "$key" | tr -d '\r')
  issue=$(printf '%s' "$issue" | tr -d '[:space:]')

  # 1. 原子认领（closed_at 置位=出队；空输出=已被并行轮次认领，跳过）。
  #   psql -At -c "UPDATE..RETURNING" 会把命令标签「UPDATE 1」一并打到
  #   stdout（多行输出）——比对只取首行再净化，否则永远误判 SKIP。
  #   日志消息一律 ASCII：bash 3.2 无 UTF-8 locale 下 "$var<多字节>" 会触发
  #   变量名扫描 bug（key（ → unbound key\r，2026-11-12 launchd 实测）。
  claimed=$(pgq "UPDATE ops_tasks SET closed_at = now() WHERE id = $id AND closed_at IS NULL RETURNING id")
  claimed=$(printf '%s' "$claimed" | head -n 1 | tr -d '[:space:]')
  if [ "$claimed" != "$id" ]; then
    log "SKIP id=$id key=$key (claim lost to parallel round)"
    continue
  fi
  log "CLAIM id=$id key=$key issue=#$issue"

  # 2. gh 证据评论 + 关单（evidence 快照 markdown 化）
  body=$(printf 'ops_tasks 自动关单（issue #290 B 档）：任务 **%s** 连续 2 次达标（双击防抖）。\n\n```json\n%s\n```\n\n— 由 Mac 侧消费者（launchd com.noda.ops-task-close）于达标队列认领后自动发出。' "$key" "$evidence")
  if ! gh issue comment "$issue" -R "$REPO" --body "$body" >>"$LOG" 2>&1; then
    log "ERROR id=$id key=$key issue=#$issue comment failed - rollback claim for retry"
    pgq "UPDATE ops_tasks SET closed_at = NULL WHERE id = $id" >/dev/null
    log "ROLLBACK id=$id"
    continue
  fi
  if ! gh issue close "$issue" -R "$REPO" --reason completed >>"$LOG" 2>&1; then
    log "ERROR id=$id key=$key issue=#$issue close failed (comment sent) - claim kept, manual check"
    continue
  fi
  log "CLOSED id=$id key=$key issue=#$issue"
done
