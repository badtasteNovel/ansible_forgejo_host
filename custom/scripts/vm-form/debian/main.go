package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"strings"

	"github.com/charmbracelet/huh"
)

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
		"vm_name":       realVMName,
		"is_basic_host": isBasicHost,
		"use_nas":       useNas,
		"nas_path":      nasPath,
	}

	out, err := json.Marshal(answers)
	if err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：組不出結果 JSON：%v\n", err)
		os.Exit(1)
	}
	fmt.Println(string(out))
}
