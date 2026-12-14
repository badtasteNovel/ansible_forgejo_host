package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"strings"

	"github.com/charmbracelet/huh"
)

// wg-cluster 網段改成每次 build 現場填（原本是 var/global/wireguard.yaml
// 裡依 is_dev 寫死的 10.105.0.0/24（range）/10.106.0.0/24（production）），
// 但限制只能是 10.0.0.0/8 內的任一 /24——兩個限制各有理由：
//
//   - 「必須在 10.0.0.0/8 內」不是美觀問題：有些規則是在任何一次 build
//     之前、跟任何一台 VM 都無關的時間點就得寫死的——目前是
//     playbook/wsl/network/network.yml 的 Windows 防火牆規則（跑一次就好
//     的本機網路設定，放行 wgx 子網來源的 cilium 流量），它不可能知道
//     之後每台 VM 會選什麼網段，只能一次放行整個 10.0.0.0/8；這題的答案
//     落在 /8 的範圍內，才會被那種預先寫好的規則涵蓋到。（chrony 的
//     allow 一度也屬於這類，後來發現它其實可以等到 Stage 2 網段已知時
//     再寫精確值，已經搬過去了——能等到網段已知再寫的就不要預先放寬，
//     見 day0-preseed.cfg.j2 chrony 那段的說明。）
//   - 「必須是 /24」是因為整個專案的位址推導慣例都建立在 /24 上：VM 自己
//     固定是 .1、WSL2 的 bootstrap peer 固定是 .2、原生 Windows 預設 .3、
//     VM 端 /srv/network/cluster/add-peer.sh 用末八位元遞增配位址——放開
//     prefix 長度就要把這些全部改成真正的 IP 運算，沒有對應的需求。
//
// 另外擋掉跟專案其他保留網段的重疊——這些網段在 VM 上各自有真正的路由
// /介面存在，wg-cluster 跟它們重疊的話，流量會被錯的介面吃掉，壞法
// 非常難查（WireGuard handshake 看起來通了，實際封包卻進了 podman
// bridge 之類的）。清單對應的來源寫在各自的註解裡。
var reservedSubnets = []struct {
	cidr string
	why  string
}{
	{"10.104.0.0/24", "wg-basic（var/global/wireguard.yaml 的 wireguard_basic_peer_subnet）"},
	{"10.90.0.0/24", "ansible-builder-network（srv/init/podman-network.sh）"},
	{"10.80.0.0/24", "caddy-services-network（srv/init/podman-network.sh）"},
	{"10.0.2.0/24", "QEMU user-mode/passt 的 guest 網段（playbook/range/deploy.yml、day0 的 SLIRP）"},
	{"10.42.0.0/16", "k3s 的 pod CIDR（cilium clusterPoolIPv4PodCIDRList）"},
	{"10.43.0.0/16", "k3s 的 service CIDR（k3s 預設值，node-local-dns 的 10.43.0.10 也在裡面）"},
}

func validateClusterCIDR(s string) error {
	s = strings.TrimSpace(s)
	ip, ipnet, err := net.ParseCIDR(s)
	if err != nil {
		return fmt.Errorf("不是合法的 CIDR（例如 10.106.0.0/24）")
	}
	ones, _ := ipnet.Mask.Size()
	if ones != 24 {
		return fmt.Errorf("必須是 /24（專案的位址推導慣例建立在 /24 上，見 main.go 的說明）")
	}
	if !ip.Equal(ipnet.IP) {
		return fmt.Errorf("要填網段本身（主機位元必須是 0）：%s 應該寫成 %s", s, ipnet.String())
	}
	_, ten, _ := net.ParseCIDR("10.0.0.0/8")
	if !ten.Contains(ipnet.IP) {
		return fmt.Errorf("必須在 10.0.0.0/8 內（day0 共用映像預先寫好的放行規則只涵蓋這個範圍）")
	}
	for _, r := range reservedSubnets {
		_, rn, _ := net.ParseCIDR(r.cidr)
		// 候選網段固定 /24，保留網段是 /24 或 /16——兩個方向各查一次
		// Contains 就涵蓋所有重疊情況（相等、誰包誰）。
		if rn.Contains(ipnet.IP) || ipnet.Contains(rn.IP) {
			return fmt.Errorf("跟專案保留網段 %s 重疊——那是 %s", r.cidr, r.why)
		}
	}
	return nil
}

// 建立 Debian VM 要填的欄位，直接寫在這一個檔案裡——要加欄位就在這裡加
// huh.NewInput()、在下面的 answers 多塞一個 key，一眼就看得到全部欄位，
// 不用額外去開一個 JSON 檔案對照。
//
// 這裡問的不是「要不要裝 Harbor」這種獨立的一題——是不是要把這台 VM
// 設成 basic 網段（10.104.0.0/24）的 host（10.104.0.1/32），跟「要不要
// 當 Harbor 伺服器」是同一件事，這個專案目前唯一會用到 basic 網段的
// 服務就是 Harbor，所以直接合併成一題用 Harbor 的角度問，不另外問
// is_basic_host（之前兩題分開問過，問完才發現永遠是同一個答案，純粹
// 多問一次）。答案是 true：control-panel/debian/debian.yml 接下來就會
// 去下載 Harbor 的 offline installer、連同 custom/preseed_iso/srv/harbor/offline-installer/
// 整個目錄一起烘焙進 ISO（見該檔案的說明）；VM 開機後 bootstrap-services
// 單純檢查這個目錄存不存在就知道要不要在本機裝 Harbor，不會再互動問
// 一次（見 custom/scripts/bootstrap-services/main.go 開頭的說明）。答案是
// false：這個目錄完全不會出現在 ISO 裡，bootstrap-services 會走「接外部
// 既有 Harbor」那個分支。這裡輸出的 key 仍然叫 is_basic_host，不是
// is_harbor_server——下游（control-panel/debian/debian.yml、wireguard_keys/vm_key.yml、
// firewall.sh.j2、dns-apply.sh、/srv/network/basic/join.sh……）一路都是用
// 這個名字接的，改名字是牽動一大圈的事，這裡只改使用者看到的問題文字，
// 不改變數本身的名字。
func main() {
	var vmName string
	var clusterCIDR string
	var isBasicHost bool
	var useNas bool
	var nasPath string

	// 使用者填的 vm_name 只是個友善標籤，真正往下游（hostname、
	// custom/generated/<vm_name>/ 這些建置路徑、WireGuard 命名……全部
	// 用這個值）傳的是加上這組隨機尾碼的版本——理由是外部既有 Harbor 的
	// 情境下，可能有多台 VM 接到同一個外部 Harbor，這幾台各自要在那個
	// Harbor 上建自己專屬的 local project robot 帳號（見 harbor.sh 的
	// harbor_ensure_local_robot()），帳號名稱目前規劃直接帶 vm_name，如果
	// 兩台 VM 不小心取了同名字（人為失誤，例如不同環境各自取了
	// "debian-vm"），帳號會撞名、第二台永遠拿不到可用的 push 憑證（Harbor
	// 的 robot secret 只在建立那一刻回傳一次，查不到既有的值）。從 vm_name
	// 本身的源頭就保證全域唯一，不只是解這一個 Harbor 帳號命名的問題，連
	// hostname/建置路徑等其他任何已經假設 vm_name 唯一的地方也一併受益。
	//
	// 用 crypto/rand 產生一段隨機十六進位尾碼，不是 github.com/google/uuid
	// ——這個專案的 Go 小工具一向盡量不多拉依賴（這支程式原本只用
	// charmbracelet/huh 一個套件），標準函式庫的 crypto/rand 就能產生夠用
	// 的隨機性，不需要為了格式化成正式的 RFC 4122 UUID 字串額外引入一個
	// 套件。4 bytes（8 個十六進位字元）在這個情境（同時存在的 VM 數量不
	// 會多到需要真正的 128-bit UUID 碰撞率）已經足夠，不是故意縮短安全性。
	//
	// 只在程式一開始生成一次，不是每次 DescriptionFunc 被呼叫時重新生成
	// ——DescriptionFunc 在使用者每次按鍵都可能被 huh 重新呼叫，尾碼要固定
	// 不變，不然使用者會看到下面顯示的「真實 VM 名稱」每打一個字就換一個
	// 尾碼，而且最終真正寫進 answers 的也必須是同一個值。
	suffixBytes := make([]byte, 4)
	if _, err := rand.Read(suffixBytes); err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：產生隨機 VM 名稱尾碼失敗：%v\n", err)
		os.Exit(1)
	}
	vmNameSuffix := hex.EncodeToString(suffixBytes)

	// NAS_PATH 選填：custom/.env 裡有填（非空字串）就直接用這個值，跳過
	// 下面那一題互動輸入——跟 nas_host/nas_username/nas_password 三個值
	// 本來就只能從 .env 讀、從來不問表單的待遇一致（見
	// playbook/control-panel/debian/var/rustfs.yaml 的說明），理由是同一個：
	// 每次 build 都要重新手動輸入同一個值，純粹增加打錯字的機會（實機剛
	// 撞過一次，"mesfolder" 打成少一個底線），填進 .env 一次、以後每次
	// build 都直接沿用，才是真正降低出錯機率的做法。.env 沒填（留空/整行
	// 註解掉）才照舊問表單那一題——保留「沒有也能跑」的彈性，不是把這題
	// 改成強制從 .env 來。
	envNasPath := strings.TrimSpace(os.Getenv("NAS_PATH"))

	form := huh.NewForm(
		huh.NewGroup(
			huh.NewInput().
				Title("VM 名稱").
				Value(&vmName).
				DescriptionFunc(func() string {
					return fmt.Sprintf("真實 VM 名稱（會自動帶上隨機尾碼，確保全域唯一）：%s-%s", vmName, vmNameSuffix)
				}, &vmName),
			// 刻意不給預設值、也不給 Placeholder——production 跟
			// range 必須用不同的網段（兩者共用同一個控制端 WSL2 的
			// known_hosts/wg0.conf，撞同一個網段會互相污染，實機撞過，見
			// var/global/wireguard.yaml 開頭的完整說明），而這支表單是兩邊
			// 共用的、不知道自己正在幫哪一邊 build：輸入框裡出現任何一邊的
			// 慣例值（就算只是 Placeholder 的灰字）都會誘導操作者照抄撞
			// 上去。強迫每次從空白有意識地打一次，就是這題的防呆；格式
			// 範例放在 Description 的文字裡就夠了。
			huh.NewInput().
				Title("wg-cluster 網段（10.0.0.0/8 內的任一 /24）").
				Description("這台 VM 的管理面 WireGuard（wg-cluster）網段，VM 自己固定佔 .1、WSL2 固定 .2、原生 Windows 預設 .3。慣例：production 用 10.106.0.0/24、本機靶場（range）用 10.105.0.0/24——兩邊一定要錯開，不要填同一個。").
				Value(&clusterCIDR).
				Validate(validateClusterCIDR),
			// 用 Select 不用 Confirm——Confirm 的 Yes/No 兩個按鈕，目前選到
			// 哪一個純粹只靠背景顏色反白區分，沒有任何文字符號，終端機
			// 顏色顯示不出來（或者輸出被轉貼到別的地方、顏色跟著不見）
			// 的時候完全看不出來選到哪個。Select 預設會在目前選到的選項
			// 前面加一個固定的 "> " 文字游標，不管顏色顯不顯示都看得到，
			// 同一個問題用 Select 不會發生。
			huh.NewSelect[bool]().
				Title("這台 VM 要當 Harbor 伺服器嗎？").
				Description("選 Yes：這裡會先在本機下載好 Harbor 的 offline installer 再烘焙進 ISO，這台 VM 也會因此成為 basic 網段（10.104.0.0/24）的 host，固定位址 10.104.0.1/32。選 No：不下載、不烘焙，VM 開機後走接外部既有 Harbor 的流程。").
				Options(
					huh.NewOption("Yes", true),
					huh.NewOption("No", false),
				).
				Value(&isBasicHost),
			// RustFS 的 rclone 備份排程要同步去哪裡——選 Yes 用 custom/.env
			// 裡 NAS_HOST/NAS_USERNAME/NAS_PASSWORD 這組連線資訊（SMB），
			// 下面那個 group 會多問一題 nas_path；選 No 的話 rclone.conf
			// 改寫成 type = local，排程改成同步到本機的
			// vm_rustfs_endpoint_mount_path（/var/backups/rustfs）。
			huh.NewSelect[bool]().
				Title("RustFS 的備份要同步到 NAS 嗎？").
				Description("選 Yes：rclone.conf 填 custom/.env 裡的 NAS_HOST/NAS_USERNAME/NAS_PASSWORD（SMB），下一題再問要寫到 NAS 上哪個路徑。選 No：改成同步到本機的 /var/backups/rustfs 分割區，不連任何 NAS。").
				Options(
					huh.NewOption("Yes", true),
					huh.NewOption("No", false),
				).
				Value(&useNas),
		),
		// 獨立一個 group、用 WithHideFunc 動態隱藏——useNas 選 No 的時候
		// 這題完全不需要出現，不是「出現但留空」；envNasPath 有值的時候
		// 也跳過，直接用 .env 填的那個值，不要讓使用者多打一次字（見上面
		// envNasPath 宣告處的說明）。huh 的 group 在使用者導覽到下一個
		// group 之前才會重新評估 HideFunc，所以上一個 group 選完 useNas
		// 之後導覽到這裡，判斷結果一定是最新的。
		huh.NewGroup(
			huh.NewInput().
				Title("NAS 路徑（share 名稱/子路徑，結尾必須是 /，例如 backup/rustfs/）").
				Value(&nasPath).
				Validate(func(s string) error {
					if !strings.HasSuffix(s, "/") {
						return fmt.Errorf("必須以 / 結尾")
					}
					return nil
				}),
		).WithHideFunc(func() bool {
			return !useNas || envNasPath != ""
		}),
	)

	if err := form.Run(); err != nil {
		fmt.Fprintf(os.Stderr, "表單已取消或發生錯誤：%v\n", err)
		os.Exit(1)
	}

	// envNasPath 有值時，上面那一題整題被跳過（nasPath 這個變數維持初始
	// 空字串），這裡才真的把值接上——驗證規則跟表單裡 Validate 那段故意
	// 寫成完全一樣（結尾必須是 /），不然 .env 填錯格式會在這裡被放過、
	// 留到 debian.yml 的 assert 才被擋下來，使用者看到的錯誤訊息會變成
	// 「表單沒問過的東西突然報錯」，比不上在這裡直接說清楚。
	if useNas && envNasPath != "" {
		if !strings.HasSuffix(envNasPath, "/") {
			fmt.Fprintf(os.Stderr, "錯誤：custom/.env 的 NAS_PATH（目前是 %q）必須以 / 結尾\n", envNasPath)
			os.Exit(1)
		}
		nasPath = envNasPath
	}

	// 真正輸出的 vm_name 是帶尾碼的版本——見上面 vmNameSuffix 宣告處的
	// 完整說明，下游一路都用這個值，不是使用者原始輸入的那個友善標籤。
	realVMName := vmName + "-" + vmNameSuffix

	answers := map[string]any{
		"vm_name": realVMName,
		// Validate 已經確認過格式，這裡只把使用者可能多打的前後空白修掉
		// ——Validate 自己 TrimSpace 過才檢查，但 huh 存進變數的是原始
		// 輸入，兩邊要一致。
		"wireguard_cluster_cidr": strings.TrimSpace(clusterCIDR),
		"is_basic_host":          isBasicHost,
		"use_nas":                useNas,
		"nas_path":               nasPath,
	}

	out, err := json.Marshal(answers)
	if err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：組不出結果 JSON：%v\n", err)
		os.Exit(1)
	}
	fmt.Println(string(out))
}
