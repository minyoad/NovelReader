#!/usr/bin/env bash
# 看看 pymobiledevice3 能不能回捞已经产生的日志（syslog collect / archive）。
set -u
cd /home/yang/ios/NovelReader/Tools || exit 1
. ./device.sh >/dev/null 2>&1

echo "=== syslog 子命令 ==="
"$PMD3_PY" syslog --help 2>&1 | head -30
