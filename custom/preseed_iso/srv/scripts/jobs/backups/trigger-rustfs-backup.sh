#!/bin/bash
set -euo pipefail

# 這支腳本有兩個呼叫端，不是「觸發器」跟「真正做事的腳本」分兩支——
# rclone-backup.service（rustfs 自己的 systemd --user unit，每週由
# rclone-backup.timer 自動觸發一次）的 ExecStart 直接指到這支腳本本身；
# 人手動想「現在就跑一次，不想等到排程時間」時，也是直接 sudo 執行這一支
# ——這支腳本本身就是那個工作，不需要再多造一個檔案。
#
# 把 vm_rustfs_storage_mount_path（/var/lib/rustfs）底下每個 bucket，
# 各自複製到備份目的地**相同的相對路徑**——bucket 內部已經有
# forgejo-volume-sync.sh 自己寫好的日期子資料夾（例如
# /var/lib/rustfs/forgejo_data/2026-12-07/），這裡原封不動把這個結構
# 複製過去（/var/backups/rustfs/forgejo_data/2026-12-07/），不會在
# 外面多包一層自己的日期資料夾——來源跟備份目的地的路徑要能直接對得
# 起來，不是各自有一套日期編號。
#
# 故意用「複製」不是「鏡像同步」：bucket 本身只保留最新 2 個日期子資料夾
# （forgejo-volume-sync.sh 自己的 retention），但備份目的地要保留更長
# 的歷史（5 份）——如果用會刪除目的地多餘內容的鏡像同步，來源剛轉動掉的
# 舊日期資料夾會被連帶從備份目的地也清掉，備份反而比來源保留的還少。
# 改成只新增/更新、從不刪除的複製，retention 完全交給下面每個 bucket
# 自己的那段清理邏輯決定，跟來源轉動掉什麼無關。
#
# 目的地有兩種可能，用「/var/backups/rustfs 這個掛載點存不存在」當判斷
# 依據，不需要另外讀一份 use_nas 的值，這個信號本來就已經隱含在磁碟有沒有
# 被格式化出這個分割區裡（見 var/hardware/debian-dev.yml 的
# effective_partitions 說明）：
#   - 掛載點存在（use_nas=false）：/var/backups/rustfs 本身就是跟
#     vm_rustfs_storage_mount_path 同一顆磁碟切出來、chown 給 rustfs 的
#     分割區（見 var/hardware/debian-{dev,production}.yml）——直接
#     rsync（不加 --delete，同樣是只新增/更新、不刪除的語意，跟上面
#     nas-clone copy 的理由一致），不需要任何額外工具。
#   - 掛載點不存在（use_nas=true）：真正的 NAS，透過 nas-clone 存取
#     （讀 OpenBao 的連線密碼、組 rclone connection string）。nas-clone
#     本身假設自己被 sudo 拉到 root 才能讀 /srv/openbao/secrets/
#     init.json（見該腳本的說明），這裡用窄範圍 sudo（postinst.j2 裡
#     rustfs 的 sudoers.d）只把這一條指令拉高，不是整支腳本都用 root 跑。
#
# bucket 名稱不寫死——直接掃 $STORAGE_ROOT 底下實際存在的子目錄，以後
# vm_rustfs_bucket_names 多幾個 bucket，這支腳本不用跟著改。
#
# 可以直接用 rustfs 身份跑（systemd --user 本來就是這個身份），也可以
# 用 root 身份跑（人手動 sudo 執行）——兩種身份寫 /var/backups/rustfs、
# 呼叫 sudo nas-clone 都沒問題（root 本來就能寫任何檔案、sudo 到 root
# 對 root 自己是 no-op），不需要像舊版那樣限定只能 root 執行。

STORAGE_ROOT="/var/lib/rustfs"
LOCAL_ENDPOINT="/var/backups/rustfs"
RETENTION=5

echo "開始備份 RustFS（${STORAGE_ROOT}）..." >&2

use_nas=true
if mountpoint -q "$LOCAL_ENDPOINT"; then
  use_nas=false
fi

for bucket_path in "${STORAGE_ROOT}"/*/; do
  bucket_name=$(basename "$bucket_path")

  if [ "$use_nas" = false ]; then
    dest_bucket_dir="${LOCAL_ENDPOINT}/${bucket_name}"
    mkdir -p "$dest_bucket_dir"
    rsync -a "${bucket_path}" "${dest_bucket_dir}/"

    ls -1dt "${dest_bucket_dir}"/*/ 2>/dev/null | tail -n "+$((RETENTION + 1))" | while IFS= read -r old_dir; do
      echo "刪掉 ${bucket_name} 在本機過舊的備份：${old_dir}" >&2
      rm -rf "$old_dir"
    done
  else
    sudo /usr/local/bin/nas-clone copy "${bucket_path}" "${bucket_name}"
    sudo /usr/local/bin/nas-clone prune "${bucket_name}" "$RETENTION"
  fi
done

echo "RustFS 備份完成（$(date +%Y-%m-%d)）。" >&2
