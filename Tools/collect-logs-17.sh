#!/usr/bin/env bash
# 导出 iPhone 17 的系统日志存档（.logarchive），再从中挑出夜读相关的行。
# 用法: collect-logs-17.sh
set -u
cd /home/yang/ios/NovelReader/Tools || exit 1
. ./device.sh >/dev/null 2>&1

UDID=00008150-000C42C20E61401C
OUT=/home/yang/ios/logs
mkdir -p "$OUT"

echo "=== 导出 logarchive（可能需要几十秒）==="
ARCHIVE="$OUT/system-$UDID-$(date +%Y%m%d-%H%M%S).logarchive"
"$PMD3_PY" syslog collect --udid "$UDID" "$ARCHIVE" 2>&1 | tail -5

echo "=== 存档: $ARCHIVE ==="
[ -e "$ARCHIVE" ] || { echo "未生成"; exit 1; }
ls -la "$OUT" | tail -5

echo "=== 用 log 工具筛选（Linux 上可能没有 log 命令，先试）==="
if command -v log >/dev/null 2>&1; then
  log show --archive "$ARCHIVE" --predicate 'subsystem == "com.yang.NovelReader"' 2>&1 | tail -200
else
  echo "（Linux 没有 log 命令，改看原始 ndjson 里的字符串）"
  find "$ARCHIVE" -type f | head -20
fi
