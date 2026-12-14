#!/bin/bash
set -euo pipefail

# forgejo-volume-sync.service（rustfs 自己的 systemd --user unit，見
# rustfs-install.yml 開頭的說明）的 ExecStart 本體，透過
# `sudo -u forgejo` 整支腳本都以 forgejo 身份執行（見 postinst.j2 裡
# rustfs 的 sudoers.d）——不是像舊版那樣以 root 執行、內部再用
# `su -s /bin/sh forgejo -c "..."` 切身份跑 podman；整支腳本從外層呼叫
# 那一刻起就已經是 forgejo，不需要再內部切換一次（forgejo su 給自己這個
# 動作本身在這台機器的 PAM 堆疊下不保證能動，見這次改寫前的討論）。
#
# 兩個 bucket 的處理方式刻意不一樣：
#
# - forgejo-data（git repo/attachment）——不再用 rsync 直接複製 podman
#   volume 的真實掛載路徑。rsync 對正在被讀寫的檔案沒有任何原子性保證，
#   附件上傳中、或 git push 進行到一半（物件寫完但 ref 還沒更新）那個
#   瞬間被掃到，有機會撈到不一致的中間狀態——跟 forgejo-db-data 的風險
#   等級不同，但不是零風險。改用 Forgejo 官方自己的 `forgejo dump` 指令，
#   由 Forgejo 自己決定怎麼安全地把 repo/attachment 打包成一個檔案。
#   原本想加 `--skip-db`（資料庫那半交給下面 pg_dump，Forgejo 自己內建的
#   Postgres 匯出已知有長期存在的 bug，不能依賴）——實測對這個版本
#   （forgejo:17.0.2-rootless，`forgejo dump --help` 的完整輸出為準）
#   根本沒有這個參數，傳了直接 `Incorrect Usage` 整支腳本中斷，兩個
#   bucket 都備份不到。這個版本的 dump 本身也沒有任何等價的「跳過資料庫」
#   選項，拿掉 --skip-db 後 forgejo dump 的輸出裡還是會多帶一份它自己的
#   DB 匯出——跟下面 pg_dump 重複，但無害（只是多佔一點空間），真正要
#   還原資料庫時還是用 pg_dump 那份，不依賴這份內建的。
#
# - forgejo-db-data（forgejo-db 的 PGDATA）——維持 pg_dump -Fc 邏輯備份，
#   跟改寫前一樣（這部分本來就是對的，不是 rsync，不會有上面那個問題）。
#   連線靠 podman exec 直接在容器內部用 unix socket 連本機 postgres，
#   官方 postgres image 預設 pg_hba.conf 對 unix socket（local）是
#   trust，不需要密碼。
#
# 每個 bucket 底下用日期子資料夾隔開每一次執行的結果（不是在檔名上加
# 時間戳）——例如 /var/lib/rustfs/forgejo-data/2026-12-07/、
# /var/lib/rustfs/forgejo-db-data/2026-12-07/——執行完只保留最新 2 個
# 日期資料夾，其餘整個刪掉（使用者明確要求的 retention policy，原始設計
# 是單純覆蓋同一個檔案，一旦這次備份到一份壞掉的資料，上一份好的就沒了）。
#
# 兩個 bucket 資料夾本身不另外 mkdir -p——preseed late_command 裝機時已經
# 無條件建好（見 var/rustfs.yaml 的 vm_rustfs_bucket_names 說明），這支腳本
# 假設 VM 是照這個專案的標準流程裝出來的。

# 直接以 root（或任何非 forgejo 身份）執行會讓下面的 podman exec 查到
# root 自己的 rootless container storage（裡面沒有 forgejo/forgejo-db），
# 報 "no container with name or ID forgejo found"——不是容器真的不存在，
# 是查詢的身份不對，及早擋下來，不要讓錯誤訊息誤導成容器本身有問題。
if [ "$(id -un)" != "forgejo" ]; then
  echo "錯誤：請用 sudo -u forgejo $(readlink -f "$0") 執行這支程式" >&2
  exit 1
fi

cd / # 避免呼叫端 cwd 在 forgejo 進不去的目錄（跟 /srv/scripts/podman/ps.sh 撞過的同一個問題）

STORAGE_ROOT="/var/lib/rustfs"
# bucket 資料夾名 = podman volume 名，逐字一致（串燒命名——S3 bucket
# 不允許底線，2026-12-14 實機撞過之後 volume 本身改名，見
# forgejo/var/volumes.yaml 的說明）。這支腳本實際上只拿它們當資料夾名
# 用（podman exec 全走容器名 forgejo/forgejo-db）。
DATA_VOLUME="forgejo-data"
DB_VOLUME="forgejo-db-data"
RETENTION=2
TODAY=$(date +%Y-%m-%d)

# ────────────────────────── forgejo-data：forgejo dump --skip-db ──────────────────────────

# /var/lib/gitea/git/repositories 是 Forgejo/Gitea 自己 lazy 建立的——只有
# 真的建立過第一個 repository 才會出現，全新安裝、還沒有任何 repo 時這個
# 目錄根本不存在。forgejo dump 打包時直接假設它存在，缺了就整個中斷
# （"Failed to include repositories: ... no such file or directory"）。
# 不在這裡自己 mkdir 補一個空目錄——那只是讓 dump 指令騙過去，不代表
# Forgejo 真的已經可以備份；直接擋下來讓使用者知道要先建立第一個 repo。

DATA_DAY_DIR="${STORAGE_ROOT}/${DATA_VOLUME}/${TODAY}"
mkdir -p "$DATA_DAY_DIR"

podman exec -w /tmp forgejo forgejo dump --file /tmp/forgejo-dump.tar.gz --type tar.gz
podman cp forgejo:/tmp/forgejo-dump.tar.gz "${DATA_DAY_DIR}/forgejo-dump.tar.gz"
podman exec forgejo rm -f /tmp/forgejo-dump.tar.gz

ls -1dt "${STORAGE_ROOT}/${DATA_VOLUME}"/*/ 2>/dev/null | tail -n "+$((RETENTION + 1))" | while IFS= read -r old_dir; do
  echo "刪掉 forgejo-data 過舊的備份：${old_dir}" >&2
  rm -rf "$old_dir"
done

# ────────────────────────── forgejo-db-data：pg_dump ──────────────────────────
DB_DAY_DIR="${STORAGE_ROOT}/${DB_VOLUME}/${TODAY}"
mkdir -p "$DB_DAY_DIR"

podman exec forgejo-db pg_dump -U forgejo -Fc forgejo >"${DB_DAY_DIR}/forgejo.dump"

ls -1dt "${STORAGE_ROOT}/${DB_VOLUME}"/*/ 2>/dev/null | tail -n "+$((RETENTION + 1))" | while IFS= read -r old_dir; do
  echo "刪掉 forgejo-db-data 過舊的備份：${old_dir}" >&2
  rm -rf "$old_dir"
done
