#!/bin/bash
set -euo pipefail

# 裝 Forgejo——apply.sh 等 harbor_finalize 做完才呼叫這支（裝機順序固定是
# harbor → caddy → forgejo，見 apply.sh 自己的編排說明），這樣 Forgejo 要
# pull 的 image 才吃得到 Harbor 的 pull-through cache，而且 caddy-proxy
# 這時候早就在跑了，forgejo-install.yml 自己內部才能直接透過反代做健康
# 檢查，不需要額外的 delegate_to。Forgejo 是強制功能，跟 caddy-proxy 一樣
# ——不是表單問「要不要裝」才決定，沒有條件判斷，這支沒有函式包裝、也不
# 是用 source 讀進來（跟 caddy.sh 同一個模式），只有 forgejo_hostname 這一
# 個表單問出來的值要傳進去。

# shellcheck source=/srv/ansible/config.sh
source /srv/ansible/config.sh

# /home/forgejo 已經在 apply.sh 裡集中建好了（跟 /home/harbor、
# /home/caddy-proxy 同一個理由），這裡不用再處理。

# 先用 ansible-runner 的身份（透過 config.sh 的 pull_and_save_via_harbor()，
# 見該函式自己的說明）把 forgejo/forgejo-db 兩個 image 透過 Harbor 的
# pull-through cache 拉下來、存成 tar 放進 /srv/podman-svc/images/——
# forgejo-install.yml 裡面只會 podman load 這兩份 tar，自己完全不連
# Harbor、也沒有讀憑證的權限。image 名稱直接讀 /srv/ansible/var/
# images.yaml（跟 forgejo-install.yml 自己 vars_files 讀的是同一份，原封
# 不動複製自 var/images.yaml，見 control-panel/debian/debian.yml「/srv/
# ansible/var/」那段的說明），不用另外重複宣告一次。
if [ -f "$FORGEJO_PLAYBOOK" ]; then
  # 拉取放在 guard 裡面（2026-12-14 搬進來的——這支是 pull_and_save 模式
  # 的始祖，拉取原本寫在 guard 外面無條件執行；其他 7 個 wrapper 後來加
  # 拉取時都放 guard 裡，重跑時 playbook 已自刪＝裝過＝tar 也已經在，
  # 不需要重拉。舊的 podman save 覆寫既存檔案所以沒症狀，換 skopeo 之後
  # docker-archive 目的地不允許覆寫、重跑直接硬錯，才回頭對齊）。
  echo "==> 以 ansible-runner 的身份透過 Harbor pull-through cache，把 Forgejo 要用的 image 先拉下來、存成 tar..." >&2
  forgejo_image=$(yq '.forgejo_image' /srv/ansible/var/images.yaml)
  forgejo_db_image=$(yq '.forgejo_db_image' /srv/ansible/var/images.yaml)
  pull_and_save_via_harbor "$forgejo_image" /srv/podman-svc/images/forgejo.tar
  pull_and_save_via_harbor "$forgejo_db_image" /srv/podman-svc/images/forgejo-db.tar

  echo "==> 開始在本機安裝 Forgejo（ansible-navigator run forgejo-install.yml）..." >&2
  run_navigator "$FORGEJO_PLAYBOOK" --extra-vars "forgejo_hostname=$FORGEJO_HOSTNAME"
else
  # $FORGEJO_PLAYBOOK 跑完成功時會自刪自己（見該檔案結尾的說明）——不
  # 存在，代表上一次 apply.sh 呼叫鏈已經成功裝過一次，不用再重裝一次。
  # 跟 harbor.sh 的 harbor_install() 同一個理由；裝過就跳過重裝這件事
  # 本身不額外驗證 Forgejo 現在是不是真的活著——它自己那個 wait_for
  # 已經把關過，不交給外部輪詢重複確認。
  echo "==> $FORGEJO_PLAYBOOK 已經不存在（上次已經成功裝過 Forgejo），跳過重裝..." >&2
fi
