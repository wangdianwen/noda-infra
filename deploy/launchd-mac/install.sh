#!/bin/bash
# Mac mini noda 定时任务安装器（launchd 版，2026-11-05 自 crontab 迁出）。
# 幂等：重复执行 = 刷新副本并重载。源 plist 即本目录 com.noda.*.plist（版本库管理），
# 安装位 ~/Library/LaunchAgents/。cron 退役存档见 crontab-retired-2026-11-05.txt。
set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)"
DEST="$HOME/Library/LaunchAgents"
UID_N="$(id -u)"

shopt -s nullglob
# 2026-12-13（#31）：glob 由 com.noda.*.plist 扩为 *.plist——noda.social.*、
# noda.weekly-maintenance 等非 com.noda 前缀的在役件一并纳入幂等安装；
# retired/ 与 reeval-timers/ 是子目录，顶层 glob 不会误装。
plist_files=("$SRC"/*.plist)
if [ ${#plist_files[@]} -eq 0 ]; then
  echo "错误：$SRC 下没有 com.noda.*.plist" >&2
  exit 1
fi

for f in "${plist_files[@]}"; do
  name="$(basename "$f")"
  label="${name%.plist}"
  cp "$f" "$DEST/$name"
  # 先卸旧再装新（bootstrap 对已加载 label 会报错）
  launchctl bootout "gui/$UID_N/$label" 2>/dev/null || true
  launchctl bootstrap "gui/$UID_N" "$DEST/$name"
  echo "已安装 $label"
done

# 2026-12-14（#40）：consumers/ 消费脚本部署。plist 的 ProgramArguments 引用的是
# 部署位绝对路径（~/Library/Application Support/noda/*.sh），顶层 *.plist glob
# 不覆盖子目录，故在此单独把 consumers/*.sh 刷新到部署位——ops-close 自此可
# 完全由本仓复现部署（仓内为唯一事实源，部署位副本由 install 幂等覆盖）。
consumer_files=("$SRC"/consumers/*.sh)
if [ ${#consumer_files[@]} -gt 0 ]; then
  mkdir -p "$HOME/Library/Application Support/noda"
  for s in "${consumer_files[@]}"; do
    cp "$s" "$HOME/Library/Application Support/noda/$(basename "$s")"
    echo "已部署消费脚本 $(basename "$s") → ~/Library/Application Support/noda/"
  done
fi

echo "全部完成。查看状态：launchctl print gui/$UID_N/com.noda.gate-probe"
