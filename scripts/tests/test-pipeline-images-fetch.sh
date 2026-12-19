#!/usr/bin/env bash
# test-pipeline-images-fetch.sh — pipeline_test images 清单门守卫（#742 后续）
# 模式沿用 batch-release-test.sh：bash 语法 + 历史踩坑 needle + 行为断言。
# 背景：原 rsync 回拉门（#2047 剖析判例：每班全量 1.43G/353s，「ws 跨班持久」
# 被 CleanBeforeCheckout 的 git clean -fdx 击穿）改为「r4s live 文件清单门」——
# 不回拉字节，守卫经 noda-apps src/test-support/images-availability.ts 清单对账。
# 清单门必须在 Node lint/test 前且 LAYER=api 跳过；CI 路径不得再调 fetch-images.sh。
set -uo pipefail
DIR="$(cd "$(dirname "$0")/.." && pwd)"   # .../scripts
S="$DIR/pipeline-stages.sh"
# 注：scripts/fetch-images.sh 属 noda-apps 仓（本地 dev 回拉工具，保留）；
# 本守卫只锁 noda-infra 侧清单门，不跨仓断言。
FAIL=0
need() { # need <描述> <固定串> <文件>
  if grep -qF -- "$2" "$3" >/dev/null 2>&1; then echo "  ✓ $1"; else echo "  ✗ $1"; FAIL=1; fi
}
need_absent() { # need_absent <描述> <固定串> <文件>
  if grep -qF -- "$2" "$3" >/dev/null 2>&1; then echo "  ✗ $1"; FAIL=1; else echo "  ✓ $1"; fi
}

echo "== needle 守卫 =="
bash -n "$S" && echo "  ✓ pipeline-stages.sh bash 语法" || { echo "  ✗ pipeline-stages.sh bash 语法"; FAIL=1; }
need "清单门存在（成功日志）" "images 清单门" "$S"
need "r4s live 树 find 拉清单" 'cd $PROD_STATIC_ROOT/sites/nearby/images && find . -type f' "$S"
need "清单落盘 <web>/.images-listing.txt" '.images-listing.txt' "$S"
need "IMAGES_LISTING 导出（测试进程消费）" 'export IMAGES_LISTING' "$S"
need "清单过滤在本机 sed（#2044 判例：BusyBox/引号展开坑）" "sed 's|^\\./||'" "$S"
need "LAYER=api 跳过（api 班不需要图）" '[ "${LAYER_FILTER:-all}" != "api" ]' "$S"
need "仅 nearby/全仓回退切片" 'nearby|"")' "$S"
need "fail-fast：清单 <1000 行即红" "live 树异常" "$S"
need "降级路径：盘上字节完整时告警放行" "旧 ws 遗留" "$S"
need "fail-fast：3 次重试皆空且盘上无字节" "3 次重试皆空（r4s 不可达）且盘上无字节" "$S"
need "重试容瞬断（#2049 判例：单次拉取瞬断即空）" "第 \${_attempt}/3 次拉取为空" "$S"
need_absent "CI 路径不再调用 fetch-images.sh（回拉门已移除）" 'bash "$apps_dir/scripts/fetch-images.sh"' "$S"
need_absent "旧回拉门日志已移除" "images 回拉前置检查" "$S"

echo "== 顺序守卫 =="
# 清单门必须落在 Node lint/test 之前（守卫测试消费清单）、Go 测试段之后（Go 面不消费图）
GATE_LINE=$(grep -n 'images 清单门：r4s live 清单' "$S" | head -1 | cut -d: -f1)
NODE_LINE=$(grep -n 'Node 侧 lint/test（2026-09-13' "$S" | head -1 | cut -d: -f1)
GO_LINE=$(grep -n 'Go 测试全部通过' "$S" | head -1 | cut -d: -f1)
if [ -n "$GATE_LINE" ] && [ -n "$NODE_LINE" ] && [ "$GATE_LINE" -lt "$NODE_LINE" ]; then
  echo "  ✓ 清单门($GATE_LINE) 在 Node lint/test($NODE_LINE) 之前"
else
  echo "  ✗ 清单门顺序错误（gate=${GATE_LINE:-?} node=${NODE_LINE:-?}）"; FAIL=1
fi
if [ -n "$GO_LINE" ] && [ -n "$GATE_LINE" ] && [ "$GATE_LINE" -gt "$GO_LINE" ]; then
  echo "  ✓ 清单门($GATE_LINE) 在 Go 测试段($GO_LINE) 之后"
else
  echo "  ✗ 清单门位置错误（go=${GO_LINE:-?} gate=${GATE_LINE:-?}）"; FAIL=1
fi

if [ "$FAIL" = "0" ]; then echo "== 全部通过 =="; else echo "== 有失败 =="; fi
exit "$FAIL"
