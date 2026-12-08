#!/usr/bin/env bash
# 抓 iPhone 17 上朗读相关的系统日志（subsystem com.yang.NovelReader, category tts）。
# 需要先让用户在手机上打开一本书、点朗读，再跑这个。
set -u
cd /home/yang/ios/NovelReader/Tools || exit 1
. ./device.sh >/dev/null 2>&1

UDID=00008150-000C42C20E61401C
DURATION="${1:-20}"

echo "=== 采集 ${DURATION}s 的 tts 日志（现在去手机上点朗读）==="
timeout "$((DURATION + 10))" "$PMD3_PY" syslog live --udid "$UDID" 2>/dev/null \
  | grep -iE 'NovelReader|tts|fish|chunk|合成|朗读' \
  | head -80
