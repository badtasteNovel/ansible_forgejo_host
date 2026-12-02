#!/bin/bash
set -uo pipefail

# /srv/scripts/podman/ 是跟 await/（被動輪詢既有服務狀態）、jobs/（主動
# 觸發一次 systemd unit）平行的第三個分類——這裡裝的是「查詢 podman 本身
# 狀態」用的腳本，性質跟前兩類都不一樣，所以另開一層，不塞進既有兩個
# 資料夾裡。
#
# 存在的理由：harbor/caddy-proxy/forgejo/rustfs 這四個容器都是用各自
# rootless 使用者的 systemd --user unit（搭配 loginctl enable-linger）
# 跑起來的（見 rootless_podman_user_setup.yml），rootless podman 的
# socket/storage 是以「呼叫者的 uid」區分，不是檔案權限問題——root 自己
# 的 uid 沒有對應到任何一個這四個使用者的 rootless podman 環境，直接
# 用 root 身份跑 `podman ps` 只會看到一個空的、屬於 root 自己的 namespace，
# 四個服務的容器全部看不到。要看到真正的狀態，一定要分別切成每個使用者
# 身份（su -s /bin/sh "$user" -c "XDG_RUNTIME_DIR=... podman ps"）去查，
# 跟 forgejo-volume-sync.sh 查 forgejo 的 podman volume/exec 用的是
# 同一個 su + 手動組 XDG_RUNTIME_DIR 的做法（理由見那支腳本自己的說明：
# su 預設不保留呼叫者環境變數，也不需要靠它的 PAM session 自動設好）。
#
# 四個使用者名稱直接寫死常數——跟 apply.sh 自己 mkdir -p /home/harbor
# /home/caddy-proxy /home/forgejo /home/rustfs、forgejo-volume-sync.sh
# 寫死 FORGEJO_USER 同一個理由：這是這個專案已經固定下來的服務清單，
# 不是每次 build 才決定的表單值，不需要額外樣板化。
#
# 刻意不用 set -e：四個使用者彼此獨立查詢，其中一個查詢失敗（例如還沒
# 裝、systemd --user 還沒跑起來、linger 還沒生效）不該讓其他三個也看不到
# 結果——所以每個使用者的查詢結果各自判斷成功/失敗，整支腳本最後再依照
# 「是不是每個都成功」決定自己的 exit code。
#
# 用法：sudo /srv/scripts/podman/ps.sh

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 sudo 執行這支程式（例如：sudo /srv/scripts/podman/ps.sh）" >&2
  exit 1
fi

readonly rootless_users=(harbor caddy-proxy forgejo rustfs)
any_failed=0

for user in "${rootless_users[@]}"; do
  echo "=== ${user} ==="

  if ! id "$user" >/dev/null 2>&1; then
    echo "（跳過：找不到這個使用者，這台 VM 可能還沒裝這個服務）"
    echo
    continue
  fi

  runtime_dir="/run/user/$(id -u "$user")"

  if [ ! -d "$runtime_dir" ]; then
    echo "（跳過：${runtime_dir} 不存在——systemd --user 還沒啟動，或 linger 還沒生效）"
    echo
    any_failed=1
    continue
  fi

  if ! su -s /bin/sh "$user" -c "XDG_RUNTIME_DIR=${runtime_dir} podman ps"; then
    echo "錯誤：以 ${user} 身份查詢 podman ps 失敗" >&2
    any_failed=1
  fi

  echo
done

exit "$any_failed"
