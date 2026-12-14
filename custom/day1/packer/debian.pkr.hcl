# Stage 2（day-1）建置用的 Packer 範本——跟 custom/day0/packer/debian.pkr.hcl
# 的關鍵差異：day0 那份是從 ISO 裝機（iso_url 指向一顆 netinst ISO，
# d-i 吃 preseed.cfg 做完整安裝）；這份是直接開一顆「已經裝好系統」的
# 現成磁碟（disk_image = true），不跑任何安裝程式——這就是為什麼 Stage 2
# 不能、也不需要再用 preseed.cfg（d-i 的 late_command 只在 debian-installer
# 真正跑裝機那一刻才存在，這裡根本沒有 d-i chroot 可以寫）：day-1 的設置
# 改成用 Packer 的 file/shell provisioner，透過 SSH 直接對這台已經開機的
# VM 做事——file provisioner 推檔案過去，shell provisioner 執行指令，跟
# ansible-navigator 日常對已開機 VM 跑 playbook 是同一種「SSH 進去做事」
# 的模式，只是這裡是 Packer 自己的 provisioner，不是 ansible-navigator。
#
# 這顆磁碟（iso_url 指到的那個路徑）不是 day0 的 qcow2 本尊，是
# debian.yml 先 qemu-img create -b 出來的工作副本（copy-on-write，不動
# day0 本尊，day0 要能重複被很多台 VM 的 Stage 2 各自拿去用）；而且
# debian.yml 會先用 virt-customize 離線（不開機）注入一把這次建置專用
# 的臨時 SSH 金鑰——day0 build 完成時，Packer 的 shutdown_command 已經
# 把 charlie 的 authorized_keys 清空過一次（見 debian.pkr.hcl 的
# day0 版本自己的說明），這裡要重新開機這份磁碟，得先想辦法讓這支
# Packer 範本的 SSH communicator 連得進去，virt-customize 就是做這件事
# 的工具（libguestfs 提供的「不開機直接改磁碟映像內容」能力）。
#
# 這份範本沒有在真實環境跑過驗證，跟這個專案其他地方一樣，第一次真的跑
# 之前自己先核對。

packer {
  required_plugins {
    qemu = {
      version = ">= 1.1.0"
      source  = "github.com/hashicorp/qemu"
    }
  }
}

variable "source_qcow2_path" {
  type        = string
  description = "debian.yml 用 qemu-img create -b day0.qcow2 產生的工作副本路徑（copy-on-write，不是 day0 本尊）"
}

variable "ssh_private_key_file" {
  type        = string
  description = "debian.yml 用 virt-customize 離線注入進這顆工作副本的臨時金鑰私鑰路徑——只用來讓 Packer 連上去做 day-1 provisioning，不是這台真正 VM 最終會用的 charlie 身分"
}

variable "output_dir" {
  type        = string
  description = "最終（已經裝好 day-1）qcow2 要輸出到哪個資料夾——跟 day0 自己的 debian.pkr.hcl 一樣，output_directory 要求事先不存在，debian.yml 傳一個每次建置都全新的暫存路徑進來"
}

variable "day1_deb_path" {
  type        = string
  description = "debian.yml 現場打包好的 day1.deb 路徑，由 file provisioner 推進這台 VM"
}

variable "ssh_host_private_key_path" {
  type = string
}
variable "ssh_host_public_key_path" {
  type = string
}
variable "wireguard_cluster_conf_path" {
  type = string
}
variable "wireguard_basic_conf_path" {
  type    = string
  default = "" # 空字串代表這台 VM 不是 is_basic_host，下面 shell provisioner 用這個判斷要不要處理
}
variable "firewall_day0_path" {
  type        = string
  description = "firewall-day0.sh 的最終（真正 is_basic_host/is_dev 值，不是 day0 image 裡那份安全預設值版本）渲染結果路徑"
}
variable "format_extra_disks_script_path" {
  type    = string
  default = "" # 空字串代表這次 build 沒有任何 vm_extra_disks（理論上不會發生——至少都有 data 這顆碟——但保留這個開關，等於「這台 VM 沒有任何額外磁碟要處理」時可以整個跳過）
}
variable "wireguard_cluster_peer_subnet" {
  type        = string
  description = "這台 VM 的 wg-cluster 網段（build 表單填的，例如 10.106.0.0/24）——chrony 的 allow 規則用。day0 的共用映像刻意一條 allow 都不寫（網段是 Stage 2 才知道的每 VM 輸入，day0 建置當下不可能知道，見 day0-preseed.cfg.j2 chrony 那段的說明），由下面的 shell provisioner 用這個確定值補上"
}

variable "vm_hostname" {
  type = string
}
variable "charlie_authorized_keys_content" {
  type        = string
  description = "這台 VM 真正的 charlie authorized_keys 內容（from= 限制 WireGuard peer 子網），取代 virt-customize 注入的臨時金鑰"
}
variable "ansible_runner_authorized_keys_content" {
  type = string
}
variable "ansible_runner_private_key_path" {
  type = string
}
variable "is_basic_host" {
  type = bool
}
variable "memory_mb" {
  type        = number
  description = "這台 VM 真正要用的記憶體（MB）——debian.yml 從 var/hardware/debian-{dev,production}.yml 讀到的 vm_memory_mb，原封不動傳進來。這裡不像 day0 自己的範本那樣另外給一個固定的建置用預設值：day0 的磁碟跟任何一台真正的 VM 都無關，day1 這裡開的卻已經是這台 VM 自己的磁碟，Packer 這次開機規格理當就是這台 VM 真正的規格。沒有明確給這個值，qemu builder 會退回自己的預設值（512MB）——實測真的撞過這個 bug：day1.deb 透過 SCP 上傳到 /tmp 時，檔案體積大一點（is_basic_host=true 時含 Harbor offline installer，700MB 以上）就會在上傳到快 100% 時失敗，根本原因是 512MB 太小，trixie 預設 tmpfs 掛載的 /tmp 根本放不下這個檔案"
}
variable "cpus" {
  type        = number
  description = "這台 VM 真正要用的 CPU 核數——理由跟 memory_mb 一樣，debian.yml 從 vm_cpus 原封不動傳進來"
}

source "qemu" "debian_day1" {
  iso_url      = var.source_qcow2_path
  iso_checksum = "none" # 本機剛產生的工作副本，不是下載下來的第三方檔案，跟 day0 自己的 debian.pkr.hcl 同一個理由
  disk_image   = true   # 關鍵差異——開一顆現成的磁碟，不是從 ISO 裝機；qemu builder 文件明確說這個旗標開著時 iso_url 被當成既有磁碟使用

  memory = var.memory_mb
  cpus   = var.cpus

  # disk_size 一定要明確指定、而且要 >= day0 自己的 disk_size_mb（目前
  # 101GB，day0-preseed.cfg.j2 的 custom expert_recipe 切出 /boot+root+
  # swap+/home+/srv 的總和 99GB + 2GB overhead，見 day0 自己的
  # debian.pkr.hcl 的完整說明）——disk_image = true 模式下，qemu builder
  # 沒有明確指定時會用自己的預設值去 resize 這顆工作副本磁碟，day0 原本是
  # 10GB、預設值夠大沒事；day0 改成切出 /srv 這塊 30GB 獨立磁區、後來又
  # 為了 /home XFS Project Quota + 給未來 k3s 預留空間把 root/home 都放大，
  # 之後 otel-collector 本機 podman build 把 /home quota 塞爆又再放大一次
  # ——總容量一路長到 101GB，比 qemu builder 自己的預設值還大，變成要
  # 「縮小」，qemu-img 直接拒絕（要求加 --shrink，Packer 沒有這個選項——
  # 實機撞過一次：day0 放大到 97280MB 之後，這裡還停在舊的 65536M，
  # task range:build 直接在 Resizing hard drive 這一步噴 "Use the
  # --shrink option" 失敗）。這裡給一個明顯比 day0 任何合理大小都大的值，
  # 兩邊是兩支完全獨立的 Packer 範本、沒有共用變數的機制，不是跟著 day0
  # 的數字算出來的，之後 day0 的分割總量再變大，要記得一起檢查這裡夠不夠。
  disk_size = "137216M" # 134GB，day0 目前總容量 101GB + 33GB 餘裕

  format         = "qcow2"
  disk_interface = "virtio"
  net_device     = "virtio-net"

  # headless = false，同一個理由跟 custom/day0/packer/debian.pkr.hcl
  # 一樣：開真的視窗（WSLg 的話會出現在 Windows 桌面上）才能看到進度，
  # 不是只留一個要另外用 VNC client 連的 port，見那份檔案同一行的
  # 完整說明。這裡開機後完全沒有 d-i（disk_image 模式，不裝機），
  # 但一樣有助於確認 shell provisioner 卡在哪一步。
  headless  = false
  boot_wait = "2s"

  communicator         = "ssh"
  ssh_username         = "charlie"
  ssh_private_key_file = var.ssh_private_key_file
  ssh_port             = 52222
  ssh_timeout          = "10m" # 不用像 day0 那樣給 30m——這裡只是開一顆已經裝好系統的現成磁碟，不用等 debootstrap+裝套件

  # shutdown_command 在所有 provisioner 跑完之後、透過同一個已經認證過的
  # SSH 連線執行——這裡把 charlie 的 authorized_keys 覆寫成這台 VM 真正
  # 的內容（provisioner 階段已經做過這件事了，這裡是保險：萬一哪個
  # provisioner 步驟漏寫，至少這裡再確保一次不會把臨時金鑰留在最終
  # image 裡），再關機。
  shutdown_command = "sudo poweroff"
  shutdown_timeout = "5m"

  output_directory = var.output_dir
  vm_name          = "disk" # 輸出檔名固定是 disk（不是 disk.qcow2，見 day0 自己的範本同一行的說明），debian.yml 搬動時照這個檔名找
}

build {
  sources = ["source.qemu.debian_day1"]

  # 把這次建置需要的所有檔案推進去——分開成好幾個 file provisioner，
  # 不是打包成一個 tar：這些檔案數量不多、體積也不大（day1.deb 本身是
  # 唯一比較大的一個），分開推清楚標示每個檔案的用途，debug 時比對哪個
  # provisioner 失敗也更直接。
  provisioner "file" {
    source      = var.day1_deb_path
    destination = "/tmp/day1.deb"
  }
  provisioner "file" {
    source      = var.ssh_host_private_key_path
    destination = "/tmp/ssh_host_ed25519_key"
  }
  provisioner "file" {
    source      = var.ssh_host_public_key_path
    destination = "/tmp/ssh_host_ed25519_key.pub"
  }
  provisioner "file" {
    source      = var.wireguard_cluster_conf_path
    destination = "/tmp/wg-cluster.conf"
  }
  provisioner "file" {
    source      = var.firewall_day0_path
    destination = "/tmp/firewall-day0.sh"
  }
  provisioner "file" {
    source      = var.ansible_runner_private_key_path
    destination = "/tmp/ansible_runner_ed25519"
  }
  provisioner "file" {
    # 只有 is_basic_host 才會真的傳有內容的檔案——variable 預設空字串時，
    # debian.yml 會傳一個空檔案進來（不是跳過這個 provisioner：HCL 的
    # provisioner 沒有條件式跳過的語法，寧可傳空檔案，讓下面 shell
    # provisioner 自己用 [ -s ... ] 判斷檔案是不是真的有內容）。
    source      = var.wireguard_basic_conf_path
    destination = "/tmp/wg-basic.conf"
  }
  provisioner "file" {
    source      = var.format_extra_disks_script_path
    destination = "/tmp/format-extra-disks.sh"
  }
  provisioner "file" {
    # 這個 unit 定義本身完全靜態（沒有任何 per-VM 的 Jinja 值），跟這份
    # .pkr.hcl 檔案放在同一個目錄，不需要 debian.yml 另外渲染——直接
    # 當一個固定的來源檔案推過去就好。
    source      = "${path.root}/format-extra-disks.service"
    destination = "/tmp/format-extra-disks.service"
  }

  # 真正做事的 shell provisioner——裝 day1.deb（day-1 的帳號/權限/
  # firewall-day1 全部在它的 postinst 做，見 custom/day1/deb/DEBIAN/
  # postinst.j2 自己的說明）、把上面推過去的檔案搬到最終位置、設
  # hostname、啟用 WireGuard、覆寫 firewall-day0、裝好 format-extra-disks
  # 這個開機自動腳本（真正執行要等這台 VM 在 hypervisor 上開機、額外
  # 磁碟真的被接上去才會跑，見該腳本自己的說明）。
  provisioner "shell" {
    inline = [
      "set -euo pipefail",
      "sudo apt-get install -y /tmp/day1.deb",
      "sudo mv /tmp/ssh_host_ed25519_key /etc/ssh/ssh_host_ed25519_key",
      "sudo mv /tmp/ssh_host_ed25519_key.pub /etc/ssh/ssh_host_ed25519_key.pub",
      "sudo chmod 600 /etc/ssh/ssh_host_ed25519_key",
      "sudo chmod 644 /etc/ssh/ssh_host_ed25519_key.pub",
      "sudo chown root:root /etc/ssh/ssh_host_ed25519_key /etc/ssh/ssh_host_ed25519_key.pub",
      "sudo mv /tmp/wg-cluster.conf /etc/wireguard/cluster/wg-cluster.conf", # /etc/wireguard/cluster/、/etc/wireguard/basic/ 這兩個子目錄現在是 day0-preseed.cfg.j2 建的（純靜態結構，跟 wg-cluster.service/wg-basic.service 這兩個 unit 定義一樣跟哪台 VM 無關，不該留在這裡——一開始誤放在這支 provisioner 裡，後來移回 day0 歸隊，見那份檔案自己的說明）
      "sudo chmod 600 /etc/wireguard/cluster/wg-cluster.conf",
      "sudo mv /tmp/firewall-day0.sh /srv/init/firewall-day0.sh",
      "sudo chmod 700 /srv/init/firewall-day0.sh",
      "sudo mv /tmp/ansible_runner_ed25519 /srv/podman/keys/ansible_runner_ed25519", # /srv/podman/keys 這個目錄（連同權限）day0-preseed.cfg.j2 自己的 late_command 已經建好了，不需要在這裡重複 mkdir -p
      "sudo chmod 600 /srv/podman/keys/ansible_runner_ed25519",
      "sudo chown root:root /srv/podman/keys/ansible_runner_ed25519",
      "sudo hostnamectl set-hostname '${var.vm_hostname}'", # 不需要再手動同步 /etc/hosts 的 127.0.1.1 那行了——day0 已經把 libnss-myhostname 接上 NSS（見 day0-preseed.cfg.j2 自己的說明），系統會自動認得「當下設定的 hostname」，不管這裡改成什麼都不用再管 /etc/hosts
      # chrony 的 allow 規則——day0 刻意一條都沒寫（網段是表單現場填的每
      # VM 輸入，day0 建置當下不可能知道，見 day0-preseed.cfg.j2 chrony
      # 那段的說明），這裡用這次 build 確定的網段補上精確的一條。不需要
      # restart chrony：這台 VM provisioning 完就 poweroff，設定檔是給
      # 之後真正部署開機的那一次讀的，而 provisioning 期間沒有任何 peer
      # 需要向它校時。
      "echo 'allow ${var.wireguard_cluster_peer_subnet}' | sudo tee -a /etc/chrony/chrony.conf >/dev/null",
      "echo '${var.charlie_authorized_keys_content}' | sudo tee /home/charlie/.ssh/authorized_keys >/dev/null",
      "sudo chmod 600 /home/charlie/.ssh/authorized_keys",
      "sudo chown charlie:charlie /home/charlie/.ssh/authorized_keys",
      "echo '${var.ansible_runner_authorized_keys_content}' | sudo tee /home/ansible-runner/.ssh/authorized_keys >/dev/null", # /home/ansible-runner/.ssh 這個目錄（連同權限）day0-preseed.cfg.j2 自己的 late_command 已經建好了，不需要在這裡重複 mkdir -p
      "sudo chmod 700 /home/ansible-runner/.ssh",
      "sudo chmod 600 /home/ansible-runner/.ssh/authorized_keys",
      "sudo chown -R ansible-runner:ansible-runner /home/ansible-runner/.ssh",
      "if [ -s /tmp/wg-basic.conf ]; then sudo mv /tmp/wg-basic.conf /etc/wireguard/basic/wg-basic.conf; sudo chmod 600 /etc/wireguard/basic/wg-basic.conf; sudo systemctl enable wg-basic.service; else rm -f /tmp/wg-basic.conf; fi",
      "sudo systemctl enable wg-cluster.service",
      "sudo systemctl restart firewall-day0.service",
      # format-extra-disks.service 的 ConditionPathExists 本身就擋住了
      #「已經跑過一次」的情況（/srv/done/extra-disks.done），所以可以
      # 安全設成每次開機都 WantedBy=multi-user.target——額外磁碟是在這次
      # Packer provisioning 結束、qcow2 轉檔上傳之後才會被真正接上 VM
      # （這次 provisioning 的時候根本沒有這些磁碟存在），這個 unit 這次
      # 建置期間不會真的跑成功，只會在 VM 真正開機、磁碟真的被接上去
      # 那一次才跑。只有這次 build 真的有 vm_extra_disks（format-extra-disks.sh
      # 有內容）才會啟用這個 unit。
      "if [ -s /tmp/format-extra-disks.sh ]; then sudo mv /tmp/format-extra-disks.sh /srv/init/format-extra-disks.sh; sudo chmod 700 /srv/init/format-extra-disks.sh; sudo mv /tmp/format-extra-disks.service /etc/systemd/system/format-extra-disks.service; sudo systemctl enable format-extra-disks.service; else rm -f /tmp/format-extra-disks.sh /tmp/format-extra-disks.service; fi",
    ]
  }
}
