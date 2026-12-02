package main

import (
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
			huh.NewInput().Title("VM 名稱").Value(&vmName),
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

	answers := map[string]any{
		"vm_name":       vmName,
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
