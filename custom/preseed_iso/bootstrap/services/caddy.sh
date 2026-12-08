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
if [ -f "$CADDY_PROXY_PLAYBOOK" ]; then
  echo "==> 開始安裝 caddy-proxy（ansible-navigator run caddy-proxy-install.yml）..." >&2
  run_navigator "$CADDY_PROXY_PLAYBOOK"
else
  # $CADDY_PROXY_PLAYBOOK 跑完成功時會自刪自己（見該檔案結尾的說明）——
  # 不存在，代表上一次 apply.sh 呼叫鏈已經成功裝過一次，不用再重裝一次。
  # 跟 harbor.sh 的 harbor_install() 同一個理由。
  echo "==> $CADDY_PROXY_PLAYBOOK 已經不存在（上次已經成功裝過 caddy-proxy），跳過重裝..." >&2
fi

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
# 當時 curl 裸連 https://<位址>:<port>/（沒有 --resolve 任何 hostname、
# 沒有 SNI 吻合任何既有 site）直接拿到 curl exit 35（SSL connect
# error），不是任何 HTTP 回應。原因是當時 Caddy 的 tls internal 沒有
# 預設/catch-all 憑證，連線的 SNI 沒有吻合 sites.d 底下任何一個 site
# 時，Caddy 在 ClientHello 階段就直接把連線關掉或回一個 TLS alert，
# handshake 根本沒有正常完成。
#
# 後來 sites.d 加了 catch-all.caddy（見該檔案自己的說明——同一個現象
# 對真人使用者太不友善，不是只影響這支 healthcheck），但光加 catch-all
# 還不夠：裸連（沒帶 SNI）在這台機器上同時存在 harbor.caddy/
# forgejo.caddy/catch-all.caddy 三個 tls internal 自動化設定時，Caddy
# 沒辦法只靠「有沒有吻合某個 site」決定證書，ServerName 是空字串時直接
# 在 TLS 層回 internal_error alert，exit 35 照樣會發生——實機確認過。
# 真正的根因是 Caddyfile 缺了 default_sni（見該檔案自己的說明），加上
# 那個選項之後，裸連才會真的被導去 catch-all.caddy 走完 handshake、拿到
# 400。exit 35 不再是「活著」的訊號，是 default_sni 沒套用成功的徵兆，
# 不應該再當成功分支吃掉——跟這個專案一貫「修根因，不堆 resume/重試
# 包裝」的原則一致，查到真因就該讓檢查反映真因，不是繼續容忍症狀。
# 實機確認過 port 真的沒人聽（connection refused）是 exit 7，跟這兩種
# 「活著」訊號不一樣。這支機器上這個版本的 curl 沒有 --connect-only
# （純 TCP、不做 TLS 的選項，查過 curl --help all 確認這個選項根本不
# 存在，不是漏打參數），不然會是更乾淨的做法。
caddy_healthcheck() {
  local attempt rc
  echo "==> 確認 caddy-proxy 真的開始服務了（curl https://${WIREGUARD_CLUSTER_VM_ADDRESS}:${CADDY_PROXY_INTERNAL_PORT}/）..." >&2
  for attempt in $(seq 1 60); do
    # && rc=0 || rc=$?：跟 config.sh 的 run_navigator() 同一個手法，接住
    # curl 的真實 exit code 而不觸發 set -e（這個組合裡最後真正執行到的
    # 永遠是一個單純的賦值，恆成功）。
    curl -ks -o /dev/null --max-time 5 "https://${WIREGUARD_CLUSTER_VM_ADDRESS}:${CADDY_PROXY_INTERNAL_PORT}/" && rc=0 || rc=$?
    if [ "$rc" = 0 ]; then
      return 0
    fi
    sleep 5
  done
  echo "錯誤：caddy-proxy 在 60 次重試（5 秒一次）之後仍連不上 ${WIREGUARD_CLUSTER_VM_ADDRESS}:${CADDY_PROXY_INTERNAL_PORT}（curl exit=${rc}）" >&2
  exit 1
}

caddy_healthcheck
