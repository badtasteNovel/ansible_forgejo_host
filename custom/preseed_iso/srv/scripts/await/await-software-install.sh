#!/bin/bash
set -euo pipefail

# bootstrap-services（~/bootstrap/bootstrap-services，main.go 的
# waitForFirstBootProvisioning）呼叫這支腳本，等 software-install.service
# （task/gum/yq/ansible-navigator 的背景安裝，見 /srv/init/software-install.sh）
# 真的跑完才讓表單繼續往下走——這支程式問完表單就會馬上跑到 apply.sh 的
# ensure_navigator_tools，沒有東西天然擋著它比背景安裝更早跑到那裡（實機
# 撞過：squid 已就緒，下一步直接噴「找不到 ansible-navigator」）。
#
# 判斷「成功」只認 /srv/done/software-installed.done 這個完成標記——跟
# preseed.cfg.j2/finalizer.sh 用的是同一套機制（見那邊的說明）：標記獨立於
# /srv/init 之外，不會被 finalizer.sh 的 rm -rf /srv/init 一起清掉，所以
# 重開機後依然能正確分辨「已經成功跑過一次」跟「這次開機根本沒跑過」——
# 這兩種情況如果只看 systemctl is-active，都會回報 inactive，分不出來。
#
# systemctl is-active 只保留用來在同一次開機、標記還沒出現的這段時間內，
# 分辨「還在跑」跟「已經失敗了」——這是先前在低記憶體靶場 VM 上撞過真實
# 案例修的：software-install.sh 裝 task/gum 時解壓完沒清掉中間檔案，裝到
# yq 時把很小的 /run tmpfs 塞滿，curl 寫入失敗（ENOSPC），
# software-install.service 直接進入 failed 狀態；如果只靠標記去等，會
# 一路死等到逾時才間接發現有問題。中間檔案沒清掉這個根因已經在
# software-install.sh 自己修掉了，這裡仍然留著 is-active 檢查，因為「失敗
# 要立刻被發現、不要乾等逾時」本身是對的。
#
# 獨立成這支腳本（而不是直接寫在 main.go 裡）：這段邏輯本質上是在問
# VM 當下的狀態，跟 bootstrap-services 本身「問表單、丟 JSON 給
# apply.sh」的職責是兩件事；放進 /srv/scripts/（跟 /srv/init、/srv/done
# 一樣是長期留著用的 VM 端基礎設施）而不是 ~/bootstrap/（一次性、跑完
# 自我刪除），因為日後其他程式也可能需要等同一個背景安裝跑完，不該綁死
# 在 bootstrap-services 這一支程式裡。
#
# 用法：sudo /srv/scripts/await/await-software-install.sh

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 sudo 執行這支程式（例如：sudo /srv/scripts/await/await-software-install.sh）" >&2
  exit 1
fi

readonly done_marker=/srv/done/software-installed.done
readonly unit=software-install.service
readonly deadline=$(( $(date +%s) + 300 ))
printed_waiting=0

while true; do
  if [ -e "$done_marker" ]; then
    if [ "$printed_waiting" -eq 1 ]; then
      echo "software-install.service 已經跑完，繼續。" >&2
    fi
    exit 0
  fi

  state="$(systemctl is-active "$unit" 2>/dev/null || true)"

  # 不判斷 active——touch "$done_marker" 是這個 unit 最後一條
  # ExecStart，Type=oneshot 的服務要等全部 ExecStart 跑完才會變成
  # active (exited)，也就是標記出現跟 is-active 回報 active 幾乎是同一
  # 瞬間，但上面那個標記檢查每次都先跑，一定會先抓到，這裡永遠等不到
  # active——只留 failed 用來快速偵測真正的失敗。
  if [ "$state" = failed ]; then
    echo "錯誤：software-install.service 執行失敗了（不是還在跑）——先用「systemctl status software-install.service」「journalctl -u software-install.service」查原因、修好，讓它成功跑完一次（systemctl restart software-install.service 或重開機讓它重跑），再回來跑這支程式" >&2
    exit 1
  fi

  if [ "$printed_waiting" -eq 0 ]; then
    echo "VM 開機後的軟體安裝（task/gum/yq/ansible-navigator，見 software-install.service，目前狀態：${state}）還在背景跑，等它跑完再繼續……" >&2
    printed_waiting=1
  fi

  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "錯誤：等了 5 分鐘，software-install.service 還是「${state}」狀態，不像會自己跑完——先用「systemctl status software-install.service」查一下，不要讓這支程式在這裡無限等下去假裝沒事" >&2
    exit 1
  fi

  sleep 5
done
