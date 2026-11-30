#!/bin/sh
# cron-drift-check.sh：r4s 线上 crontab 与仓库 deploy/crontab-r4s-host 对账守卫
# （noda-infra#25，2026-12-01。前科：#23 之前线上/仓库曾漂移 14 行，重装 crontab
#   以仓库版为准会丢线上独有任务行；本守卫让漂移在收敛动作前先被看见。）
#
# 口径：字节级 diff（#23 收敛后判例：两侧逐字节一致为常态，注释块也计漂移——
#   注释进仓库即应随重装下发，避免「仓库注释永不下发」的伪收敛）。
#
# 用法：
#   sh deploy/cron-drift-check.sh                    # ssh r4s 取线上，对账仓库文件
#   sh deploy/cron-drift-check.sh --host <ssh目标>   # 换目标主机
#   sh deploy/cron-drift-check.sh --file <本地文件>  # 用本地导出件替代 ssh（离线审计/自测）
#
# 退出码：0=一致；1=漂移（打印 diff）；2=取线上 crontab 失败（连通性/无 crontab）
# 安装线上（收敛动作，改前先备份）：
#   ssh r4s "crontab -l > ~/crontab-backup-$(date +%Y%m%d).txt"
#   ssh r4s "crontab -" < deploy/crontab-r4s-host && sh deploy/cron-drift-check.sh

set -u

HOST="r4s"
CHECK_FILE=""
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_FILE="$SCRIPT_DIR/crontab-r4s-host"

while [ $# -gt 0 ]; do
  case "$1" in
    --host) HOST="$2"; shift 2 ;;
    --file) CHECK_FILE="$2"; shift 2 ;;
    *) echo "未知参数: $1（支持 --host/--file）" >&2; exit 2 ;;
  esac
done

if [ ! -f "$REPO_FILE" ]; then
  echo "[cron-drift] 仓库基准文件不存在: $REPO_FILE" >&2
  exit 2
fi

LIVE_TMP=$(mktemp "${TMPDIR:-/tmp}/cron-live-XXXXXX")
trap 'rm -f "$LIVE_TMP"' EXIT

if [ -n "$CHECK_FILE" ]; then
  if [ ! -f "$CHECK_FILE" ]; then
    echo "[cron-drift] 本地核对文件不存在: $CHECK_FILE" >&2
    exit 2
  fi
  cp "$CHECK_FILE" "$LIVE_TMP"
else
  if ! ssh "$HOST" "crontab -l" >"$LIVE_TMP" 2>/dev/null; then
    echo "[cron-drift] 取 $HOST 线上 crontab 失败（连通性或无 crontab），未对账" >&2
    exit 2
  fi
fi

if diff -u "$REPO_FILE" "$LIVE_TMP" >"${LIVE_TMP}.diff"; then
  echo "[cron-drift] OK：$HOST 线上 crontab 与仓库 deploy/crontab-r4s-host 逐字节一致（$(grep -c '^[^#[:space:]]' "$REPO_FILE" 2>/dev/null || echo '?') 条非注释行）"
  exit 0
fi

echo "[cron-drift] 漂移！$HOST 线上 crontab 与仓库 deploy/crontab-r4s-host 不一致（< = 仓库应有 / > = 线上实际）："
cat "${LIVE_TMP}.diff"
rm -f "${LIVE_TMP}.diff"
echo "[cron-drift] 处置：以仓库版收敛前先备份线上——ssh $HOST \"crontab -l > ~/crontab-backup-\$(date +%Y%m%d).txt\"；逐行定性后再装（用法见本脚本头注）"
exit 1
