#!/bin/bash
set -euo pipefail

# 裝 caddy-proxy——apply.sh 的編排順序其實是 harbor_install → caddy.sh →
# harbor_finalize（見 apply.sh 自己的說明：harbor_finalize 的 trust CA/
# podman login/寫 registries.conf.d mirror 這三步要等 caddy-proxy 真的
# 啟動、TLS 終止存在之後才能跑，caddy.sh 正是啟動 caddy-proxy 的那一步，
# 不可能排在它之前）。這支之前的版本在這裡寫錯了因果順序（以為 mirror
# 設定在這之前就已經設好），已經修正——下面 run_navigator 那段有完整
# 說明。caddy-proxy 是強制功能，不像 harbor.sh 要看 INSTALL_HARBOR 分支，
# 這支沒有條件判斷。

# shellcheck source=/srv/ansible/config.sh
source /srv/ansible/config.sh

# /home/harbor、/home/caddy-proxy 兩個目錄已經在 apply.sh 裡集中建好了
# （ansible-navigator.yml 的 volume-mounts 是共用設定，驗證的是清單裡
# 全部的來源路徑，不只是這次用到的那一個），這裡不用再處理。

# 沒有、也不需要傳 mirror-auth 的內容進去——rootless_podman_user_setup.yml
# 現在直接讓 REGISTRY_AUTH_FILE 指到 host 上真正的 /etc/containers/
# mirror-auth.json（見該檔案開頭的說明），不用這支腳本讀檔/base64/
# --extra-vars 轉送。而且這支呼叫本身是結構上的先有雞先有蛋：
# harbor_finalize（trust CA + podman login + 寫 registries.conf.d mirror）
# 要等 caddy-proxy 真的啟動、TLS 終止存在之後才能跑（見 apply.sh 的編排），
# 這支正是啟動 caddy-proxy 的那一步，所以這裡 pull 的
# {{ caddy_proxy_image }} 這次一定是直接連上游拉（mirror-auth.json/
# registries.conf.d mirror 設定這時候都還不存在），不是可以修的 bug，是
# 裝機順序本身決定的——只有 harbor_finalize 之後才裝的 Forgejo 這類服務，
# 才真的吃得到 pull-through cache。
echo "==> 開始安裝 caddy-proxy（ansible-navigator run caddy-proxy-install.yml）..." >&2
run_navigator "$CADDY_PROXY_PLAYBOOK"

# 獨立的健康檢查，跟 harbor.sh 的 harbor_healthcheck() 同一個理由——這支
# playbook 本身已經有 wait_for 那個 task 在等 TCP port 通（見
# caddy-proxy-install.yml 那個 task 自己完整的說明：改用 wait_for 量測
# 外部可觀察到的真實狀態，不問 podman 自己回報的 running 狀態，因為
# become_user 這種呼叫方式查 podman 本身在這台機器上實測不可靠），但那個
# 只保證「run_navigator 這次呼叫完成的那一刻」caddy-proxy 是通的，caddy.sh
# 這裡用 curl 再做一次，故意用跟 ansible wait_for 不同的管道（真正的 TLS
# handshake，不是單純 TCP connect）驗證：curl -k 是因為這個時間點（caddy.sh
# 跑完才輪到 harbor_finalize 去信任 Caddy 自己的本地 CA）系統還不認得
# Caddy 的憑證，而且這裡故意不帶任何 --resolve/Host，不針對某一個特定
# site（caddy-proxy 剛裝好、甚至可能一個 site 都還沒設定——接外部既有
# Harbor 的情境下 sites.d 可能是空的），只要 TLS handshake 完成、拿到任何
# HTTP 回應（即使是 Caddy 自己回的 400/421 Misdirected Request），就代表
# caddy-proxy 這個行程本身真的在監聽、真的在做 TLS termination，不是只是
# port 被佔用。
caddy_healthcheck() {
  local attempt
  echo "==> 確認 caddy-proxy 真的開始服務了（curl https://${WIREGUARD_CLUSTER_VM_ADDRESS}:${CADDY_PROXY_INTERNAL_PORT}/）..." >&2
  for attempt in $(seq 1 60); do
    if curl -ks -o /dev/null --max-time 5 "https://${WIREGUARD_CLUSTER_VM_ADDRESS}:${CADDY_PROXY_INTERNAL_PORT}/"; then
      return 0
    fi
    sleep 5
  done
  echo "錯誤：caddy-proxy 在 60 次重試（5 秒一次）之後仍連不上 ${WIREGUARD_CLUSTER_VM_ADDRESS}:${CADDY_PROXY_INTERNAL_PORT}" >&2
  exit 1
}

caddy_healthcheck
