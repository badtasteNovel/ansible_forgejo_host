#!/bin/bash
set -euo pipefail

# 給 agent（不是互動式人類終端機）用的 range VM 連線腳本——跟
# custom/scripts/tasks/go-task/ssh.yaml 的 ssh:range 用的是同一組連線
# 參數（charlie 身分、靶場專用金鑰、port 52222、不留 known_hosts）。
# VM 現在固定透過 QEMU hostfwd 轉發到 127.0.0.1（見 task range:deploy），
# 不是像以前 Hyper-V External Switch 那樣配一個會變動的 LAN DHCP IP，
# 不需要再用參數傳 IP 進來。
#
# 用法：connect.sh [遠端指令...]
# ——帶遠端指令就非互動執行一次就回傳（agent 的 Bash 工具本來就是一次性
# 呼叫，不是長駐的互動 shell，所以這是預期的主要用法）；完全不帶遠端
# 指令的話會嘗試開一個真正的互動 session，只有人類自己在終端機裡用
# `! ` 前綴跑這支腳本時才有意義，agent 自己呼叫時不要省略指令。

identity="custom/range/generated/keys/ssh/charlie_ed25519"
if [ ! -f "$identity" ]; then
  echo "錯誤：找不到 $identity，請先跑 task range:build（會順便產生這把金鑰）" >&2
  exit 1
fi

# 不留 known_hosts：跟 task ssh:range 同一個理由——拋棄式測試環境，每次
# task range:deploy 都是一台全新的 VM、host key 會換，每次都現場
# accept-new、不持久化任何一行進檔案，比維護一份馬上就會失真的
# known_hosts 簡單。
exec ssh \
  -o UserKnownHostsFile=/dev/null \
  -o StrictHostKeyChecking=accept-new \
  -o ConnectTimeout=10 \
  -o BatchMode=yes \
  -p 52222 \
  -i "$identity" \
  charlie@127.0.0.1 "$@"
