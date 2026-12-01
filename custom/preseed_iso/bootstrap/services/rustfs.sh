#!/bin/bash
set -euo pipefail

# 裝 RustFS——跟 caddy.sh 一樣沒有條件判斷（RustFS 是強制功能，不是
# INSTALL_HARBOR 那種使用者表單選出來的分支），只有 rustfs_hostname 這一個
# 表單問出來的值要傳進去（跟 forgejo.sh 傳 forgejo_hostname 同一個模式）。
# apply.sh 排在 forgejo.sh 之後才呼叫這支：RustFS 本身不依賴 Harbor/
# caddy-proxy/Forgejo 任何東西，純粹是把新服務接在既有流程最後面，不打擾
# 既有 Harbor/caddy-proxy/Forgejo 那幾步互相依賴的順序——跟 forgejo.sh
# 當初接進來的理由一樣。

# shellcheck source=/srv/ansible/config.sh
source /srv/ansible/config.sh

# /home/rustfs 已經在 apply.sh 裡跟其他三個使用者一起集中建好了
# （ansible-navigator.yml 的 volume-mounts 是共用設定，驗證的是清單裡
# 全部的來源路徑，不只是這次用到的那一個），這裡不用再處理。

echo "==> 開始安裝 RustFS（ansible-navigator run rustfs-install.yml）..." >&2
run_navigator "$RUSTFS_PLAYBOOK" --extra-vars "rustfs_hostname=$RUSTFS_HOSTNAME"

# 沒有另外的獨立健康檢查（不像 caddy.sh 的 caddy_healthcheck()）——
# rustfs-install.yml 自己那個 wait_for 已經 delegate_to: ansible_runner_host
# 量測過兩個埠的 TCP 狀態，RustFS 現在也沒有像 caddy-proxy 那樣經過 TLS/
# SNI 的額外失敗模式需要再交叉驗證一次。
