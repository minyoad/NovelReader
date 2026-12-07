#!/usr/bin/env bash
# 看当前 USB 上有哪些 iOS 设备在线。
cd /home/yang/ios/NovelReader/Tools || exit 1
. ./device.sh >/dev/null 2>&1
echo "USBMUXD_SOCKET_ADDRESS=$USBMUXD_SOCKET_ADDRESS"
"$PMD3_PY" usbmux list 2>&1 | head -40
