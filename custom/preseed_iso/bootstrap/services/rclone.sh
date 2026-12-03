#!/bin/bash
set -euo pipefail

# 寫 /etc/rclone/rclone.conf——跟 caddy.sh/forgejo.sh 一樣沒有條件判斷
# （這支一定會跑，裡面才依 use_nas 分 local/NAS 兩條路），不需要任何表單
# 值（use_nas/NAS 連線資訊都是裝機前就決定好的，見下面的說明）。apply.sh
# 排在 openbao.sh 之後才呼叫這支——理由見 preseed.cfg.j2 裡原本呼叫
# rclone-setup.sh 那段的完整說明：這支原本在 late_command（裝機當下）就
# 跑了，改成這裡是因為 NAS 密碼現在交給 OpenBao 管，OpenBao 要等這條鏈
# 才存在；而且 rclone-backup.timer 備份的是 RustFS 的資料，RustFS 容器
# 本身也是這條鏈才裝起來，裝機當下先設定好「備份一個還不存在的東西」
# 本來就本末倒置，搬到這裡時機更合理。
#
# 跟 harbor.sh/openbao.sh 不一樣：這支完全不透過 ansible-navigator/EE
# 容器，純粹是 apply.sh（整條鏈本來就以 root 身份執行）直接呼叫的 bash
# ——寫 rclone.conf、讀 OpenBao 的 root_token 都不需要碰 podman/rootless
# 使用者，用不到那套機制，直接在這裡做最簡單。

# 不需要 source config.sh——這支完全不呼叫 run_navigator、也不用任何
# config.sh 裡定義的常數，跟每個其他 bootstrap/services/*.sh 都要
# source 它的慣例不同，是因為那些都要透過 ansible-navigator 跑，這支
# 從頭到尾只是 bash 配 curl/jq/rclone，不需要那套機制。

mkdir -p /etc/rclone

# use_nas 這個布林值直接從 openbao_runtime_vars.yml 讀（build time 就渲染
# 好、烘焙進 ISO 的值，跟 harbor.sh 讀 harbor_internal_http_port 同一招，
# 不需要為了這一個值另外渲染一份 bash 專用的檔案）——渲染時已經用
# Jinja 的 | lower 處理過，這裡抓到的字面值保證是 "true" 或 "false"。
use_nas=$(grep -oP '^use_nas:\s*\K\w+' /srv/ansible/playbook/openbao_runtime_vars.yml)

if [ "$use_nas" = "true" ]; then
  echo "==> use_nas=true，向 OpenBao 要 NAS 連線資訊，寫 rclone.conf（SMB）..." >&2

  # root_token 直接讀——這支腳本本身已經是 root 身份在跑（apply.sh 一開頭
  # 就檢查過 id -u == 0），跟 /srv/scripts/encode|decode/openbao.sh 需要
  # 額外 sudo 的情境不一樣：那兩支是給「不是 root 的呼叫者」（ansible-runner
  # 透過 EE 容器、或互動登入的人）用的，這支從頭到尾沒有離開 root 的
  # context，不需要繞那一圈。
  root_token=$(jq -r '.root_token' /srv/openbao/secrets/init.json)
  nas_secret=$(curl -fsS -H "X-Vault-Token: ${root_token}" "http://127.0.0.1:8200/v1/secret/data/nas/rclone" | jq -r '.data.data')
  nas_host=$(jq -r '.host' <<<"$nas_secret")
  nas_username=$(jq -r '.username' <<<"$nas_secret")
  nas_password=$(jq -r '.password' <<<"$nas_secret")

  # 密碼一定要過 rclone obscure 才能寫進 rclone.conf 的 pass 欄位——rclone
  # 載入設定檔時對標記成密碼欄位的值呼叫反向的 reveal，不是單純明文字串
  # 比對，直接寫明文密碼會在真正跑 rclone sync 時認證失敗。這裡不需要
  # 像舊版 rclone-setup.sh.j2 那樣特別處理「三層引號打架」的風險——這支
  # 腳本是一次性、沒有巢狀 late_command 字串的問題，$nas_password 只是
  # 這個 shell 自己的一個變數，直接當參數傳給 rclone 即可。
  nas_pass_obscured=$(rclone obscure "$nas_password")

  cat >/etc/rclone/rclone.conf <<EOF
[backup]
type = smb
host = ${nas_host}
user = ${nas_username}
pass = ${nas_pass_obscured}
EOF
else
  echo "==> use_nas=false，寫 rclone.conf（本機 local backend）..." >&2
  cat >/etc/rclone/rclone.conf <<'EOF'
[backup]
type = local
EOF
fi

chmod 600 /etc/rclone/rclone.conf
echo "==> /etc/rclone/rclone.conf 已就緒" >&2
