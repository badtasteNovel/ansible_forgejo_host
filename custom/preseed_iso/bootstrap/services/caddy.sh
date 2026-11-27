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
