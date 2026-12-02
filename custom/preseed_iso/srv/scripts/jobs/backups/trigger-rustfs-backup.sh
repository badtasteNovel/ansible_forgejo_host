#!/bin/bash
set -euo pipefail

# /srv/scripts/jobs/ 是給「針對 systemctl 的一次性工作」用的新分類——跟
# /srv/scripts/await/（等某個背景服務跑完）是不同性質：await/ 底下的腳本
# 是被動輪詢既有狀態，jobs/ 底下的腳本是主動觸發一次 systemd unit。兩者
# 都是長期留著用的 VM 端基礎設施，所以放在 /srv/scripts/（不是一次性、
# 跑完自我刪除的 ~/bootstrap/），道理跟 await-software-install.sh 開頭
# 說明的一樣。backups/ 這一層是依「這次性工作屬於哪個領域」分的子資料夾
# ——目前只有 RustFS 這一個備份工作，以後其他服務要加自己的「馬上跑一次」
# 腳本，開同一層的新子資料夾（例如 jobs/harbor/）即可，不需要改這支腳本。
#
# 這支腳本只做一件事：手動觸發一次 rclone-backup.service（RustFS 的備份，
# 平常由 rclone-backup.timer 每天 03:00 自動觸發一次，見 preseed.cfg.j2
# 裡這兩個 unit 的定義）。不是繞過/取代 timer——timer 還是照原來的排程
# 繼續跑，這支腳本單純是「現在就手動跑一次，不想等到 03:00」用的，跑完
# 之後 timer 下一次該觸發的時間完全不受影響（systemctl start 一個
# service 跟 timer 是不是觸發過它，彼此獨立）。
#
# rclone-backup.service 是 Type=oneshot：systemctl start 預設會同步等到
# ExecStart 整個跑完才返回（不是丟到背景就馬上回來），所以這支腳本執行
# 完，備份就已經真的做完了（或者真的失敗了），不需要額外的等待迴圈
# （跟 await-software-install.sh 要等的 software-install.service 不一樣，
# 那支是開機時背景自動觸發、呼叫端跟它沒有同步關係，才需要輪詢）。
# systemctl start 的 exit code 本身就反映這次啟動有沒有成功（unit 進入
# failed 狀態會回傳非 0），直接拿來判斷成功/失敗即可。
#
# 用法：sudo /srv/scripts/jobs/backups/trigger-rustfs-backup.sh

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 sudo 執行這支程式（例如：sudo /srv/scripts/jobs/backups/trigger-rustfs-backup.sh）" >&2
  exit 1
fi

echo "手動觸發一次 rclone-backup.service（RustFS 備份，不影響 rclone-backup.timer 原本的排程）..." >&2

if systemctl start rclone-backup.service; then
  echo "rclone-backup.service 執行成功，最近一次紀錄：" >&2
  journalctl -u rclone-backup.service -n 20 --no-pager
  exit 0
fi

echo "錯誤：rclone-backup.service 執行失敗——用「systemctl status rclone-backup.service」「journalctl -u rclone-backup.service」查原因，常見原因是 /etc/rclone/rclone.conf 裡的 NAS 帳密/位址不對，或是本機備份目的地分割區沒掛上" >&2
journalctl -u rclone-backup.service -n 20 --no-pager
exit 1
