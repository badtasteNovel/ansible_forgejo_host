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
# 不再由這支腳本傳——var/harbor.yaml 現在直接把這個值寫成字面值，
# openbao-install.yml 自己的 vars_files 讀 /srv/ansible/var/harbor.yaml
# 就直接拿到，這支腳本不用再自己 grep/傳任何東西。

if [ -f "$OPENBAO_PLAYBOOK" ]; then
  echo "==> 開始安裝 OpenBao（ansible-navigator run openbao-install.yml）..." >&2
  run_navigator "$OPENBAO_PLAYBOOK" --extra-vars "install_harbor=$INSTALL_HARBOR"
else
  # $OPENBAO_PLAYBOOK 跑完成功時會自刪自己（見該檔案結尾的說明）——
  # 不存在，代表上一次 apply.sh 呼叫鏈已經成功裝過一次，不用再重裝一次。
  # 跟 harbor.sh 的 harbor_install() 同一個理由。
  echo "==> $OPENBAO_PLAYBOOK 已經不存在（上次已經成功裝過 OpenBao），跳過重裝..." >&2
fi

# 沒有另外的獨立健康檢查——openbao-install.yml 自己那個 wait_for 已經
# delegate_to: ansible_runner_host 量測過 TCP 狀態，跟 rustfs.sh/
# ci-daemon.sh 同一個理由，這裡不用再交叉驗證一次；裝過就跳過重裝這件事
# 本身也不額外驗證服務現在是不是真的活著——playbook 自己的 wait_for 已經
# 把關過，不交給外部輪詢重複確認（跟 harbor.sh/caddy.sh 的獨立健康檢查
# 不同調，是刻意的選擇，不是遺漏）。
