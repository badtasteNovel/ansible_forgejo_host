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

# install_harbor/harbor_internal_http_port 用 --extra-vars 傳進去，不經過
# openbao_runtime_vars.yml——跟 Harbor 完全無關的值才走那份檔案，見
# openbao-install.yml 開頭的說明。harbor_internal_http_port 只有
# INSTALL_HARBOR=true 時才去抓（跟 harbor.sh 自己組 harbor_port 同一招：
# grep harbor_runtime_vars.yml），install_harbor=false 時這個值永遠不會被
# openbao-install.yml 用到（它自己的 when: install_harbor 擋掉了），這裡
# 給空字串即可，不用另外判斷。
harbor_internal_http_port=""
if [ "$INSTALL_HARBOR" = "true" ]; then
  harbor_internal_http_port=$(grep -oP '^harbor_internal_http_port:\s*\K[0-9]+' /srv/ansible/playbook/harbor_runtime_vars.yml)
fi

echo "==> 開始安裝 OpenBao（ansible-navigator run openbao-install.yml）..." >&2
run_navigator "$OPENBAO_PLAYBOOK" --extra-vars "install_harbor=$INSTALL_HARBOR harbor_internal_http_port=$harbor_internal_http_port"

# 沒有另外的獨立健康檢查——openbao-install.yml 自己那個 wait_for 已經
# delegate_to: ansible_runner_host 量測過 TCP 狀態，跟 rustfs.sh/
# ci-daemon.sh 同一個理由，這裡不用再交叉驗證一次。
