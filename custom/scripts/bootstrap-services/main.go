package main

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/charmbracelet/huh"
)

// bootstrap-services 只負責一件事：偵測要不要在本機裝 Harbor（還是接一個
// 已經存在的外部 Harbor）、問 hostname（本機裝 Harbor 的情境）或外部 Harbor
// 的網址/帳密（接外部既有 Harbor 的情境）、問 Forgejo 要用的 hostname
// （Forgejo 本身是強制功能，跟 caddy-proxy 一樣，不是表單問「要不要裝」才
// 決定——只有 hostname 這個值需要問），把答案整理成 JSON，丟給同一個資料夾裡
// services/apply.sh 去做真正的工作（pull image、podman login、寫
// registries.conf.d、跑 ansible-navigator……——apply.sh 自己又拆成
// env.sh/harbor.sh/caddy.sh/forgejo.sh 幾支，見各自開頭的說明）。這些事交給 shell 來做
// 比較自然——curl/jq/podman 這些指令列工具本來就是殼層的拿手戲，不需要在
// Go 裡面包一層又一層去重做 shell 工具已經做得很好的事。Go 負責的部分只剩
// 「表單」這個 shell 做不好的事。
//
// 「要不要在本機裝 Harbor」這題不再是表單問出來的——答案在 task build:debian
// 一開始的表單（custom/scripts/vm-form/debian/main.go 問的「這台 VM 要當
// Harbor 伺服器嗎？」）就已經決定了：答案是 true，control-panel/debian/debian.yml
// 會把 Harbor 的 offline installer 下載好、連同 custom/preseed_iso/srv/harbor/offline-installer/
// 整個目錄一起烘焙進 ISO；答案是 false，這個目錄完全不會出現在 ISO 裡
// （見該 playbook 的說明——這個目錄故意跟整棵 srv/ 樹分開同步，不是無條件
// 跟著其他 srv/ 檔案一起進去）。VM 開機之後這個決定早就是既定事實，沒有
// 「現在才要不要裝」這個選項可以反悔——要反悔的話，重新用 build:debian
// 的表單選別的答案，重建一台新 VM。這裡因此只需要在開頭檢查
// /srv/harbor/offline-installer/ 存不存在，不用再問一次。
//
// services/ 整個資料夾都是一次性的：apply.sh 成功跑完，這支程式會把整個
// services/ 資料夾跟自己一起刪掉（道理跟 bootstrap-sudo 一樣，見那支程式
// 開頭的說明）；apply.sh 失敗的話整個資料夾留著，方便修完問題後直接重跑
// services/apply.sh（不用再填一次表單——失敗時的錯誤訊息裡會提示怎麼重跑）。
//
// 沒有另外用一個標記檔案判斷「跑過沒有」——跟 bootstrap-sudo/bootstrap-firewall.sh
// 一樣，自我刪除本身就是「已經跑過」的紀錄：成功之後 bootstrap-services 跟
// services/ 都不在了，想重跑也找不到東西可以跑，不需要額外的標記檔案來擋。
//
// /srv/harbor/offline-installer/ 存在（本機裝 Harbor）：直接問 hostname，
// 不用再問一次「要不要裝」。
// /srv/harbor/offline-installer/ 不存在（接外部既有的 Harbor）：追問外部
// Harbor 的網址 + 登入用的帳密（robot 或一般帳號都可以），任何一個欄位
// 空白都視為沒填好、整支程式 exit 1，不會呼叫 apply.sh。
//
// 本機裝 Harbor 那個分支問完 hostname 之後，還會呼叫
// dns-apply.sh（跟 services/ 平級，不是 apply.sh 那條鏈的一環，見該腳本
// 開頭的完整說明）把這個 hostname 對應進 /etc/hosts——這一步同樣不適合
// 寫進 apply.sh/harbor.sh 那條鏈：這個值只有表單問完這一刻才知道，寫
// /etc/hosts 本身又是系統層面的操作，不是表單，職責上屬於 shell，所以
// 由這支程式問完表單之後直接呼叫一支獨立的 shell script 來做，不是在
// 這裡用 Go 重新實作一次 shell 本來就做得很好的事（跟最前面的說明同一個
// 理由），也不是塞進 apply.sh 自己的那條安裝鏈裡（那條鏈跟寫 DNS 對應是
// 兩件獨立的事）。

type answers struct {
	InstallHarbor   bool   `json:"install_harbor"`
	HarborHostname  string `json:"harbor_hostname"`
	HarborURL       string `json:"harbor_url"`
	HarborIp        string `json:"harbor_ip"`
	HarborUsername  string `json:"harbor_username"`
	HarborPassword  string `json:"harbor_password"`
	ForgejoHostname string `json:"forgejo_hostname"`
}

// /srv/init/software-install.sh（透過自己的 systemd unit）在背景把
// task/gum/yq/ansible-navigator 裝進 /usr/local/bin，是裝機後跟這支程式
// 完全不同步、各自獨立觸發的兩條路——使用者開機後一登入就手動跑這支程式，
// 沒有任何東西擋他比背景安裝更早跑到 apply.sh 的 ensure_navigator_tools。
// 實機撞過：這支程式問完表單、跑到 apply.sh 的 squid.sh 那步印出
// 「squid 已就緒」，下一步 ensure_navigator_tools 直接噴「找不到
// ansible-navigator」。
//
// 直接查 software-install.service 這個 unit 自己的狀態（systemctl
// is-active），不是用 /srv/init 存不存在這種間接代理——原本用那個檔案
// 當依據，重點放在「現在在 file info 上看起來還沒跑完」，但真正要知道的
// 是「對應的這個 systemd unit 到底有沒有真的執行成功」，這是兩回事：
// 這支程式本身就是用 sudo/root 權限執行的，查 systemctl 本來就做得到，
// 沒有理由繞去查一個只是間接反映結果的檔案。實機就撞過兩者分歧的真實
// 案例：這台靶場 VM 記憶體只有 452Mi，/run 這個 tmpfs 因此只分到 90M，
// software-install.sh 裝 task/gum 時解壓完沒清掉中間檔案，三個工具的
// 壓縮檔/執行檔同時堆在這個很小的 tmpfs 裡，裝到 yq 時空間被吃滿，
// curl 寫入失敗（ENOSPC），software-install.service 直接進入 failed
// 狀態——這種情況用 /srv/init 存不存在去等，只會死等到 5 分鐘逾時才
// 間接發現有問題；查 systemctl is-active 可以立刻分辨「還在跑」跟
// 「已經失敗了」，不用等滿逾時。中間檔案沒清掉這個根因已經在
// software-install.sh 自己修掉了，這裡仍然把判斷方式換成直接查 unit
// 狀態，因為這才是真正該問的問題，不是去猜一個間接訊號。
func waitForFirstBootProvisioning() {
	const unit = "software-install.service"
	deadline := time.Now().Add(5 * time.Minute)
	printedWaiting := false
	for {
		out, _ := exec.Command("systemctl", "is-active", unit).Output()
		state := strings.TrimSpace(string(out))
		switch state {
		case "active":
			if printedWaiting {
				fmt.Fprintln(os.Stderr, "software-install.service 已經跑完，繼續。")
			}
			return
		case "failed":
			fmt.Fprintf(os.Stderr, "錯誤：software-install.service 執行失敗了（不是還在跑）——先用「systemctl status software-install.service」「journalctl -u software-install.service」查原因、修好，讓它成功跑完一次（systemctl restart software-install.service 或重開機讓它重跑），再回來跑這支程式\n")
			os.Exit(1)
		}
		if !printedWaiting {
			fmt.Fprintf(os.Stderr, "VM 開機後的軟體安裝（task/gum/yq/ansible-navigator，見 software-install.service，目前狀態：%s）還在背景跑，等它跑完再繼續……\n", state)
			printedWaiting = true
		}
		if time.Now().After(deadline) {
			fmt.Fprintf(os.Stderr, "錯誤：等了 5 分鐘，software-install.service 還是「%s」狀態，不像會自己跑完——先用「systemctl status software-install.service」查一下，不要讓這支程式在這裡無限等下去假裝沒事\n", state)
			os.Exit(1)
		}
		time.Sleep(5 * time.Second)
	}
}

func main() {
	if os.Geteuid() != 0 {
		fmt.Fprintln(os.Stderr, "錯誤：請用 sudo 執行這支程式（例如：sudo ~/bootstrap/bootstrap-services）")
		os.Exit(1)
	}

	waitForFirstBootProvisioning()

	exe, err := os.Executable()
	if err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：找不到自己的執行檔路徑：%v\n", err)
		os.Exit(1)
	}
	servicesDir := filepath.Join(filepath.Dir(exe), "services")
	applyScript := filepath.Join(servicesDir, "apply.sh")
	if _, err := os.Stat(applyScript); err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：找不到 %s（應該跟這支程式放在同一個資料夾下的 services/ 子資料夾）：%v\n", applyScript, err)
		os.Exit(1)
	}
	// dns-apply.sh 跟這支程式平級（不在 services/ 底下——那裡是 apply.sh
	// 自己 orchestrate 的那條鏈，這支完全獨立在那條鏈之外，見該腳本自己
	// 開頭的說明，為什麼職責要分開）。
	dnsApplyScript := filepath.Join(filepath.Dir(exe), "dns-apply.sh")
	if _, err := os.Stat(dnsApplyScript); err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：找不到 %s（應該跟這支程式放在同一個資料夾下）：%v\n", dnsApplyScript, err)
		os.Exit(1)
	}

	ans := answers{}

	// 不再用表單問「要在本機裝 Harbor 嗎」——答案在 build:debian 當下就
	// 已經決定了（見上面的說明），這裡只檢查這個目錄存不存在。err 是
	// os.ErrPermission 之類非「不存在」的錯誤時直接中止，不要悶著頭把
	// 「查不出來」當成「false」處理。
	const harborOfflineInstallerDir = "/srv/harbor/offline-installer"
	if _, err := os.Stat(harborOfflineInstallerDir); err == nil {
		ans.InstallHarbor = true
	} else if os.IsNotExist(err) {
		ans.InstallHarbor = false
	} else {
		fmt.Fprintf(os.Stderr, "錯誤：檢查 %s 是否存在時發生錯誤：%v\n", harborOfflineInstallerDir, err)
		os.Exit(1)
	}

	if ans.InstallHarbor {
		// 固定預設值，使用者可以直接接受或改掉——不需要去讀任何檔案當預設值：
		// harbor.yml/harbor.caddy 這兩個樣板現在是 harbor-install.yml 在
		// VM 上才渲染的（見該檔案開頭的說明），這支程式問完這個問題之後
		// 才會去呼叫 apply.sh（進而跑到 harbor-install.yml），問的當下
		// harbor.yml 根本還不存在，沒有「真實值」可以讀。這裡填的值會透過
		// --extra-vars 傳進 harbor-install.yml，直接變成 harbor.yml/
		// harbor.caddy 渲染出來的真正內容，不會有脫鉤的問題——這個值從頭
		// 到尾只有這裡這一個來源。
		ans.HarborHostname = "harbor.internal"

		hostnameForm := huh.NewForm(
			huh.NewGroup(
				huh.NewInput().
					Title("本機 Harbor 要用的 hostname（caddy-proxy 後面的 vhost 名稱）").
					Description("已經帶入預設值，直接 Enter 接受就好，或自己改。").
					Value(&ans.HarborHostname),
			),
		)
		if err := hostnameForm.Run(); err != nil {
			fmt.Fprintf(os.Stderr, "表單已取消或發生錯誤：%v\n", err)
			os.Exit(1)
		}
		if strings.TrimSpace(ans.HarborHostname) == "" {
			fmt.Fprintln(os.Stderr, "錯誤：沒有填 Harbor 的 hostname，不會做任何變更")
			os.Exit(1)
		}

		// 把這個 hostname 對應進 /etc/hosts，指到 VM 自己 wg-basic（優先，
		// 這台 VM 真的有這個介面的話）或 wg-cluster 介面目前的位址——交給
		// 獨立的 dns-apply.sh 做（見該腳本開頭的完整說明：為什麼要獨立成
		// 一支腳本、為什麼 Harbor 要傳 prefer-basic 而 Forgejo 不傳），這支
		// 程式這裡只負責呼叫它、把表單問到的 hostname 當參數傳過去。這個
		// 步驟要排在呼叫 apply.sh 之前——apply.sh 的 harbor_finalize 要在
		// VM 本機跑 podman login <hostname>，沒有這筆 /etc/hosts 對應會
		// 直接查 DNS 失敗（實機撞過）。
		dnsApplyCmd := exec.Command(dnsApplyScript, ans.HarborHostname, "prefer-basic")
		dnsApplyCmd.Stdout = os.Stderr
		dnsApplyCmd.Stderr = os.Stderr
		if err := dnsApplyCmd.Run(); err != nil {
			fmt.Fprintf(os.Stderr, "錯誤：%s 執行失敗，不會做任何變更：%v\n", dnsApplyScript, err)
			os.Exit(1)
		}
	} else {
		externalForm := huh.NewForm(
			huh.NewGroup(
				huh.NewInput().
					Title("外部 Harbor 伺服器解析的server-name（例如 harbor.internal ）").
					Value(&ans.HarborURL),
				huh.NewInput().
					Title("Harbor 伺服器的ip").
					Value(&ans.HarborIp),
				huh.NewInput().
					Title("登入帳號（一般帳號或 robot 帳號都可以）").
					Value(&ans.HarborUsername),
				huh.NewInput().
					Title("登入密碼／robot secret").
					EchoMode(huh.EchoModePassword).
					Value(&ans.HarborPassword),
			),
		)
		if err := externalForm.Run(); err != nil {
			fmt.Fprintf(os.Stderr, "表單已取消或發生錯誤：%v\n", err)
			os.Exit(1)
		}
		if strings.TrimSpace(ans.HarborURL) == "" {
			fmt.Fprintln(os.Stderr, "錯誤：沒有填外部 Harbor 的網址，不會做任何變更")
			os.Exit(1)
		}

		if strings.TrimSpace(ans.HarborIp) == "" {
			fmt.Fprintln(os.Stderr, "錯誤: harbor server-ip 必填")
			os.Exit(1)
		}
		if strings.TrimSpace(ans.HarborUsername) == "" || strings.TrimSpace(ans.HarborPassword) == "" {
			fmt.Fprintln(os.Stderr, "錯誤：外部 Harbor 的登入帳密沒填完整，不會做任何變更")
			os.Exit(1)
		}
	}

	// Forgejo 是強制功能，跟 caddy-proxy 一樣——不像 Harbor 要先判斷
	// /srv/harbor/offline-installer/ 存不存在，這裡沒有判斷、沒有「接外部
	// 既有的」這個分支，無條件問 hostname 就好。裝的順序永遠排在 Harbor
	// 後面（見 apply.sh 的編排說明）。
	//
	// 固定預設值，使用者可以直接接受或改掉——跟 harbor_hostname 同一個
	// 道理：forgejo.caddy 這個樣板是 forgejo-install.yml 在 VM 上才
	// 渲染的，問的當下樣板根本還不存在，沒有「真實值」可以讀。
	ans.ForgejoHostname = "forgejo.internal"

	forgejoHostnameForm := huh.NewForm(
		huh.NewGroup(
			huh.NewInput().
				Title("本機 Forgejo 要用的 hostname（caddy-proxy 後面的 vhost 名稱）").
				Description("已經帶入預設值，直接 Enter 接受就好，或自己改。").
				Value(&ans.ForgejoHostname),
		),
	)
	if err := forgejoHostnameForm.Run(); err != nil {
		fmt.Fprintf(os.Stderr, "表單已取消或發生錯誤：%v\n", err)
		os.Exit(1)
	}
	if strings.TrimSpace(ans.ForgejoHostname) == "" {
		fmt.Fprintln(os.Stderr, "錯誤：沒有填 Forgejo 的 hostname，不會做任何變更")
		os.Exit(1)
	}

	// 跟 harbor_hostname 同一個理由、同一支腳本——這個名字不是真的 DNS
	// record，VM 自己也要能解析它才能用，不只是 forgejo-install.yml 自己
	// 內部健康檢查那個只活在單次 EE 容器裡的暫時 /etc/hosts 項目（見該
	// 檔案健康檢查 task 自己的說明）。原本這裡沒呼叫，以為 forgejo_hostname
	// 只會在容器內部被用到——實機撞過：使用者自己在 VM 上 curl
	// forgejo_hostname 直接噴 "Could not resolve host"，這台 VM 本機
	// 從頭到尾沒有任何地方真正幫這個名字寫過 /etc/hosts。
	//
	// 不傳 prefer-basic——跟 harbor_hostname 不一樣，Forgejo 是這個
	// cluster 自己的服務，一律走 wg-cluster。10.104.0.0/24（wg-basic）
	// 目前只保留給 Harbor 用；is_basic_host=true 的 VM 上如果這裡也傳
	// prefer-basic，forgejo.internal 會被誤寫成指到 wg-basic 的
	// 10.104.0.1，而不是 wg-cluster 的 10.105.0.1（實機撞過，修掉前這支
	// 腳本不分呼叫者一律「有 wg-basic 就優先用」）。
	forgejoDnsApplyCmd := exec.Command(dnsApplyScript, ans.ForgejoHostname)
	forgejoDnsApplyCmd.Stdout = os.Stderr
	forgejoDnsApplyCmd.Stderr = os.Stderr
	if err := forgejoDnsApplyCmd.Run(); err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：%s 執行失敗，不會做任何變更：%v\n", dnsApplyScript, err)
		os.Exit(1)
	}

	payload, err := json.Marshal(ans)
	if err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：組不出答案 JSON：%v\n", err)
		os.Exit(1)
	}

	cmd := exec.Command(applyScript)
	cmd.Stdin = strings.NewReader(string(payload))
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		fmt.Fprintf(os.Stderr, "錯誤：%s 執行失敗，不會刪除 services/ 資料夾或這支程式——修完問題後直接重跑即可，不用再跑一次表單，用同一份 JSON 餵給 stdin：\n", applyScript)
		fmt.Fprintf(os.Stderr, "  echo '%s' | sudo %s\n", string(payload), applyScript)
		fmt.Fprintf(os.Stderr, "原始錯誤：%v\n", err)
		os.Exit(1)
	}

	// 跑完就自刪——這是一次性安裝程式，不是常駐工具，留著只會變成一支隨時
	// 可以重新觸發 Harbor/caddy-proxy 安裝流程的程式。exe 是最前面已經查過
	// 的執行檔路徑，不用再查一次。dns-apply.sh 跟 servicesDir 平級，不會被
	// 上面那行 RemoveAll(servicesDir) 一起清掉，這裡額外刪一次。
	os.RemoveAll(servicesDir)
	if err := os.Remove(dnsApplyScript); err != nil {
		fmt.Fprintf(os.Stderr, "警告：刪除 %s 失敗，手動刪掉比較安全：%v\n", dnsApplyScript, err)
	}
	if err := os.Remove(exe); err != nil {
		fmt.Fprintf(os.Stderr, "警告：自我刪除失敗，手動刪掉 %s 比較安全：%v\n", exe, err)
	}
}
