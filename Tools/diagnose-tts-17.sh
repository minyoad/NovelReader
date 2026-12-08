#!/usr/bin/env bash
# 看 App 是否在运行、屏幕是否锁着、以及夜读自己的日志存档。
set -u
cd /home/yang/ios/NovelReader/Tools || exit 1
. ./device.sh >/dev/null 2>&1
UDID=00008150-000C42C20E61401C
BID=XTL-4JBQYZ7D5X.com.yang.NovelReader

echo "=== 进程列表里找 NovelReader ==="
"$PMD3_PY" process list --udid "$UDID" 2>&1 | grep -i novel | head -5
echo "(空 = 没在运行)"

echo
echo "=== 屏幕锁定状态 ==="
"$PMD3_PY" diagnostics 2>/dev/null | head -3
"$PMD3_PY" info --udid "$UDID" 2>/dev/null | grep -iE 'locked|passcode' | head -5

echo
echo "=== 存档里搜夜读的日志（最近 2 小时）==="
ARCHIVE=$(ls -dt /home/yang/ios/logs/*.logarchive 2>/dev/null | head -1)
echo "存档: $ARCHIVE"
if [ -n "$ARCHIVE" ]; then
  # logarchive 里是二进制 tracev3，Linux 上没有 log 命令。
  # 但 .tracev3 是明文结构，string 能捞出短消息。
  strings -n 6 "$ARCHIVE/logdata.LiveData.tracev3" 2>/dev/null \
    | grep -aiE 'com\.yang\.NovelReader|chunk [0-9]+ (开始|请求|开播|命中|失败)|朗读' \
    | head -60
fi
