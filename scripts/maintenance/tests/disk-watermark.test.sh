#!/bin/bash
# ============================================
# disk-watermark.test.sh — disk-guard.sh 水位两级告警（#29 AC①）离线验证
# ============================================
# 覆盖面（2026-12-16 补齐——AC① 此前零测试覆盖）：
#   1. 阈值判定：默认 15/8 与边界（15=健康 / 14=预警 / 8=预警 / 7=告急）；
#      NODA_WATERMARK_WARN_GB / CRIT_GB env 覆盖通道（实测触发用）真实生效
#   2. 状态机：首报、同级 6h 冷却（冷却期满再报）、升级即报、恢复通知 +
#      状态清理、无状态且健康零动作、损坏 state 按无状态处理
#   3. TG 通道：fake tg.env + fake curl 捕获 sendMessage 调用（URL/chat_id/
#      文案）；tg.env 缺失降级（不炸、状态照写、下轮仍可报）
#   4. dry-run：只打印不实发、不写状态文件
# 做法：source disk-guard.sh main() 之前库段，WATERMARK_STATE_FILE 重定向到
#       临时目录，PATH 前置 fake curl 记录调用。不碰真实状态文件、不发真 TG。
# 依赖：bash、date。约 1 秒。
# 用法：bash scripts/maintenance/tests/disk-watermark.test.sh [disk-guard.sh 路径]
# ============================================

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="${1:-$HERE/../disk-guard.sh}"
[ -f "$SCRIPT" ] || { echo "找不到 disk-guard.sh: $SCRIPT" >&2; exit 2; }

S="$(mktemp -d /tmp/dg-wm.XXXXXX)"
S="$(cd "$S" && pwd -P)"

export HOME="$S/home"; mkdir -p "$HOME"
mkdir -p "$S/bin" "$S/state" "$HOME/project/website-gate/credentials"
printf 'TELEGRAM_BOT_TOKEN=fake-token\nTELEGRAM_CHAT_ID=fake-chat\n' \
    > "$HOME/project/website-gate/credentials/tg.env"
cat > "$S/bin/curl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$CAPTURE_FILE"
exit 0
EOF
chmod +x "$S/bin/curl"
export PATH="$S/bin:$PATH"

awk '/^main\(\)$/{exit} {print}' "$SCRIPT" > "$S/lib.sh"
# shellcheck disable=SC1090  # 库段为运行时生成的临时件
. "$S/lib.sh"

# 库段加载后重定向到沙箱（生产默认 ~/Library/Logs/noda-disk-watermark.state）
CAPTURE_FILE="$S/capture.log"; export CAPTURE_FILE   # fake curl 子进程要读
: > "$CAPTURE_FILE"
WATERMARK_STATE_FILE="$S/state/wm.state"

pass=0; fail=0
# shellcheck disable=SC2016  # chk 断言串在 eval 期展开，单引号是本测试形态（同 ws-deep-clean.test.sh）
chk() { if eval "$2" >/dev/null 2>&1; then pass=$((pass+1)); echo "  PASS  $1"; else fail=$((fail+1)); echo "  FAIL  $1  〔$2〕"; fi; }
O=""
has()    { grep -q -- "$1" <<<"$O"; }
hasF()   { grep -qF -- "$1" <<<"$O"; }   # [dry-run] 等含正则元字符的断言用定长匹配
nsent()  { grep -c "sendMessage" "$CAPTURE_FILE" 2>/dev/null || true; }
state_reset() { rm -f "$WATERMARK_STATE_FILE"; : > "$CAPTURE_FILE"; }
state_level()   # sed 解析代替 source（state 内容不可信，SC1090）
{
    [ -f "$WATERMARK_STATE_FILE" ] || { echo absent; return; }
    local lv
    lv=$(sed -n 's/^last_level=//p' "$WATERMARK_STATE_FILE" | head -1)
    echo "${lv:-absent}"
}

echo "【预检】语法"
chk "bash -n disk-guard.sh" "bash -n '$SCRIPT'"

echo; echo "【阈值判定】默认 15/8 与边界"
chk "avail 20 → level 0"   '[ "$(watermark_level 20)" = 0 ]'
chk "边界 avail 15 → level 0（不 <15）" '[ "$(watermark_level 15)" = 0 ]'
chk "avail 14 → level 1"   '[ "$(watermark_level 14)" = 1 ]'
chk "边界 avail 8 → level 1（不 <8）"  '[ "$(watermark_level 8)" = 1 ]'
chk "avail 7 → level 2"    '[ "$(watermark_level 7)" = 2 ]'
chk "avail 0 → level 2"    '[ "$(watermark_level 0)" = 2 ]'

echo; echo "【env 覆盖通道】NODA_WATERMARK_WARN_GB / CRIT_GB（实测触发用入口）"
( export NODA_WATERMARK_WARN_GB=999 NODA_WATERMARK_CRIT_GB=998
  awk '/^main\(\)$/{exit} {print}' "$SCRIPT" > "$S/lib2.sh"
  # shellcheck disable=SC1090  # 库段为运行时生成的临时件
  . "$S/lib2.sh"
  [ "$(watermark_level 1000)" = 0 ] && [ "$(watermark_level 998)" = 1 ] && [ "$(watermark_level 997)" = 2 ] )
chk "WARN=999/CRIT=998 时 1000→0 / 998→1 / 997→2" '[ $? = 0 ]'

echo; echo "【状态机】首报 / 冷却 / 升级 / 恢复"
state_reset
O=$(watermark_alert 50 "测试")
chk "健康且无状态 → 零发送"          '[ "$(nsent)" = 0 ]'
chk "健康且无状态 → 不产状态文件"     '[ ! -f "$WATERMARK_STATE_FILE" ]'
O=$(watermark_alert 10 "测试")
chk "首次预警（level 1）实发 1 条"    '[ "$(nsent)" = 1 ]'
chk "输出预警文案"                    'has "水位预警(level 1)" && has "< 15G"'
chk "TG 捕获含 chat_id 与预警文案"    'grep -q "chat_id=fake-chat" "$CAPTURE_FILE" && grep -q "Mac mini 磁盘水位预警" "$CAPTURE_FILE"'
chk "state 写入 last_level=1"        '[ "$(state_level)" = 1 ]'
O=$(watermark_alert 11 "测试")
chk "同级（6h 冷却内）不重发"         '[ "$(nsent)" = 1 ]'
chk "输出同级冷却说明"                 'has "同级冷却中"'
O=$(watermark_alert 5 "测试")
chk "升级 level 2 立即报（第 2 条）"  '[ "$(nsent)" = 2 ]'
chk "输出告急文案"                    'has "水位告警(level 2)" && has "< 8G"'
chk "state 升级为 last_level=2"      '[ "$(state_level)" = 2 ]'
O=$(watermark_alert 50 "测试")
chk "恢复发恢复通知（第 3 条）"        '[ "$(nsent)" = 3 ]'
chk "TG 捕获含恢复文案"               'grep -q "水位恢复" "$CAPTURE_FILE"'
chk "恢复后 state 清除"               '[ "$(state_level)" = absent ]'

echo; echo "【同级冷却期满】期满再报 / 未期满不报"
state_reset
printf 'last_level=1\nlast_sent=%s\n' "$(( $(date +%s) - 21599 ))" > "$WATERMARK_STATE_FILE"
O=$(watermark_alert 10 "测试")
chk "冷却期 5h59m59s → 不重发"        '[ "$(nsent)" = 0 ]'
printf 'last_level=1\nlast_sent=%s\n' "$(( $(date +%s) - 21600 ))" > "$WATERMARK_STATE_FILE"
O=$(watermark_alert 10 "测试")
chk "冷却期满 6h 整 → 重发"           '[ "$(nsent)" = 1 ]'

echo; echo "【tg.env 缺失降级】不炸、状态照写（下轮仍可报）"
state_reset
mv "$HOME/project/website-gate/credentials/tg.env" "$HOME/tg.env.bak"
O=$(watermark_alert 10 "测试"); rc=$?
chk "调用不失败"                      '[ "$rc" = 0 ]'
chk "输出 tg.env 缺失说明"             'has "tg.env 缺失"'
chk "零实发"                          '[ "$(nsent)" = 0 ]'
chk "state 照写（告警语义不丢）"        '[ "$(state_level)" = 1 ]'
mv "$HOME/tg.env.bak" "$HOME/project/website-gate/credentials/tg.env"

echo; echo "【损坏 state】按无状态处理（首报）"
state_reset
printf 'last_level=garbage\nlast_sent=not-a-number\n' > "$WATERMARK_STATE_FILE"
O=$(watermark_alert 5 "测试")
chk "损坏 state → 首报 level 2"       '[ "$(nsent)" = 1 ] && has "水位告警(level 2)"'
chk "state 被覆写为合法值"              '[ "$(state_level)" = 2 ]'

echo; echo "【dry-run】只打印不实发、不写状态"
state_reset; : > "$CAPTURE_FILE"
DRY_RUN=1
O=$(watermark_alert 10 "测试")
chk "零实发（仅 dry-run 打印）"        '[ "$(nsent)" = 0 ]'
chk "输出将发 TG 的 dry-run 行"        'hasF "[dry-run] 将发 TG 告警"'
chk "输出不写状态说明"                 'hasF "[dry-run] 不写告警状态文件"'
chk "state 未写"                      '[ ! -f "$WATERMARK_STATE_FILE" ]'
O=$(watermark_alert 50 "测试")
chk "dry-run 恢复路径零发送零写"        '[ "$(nsent)" = 0 ] && [ ! -f "$WATERMARK_STATE_FILE" ]'
DRY_RUN=""

echo
echo "结果: $pass 通过, $fail 失败"
[ "$fail" = 0 ]
