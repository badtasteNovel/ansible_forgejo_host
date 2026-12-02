#!/bin/bash
set -euo pipefail

# 放在 backups/ 這個子資料夾底下，跟同目錄的 trigger-rustfs-backup.sh
# 同一個領域（RustFS 備份），但性質不一樣：trigger-rustfs-backup.sh 是給
# 人手動呼叫、觸發既有 rclone-backup.service 的小工具；這支是
# forgejo-volume-sync.service（preseed.cfg.j2）真正的 ExecStart 本體——
# 系統 timer 每天會跑的那個「工作」本身，不是人手動觸發用的 wrapper。兩支
# 都算 /srv/scripts/jobs/ 說的「針對 systemctl 的一次性工作」，只是一個是
# 工作本體、一個是工作的手動觸發器，放同一層沒有衝突。
#
# 刻意不經過 ansible.builtin.template 渲染（不是 .sh.j2）——下面用到的
# 四個值（FORGEJO_USER/STORAGE_ROOT/DATA_VOLUME/DB_VOLUME）全部是這個專案
# 已經固定寫死的常數（var/forgejo.yaml 的 forgejo_user、var/rustfs.yaml 的
# vm_rustfs_storage_mount_path、var/volumes.yaml 的 forgejo_data_volume/
# forgejo_db_data_volume），不是每次 build 才決定的表單值/密碼，跟
# apply.sh 自己 mkdir -p /home/harbor /home/caddy-proxy /home/forgejo
# /home/rustfs 那行直接寫字串、不透過樣板傳是同一個理由——真正需要樣板的
# 只有像 rclone-setup.sh.j2 那種要塞 NAS 密碼之類「build 時才問到的值」
# 的腳本。這支跟 trigger-rustfs-backup.sh 一樣是純文字腳本，靠既有的
# 整包 custom/preseed_iso/srv/ → ISO copy task + late_command 的
# cp -r /cdrom/srv/. /target/srv/ + chmod -R 700 /target/srv 就會原封不動
# 帶進 VM、順便拿到可執行權限，不需要在 debian.yml 另開一個 template task。
#
# 補 rclone-backup.service 之前原本缺的那一段：rclone 只負責把
# /var/lib/rustfs 底下的 bucket 資料夾同步出去，但 bucket 資料夾本身在
# 裝機時只是建好的空殼（跟 Forgejo 真正的兩個 podman named volume 同名，
# 見 var/rustfs.yaml 的說明），從來沒有東西把 volume 裡的真實內容寫進去。
# 這支腳本就是補那一段：由 forgejo-volume-sync.service（preseed.cfg.j2，
# systemd system unit，以 root 身份跑）在每天 rclone 同步之前先呼叫一次，
# 跑完成功才透過 OnSuccess= 接著觸發 rclone-backup.service——兩段變成
# 一條鏈，不是各自獨立排程互相賽跑。
#
# 以 root 身份跑（systemd system unit，不是哪個 rootless 使用者的
# systemd --user unit）：root 本來就能無視檔案權限直接讀寫任何使用者的
# 檔案，不需要像 ansible 那些 become_user 的 task 一樣额外處理權限——這裡
# 唯一需要「假借」forgejo 這個使用者身份的地方，是透過 su 呼叫 podman/
# podman exec 本身（rootless podman 的 socket/storage 是以呼叫者的 uid
# 區分的，不是檔案權限問題，root 自己沒有這個 uid 對應的 rootless podman
# 環境，一定要用 su -s /bin/sh 切成 forgejo 才能查得到/執行得到）。
# XDG_RUNTIME_DIR 自己現場用 id -u 查、手動組出來傳進 su -c 的指令字串裡，
# 不靠 su 本身的 PAM session 自動設好——跟 forgejo-install.yml 裡
# caddy-proxy 那段 systemctl --user restart 的做法同一個理由（見該檔案
# 自己的說明），su 預設不保留呼叫者的環境變數，這裡也不需要它保留，直接
# 在被 su 執行的指令字串裡现場組這一個值就夠。
#
# 兩個 bucket 的處理方式刻意不一樣：
#
# - forgejo_data（git repo/attachment，單純檔案，沒有「正在寫入中」導致
#   讀到一半資料的風險）——直接查 podman volume inspect 的 Mountpoint，
#   把這個 named volume 實際落地的目錄 rsync 進對應的 bucket 資料夾，不
#   猜測 podman 自己管理的儲存路徑（rootless podman 預設落在
#   ~forgejo/.local/share/containers/storage/volumes/.../_data，但這是
#   實作細節，不是公開承諾的路徑，用 inspect 查真正的值才不會因為 podman
#   版本/設定不同而悄悄讀錯目錄）。
#
# - forgejo_db_data（forgejo-db 的 PGDATA）——這顆 volume 不能直接 rsync
#   原始檔案：容器還在跑，WAL/checkpoint 可能卡在不完整的中間狀態，複製
#   出來的檔案不保證之後真的能拿去 restore。改用 pg_dump 產生一份邏輯
#   備份（-Fc，pg_restore 看得懂的自訂格式），寫進同一個 bucket 資料夾裡
#   的一個檔案，不是整個目錄的原始檔案。連線靠 podman exec 直接在容器
#   內部用 unix socket 連本機 postgres——官方 postgres image 預設
#   pg_hba.conf 對 unix socket（local）那一行是 trust，不需要密碼，這裡
#   沒有額外傳 PGPASSWORD；這個假設沿用官方 image 的預設行為，還沒有在
#   真機跑過 pg_dump 驗證過，第一次跑時建議留意。
#
# 兩個 bucket 資料夾本身不另外 mkdir -p——preseed late_command 裝機時已經
# 無條件建好（見 var/rustfs.yaml 的 vm_rustfs_bucket_names 說明），這支腳本
# 假設 VM 是照這個專案的標準流程裝出來的，不是什麼情況都要自己補一次防禦
# 性判斷（跟這個專案「壞了就重建，不加恢復性程式碼」的一貫做法一致）。

# su（沒加 -/--login）會把呼叫端當下的 cwd 原樣帶給新開的 forgejo
# shell；forgejo-volume-sync.service 的 WorkingDirectory 預設是 /，不會
# 踩到這個問題，但如果有人手動 cd 進這支腳本自己所在的目錄（root:root
# 700，forgejo 進不去）再執行，下面兩次 su 都會在 chdir 這一步失敗——跟
# /srv/scripts/podman/ps.sh 撞過的同一個問題，同樣不改目錄權限，改成腳本
# 自己先切到每個使用者都能進去的 /。
cd /

FORGEJO_USER="forgejo"
FORGEJO_RUNTIME_DIR="/run/user/$(id -u "$FORGEJO_USER")"

STORAGE_ROOT="/var/lib/rustfs"
DATA_VOLUME="forgejo_data"
DB_VOLUME="forgejo_db_data"
DATA_BUCKET="${STORAGE_ROOT}/${DATA_VOLUME}"
DB_BUCKET="${STORAGE_ROOT}/${DB_VOLUME}"

DATA_MOUNTPOINT=$(su -s /bin/sh "$FORGEJO_USER" -c \
  "XDG_RUNTIME_DIR=${FORGEJO_RUNTIME_DIR} podman volume inspect ${DATA_VOLUME} --format '{{.Mountpoint}}'")
rsync -a --delete "${DATA_MOUNTPOINT}/" "${DATA_BUCKET}/"

su -s /bin/sh "$FORGEJO_USER" -c \
  "XDG_RUNTIME_DIR=${FORGEJO_RUNTIME_DIR} podman exec forgejo-db pg_dump -U forgejo -Fc forgejo" \
  > "${DB_BUCKET}/forgejo.dump"
