#!/bin/bash
set -euo pipefail

# 裝 OpenBao——跟 caddy.sh/forgejo.sh/rustfs.sh/ci-daemon.sh 一樣沒有條件
# 判斷（OpenBao 是強制功能），不需要任何表單值。apply.sh 排在 caddy.sh 之後、
# forgejo.sh 之前才呼叫這支——順序理由見 var/openbao.yaml 開頭的完整說明：
# Forgejo/RustFS 之後的帳密改成向 OpenBao 現場要，OpenBao 自己得先存在；
# openbao-install.yml 裡面還要完成 Harbor admin/local-robot 密碼從臨時值到
# 正式值的交接，所以也要排在 Harbor 之後（harbor.sh 早就跑過了）。

# shellcheck source=/srv/ansible/config.sh
source /srv/ansible/config.sh

# /home/openbao 已經在 apply.sh 裡跟其他五個使用者一起集中建好了
# （ansible-navigator.yml 的 volume-mounts 是共用設定，驗證的是清單裡
# 全部的來源路徑，不只是這次用到的那一個），這裡不用再處理。

# install_harbor 用 --extra-vars 傳進去，純布林值。harbor_internal_http_port
# 不再由這支腳本傳——openbao-install.yml 自己現在直接 lookup('env',
# 'HARBOR_INTERNAL_HTTP_PORT') 讀（run_navigator() 已經把 runtime.env
# source 進這個 shell process，見 config.sh 自己的說明），這支腳本不用再
# 自己 grep 任何檔案。

echo "==> 開始安裝 OpenBao（ansible-navigator run openbao-install.yml）..." >&2
run_navigator "$OPENBAO_PLAYBOOK" --extra-vars "install_harbor=$INSTALL_HARBOR"

# 沒有另外的獨立健康檢查——openbao-install.yml 自己那個 wait_for 已經
# delegate_to: ansible_runner_host 量測過 TCP 狀態，跟 rustfs.sh/
# ci-daemon.sh 同一個理由，這裡不用再交叉驗證一次。
