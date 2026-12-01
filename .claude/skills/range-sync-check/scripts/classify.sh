#!/usr/bin/env bash
# 對一批 repo 相對路徑做「task range:sync 能不能同步到這個檔案」的機械式
# 第一輪分類。只做路徑前綴判斷 + 幾個已知例外，抓不到的邊界案例（例如
# 原始碼在 custom/preseed_iso/ 以外、但編譯產物落在範圍內的 *.go；或是
# 某支 *-install.yml 現場 copy: content 產生的下游檔案）要靠 SKILL.md
# 「步驟 3」人工覆核，這支腳本刻意不嘗試猜這些。
#
# 用法：一行一個 repo 相對路徑，從 stdin 餵進來
#   git status --porcelain | awk '{print $2}' | ./classify.sh
#
# 輸出：每行一個結果，欄位用 tab 分隔：
#   <STATUS>\t<path>\t<理由>
# STATUS 是 NO_SYNC / SYNC / SYNC_BUT_EXTRA 三種之一。

set -euo pipefail

# task range:sync（playbook/wsl/sync-range.yml）實際遞迴複製的兩棵樹，
# 分別對應 ~charlie/bootstrap/ 跟 /srv/——只有落在這兩個前綴底下的檔案
# 才有可能被同步到，其他一律是 NO_SYNC。
SYNCED_PREFIXES=(
  "custom/preseed_iso/bootstrap/"
  "custom/preseed_iso/srv/"
)

while IFS= read -r path; do
  [ -z "$path" ] && continue

  in_scope=0
  for prefix in "${SYNCED_PREFIXES[@]}"; do
    case "$path" in
      "$prefix"*) in_scope=1 ;;
    esac
  done

  if [ "$in_scope" -eq 0 ]; then
    printf 'NO_SYNC\t%s\t%s\n' "$path" "不在 custom/preseed_iso/bootstrap/ 或 custom/preseed_iso/srv/ 之下，range:sync 完全不會碰到，需要 task range:build 重新封裝 ISO 才會生效"
    continue
  fi

  case "$path" in
    custom/preseed_iso/srv/ansible/Containerfile)
      printf 'SYNC_BUT_EXTRA\t%s\t%s\n' "$path" "檔案本身會被複製過去，但 EE image 有快取（ensure_ee_image()），不會自動重 build，要額外手動觸發重建才會真的吃到新內容"
      ;;
    *-install.yml)
      printf 'SYNC_BUT_EXTRA\t%s\t%s\n' "$path" "檔案會被複製過去；如果這支 playbook 裝成功會自我刪除、或有「檔案存在即視為還沒裝過」的判斷（目前已知的是 harbor-install.yml），sync 回去會讓對應服務在下次跑 bootstrap-services 時被當成還沒裝過而重新觸發安裝"
      ;;
    *)
      printf 'SYNC\t%s\t%s\n' "$path" "在同步範圍內，sync 完下次對應的腳本/ansible-navigator 執行就會吃到新內容"
      ;;
  esac
done
