#!/bin/bash
set -euo pipefail

# 裝 task（go-task）、gum 兩個這個專案需要、但不在 pkgsel/include 清單裡的
# 工具，整支以 rootless 身份跑（systemd unit 的 User={{ vm_user }} 這一行，
# 不帶 + 號）：只做下載、checksum 驗證、解壓到暫存目錄這些碰不可信下載內容
# 的工作，完全不碰 /usr/local/bin 這個系統全域路徑——那是 root 的事，由
# software-install.service 自己另外兩行帶 + 號的 ExecStart（mv 到
# /usr/local/bin）負責，見 preseed.cfg.j2 裡那個 unit 的定義。
# ansible-navigator 也不在這裡裝：pipx install --global 的目的地
# （/opt/pipx、/usr/local/bin）預設是 root:root，這個專案刻意不去 chown
# 這兩個系統路徑（改動範圍太大），所以 pipx install --global 這一步本來
# 就需要 root，直接交給 unit 裡那一行帶 + 號的 ExecStart 處理，不屬於這支
# 腳本的工作範圍。
#
# 暫存目錄不是這支腳本自己用 mktemp 開的，是 unit 裡的 CacheDirectory=
# software-install 讓 systemd 自己建好（/var/cache/software-install，
# ownership 自動設成 User=/Group= 指定的帳號，所以這支腳本寫得進去）、再
# 透過 ${CACHE_DIRECTORY} 參數展開傳成這支腳本的 $1——2026-12-11 從
# RuntimeDirectory=（/run tmpfs）改過來的：tmpfs 大小是 RAM 的一成
# （2048MB 的 day0 build VM 只有約 196M），k3s 線把 helm（解開約 50MB）
# ＋helmfile（約 90MB）加進這份工具清單之後，所有執行檔累積在同一個
# staging 目錄（要留到 unit 後面 root 階段的 mv 才能清），總量直接撐爆
# tmpfs——實機撞到 helmfile 解壓時 "tar: Wrote only 9216 of 10240
# bytes"，service 直接失敗、Packer 的 done-檔案輪詢永遠等不到。
# /var/cache 在系統碟上（30GB），沒有這個天花板——systemd 的每一行
# ExecStart= 都是各自獨立 fork 出來的 process，彼此不共享 shell 變數，靠
# systemd 自己管理這個路徑（不管是這支腳本、還是 unit 裡後面幾行帶 + 號的
# ExecStart）比手動 mktemp 再兩邊各自硬寫同一個前綴字串更不會對不起來。
#
# curl 下載的東西全部要查 checksum 才能用——不是簽名驗證（這兩個 Go
# 專案的 release 沒有像 Debian ISO 那樣的 GPG 簽名可以驗，見
# custom/scripts/verify-iso/debian.sh 的做法），但至少要確認下載下來的
# 內容跟官方 release 當時公布的 checksums.txt 記錄的雜湊值一致。版本號/
# checksum 都寫死釘住（撰寫這份檔案時查 GitHub release 當下的最新穩定版、
# 實際下載驗證過），不是動態抓「最新版」——理由跟這個專案其他地方釘死
# 版本一樣：可重現、不會因為上游發新版而悄悄改變行為。
#
# 兩個 curl 都帶 --retry 10 --retry-delay 3 --retry-all-errors——實機撞過
# 開機當下這支 service 真正跑起來的那一瞬間，DNS 還沒準備好（curl: (6)
# Could not resolve host），systemd unit 已經加了 Wants=/After=
# network-online.target（見 preseed.cfg.j2），但這台機器的網路是
# dhcpcd（不是 ifupdown/NetworkManager/systemd-networkd），沒有確認
# dhcpcd 的 systemd 整合有正確掛上 network-online.target——加了那個
# ordering 之後問題照樣重現，等於完全沒被等到。改成讓 curl 自己重試，
# 不管底層用哪種網路管理工具都有效，不用去猜/依賴哪個 systemd target
# 有沒有正確接線。--retry-all-errors 是必要的：curl 預設 --retry 只在
# 特定 HTTP 5xx/408/429 這類「暫時性」錯誤才重試，DNS 解析失敗
# （CURLE_COULDNT_RESOLVE_HOST）不在預設清單裡，不加這個旗標遇到這個
# 錯誤還是會直接放棄，retry 次數再多都沒用。

STAGE_DIR="$1"

# 解壓完立刻刪掉 tar.gz（跟下面 gum 那段一樣）——實機撞過（當年
# $STAGE_DIR 還是 RuntimeDirectory=、/run 底下的 tmpfs 時）：tmpfs 大小
# 是系統開機時照實體記憶體比例分配的，不是這個專案自己能控制的固定值；
# 現在 staging 已改到磁碟上的 CacheDirectory=（見開頭說明），這個「及早
# 刪壓縮檔」的習慣仍然保留——省空間沒有壞處，歷史教訓如下。這個靶場的
# range VM 只有 452Mi 記憶體，/run 因此只分到 90M。task.tar.gz 解壓完
# 不刪、gum.tar.gz 解壓完也不刪的話，三個工具的壓縮檔＋解壓出來的執行檔
# 全部同時堆在這 90M 裡，輪到裝 yq（單一 binary，沒有 tar.gz 可以晚點
# 清）時空間已經幾乎被吃滿，curl 寫入每次重試都在差不多同一個位置因為
# ENOSPC 失敗（"Failure writing output to destination, passed X returned
# Y"，Y 遠小於 X），software-install.service 因此直接失敗、不是卡著——
# 10 次重試、重試間隔都救不回來，因為問題不是暫時性的網路狀況，是空間
# 真的不夠。清掉用不到的中間檔案，不要讓這個已經很小的 tmpfs 同時裝三份
# 東西。
if ! command -v task >/dev/null 2>&1; then
  echo "==> 裝 task（go-task v3.54.0）..."
  task_tarball="$STAGE_DIR/task_linux_amd64.tar.gz"
  curl -fsSL --retry 10 --retry-delay 3 --retry-all-errors -o "$task_tarball" \
    https://github.com/go-task/task/releases/download/v3.54.0/task_linux_amd64.tar.gz
  echo "680859dbb4d881a9c72d4d9a8f510825450849af8567deacd7302c01124416fb  $task_tarball" | sha256sum -c -
  tar -xzf "$task_tarball" -C "$STAGE_DIR" task
  rm -f "$task_tarball"
fi

if ! command -v gum >/dev/null 2>&1; then
  echo "==> 裝 gum（v2.0.2）..."
  gum_tarball="$STAGE_DIR/gum_2.0.2_Linux_x86_64.tar.gz"
  curl -fsSL --retry 10 --retry-delay 3 --retry-all-errors -o "$gum_tarball" \
    https://github.com/charmbracelet/gum/releases/download/v2.0.2/gum_2.0.2_Linux_x86_64.tar.gz
  echo "d842e06d93dbed90af48cb8dd10698db6f22e331fc40346bb37bbc753109edc2  $gum_tarball" | sha256sum -c -
  tar -xzf "$gum_tarball" -C "$STAGE_DIR" gum_2.0.2_Linux_x86_64/gum
  mv "$STAGE_DIR/gum_2.0.2_Linux_x86_64/gum" "$STAGE_DIR/gum"
  rm -rf "$gum_tarball" "$STAGE_DIR/gum_2.0.2_Linux_x86_64"
fi

# yq（mikefarah 的 Go 版，v4.54.3，跟 srv/ansible/Containerfile 裡釘的
# 版本一致）——實機撞過：harbor-install.yml 裡「移除 prepare 產出
# docker-compose.yml 的 log service」這個 task 這一輪改成
# delegate_to: ansible_runner_host，變成是在這台真正的 host 上執行
# （不是 EE 容器裡），但 yq 從頭到尾只裝在 Containerfile 裡——host 本身
# 的 $PATH 找不到這個指令，直接噴 "[Errno 2] No such file or directory:
# b'yq'"。單一 binary，不是 tar.gz，不用解壓這一步。
if ! command -v yq >/dev/null 2>&1; then
  echo "==> 裝 yq（v4.54.3）..."
  curl -fsSL --retry 10 --retry-delay 3 --retry-all-errors -o "$STAGE_DIR/yq" \
    https://github.com/mikefarah/yq/releases/download/v4.54.3/yq_linux_amd64
  echo "129534601871538efe0ba4c5e62a34fb1d5f469bcb975c4fddeb467d82974973  $STAGE_DIR/yq" | sha256sum -c -
fi

# rc（RustFS 官方 CLI client，github.com/rustfs/cli，v0.1.38）——跟
# task/gum/yq 不一樣，這個專案直接用官方發布的 .deb（statically linked，
# dpkg -I 確認過沒有額外相依套件），不是裸執行檔 tarball：下載/驗證還是
# 在這支腳本的 rootless 階段做，真正的 dpkg -i（會動到 /usr/bin，需要
# root）留給 unit 裡後續帶 + 號的 ExecStart，跟 yq 的 mv/chmod 同一個
# 道理。不用解壓這一步（.deb 本身就是最終要交給 dpkg 的檔案）。
if ! command -v rc >/dev/null 2>&1; then
  echo "==> 裝 rc（RustFS CLI，v0.1.38）..."
  curl -fsSL --retry 10 --retry-delay 3 --retry-all-errors -o "$STAGE_DIR/rustfs-cli.deb" \
    https://github.com/rustfs/cli/releases/download/v0.1.38/rustfs-cli_0.1.38_amd64.deb
  echo "06d5bae1b616fcc6586837d0ea666bb0aba5bd5687098d8e9e8beb29d43b13a7  $STAGE_DIR/rustfs-cli.deb" | sha256sum -c -
fi

# helm/helmfile——k3s-install.yml（custom/preseed_iso/srv/ansible/
# playbook/k3s-install.yml）自己不再檢查/安裝這兩個工具，改成當作「這台
# VM 既有的基礎設施」直接使用，跟 task/gum/yq 同一個道理：k3s 本身雖然
# 不在 day0/day1 的範圍內（手動裝，見 k3s-install.sh 開頭的說明），但
# helm/helmfile 是通用的操作者工具，不是某個 podman 服務專屬的東西，裝一次、
# 每台 VM 都有，不需要等到真的要裝 k3s 那一刻才現場裝。版本號釘住理由跟
# 檔案開頭說明一致：v3.22.2 是撰寫這段時 helm 官方最新的 3.x 穩定版（這個
# 時間點官方最新其實已經是 4.x，但這個專案沒有在任何環境驗證過 v4 跟後面
# 要用到的 CLI 旗標/OCI chart 行為是否相容，刻意不跳主版本）。
if ! command -v helm >/dev/null 2>&1; then
  echo "==> 裝 helm（v3.22.2）..."
  helm_tarball="$STAGE_DIR/helm-v3.22.2-linux-amd64.tar.gz"
  curl -fsSL --retry 10 --retry-delay 3 --retry-all-errors -o "$helm_tarball" \
    https://get.helm.sh/helm-v3.22.2-linux-amd64.tar.gz
  echo "ceb5ab7ba9f8e973a79c23fe68b5932dbf4f943cb2de0679aaf54e68794a9ffd  $helm_tarball" | sha256sum -c -
  tar -xzf "$helm_tarball" -C "$STAGE_DIR" linux-amd64/helm
  mv "$STAGE_DIR/linux-amd64/helm" "$STAGE_DIR/helm"
  rm -rf "$helm_tarball" "$STAGE_DIR/linux-amd64"
fi

if ! command -v helmfile >/dev/null 2>&1; then
  echo "==> 裝 helmfile（v1.8.7）..."
  helmfile_tarball="$STAGE_DIR/helmfile_1.8.7_linux_amd64.tar.gz"
  curl -fsSL --retry 10 --retry-delay 3 --retry-all-errors -o "$helmfile_tarball" \
    https://github.com/helmfile/helmfile/releases/download/v1.8.7/helmfile_1.8.7_linux_amd64.tar.gz
  echo "33ce9d7507fb631a59361fb78878e48050932326f26b8a1e3946d774b6623bc2  $helmfile_tarball" | sha256sum -c -
  tar -xzf "$helmfile_tarball" -C "$STAGE_DIR" helmfile
  rm -f "$helmfile_tarball"
fi

# helm-diff（helm plugin——helmfile 的 apply/diff 硬性要求它存在才能跑）
# 現在也走跟其他工具完全同一個「curl 下載→驗 checksum→解壓進 staging→
# root 階段 mv」模式——原本是留給 unit 後段用 `helm plugin install
# <GitHub 網址>` 裝的，實機撞到 "Error: git is not installed"：helm 對
# VCS 網址的 plugin 安裝要靠 git 執行檔，day0 的套件清單裡沒有 git，
# 整個 service 因此失敗。與其為了一個 plugin 把 git 加進 day0 套件
# （多一個常駐工具、而且 helm plugin install 本身不驗 checksum），不如
# 直接下載官方 release 的打包 tgz——helm plugin 的「安裝」本質上就是
# 「一個含 plugin.yaml 的目錄放進 $HELM_PLUGINS 底下」，不需要任何
# 專用指令。checksum 對照過官方 release 的 checksums.txt。tgz 頂層目錄
# 名是 diff/（plugin 自己的名字），解開直接放進 staging，root 階段 mv
# 進 /usr/local/share/helm/plugins/diff。
if [ ! -d /usr/local/share/helm/plugins/diff ]; then
  echo "==> 裝 helm-diff（v3.15.16）..."
  helm_diff_tarball="$STAGE_DIR/helm-diff-linux-amd64.tgz"
  curl -fsSL --retry 10 --retry-delay 3 --retry-all-errors -o "$helm_diff_tarball" \
    https://github.com/databus23/helm-diff/releases/download/v3.15.16/helm-diff-linux-amd64.tgz
  echo "41396f43a9cbd78831d72cd28f30e828a2d8f158d0c9c1acacfe1bafbaeb703f  $helm_diff_tarball" | sha256sum -c -
  tar -xzf "$helm_diff_tarball" -C "$STAGE_DIR" diff
  rm -f "$helm_diff_tarball"
fi

echo "software-install.sh（rootless 階段）完成：task/gum/yq/rc/helm/helmfile/helm-diff 已驗證、解壓到 $STAGE_DIR，等 unit 裡後續的 root 階段 mv/dpkg 進系統路徑"
