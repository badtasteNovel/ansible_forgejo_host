#!/bin/bash
set -uo pipefail

# /srv/scripts/podman/ 是跟 await/（被動輪詢既有服務狀態）、jobs/（主動
# 觸發一次 systemd unit）平行的第三個分類——這裡裝的是「查詢 podman 本身
# 狀態」用的腳本，性質跟前兩類都不一樣，所以另開一層，不塞進既有兩個
# 資料夾裡。
#
# 存在的理由：harbor/caddy-proxy/forgejo/rustfs/ci-daemon/openbao/
# prometheus/perses 這八個容器都是用各自 rootless 使用者的 systemd --user
# unit（搭配 loginctl enable-linger）跑起來的（見
# rootless_podman_user_setup.yml），rootless podman 的 socket/storage 是以
# 「呼叫者的 uid」區分，不是檔案權限問題——root 自己的 uid 沒有對應到任何
# 一個這八個使用者的 rootless podman 環境，直接用 root 身份跑
# `podman ps` 只會看到一個空的、屬於 root 自己的 namespace，八個服務的
# 容器全部看不到。要看到真正的狀態，一定要分別切成每個使用者
# 身份（su -s /bin/bash "$user" -c "XDG_RUNTIME_DIR=... podman ps ..."）
# 去查，跟 forgejo-volume-sync.sh 查 forgejo 的 podman volume/exec 用的
# 是同一個 su + 手動組 XDG_RUNTIME_DIR 的做法（理由見那支腳本自己的
# 說明：su 預設不保留呼叫者環境變數，也不需要靠它的 PAM session 自動
# 設好）。-s 指定 /bin/bash 而不是 /bin/sh：下面的 column -t -s $'\t'
# 要靠 bash 的 ANSI-C quoting（$'...'）才能塞進一個真正的 tab 字元，
# dash（Debian 的 /bin/sh）沒有這個語法。
#
# 原本直接印 `podman ps` 的預設輸出，但那個格式 PORTS 欄位太長，一多個
# port mapping 就整行擠爆、很難讀。改成 --format json 配 jq 重新排版成
# CONTAINER ID/IMAGE/STATUS/PORT MAPPINGS 四欄：PORT MAPPINGS 只列真的
# 有對外發布的項目（host_port 不是 null/0），用意是只看「host 上實際
# 能連到的入口」，容器內部沒對外發布的 port 不是要找的資訊、印出來只會
# 洗版；host_ip 是空字串時代表綁在所有介面，不特別加 IP 前綴。
#
# 八個使用者名稱直接寫死常數——跟 apply.sh 自己 mkdir -p /home/harbor
# /home/caddy-proxy /home/forgejo /home/rustfs /home/ci-daemon /home/openbao
# /home/prometheus /home/perses、forgejo-volume-sync.sh 寫死 FORGEJO_USER
# 同一個理由：這是這個專案已經固定下來的服務清單，不是每次 build 才決定
# 的表單值，不需要額外樣板化。
#
# 刻意不用 set -e：八個使用者彼此獨立查詢，其中一個查詢失敗（例如還沒
# 裝、systemd --user 還沒跑起來、linger 還沒生效）不該讓其他幾個也看不到
# 結果——所以每個使用者的查詢結果各自判斷成功/失敗，整支腳本最後再依照
# 「是不是每個都成功」決定自己的 exit code。
#
# 用法：sudo /srv/scripts/podman/ps.sh

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 sudo 執行這支程式（例如：sudo /srv/scripts/podman/ps.sh）" >&2
  exit 1
fi

# su（沒加 -/--login）預設會嘗試把呼叫端當下的 cwd 原樣帶給新開的使用者
# shell；如果這支腳本是被人用 `cd /srv/scripts/podman && ./ps.sh` 這樣
# 現場 cd 進來跑的，harbor/caddy-proxy/forgejo/rustfs/ci-daemon/openbao/
# prometheus/perses 這八個使用者對這一層
# （root:root 700，跟 /srv 底下沒特別開放的其他目錄一樣）完全沒有權限，
# su 會在 chdir 這一步直接失敗。不該為了這支腳本去放寬 /srv/scripts/
# podman 的權限——改成腳本自己先切到每個使用者都能進去的 /，不管呼叫者
# 自己站在哪個目錄執行都一樣。
cd /

readonly rootless_users=(harbor caddy-proxy forgejo rustfs ci-daemon openbao prometheus perses)
any_failed=0

# 用引號引住的 heredoc（<<'JQ_PIPELINE'）整段原樣存進變數，不經過任何
# bash 展開/轉義——裡面的雙引號、$、\( 都是 jq 語法本身要的字元，不是
# 要讓 ps.sh 這層 bash 解讀的。之後用 "$podman_ps_pipeline" 整個當一個
# 字串傳給 su -c，也不會被重新解析，所以不需要再對內容做任何跳脫。
read -r -d '' podman_ps_pipeline <<'JQ_PIPELINE'
podman ps --format json | jq -r '
  ["CONTAINER ID","IMAGE","STATUS","PORT MAPPINGS"],
  (.[] | [
    .Id[0:12],
    .Image,
    .Status,
    ([.Ports[]? | select(.host_port != null and .host_port != 0) |
      (if (.host_ip // "") != "" then
        "\(.host_ip):\(.host_port)->\(.container_port)/\(.protocol)"
      else
        "\(.host_port)->\(.container_port)/\(.protocol)"
      end)
    ] | join(", "))
  ]) | @tsv
' | column -t -s $'\t'
JQ_PIPELINE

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

  if ! su -s /bin/bash "$user" -c "XDG_RUNTIME_DIR=${runtime_dir} ${podman_ps_pipeline}"; then
    echo "錯誤：以 ${user} 身份查詢 podman ps 失敗" >&2
    any_failed=1
  fi

  echo
done

exit "$any_failed"
