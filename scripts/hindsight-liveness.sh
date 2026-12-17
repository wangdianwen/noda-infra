#!/bin/bash
# hindsight-liveness.sh - hindsight 容器僵态自查自愈看门狗（launchd 每 5 分钟，issue #42 AC2）
#
# 背景：2026-12-17 Docker Desktop daemon 的 containerd meta.db 只读拒写，先前发出的
#   docker rm 写不进 meta.db 而挂起，hindsight 卡「marked for removal」僵态，若无人
#   察觉即静默断供（记忆 recall/retain 全线不可用）。headroom-liveness 只看 headroom，
#   container-update-check 只在周日——僵态窗口完全无人盯。本脚本补位。
#
# 行为：
#   1. docker inspect $CONTAINER --format {{.State.Status}}；非 running（含 inspect
#      报错、容器不存在）则连续异常计数 +1，恢复正常即清零。
#   2. 连续 >= THRESHOLD（默认 2，防 daemon 重启窗口误杀）则 TG 告警 + 自愈：
#      仅当容器名为默认 hindsight 才调 hindsight-recreate.sh rebuild（该脚本硬编码
#      重建 hindsight 容器——覆盖名金丝雀绝不进此分支，防误重建真 hindsight）；
#      重建后复检 running + /health，结果二次 TG 告警。
#   3. 自愈失败则 1h 冷却内静默（日志留痕），期满重新告警 + 再试重建；
#      恢复（含自愈成功或人工处置）则 TG 恢复通知（若此前告警过）。
#
# 凭据：TG 走 scripts/jenkins/tg-notify.sh（config/telegram.env，已 gitignore）。
# 状态文件：~/.config/hindsight/liveness-{count,acted,cooldown}。
#
# 测试钩子（不碰真 hindsight）：
#   HINDSIGHT_LIVENESS_CONTAINER=hindsight-liveness-canary HINDSIGHT_LIVENESS_THRESHOLD=1 \
#   HINDSIGHT_LIVENESS_NO_ACT=1 HINDSIGHT_LIVENESS_NO_TG=1 bash scripts/hindsight-liveness.sh
#   HINDSIGHT_LIVENESS_RECREATE / HINDSIGHT_LIVENESS_TG / HINDSIGHT_LIVENESS_DOCKER：
#   注入测试桩（docker 桩必须走此钩子——脚本自身前置系统 PATH，PATH 前置法抢不过真 docker）。
#   HINDSIGHT_LIVENESS_VERIFY_WAIT：重建后复检轮询间隔秒数（默认 10）。
set -u

PATH="/opt/homebrew/bin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONTAINER="${HINDSIGHT_LIVENESS_CONTAINER:-hindsight}"
THRESHOLD="${HINDSIGHT_LIVENESS_THRESHOLD:-2}"
NO_ACT="${HINDSIGHT_LIVENESS_NO_ACT:-}"
NO_TG="${HINDSIGHT_LIVENESS_NO_TG:-}"
HEALTH_URL="${HINDSIGHT_LIVENESS_HEALTH_URL:-http://localhost:8888/health}"
RECREATE="${HINDSIGHT_LIVENESS_RECREATE:-$SCRIPT_DIR/hindsight-recreate.sh}"
TG="${HINDSIGHT_LIVENESS_TG:-$SCRIPT_DIR/jenkins/tg-notify.sh}"
DOCKER_BIN="${HINDSIGHT_LIVENESS_DOCKER:-docker}"
VERIFY_WAIT="${HINDSIGHT_LIVENESS_VERIFY_WAIT:-10}"
STATE_DIR="$HOME/.config/hindsight"
COUNT_FILE="$STATE_DIR/liveness-count"        # 连续异常计数
ACTED_MARK="$STATE_DIR/liveness-acted"        # 存在=本故障期已告警/自愈过（恢复通知依据）
COOLDOWN_EPOCH="$STATE_DIR/liveness-cooldown" # 上次告警+自愈动作 epoch
COOLDOWN=3600

mkdir -p "$STATE_DIR"

log() { echo "[$(date '+%F %T')] $*"; }

tg_send()
{
    [ -n "$NO_TG" ] && return 0
    [ -f "$TG" ] || { log "tg 助手不存在（${TG}），跳过 TG"; return 0; }
    "$TG" "$1"
    return 0
}

clear_state() { rm -f "$COUNT_FILE" "$ACTED_MARK" "$COOLDOWN_EPOCH"; }

is_running()
{
    local status
    status=$("$DOCKER_BIN" inspect "$CONTAINER" --format '{{.State.Status}}' 2>/dev/null) || return 1
    [ "$status" = "running" ]
}

container_status()
{
    "$DOCKER_BIN" inspect "$CONTAINER" --format '{{.State.Status}}' 2>/dev/null || echo "inspect-failed"
}

# ---------- 恢复分支 ----------
if is_running; then
    if [ -f "$ACTED_MARK" ]; then
        clear_state
        log "OK $CONTAINER 已恢复（running）"
        tg_send "hindsight 僵态已恢复：容器 $CONTAINER 回到 running（自愈或人工处置生效）$(date '+%m-%d %H:%M')"
    elif [ -f "$COUNT_FILE" ]; then
        rm -f "$COUNT_FILE"
        log "OK $CONTAINER 恢复 running（异常计数清零）"
    fi
    # 健康心跳（限流每小时一行）：launchd 日志留活证据，防「静默死亡不可察」
    HB_FILE="$STATE_DIR/liveness-heartbeat"
    HB_LAST=$(cat "$HB_FILE" 2>/dev/null || echo 0)
    HB_NOW=$(date +%s)
    if [ $((HB_NOW - HB_LAST)) -ge 3600 ]; then
        date +%s > "$HB_FILE"
        log "OK healthy：$CONTAINER running（心跳）"
    fi
    exit 0
fi

# ---------- 异常分支：连续计数 + 防抖 ----------
STATUS="$(container_status)"
COUNT=$(( $(cat "$COUNT_FILE" 2>/dev/null || echo 0) + 1 ))
echo "$COUNT" > "$COUNT_FILE"
log "NG $CONTAINER 异常态：${STATUS}（连续第 $COUNT 次，阈值 ${THRESHOLD}）"

if [ "$COUNT" -lt "$THRESHOLD" ]; then
    log "防抖观察中（$COUNT/${THRESHOLD}），暂不动作"
    exit 1
fi

# 已达阈值：冷却期内静默（不重复告警、不重复重建）
if [ -f "$COOLDOWN_EPOCH" ]; then
    LAST=$(cat "$COOLDOWN_EPOCH" 2>/dev/null || echo 0)
    NOW=$(date +%s)
    if [ $((NOW - LAST)) -lt "$COOLDOWN" ]; then
        log "冷却期内（上次动作 $(date -r "$LAST" '+%F %T')），不重复告警/重建"
        exit 1
    fi
fi

# ---------- 告警 + 自愈 ----------
date +%s > "$COOLDOWN_EPOCH"
touch "$ACTED_MARK"
log "ALERT 触发自愈：$CONTAINER 僵态（${STATUS}）连续 $COUNT 次 >= 阈值 $THRESHOLD"
tg_send "hindsight 僵态检测：容器 $CONTAINER 状态=${STATUS}（连续 $COUNT 次 >= 阈值）$(date '+%m-%d %H:%M')
开始自愈：hindsight-recreate.sh rebuild（卷 hindsight-data 保留，记忆不丢）。稍后二次报告。
判例：#42 daemon meta.db 只读拒写——若 rebuild 也报 read-only，需重启 Docker Desktop。"

POST_RESULT=""
if [ "$NO_ACT" = "1" ]; then
    POST_RESULT="NO_ACT=1 测试模式：仅检测+告警，未执行动作"
elif [ "$CONTAINER" != "hindsight" ]; then
    # 防误重建守卫：hindsight-recreate.sh 硬编码重建 hindsight 容器，
    # 容器名被覆盖（金丝雀/测试）时绝不调用——验证止于检测+告警。
    POST_RESULT="容器名 $CONTAINER 非 hindsight：rebuild 分支已守卫跳过（防误重建），验证止于检测+告警"
    log "$POST_RESULT"
elif [ -f "$RECREATE" ]; then
    log "执行：bash $RECREATE rebuild"
    if bash "$RECREATE" rebuild >>"$STATE_DIR/liveness-recreate.log" 2>&1; then
        POST_RESULT="rebuild 退出 0"
    else
        POST_RESULT="rebuild 退出失败（日志 $STATE_DIR/liveness-recreate.log）"
    fi
    log "自愈动作：$POST_RESULT"
    # 复检：running + /health（rebuild 内部已等就绪，此处兜底再验）
    POST_VERIFY=""
    for _ in 1 2 3 4 5 6; do
        sleep "$VERIFY_WAIT"
        if is_running && curl -fsS --max-time 5 "$HEALTH_URL" >/dev/null 2>&1; then
            POST_VERIFY=1
            break
        fi
    done
    if [ -n "$POST_VERIFY" ]; then
        clear_state
        log "OK 重建后复检通过（running + ${HEALTH_URL}）"
        tg_send "hindsight 自愈成功：rebuild 后容器 running 且 /health 通过 $(date '+%m-%d %H:%M')"
        exit 0
    fi
    POST_RESULT="rebuild 后复检未通过（running+/health）"
    log "NG $POST_RESULT"
else
    POST_RESULT="找不到 ${RECREATE}，无法自愈（需人工：bash $SCRIPT_DIR/hindsight-recreate.sh rebuild）"
    log "NG $POST_RESULT"
fi

# ---------- 自愈未闭环：失败二次告警（冷却期机制已挡重复轰炸）----------
log "ALERT 自愈未闭环：$POST_RESULT"
tg_send "hindsight 自愈未闭环：容器 $CONTAINER 仍异常（${STATUS}）
动作结果：$POST_RESULT
人工介入：docker logs hindsight --tail 50 / 考虑重启 Docker Desktop（#42 判例）/ bash hindsight-recreate.sh rebuild
（1h 冷却内不重复告警；恢复后会发恢复通知）$(date '+%m-%d %H:%M')"
exit 1
