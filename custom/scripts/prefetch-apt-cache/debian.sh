#!/usr/bin/env bash
# range:build（debian.yml）在互動詢問「要不要重新下載本地 apt 套件
# 快取」時，使用者選了「y」才會呼叫這支腳本——每次 range:build 都會問，
# 不是只在第一次跑或快取被清掉時才問：trixie 是滾動更新的 suite，套件
# 版本隨時可能變，沒辦法單靠「這個目錄裡有沒有東西」判斷快取是不是已經
# 過期，所以乾脆每次都讓使用者自己決定要不要花這幾分鐘重新整理一次，
# 見 debian.yml 那段 ansible.builtin.pause 自己的說明。
#
# 讀 playbook/control-panel/debian/var/preseed-packages.yaml 的
# preseed_packages + preseed_packages_dev_extra（這份快取只給 is_dev
# 用，兩份清單都要含進去，才會跟 is_dev 實際裝機的 pkgsel/include 內容
# 一致），用一個全新、一次性的 debian:13-slim 容器（版本對齊目標 VM 的
# Debian 13 trixie，不是借用本機（Ubuntu）的 apt/dpkg——套件版本、依賴
# 解析結果不一樣，混用會裝出跟真正目標環境不一致的東西）跑
# `apt-get install --download-only`，把完整依賴鏈的 .deb 全部抓進
# custom/range/generated/apt-cache/，再用 dpkg-scanpackages 做出一份
# flat repository 格式的 Packages 索引（沒有 dists/ 目錄結構、沒有
# 簽過名的 Release 檔——preseed.cfg.j2 is_dev 那段用
# `apt-setup/local0/repository` 搭配 `[trusted=yes]` 直接標記這個本地
# 來源為信任，不需要真正的 GPG 簽名鏈，見該檔案開頭的完整說明）。
#
# 每次真的執行都是「整個目錄砍掉重練」，不是嘗試局部增量更新：
# dpkg-scanpackages 本身沒有增量機制，最簡單可靠的做法就是整份重下，
# 不是去猜哪些舊 .deb 還能留著（這個專案一貫「不做局部恢復/增量機制」
# 的立場，見這個專案的其他一次性 build 腳本）。
#
# **老實的未驗證註記**：這裡能確定的是「這份本地套件庫一定會被 apt-setup
# 接受、裝得到」——`[trusted=yes]` 是 Debian 官方文件上有據、被廣泛使用
# 的標準做法，不是猜的。不能確定的是「pkgsel/include 裝的每一個套件，
# 一定會從這個本地來源拿、完全不會再碰一次網路」——如果同一個套件同一個
# 版本同時存在於這個本地 repo 跟 mirror/http 設定的那個真正網路 mirror，
# 最終 apt 選哪一邊下載，取決於 apt-setup 產生 /etc/apt/sources.list 時
# 這兩行的先後順序，這一點沒辦法在開發環境裡實際跑一次真正的 d-i 安裝
# 來驗證，第一次用 task range:pack 跑完之後需要實機確認效果。另外，
# debootstrap/base-installer 這個「裝基礎系統」的最早階段，從頭到尾都
# 還是會連真正的網路 mirror（deb.debian.org）——netinst 這種 ISO 類型
# 本身就沒有「整台裝機完全不碰網路」的選項，這份本地快取只處理
# pkgsel/include 那一段，不是全部，見 preseed.cfg.j2 is_dev 區塊自己的
# 說明。
#
# 用法: debian.sh <path/to/preseed-packages.yaml> <output_dir>
set -euo pipefail

usage() {
  echo "Usage: $0 <path/to/preseed-packages.yaml> <output_dir>" >&2
  exit 1
}

[ $# -eq 2 ] || usage
PACKAGES_YAML="$1"
OUTPUT_DIR="$2"

[ -f "$PACKAGES_YAML" ] || { echo "錯誤：找不到 $PACKAGES_YAML" >&2; exit 1; }

if ! command -v podman >/dev/null 2>&1; then
  echo "錯誤：找不到 podman——這支腳本要用一個乾淨的 debian:13-slim 容器下載套件，不能直接用本機（Ubuntu）的 apt，版本/依賴解析結果會跟目標的 Debian 13 不一樣" >&2
  exit 1
fi

# 用系統 python3 讀 YAML——這個控制端已經靠 task install:ansible 裝了
# ansible（sudo apt-get install -y ansible），ansible-core 本身依賴
# python3-yaml，所以系統 python3 一定讀得到 PyYAML，不需要為這支腳本
# 額外裝任何新工具。
PACKAGE_LIST="$(python3 -c "
import sys
import yaml

with open(sys.argv[1]) as f:
    data = yaml.safe_load(f)

packages = list(data.get('preseed_packages') or []) + list(data.get('preseed_packages_dev_extra') or [])
print(' '.join(packages))
" "$PACKAGES_YAML")"

[ -n "$PACKAGE_LIST" ] || { echo "錯誤：$PACKAGES_YAML 裡的 preseed_packages/preseed_packages_dev_extra 是空的" >&2; exit 1; }

echo "重新下載整份本地套件快取（舊內容先清掉重練）：$OUTPUT_DIR" >&2
# 用 git clean -fdX，不是 rm -rf——這個目錄下有要留著進版控的
# .gitignore/.gitkeep（見該目錄自己的 .gitignore 說明），rm -rf 連這兩個
# 檔案也會一起砍掉，這個專案在 custom/range/generated/、custom/generated/
# 底下其他地方已經撞過這個坑（見 task range:clean 的做法）。git clean
# -fdX 只清掉被 .gitignore 規則覆蓋的下載產物（.deb/Packages/lock/
# partial/...），.gitignore/.gitkeep 本身因為被 !.gitignore/!.gitkeep
# 排除在外，不會被清掉。
git clean -fdX "$OUTPUT_DIR"
mkdir -p "$OUTPUT_DIR"

echo "套件清單：$PACKAGE_LIST" >&2

# -v "$OUTPUT_DIR:/cache"：容器內的 /cache 直接對應這個目錄，
# `apt-get --download-only` 抓下來的 .deb 直接落在這裡，不用額外複製
# 一次。--rm：這個容器只是用來跑一次 apt-get，跑完就丟，不留任何常駐
# 狀態——跟這次對話明確要求「不要長駐伺服器、只是靜態檔案塞進 ISO」
# 的設計一致，這個容器的生命週期只在這支腳本執行期間存在，跟靶場 VM
# 本身的記憶體用量完全無關。
podman run --rm \
  -v "$OUTPUT_DIR:/cache" \
  debian:13-slim \
  bash -c "
    set -euo pipefail
    apt-get update
    # dpkg-dev 是真的裝進這個容器本身（不是 --download-only），才會有
    # dpkg-scanpackages 這個執行檔可以用；沒有另外指定
    # Dir::Cache::Archives，所以這一步下載的 .deb 落在容器自己預設的
    # /var/cache/apt/archives/，不會污染掛進來的 /cache。
    apt-get install --yes dpkg-dev
    apt-get install --yes --download-only -o Dir::Cache::Archives=/cache $PACKAGE_LIST
    cd /cache
    dpkg-scanpackages . /dev/null > Packages
    gzip -9kf Packages
    # apt 在 /cache 底下建的 partial/、lock 是它自己下載期間用的暫存，
    # 容器內還是 root，這裡清得掉；放著不管的話，容器結束後這個目錄的
    # 擁有者是容器自己的內部 UID（經 user namespace 映射成 host 上的
    # 某個 subuid），host 上的一般使用者對它連 ls 都沒有權限（雖然
    # git clean/rmdir 不需要讀取權限也能刪掉空目錄，但平白留著只會讓
    # git status/find 這類會遍歷整個目錄的指令印出一堆「Permission
    # denied」的雜訊），不如在容器還是 root 的這一刻直接清掉。
    rm -rf partial lock
  "

DEB_COUNT=$(find "$OUTPUT_DIR" -maxdepth 1 -name '*.deb' | wc -l)
echo "本地套件快取已經備好：$OUTPUT_DIR/Packages（$DEB_COUNT 個 .deb）" >&2
