#!/bin/bash
set -euo pipefail

# 裝 ci-daemon——跟 caddy.sh/forgejo.sh/rustfs.sh 一樣沒有條件判斷（ci-daemon
# 是強制功能，不是使用者表單選出來的分支），不需要任何表單值——沒有
# hostname 這種要問的東西，ci-daemon-install.yml 要用的值全部 build time
# 就原封不動複製進 /srv/ansible/var/ 底下了（見 debian.yml「/srv/ansible/
# var/」那段的完整說明）。apply.sh
# 排在 rustfs.sh 之後才呼叫這支：ci-daemon 本身不依賴 harbor/caddy-proxy/
# forgejo/rustfs 任何東西（它唯一要透過 caddy-proxy 的是對外曝露，而
# sites.d/ci-daemon.caddy 是裝機前就渲染好的靜態檔案，caddy-proxy 容器
# 啟動時就會載入，不需要等這支執行），純粹是把新服務接在既有流程最後面，
# 不打擾既有 Harbor/caddy-proxy/Forgejo/RustFS 那幾步互相依賴的順序——跟
# rustfs.sh 當初接進來的理由一樣。

# shellcheck source=/srv/ansible/config.sh
source /srv/ansible/config.sh

# /home/ci-daemon 已經在 apply.sh 裡跟其他四個使用者一起集中建好了
# （ansible-navigator.yml 的 volume-mounts 是共用設定，驗證的是清單裡
# 全部的來源路徑，不只是這次用到的那一個），這裡不用再處理。

# install_harbor 用 --extra-vars 傳進去——ci-daemon-install.yml 要用這個
# 值決定要不要向 OpenBao 要 Harbor 的 local-robot 推送憑證（只有本機裝的
# Harbor 才有這組憑證可以要，外部既有的 Harbor 不是這個專案管理的範圍，
# 見 openbao-install.yml/var/openbao.yaml 開頭的說明），跟 openbao.sh 自己
# 傳這個值的理由一致。

echo "==> 開始安裝 ci-daemon（ansible-navigator run ci-daemon-install.yml）..." >&2
run_navigator "$CI_DAEMON_PLAYBOOK" --extra-vars "install_harbor=$INSTALL_HARBOR"

# 沒有另外的獨立健康檢查——ci-daemon-install.yml 自己那個 wait_for 已經
# delegate_to: ansible_runner_host 量測過 buildkitd 的 TCP 狀態，跟
# rustfs.sh 同一個理由，這裡不用再交叉驗證一次。
