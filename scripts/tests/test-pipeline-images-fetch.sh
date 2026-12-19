#!/usr/bin/env bash
# test-pipeline-images-fetch.sh — pipeline_test images 冻结回拉门守卫（#742 判例）
# 模式沿用 batch-release-test.sh：bash 语法 + 历史踩坑 needle + 行为断言。
# 背景：nearby public/images 去仓库二进制后 CI 检出无图，17 个「资产在盘」守卫全红
# （#2038-#2041 四连败）；回拉门必须在 Node lint/test 前且 LAYER=api 跳过。
set -uo pipefail
DIR="$(cd "$(dirname "$0")/.." && pwd)"   # .../scripts
S="$DIR/pipeline-stages.sh"
# 注：scripts/fetch-images.sh 属 noda-apps 仓（本守卫只锁 noda-infra 侧回拉门），
# 其自身语义（无 --delete/幂等锁）由该仓 guard 面cover，此处不跨仓断言。
FAIL=0
need() { # need <描述> <固定串> <文件>
  if grep -qF -- "$2" "$3" >/dev/null 2>&1; then echo "  ✓ $1"; else echo "  ✗ $1"; FAIL=1; fi
}

echo "== needle 守卫 =="
bash -n "$S" && echo "  ✓ pipeline-stages.sh bash 语法" || { echo "  ✗ pipeline-stages.sh bash 语法"; FAIL=1; }
need "回拉门存在（前置检查日志）" "images 回拉前置检查" "$S"
need "调用 fetch-images.sh" "scripts/fetch-images.sh" "$S"
need "LAYER=api 跳过（api 班不需要图）" '[ "${LAYER_FILTER:-all}" != "api" ]' "$S"
need "仅 nearby/全仓回退切片" 'nearby|"")' "$S"
need "fail-fast：拉后复核不足即红" "fail-fast" "$S"
need "退出码非 0 只告警不裁决（#2043 判例）" "退出码非 0" "$S"
need "拉后复核 fail-fast（锁跳过/静默失败兜底，#2042 判例）" "拉后复核不足" "$S"
need "拉后复核通过日志" "拉后复核通过" "$S"

echo "== 顺序守卫 =="
# 回拉门必须落在 Node lint/test 之前（守卫测试消费图片资产）、Go 测试段之后（Go 面不消费图）
GATE_LINE=$(grep -n 'images 回拉前置检查' "$S" | head -1 | cut -d: -f1)
NODE_LINE=$(grep -n 'Node 侧 lint/test（2026-09-13' "$S" | head -1 | cut -d: -f1)
GO_LINE=$(grep -n 'Go 测试全部通过' "$S" | head -1 | cut -d: -f1)
if [ -n "$GATE_LINE" ] && [ -n "$NODE_LINE" ] && [ "$GATE_LINE" -lt "$NODE_LINE" ]; then
  echo "  ✓ 回拉门($GATE_LINE) 在 Node lint/test($NODE_LINE) 之前"
else
  echo "  ✗ 回拉门顺序错误（gate=${GATE_LINE:-?} node=${NODE_LINE:-?}）"; FAIL=1
fi
if [ -n "$GO_LINE" ] && [ -n "$GATE_LINE" ] && [ "$GATE_LINE" -gt "$GO_LINE" ]; then
  echo "  ✓ 回拉门($GATE_LINE) 在 Go 测试段($GO_LINE) 之后"
else
  echo "  ✗ 回拉门位置错误（go=${GO_LINE:-?} gate=${GATE_LINE:-?}）"; FAIL=1
fi

if [ "$FAIL" = "0" ]; then echo "== 全部通过 =="; else echo "== 有失败 =="; fi
exit "$FAIL"
