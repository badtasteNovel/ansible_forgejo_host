# Day0 Stage 1 建置用的 Packer 範本——跟 custom/range/packer/debian.pkr.hcl
# 不一樣的地方：那支用 Hyper-V builder（因為 range 本來就要測 Hyper-V 開機
# 行為），這支用 QEMU builder，純粹在本機（WSL2）跑，不需要 Hyper-V、
# 不需要 Windows、也完全不碰 ESXi——day0 只需要「跑完一次完整
# preseed 安裝，拿到一顆裝好系統+套件的磁碟」，哪個 hypervisor 執行這個
# 安裝過程本身無關緊要，QEMU 是本機（Linux/WSL2）唯一不需要額外主機就能
# 跑的選項。
#
# 這份 day0 本身不含任何一台 VM 的身分（SSH host key、WireGuard
# 金鑰、hostname 都不在這裡注入，見 custom/preseed_iso/template/
# day0-preseed.cfg.j2 開頭的完整說明）——Packer 在這裡用的
# ssh_private_key_file 只是這次建置本身用來連線、確認裝機跑完的「用完即丟」
# 金鑰，shutdown_command 在正式關機前會把它從 charlie 的 authorized_keys
# 裡清掉，不會被封進最終的 qcow2。
#
# 這個範本沒有在真實環境跑過驗證——尤其 QEMU 在 WSL2 底下是不是真的拿得到
# KVM 硬體加速（/dev/kvm）沒有確認過，拿不到的話 QEMU 會退回純軟體模擬
# （TCG），裝機會慢很多但功能上應該還是能跑完，只是時間會拉長很多；
# 跟這個專案其他地方的 .vmx/vmkfstools 一樣，第一次真的跑之前自己先核對。

packer {
  required_plugins {
    qemu = {
      version = ">= 1.1.0"
      source  = "github.com/hashicorp/qemu"
    }
  }
}

variable "iso_path" {
  type        = string
  description = "day0.yml 重新封裝好的 preseed ISO 路徑（custom/generated/day0/debian/build/iso/day0-preseed.iso）——必帶，沒有預設值"
}

variable "ssh_private_key_file" {
  type        = string
  description = "day0.yml 現場產生、用完即丟的建置專用金鑰私鑰路徑——只用來讓 Packer 連上這台 VM 確認裝機跑完，不會被封進最終的 qcow2（見 shutdown_command 的說明）"
}

variable "output_dir" {
  type        = string
  description = "qcow2 要輸出到哪個資料夾——day0.yml 傳一個每次建置都全新的暫存路徑進來（Packer 的 qemu builder 要求 output_directory 事先不存在），建置完 day0.yml 自己再把產出的檔案搬到真正的 custom/generated/day0/debian/disk.qcow2"
}

variable "cpus" {
  type    = number
  default = 2 # 純粹用來跑一次無人值守安裝，不是這台機器平常會用到的規格，跟 production/range 的 vm_cpus 預設值無關
}

variable "memory_mb" {
  type    = number
  default = 2048
}

variable "disk_size_mb" {
  type    = number
  default = 103424 # day0-preseed.cfg.j2 現在用自訂 expert_recipe 切出 /boot(1GB)+root(30GB)+swap(2GB)+home(36GB)+srv(30GB)＝99GB，這裡要跟著調大到至少這個總和——留了 2GB 餘裕給 LVM/分割表本身的 overhead。root 從 12GB 放大到 30GB 是幫以後要裝的 k3s 預留空間（k3s/containerd 的資料目錄落在 root 底下，不是 home）；home 從 5GB 先放大到 30GB、後來又放大到 36GB，都是實機撞過真的 bug：day-1 服務共用的 podman storage 總量逼近/超過原本的固定配額（第二次是 otel-collector 本機 podman build Go image 把 quota 塞爆），見 day0-preseed.cfg.j2 那段 root/home 分割區自己的完整說明。Harbor/RustFS/data 這些才是 Stage 2 clone 之後才會有的額外磁碟，不在這個總和裡
}

source "qemu" "debian_day0" {
  iso_url      = var.iso_path
  iso_checksum = "none" # 這是本機剛重新封裝出來的 ISO，不是從網路下載的第三方檔案，沒有「傳輸途中毀損」的風險需要額外雜湊比對（跟 custom/range/packer/debian.pkr.hcl 要求真的算一次 checksum 不一樣：那份是透過 SSH 把檔案搬到 Windows 端之後才用，這份從頭到尾都在同一個檔案系統上）

  cpus      = var.cpus
  memory    = var.memory_mb
  disk_size = var.disk_size_mb
  format    = "qcow2"

  disk_interface = "virtio"
  net_device     = "virtio-net"

  # headless = false——QEMU 會真的開一個顯示視窗（如果這台機器的 WSL2
  # 有 WSLg，這個視窗會直接出現在 Windows 桌面上），不是只留一個 VNC
  # port（headless = true 時 Packer 印出來的 vnc://127.0.0.1:5960 那行）。
  # 這整個裝機過程完全無人值守（d-i 吃 preseed.cfg，不需要任何鍵盤/滑鼠
  # 操作），開視窗純粹是為了「卡在哪一步」能直接用眼睛確認，不是真的要
  # 手動操作裡面的畫面。如果這台機器的 WSL2 沒有 WSLg、開不出視窗，
  # 退回用任意 VNC client 連 Packer 印出來的那個 vnc:// 位址一樣看得到
  # 同一個畫面——headless 只決定「要不要額外開一個視窗」，VNC server
  # 不管 headless 是不是 true 都會啟動。
  headless  = false
  boot_wait = "2s" # ISO 已經是全自動安裝（remaster-iso.sh 改過開機選單），不需要任何鍵盤輸入

  communicator         = "ssh"
  ssh_username         = "charlie" # 跟 debian.yml 的 vm_user 固定值一致
  ssh_private_key_file = var.ssh_private_key_file
  ssh_port             = 52222 # 跟 debian.yml 的 vm_ssh_port 固定值一致
  # 從開機到 debootstrap+pkgsel/include 整份套件清單裝完、重開機進最終系統，
  # 跟 custom/range/packer/debian.pkr.hcl 的 ssh_timeout 同一個理由給 30m。
  ssh_timeout = "30m"

  # shutdown_command 是 Packer 核心在所有 provisioner 都跑完之後，透過同一個
  # 已經認證過的 SSH 連線執行的最後一個指令，不是另外開一個新連線——所以
  # 可以安全地「先清掉 authorized_keys，緊接著在同一個指令裡關機」：清掉之後
  # 這個連線本身還活著（SSH session 已經建立，不需要重新認證），只是之後
  # 不會再有新連線能用這把鑰匙登入。disable podman-network.service/
  # software-install.service（見 day0-preseed.cfg.j2——跟
  # preseed.cfg.j2 沿用同一組名字，不是另外取名），避免 Stage 2 clone
  # 開機時又把 software-install.sh 重跑一次（那支腳本會重新下載/安裝
  # task/gum/yq/rc，day0 裡已經裝好了，重跑只是浪費時間，不是
  # 真正的錯誤）。
  shutdown_command = "sudo sh -c 'rm -f /home/charlie/.ssh/authorized_keys; systemctl disable podman-network.service software-install.service; poweroff'"
  shutdown_timeout = "5m"

  output_directory = var.output_dir
  vm_name           = "disk" # 輸出檔名固定是 disk（Packer 的 qemu builder 不會自動幫輸出檔名加上 format 的副檔名，實測確認過——不是 disk.qcow2），day0.yml 搬動時照這個檔名找
}

build {
  sources = ["source.qemu.debian_day0"]

  # SSH 一連上只代表基本開機完成，software-install.service（Requires=
  # podman-network.service）可能才剛開始、甚至還沒開始跑——輪詢
  # /srv/done/software-installed.done 這個標記檔案是否出現（跟
  # preseed.cfg.j2 用的是同一個檔名，day0-preseed.cfg.j2 的
  # software-install.service 定義直接沿用，不是另外取名），確認整條鏈
  # 真的跑完才繼續。用 sudo test，不是直接 test——這個標記檔案在 /srv
  # 底下，/srv 本身的權限（chmod 710、group podman-svc）charlie 連 stat
  # 都過不去，跟 custom/range/packer/debian.pkr.hcl 輪詢 /srv/init 同一個
  # 理由。
  provisioner "shell" {
    inline = [
      "echo '等待 day0 的 firstboot 設置（podman-network.sh + software-install.sh）跑完...'",
      "while ! sudo test -f /srv/done/software-installed.done; do sleep 5; done",
      "echo 'firstboot 設置已經跑完，接下來 Packer 會關機、匯出 qcow2。'",
    ]
  }
}
