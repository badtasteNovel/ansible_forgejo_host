#!/bin/bash
set -euo pipefail

# 裝 Dex——跟 perses.sh/rustfs.sh 一樣沒有條件判斷（Dex 是強制功能），有
# 一個表單問出來的值要傳進去：dex_hostname（Dex 自己的 server name，跟
# harbor_hostname/perses_hostname 同一個模式）。redirect URI（未來 Argo
# Workflows UI 的 OAuth2 callback URL）不問表單——那個服務現在還沒部署，
# dex-install.yml 的 config.yaml 直接用 "PLACEHOLDER" 占著，見該檔案/
# var/dex.yaml 開頭的完整說明。apply.sh 排在 caddy.sh 之後呼叫這支——要
# 渲染 dex.caddy，caddy-proxy 得先存在（讓它吃到這個 site 的 restart 收斂
# 在 activate-services.yml，不在這裡）；也要排在 openbao.sh 之後——
# dex-install.yml 要向 OpenBao 要 email/password/client_secret，OpenBao
# 得先存在。

# shellcheck source=/srv/ansible/config.sh
source /srv/ansible/config.sh

# /home/dex 已經在 apply.sh 裡跟其他使用者一起集中建好了
# （ansible-navigator.yml 的 volume-mounts 是共用設定，驗證的是清單裡
# 全部的來源路徑，不只是這次用到的那一個），這裡不用再處理。

if [ -f "$DEX_PLAYBOOK" ]; then
  # image 透過 Harbor pull-through cache 拉（跟 forgejo.sh/openbao.sh
  # 同一個模式，完整理由見 openbao.sh 的說明；ghcr.io 的上游走
  # proxy_map.json 既有的 ghcr-proxy project）
  dex_image=$(yq '.dex_image' /srv/ansible/var/images.yaml)
  pull_and_save_via_harbor "$dex_image" /srv/podman-svc/images/dex.tar
  echo "==> 開始安裝 Dex（ansible-navigator run dex-install.yml）..." >&2
  run_navigator "$DEX_PLAYBOOK" --extra-vars "dex_hostname=$DEX_HOSTNAME"
else
  # $DEX_PLAYBOOK 跑完成功時會自刪自己（見該檔案結尾的說明）——不存在，
  # 代表上一次 apply.sh 呼叫鏈已經成功裝過一次，不用再重裝一次。跟
  # harbor.sh 的 harbor_install() 同一個理由。
  echo "==> $DEX_PLAYBOOK 已經不存在（上次已經成功裝過 Dex），跳過重裝..." >&2
fi

# 沒有另外的獨立健康檢查——dex-install.yml 自己那個 wait_for 已經
# delegate_to: ansible_runner_host 量測過 TCP 狀態，跟 rustfs.sh/
# perses.sh 同一個理由，這裡不用再交叉驗證一次。
