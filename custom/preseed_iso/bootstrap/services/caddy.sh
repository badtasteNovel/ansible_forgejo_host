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
# 這裡用 curl 再做一次，故意用跟 ansible wait_for 不同的管道驗證。
#
# **這裡原本假設「只要 TLS handshake 完成、拿到任何 HTTP 回應（即使是
# 400/421），就代表 caddy-proxy 真的在監聽」——這個假設錯了，實機撞過：**
# curl 裸連 https://<位址>:<port>/（沒有 --resolve 任何 hostname、沒有
# SNI 吻合任何既有 site）直接拿到 curl exit 35（SSL connect error），不是
# 任何 HTTP 回應。原因是 Caddy 的 tls internal 沒有預設/catch-all 憑證，
# 連線的 SNI 沒有吻合 sites.d 底下任何一個 site 時，Caddy 在 ClientHello
# 階段就直接把連線關掉，TLS handshake 根本沒完成——caddy-proxy 剛裝好、
# 甚至可能一個 site 都還沒設定（接外部既有 Harbor 的情境下 sites.d 可能
# 整個是空的，見 harbor.sh 的說明：harbor.caddy 只有本機裝 Harbor 才會
# 渲染），這個檢查不能依賴任何特定 hostname 存在。
#
# 真正可靠的分辨方式，實機兩種情況都測過、確認 curl 回的 exit code 真的
# 不一樣：port 真的沒人聽（connection refused）是 exit 7；port 有人聽、
# 只是 TLS 層因為 SNI 不吻合被拒絕，是 exit 35——後者只有「caddy-proxy
# 這個行程真的在監聽、真的在處理 TLS」才會發生，拿來當「活著」的訊號跟
# 「exit 0（剛好連到吻合的 site）」一樣可靠，不需要知道任何實際 hostname。
# 這支機器上這個版本的 curl 沒有 --connect-only（純 TCP、不做 TLS 的選項，
# 查過 curl --help all 確認這個選項根本不存在，不是漏打參數），不然會是
# 更乾淨的做法。
caddy_healthcheck() {
  local attempt rc
  echo "==> 確認 caddy-proxy 真的開始服務了（curl https://${WIREGUARD_CLUSTER_VM_ADDRESS}:${CADDY_PROXY_INTERNAL_PORT}/）..." >&2
  for attempt in $(seq 1 60); do
    # && rc=0 || rc=$?：跟 config.sh 的 run_navigator() 同一個手法，接住
    # curl 的真實 exit code 而不觸發 set -e（這個組合裡最後真正執行到的
    # 永遠是一個單純的賦值，恆成功）。
    curl -ks -o /dev/null --max-time 5 "https://${WIREGUARD_CLUSTER_VM_ADDRESS}:${CADDY_PROXY_INTERNAL_PORT}/" && rc=0 || rc=$?
    if [ "$rc" = 0 ] || [ "$rc" = 35 ]; then
      return 0
    fi
    sleep 5
  done
  echo "錯誤：caddy-proxy 在 60 次重試（5 秒一次）之後仍連不上 ${WIREGUARD_CLUSTER_VM_ADDRESS}:${CADDY_PROXY_INTERNAL_PORT}（curl exit=${rc}）" >&2
  exit 1
}

caddy_healthcheck
