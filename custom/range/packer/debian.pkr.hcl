# 用 WSL2 側 `task range:build` 已經產好的 is_dev ISO（custom/generated/iso/
# <vm_name>/<vm_name>-preseed.iso）開一台 Hyper-V VM，跑完整套 preseed 無人值守
# 安裝 + /srv/init/ 四個 systemd unit 的鏈（podman-network → firewall →
# software-install → finalizer），再加一個只有 is_dev 才會生效的
# dev-range-poweroff.service，等整條鏈跑完自動關機。
#
# 實機測試踩到的真實錯誤：這裡原本設 communicator = "none"，想法是「ISO
# 本身全自動、裝完 /srv/init 鏈會自己關機，Packer 只需要等電源狀態變成
# Off」——但這個想法本身就是錯的，Hyper-V plugin 的文件寫得很明確：
# communicator = "none" 且沒設 shutdown_command 時，Packer 完全沒有任何
# 管道可以偵測/等待 guest 側的任何動作（沒有 communicator 就沒有東西可以
# 拿來問「現在狀態如何」），shutdown_timeout 只在真的設了 shutdown_command
# 讓 Packer 透過 communicator 監看關機過程時才有意義。實測結果：Packer
# 在 boot_wait 的 2 秒後幾乎立刻認定「這一步做完了」，直接對一台還在
# debootstrap 中途的 VM 發 Stop-VM 強制關機，撞上 VM 當下正處於過渡狀態
# 而報錯（`Hyper-V\Stop-VM : failed to change state`）——跟「等整條鏈跑完
# 才關機」的設計意圖完全不符，是設計本身的錯，不是環境資源不足。
#
# 修正：communicator 改回真正的 "ssh"——is_dev 模式下 sshd 本來就不鎖
# WireGuard、監聽所有介面（見 preseed.cfg.j2 is_dev 分支），plugin 自己會
# 透過 Hyper-V 的 KVP 機制等 DHCP 配好位址再連，不需要我們自己先查 IP。
# 讓 Packer 真的等 SSH 連得上之後，用下面 build 區塊裡的 provisioner 輪詢
# /srv/init 這個目錄是不是已經消失（finalizer.sh 成功時會整個刪掉
# /srv/init，是這條鏈「真的裝完」僅有的信號），確認裝完才讓這一步結束；
# 結束的瞬間 dev-range-poweroff.service（Requires=/After=finalizer.service）
# 幾乎同時觸發自己的 poweroff，provisioner 的 expect_disconnect = true
# 告訴 Packer「SSH 連線被對面主動斷掉是預期行為，不是失敗」。
#
# 這個檔案沒有在真實 Hyper-V 環境跑過驗證——跟這個專案其他地方的 .vmx/
# vmkfstools 一樣的誠實註記，第一次跑之前自己先核對一次欄位。
packer {
  required_plugins {
    hyperv = {
      version = ">= 1.1.3"
      source  = "github.com/hashicorp/hyperv"
    }
    # post-processor "vagrant" 不是 Packer 內建的——1.7 之後拆成獨立 plugin，
    # 沒在這裡宣告，packer init 就不會去抓它，build 時會直接噴
    # `Unknown post-processor type "vagrant"`（實機測試踩到的真實錯誤，
    # 不是猜的）。
    vagrant = {
      version = ">= 1.1.5"
      source  = "github.com/hashicorp/vagrant"
    }
  }
}

variable "iso_path" {
  type        = string
  description = "task range:build 印出來的那個路徑，custom/generated/iso/<vm_name>/<vm_name>-preseed.iso——必帶，沒有預設值，故意不去猜哪個 vm_name"
}

variable "ssh_private_key_file" {
  type        = string
  description = "charlie 的 SSH 私鑰在 Windows 端的路徑（task range:pack 複製過去的那份 custom/generated/keys/ssh/charlie_ed25519）——必帶，用來讓 Packer 真的連上這台 VM 等裝機跑完，不是只開機看電源燈"
}

variable "iso_checksum" {
  type        = string
  description = "ISO 的 checksum，格式 \"sha256:<hex>\"——必帶，由 pack-range.yml 把 ISO 複製到 Windows 端之後現場用 Get-FileHash 算出來再傳進來，不是寫死 \"none\"：這個 ISO 雖然是本機剛產出的、不是第三方下載的檔案，但複製到 Windows 端那一步是透過 SSH 傳一個幾百 MB~1GB 的檔案，理論上可能半途毀損，現場算雜湊、讓 Packer 自己比對，順便能抓到複製失敗的狀況，不只是為了消掉 Packer 的 warning"
}

variable "vm_name" {
  type        = string
  default     = "debian-range"
  description = "Hyper-V 裡這台建置用 VM 的名字，跟靶場 ISO 本身的 vm_name 無關（那個只影響 ISO 內容），這裡單純是 Hyper-V Manager 看到的顯示名稱"
}

variable "switch_name" {
  type        = string
  default     = "Default Switch"
  description = "要接哪個 Hyper-V virtual switch——建議用一個 External（橋接實體網卡）的 switch，這樣 VM 會拿到跟 lan_subnet 同網段的 DHCP IP，才吃得到 firewall.sh.j2 is_dev 分支額外放行的那條 ufw 規則；用內建的 Default Switch（NAT）理論上也能開機完成安裝，但事後 Vagrant/vagrant ssh 要連得到這台 VM 得另外處理 port forwarding，不在這份範本的範圍內"
}

variable "cpus" {
  type    = number
  default = 2 # 跟 playbook/control-panel/debian/debian.yml 的 vm_cpus 預設值一致，純粹方便對照，沒有強制要求一樣
}

variable "memory_mb" {
  type    = number
  # 這是 Hyper-V 的 Startup RAM，不是「這台 VM 最終會用到的量」——跟下面
  # enable_dynamic_memory 那段註解同一次踩到的錯誤（0x800705AA），原本這裡
  # 預設 2048（跟 vm_memory_mb 對齊），以為只要開 enable_dynamic_memory 就
  # 解決了，結果同一個錯誤又真的在實機重現：Dynamic Memory 只決定「開機
  # 之後」Hyper-V 可以怎麼動態加減記憶體，Start-VM 那一刻要湊出來的量永遠
  # 是 Startup RAM 本身，跟 Dynamic Memory 有沒有開無關——跟 Minimum RAM
  # 混淆了。改成跟 custom/range/Vagrantfile 的 h.memory 一樣低（1024），
  # 這個值主機幾乎都湊得出來；這個 plugin（packer-plugin-hyperv 的
  # hyperv-iso）沒有額外的 Maximum RAM 參數可以設（跟 Vagrant provider 的
  # h.maxmemory 不同），Dynamic Memory 開機後可以往上長多少純粹看主機當下
  # 剩餘記憶體，長不封頂，不需要也沒辦法另外設一個上限。
  default = 1024
}

variable "disk_size_mb" {
  type    = number
  default = 30720 # 30GB，跟 vm_disk_system_gb 預設值一致——靶場只需要系統碟，資料碟/Harbor 碟不是每次都需要，用不到就不先建
}

variable "compression_level" {
  type    = number
  default = 0 # vagrant post-processor 封裝 box 時的壓縮等級（0-9），0 = 不壓縮——靶場是拋棄式環境，封裝速度比 box 檔案大小重要
}

source "hyperv-iso" "debian_range" {
  vm_name   = var.vm_name
  cpus      = var.cpus
  memory    = var.memory_mb
  disk_size = var.disk_size_mb

  # 實機測試踩到的真實錯誤（撞過兩次，第一次的修法不完整）：一開始靠
  # memory 設固定配置（Hyper-V 的 Startup RAM = Minimum RAM = Maximum
  # RAM），VM 一開機就要一次湊出 var.memory_mb（當時是 2048）那麼多連續
  # 可用記憶體，WSL2 本身常駐佔掉一塊之後，主機瞬間湊不出來就直接
  # Start-VM 失敗（0x800705AA Insufficient system resources）。第一次的
  # 修法只加了 enable_dynamic_memory = true、var.memory_mb 還是 2048，
  # 以為開了 Dynamic Memory 就不需要一次要到滿額——這個理解是錯的，同一個
  # 錯誤在實機又重現了一次：Dynamic Memory 只決定「開機之後」Hyper-V
  # 能不能視負載動態加減記憶體，Start-VM 那一刻仍然要先湊出 Startup RAM
  # 本身（就是這裡的 memory 欄位），跟有沒有開 Dynamic Memory 無關。真正
  # 的修法是把 var.memory_mb 本身也降到主機幾乎都湊得出來的量（見上面
  # memory_mb 變數的說明，現在是 1024，跟 custom/range/Vagrantfile 的
  # h.memory 一致）——enable_dynamic_memory 這裡仍然要開，但它的作用只是
  # 讓這台 VM 之後視主機剩餘記憶體動態往上長，不是讓 Start-VM 可以用比
  # memory 更低的量開機。
  enable_dynamic_memory = true

  # Generation 1（BIOS）——這個專案的 ESXi .vmx 也沒有特別設成 EFI
  # firmware（見 debian.vmx.j2/CLAUDE.md 的 guestOS/virtualHW.version
  # 註記），remaster-iso.sh 的開機自動化同時改了 isolinux（BIOS）跟
  # grub.cfg（UEFI）兩套選單，理論上兩種 generation 都能開機，這裡選
  # Generation 1 只是跟現有 ESXi 路徑的假設更接近，不是因為 Generation 2
  # 不支援。
  generation = 1

  iso_url      = var.iso_path
  iso_checksum = var.iso_checksum

  switch_name = var.switch_name

  # 不設 boot_command——ISO 已經是全自動安裝（remaster-iso.sh 把開機選單
  # 的 timeout 都改短、預設項目指到帶 preseed 參數的那一項），開機之後
  # 完全不需要任何鍵盤輸入。
  boot_wait = "2s"

  communicator         = "ssh"
  ssh_username         = "charlie" # 跟 debian.yml 的 vm_user 固定值一致——is_dev 的範本本身不走表單改這個值
  ssh_private_key_file = var.ssh_private_key_file
  ssh_port             = 52222 # 跟 debian.yml 的 vm_ssh_port 固定值一致（見 CLAUDE.md 對這個常數的說明）
  # sshd 要等「完整安裝好的系統」第一次真正開機才會起來監聽——這個逾時
  # 蓋的是從 VM 開機到 debootstrap + pkgsel/include 那一長串套件（podman/
  # buildah/ansible/squid-openssl/is_dev 的 hyperv-daemons……）裝完、
  # late_command 跑完、重開機進最終系統這整段，不是「裝機跑完」那段（那段
  # 判斷在下面的 provisioner 裡輪詢 /srv/init 目錄是否消失，跟這個逾時無關）。
  # 實機測試踩到的真實錯誤：原本給 10m，在主機當下資源比較緊繃（例如 WSL2
  # 佔走較多記憶體）的時候，光是 debootstrap + 裝完整個套件清單就可能超過
  # 10 分鐘，Packer 在系統其實還在裝、根本沒跑到會起 sshd 的那一步時就直接
  # 判定逾時放棄（"Timeout waiting for SSH"，VM 還沒壞，只是單純還沒裝完）。
  # 拉長到 30m，給這段留足夠寬裕的空間。
  ssh_timeout = "30m"

  # 查了 Packer Hyper-V builder 的官方文件確認：不設 shutdown_command 時，
  # Packer 會在所有 provisioner 跑完後直接對 VM 發強制關機，文件原話是
  # 「可能造成資料遺失」（檔案系統的變更可能還沒完全同步到磁碟）——這個
  # 專案的設計本來就是讓 guest 自己透過 dev-range-poweroff.service 關機
  # （見上面 provisioner 的註解），不是靠 Packer 發指令關機，disable_shutdown
  # 這個選項就是官方文件裡專門給這種情境用的：設 true 之後 Packer 不會自己
  # 動手關機，而是假設 VM 會自己關掉（「via the preseed.cfg or your final
  # provisioner」，跟這裡的情境完全對應），改成等 shutdown_timeout（預設
  # 5 分鐘，這裡沿用預設值，provisioner 裡的輪詢迴圈本身已經保證真正等到
  # /srv/init 消失才返回，5 分鐘緩衝已經足夠）去確認 VM 真的關機，而不是
  # 像之前 communicator = "none" 那樣完全沒有等待、立刻強制關機。
  disable_shutdown = true
}

build {
  sources = ["source.hyperv-iso.debian_range"]

  # SSH 一連上，只代表基本開機完成，/srv/init 四個 unit（podman-network →
  # firewall → software-install → finalizer）可能才剛開始、甚至還沒開始
  # 跑——所以不能連上就直接進下一步，要在這裡真的等整條鏈跑完。
  # finalizer.sh 成功時會整個刪掉 /srv/init（含它自己），是這條鏈唯一、
  # 可靠的「真的裝完了」信號，所以輪詢這個目錄是否消失，而不是猜一個
  # sleep 的秒數。
  #
  # 用 sudo test 檢查，不是直接 [ -d /srv/init ]：/srv 本身是 chmod 710、
  # group podman-svc（只有 harbor/caddy-proxy/forgejo/ansible-runner 在這個
  # 群組），charlie 既不是 root 也不在這個群組，連 stat 這一層都會先被
  # EACCES 擋下來——如果直接用 charlie 自己的權限判斷，會在裝機根本還沒
  # 跑完時就把「沒權限看」誤判成「目錄已經不存在」，提早結束輪詢。charlie
  # 本身是 passwordless NOPASSWD 的 sudo（見 CLAUDE.md「Project status」），
  # 用 sudo 繞過這一層權限問題。
  #
  # expect_disconnect = true：輪詢迴圈結束的瞬間，Requires=/After=
  # finalizer.service 的 dev-range-poweroff.service 幾乎同時觸發
  # poweroff，這個 provisioner 的 SSH 連線很可能被對面主動斷掉
  # （正常、預期的行為），沒有這個旗標 Packer 會把這次斷線當成 provisioner
  # 失敗，整個 build 報錯。
  provisioner "shell" {
    expect_disconnect = true
    # 實機測試踩到的真實錯誤：expect_disconnect 只讓 Packer 容忍「執行
    # inline 指令過程中」連線被對面斷掉，不包含指令執行完之後 Packer
    # 自己另外發的清理動作——shell provisioner 預設會在執行完後嘗試連回去
    # 把上傳到遠端的暫存腳本檔刪掉，而這個清理動作是在 inline 指令真正
    # 跑完之後才發生的。輪詢迴圈結束的瞬間 dev-range-poweroff.service
    # 幾乎同時把 VM 真的關機，Packer 這時候才要發清理指令，自然連不上
    # （`dial tcp ...: i/o timeout`），整個 build 被這個理應無害的清理
    # 步驟判定失敗。skip_clean = true 讓 Packer 跳過這個清理步驟，暫存
    # 腳本檔留在一台即將被關機、整個 VM 本身也會在下一步被刪除的機器上，
    # 不會有實際影響。
    skip_clean = true
    inline = [
      "echo '等待 /srv/init 四個 unit 跑完（finalizer.sh 成功時會自己刪掉整個 /srv/init，用這個當完成信號）...'",
      "while sudo test -d /srv/init; do sleep 5; done",
      "echo '/srv/init 已經跑完，dev-range-poweroff.service 接下來會自己把這台 VM 關機，這裡不用自己發 poweroff。'",
      "sleep 60",
    ]
  }

  # vagrant post-processor 把這次建置的結果包成一個本機 box（provider
  # 強制指定 hyperv，不讓它用 source type 自動猜）。output_vagrantfile
  # 這個 provider-specific 設定沒有特別需要，Vagrantfile 本身另外寫在
  # custom/range/Vagrantfile，不靠 Packer 產生的那份。
  #
  # output 這個相對路徑是相對「執行 packer build 當下的工作目錄」解析，
  # 不是相對這份 .pkr.hcl 檔案自己的位置——Packer 本來就是這樣處理相對
  # 路徑的，不是這個檔案的特例。這裡假設的慣例固定是「先 cd 進
  # custom/range/packer/ 再跑 packer build debian.pkr.hcl」，所以往上跳
  # 一層再進 output/，對到的就是 custom/range/output/。從別的工作目錄
  # 呼叫這份範本，這個路徑就會解析到別的地方，不是這裡假設的位置。
  post-processor "vagrant" {
    output             = "../output/${var.vm_name}.box"
    provider_override  = "hyperv"
    compression_level  = var.compression_level
  }
}
