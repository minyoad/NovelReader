#!/usr/bin/env bash
# 只抓 com.yang.NovelReader 的 tts 子系统日志，不掺系统噪声。
# 用法: tts-log-focused.sh <udid> [秒数]
set -u
cd /home/yang/ios/NovelReader/Tools || exit 1
. ./device.sh >/dev/null 2>&1

UDID="${1:-00008150-000C42C20E61401C}"
DURATION="${2:-60}"

echo "=== 只采集 ${DURATION}s 的 NovelReader tts 日志（udid $UDID）==="
timeout "$((DURATION + 10))" "$PMD3_PY" syslog live --udid "$UDID" 2>/dev/null \
  | grep -E 'tts|TTS|Speech|chunk|朗读' \
  | grep -vE 'SiriLogProcessor|sirittsd|CoreBrightness|CloudKit|WiFiShim' \
  | head -120
