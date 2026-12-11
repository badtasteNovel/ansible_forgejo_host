#!/bin/bash
set -euo pipefail

# bootstrap-services（Go 表單）把使用者填的答案用 JSON 丟到這支腳本的 stdin。
# 這支只負責最上層的流程編排：裝好 ansible-navigator、建
# EE image、依序處理 harbor.sh（Harbor 的安裝/CA/登入/mirror 設定）、
# caddy.sh（裝 caddy-proxy）、forgejo.sh（裝 Forgejo），最後印結果。每個
# 服務自己的細節都拆到各自的 .sh，這支不重複寫那些邏輯——好處是以後要
# 新增別的服務，一樣是「寫一支新的 xxx.sh + 在這裡多呼叫一行」，不用動
# 既有服務的程式碼（forgejo.sh 就是照這個模式加的第一個真實案例）。
#
# harbor.sh 是用 source 讀進來、再明確呼叫 harbor_install/harbor_finalize
# 這兩個函式——不是當子行程執行。跟 config.sh 的慣例一致：source 只負責
# 載入定義，不會有副作用，真正執行要靠呼叫端自己叫函式。這支需要這兩個
# 函式算出來的 harbor_registry 這個值，用函式讓它直接變成這支腳本自己的
# 變數，不需要靠 $(...) 接 stdout（那樣 harbor.sh 裡任何一行 echo 忘記送
# stderr 都會污染這個值）。caddy.sh/forgejo.sh 都不需要回傳任何東西，維持
# 子行程執行就好，不用函式包裝——兩個都是強制功能，沒有條件分支，跟
# harbor.sh 要看 INSTALL_HARBOR 分支不一樣。
#
# harbor_install 跟 harbor_finalize 中間特意插了 caddy.sh——本機裝 Harbor
# 時，harbor_install 只負責把 Harbor 本身裝起來、渲染 caddy-proxy 要用的
# site 設定，實際的 TLS 終止/CA 要等 caddy.sh 把 caddy-proxy 真的啟動
# 之後才存在，harbor_finalize 的「trust CA + podman login」兩步必須排在
# caddy-proxy 啟動之後，不然會連不上（實機撞過，見 harbor.sh 自己的說明）。
#
# 失敗就直接 exit（set -e 會讓任何一步失敗時整支腳本中止），不會自己清理
# 任何東西——bootstrap-services（Go）看到這支腳本失敗，不會刪除這組檔案，
# 讓使用者修完問題後可以直接重跑這支腳本（重跑時 stdin 要再給一次同樣的
# JSON——錯誤訊息裡會提示）。一次性：跑完成功，由 bootstrap-services 負責
# 把整個 services/ 資料夾跟自己一起刪掉，這裡完全不管自我刪除的事。沒有另外
# 用標記檔案判斷「跑過沒有」——自我刪除本身就是紀錄，東西都不在了就代表
# 跑完了，不需要額外的檔案來擋重跑。

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/srv/ansible/config.sh
source /srv/ansible/config.sh

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 root 執行這支程式" >&2
  exit 1
fi

answers=$(cat)
export INSTALL_HARBOR
export HARBOR_HOSTNAME
export HARBOR_URL
export HARBOR_USERNAME
export HARBOR_PASSWORD
# 下面「ci-daemon push 帳號」那一段用這個值當 Harbor project 名稱——
# 使用者自己填的（預設帶這台 VM 的 hostname），不是程式自動湊的尾碼，
# 見 bootstrap-services/main.go 那題的完整說明。不管 install_harbor 是
# true 還是 false 都一定會問到、一定有值。
export HARBOR_LOCAL_PROJECT_NAME
export FORGEJO_HOSTNAME
export RUSTFS_HOSTNAME
export PERSES_HOSTNAME
export DEX_HOSTNAME
INSTALL_HARBOR=$(jq -r '.install_harbor' <<<"$answers")
HARBOR_HOSTNAME=$(jq -r '.harbor_hostname' <<<"$answers")
HARBOR_URL=$(jq -r '.harbor_url' <<<"$answers")
HARBOR_USERNAME=$(jq -r '.harbor_username' <<<"$answers")
HARBOR_PASSWORD=$(jq -r '.harbor_password' <<<"$answers")
HARBOR_LOCAL_PROJECT_NAME=$(jq -r '.harbor_local_project_name' <<<"$answers")
# 沒有 INSTALL_FORGEJO——跟 caddy-proxy 一樣是強制功能，不是表單問出來的
# 選項，forgejo_hostname 這題一定會問（見 main.go 的說明）。
FORGEJO_HOSTNAME=$(jq -r '.forgejo_hostname' <<<"$answers")
# RustFS 是強制功能，跟 caddy-proxy/Forgejo 同一級，表單只問 rustfs_hostname
# 這一個值，沒有 INSTALL_RUSTFS 這種分支（見 main.go 的說明）。
RUSTFS_HOSTNAME=$(jq -r '.rustfs_hostname' <<<"$answers")
# Perses 待遇跟 RustFS 一樣，表單只問 perses_hostname 這一個值，沒有
# INSTALL_PERSES 這種分支（見 main.go 的說明）。
PERSES_HOSTNAME=$(jq -r '.perses_hostname' <<<"$answers")
# Dex 待遇跟 Perses 一樣，表單只問 dex_hostname 這一個值，沒有
# INSTALL_DEX 這種分支（見 main.go 的說明）。
DEX_HOSTNAME=$(jq -r '.dex_hostname' <<<"$answers")

# squid.sh 要排在 ensure_ee_image 之前——EE image build 需要先有 squid
# 正向代理才連得出去（full bump，見該腳本自己的說明）。squid.sh 不需要
# 表單欄位，直接執行即可，不像 harbor.sh 需要 source 進來呼叫函式。
"$SCRIPT_DIR/squid.sh"

ensure_navigator_tools
ensure_ee_image

# ansible-navigator.yml 的 volume-mounts 是一份共用設定，同時列了
# /home/harbor 跟 /home/caddy-proxy——不管接下來實際跑的是
# harbor-install.yml 還是 caddy-proxy-install.yml，ansible-navigator 自己
# 在容器啟動前都會檢查這份清單裡*全部*的來源路徑存在，不只是當次用到的
# 那一個（實機撞過 "Source: '/home/caddy-proxy' does not exist"，發生在
# 跑 harbor-install.yml 的時候，因為 /home/caddy-proxy 要等 caddy.sh 才會
# 建）。這裡集中建好兩個目錄，不要分散到 harbor.sh/caddy.sh 各自只顧自己
# 那一個：harbor.sh 原本的 mkdir 包在 INSTALL_HARBOR=true 分支裡，使用者
# 選接外部既有 Harbor 的話根本不會執行到，等 caddy.sh 呼叫 run_navigator
# 時一樣會死在 /home/harbor 不存在——這個集中寫法兩種情境都會先建好，不用
# 看 INSTALL_HARBOR 的值。harbor/caddy-proxy/forgejo/rustfs 是
# control-panel/debian/debian.yml 寫死的 rootless 使用者名稱常數，跟
# ansible-navigator.yml 裡的掛載路徑一致，這裡直接寫字串、不透過樣板傳。
# /home/forgejo、/home/caddy-proxy、/home/rustfs 同理先在這裡建好——都是
# 強制功能，沒有條件分支會跳過，但集中建好的理由跟 harbor 一樣：
# ansible-navigator 驗證的是掛載清單裡*全部*的路徑，不分散到各自 .sh
# 自己顧自己的比較不會漏。
mkdir -p /home/harbor /home/caddy-proxy /home/forgejo /home/rustfs /home/ci-daemon /home/openbao /home/prometheus /home/perses /home/otel-collector /home/dex

# 先宣告成空字串，純粹是給人看的文件（標示「這支腳本最後會用到這個變數」），
# 不影響行為——harbor_setup 執行完之後會直接覆寫成真正的值，沒有加這行
# 一樣會動，見前面測試過的「source/函式賦值不會因為重複宣告而衝突」。
harbor_registry=""

echo "==> 處理 Harbor（本機安裝或接外部既有的）..."
# shellcheck source=harbor.sh
source "$SCRIPT_DIR/harbor.sh"
harbor_install

"$SCRIPT_DIR/caddy.sh"

harbor_finalize

# openbao.sh 排在 harbor_finalize 之後、forgejo.sh 之前——裝機順序現在是
# harbor → caddy-proxy → openbao → forgejo/forgejo-db → rustfs →
# ci-daemon（見 var/openbao.yaml 開頭的完整說明）。Forgejo/RustFS 的帳密
# 改成執行期向 OpenBao 現場要，所以 OpenBao 必須排在它們之前；下面緊接著
# 要做的「Harbor 帳密交給 OpenBao 管理」也要排在 harbor_install/
# harbor_finalize 之後（Harbor 本身要先裝好）、openbao.sh 之後（OpenBao
# 本身要先裝好）。強制功能，跟 caddy.sh 一樣直接執行、沒有函式包裝。
"$SCRIPT_DIR/openbao.sh"

# ────────────────────────── Harbor 帳密交給 OpenBao 管理 ──────────────────────────
# 這整段故意不寫進 harbor-install.yml 或 openbao-install.yml 任何一邊的
# playbook——這是跨 Harbor/OpenBao 兩個服務的事，不屬於任何一個服務自己
# 的安裝範疇，放進任何一邊的 playbook 都會讓那支 playbook 多扛一個跟它
# 自己職責無關的責任。apply.sh 本來就是唯一同時知道兩個服務存不存在、
# 呼叫順序的地方，直接在這裡用 bash + curl/encode.sh 處理，不假手任何
# Ansible playbook。
#
# 這裡有兩組不一樣的東西，不要混在一起：
# 1. 「拿去認證、授權呼叫 Harbor API 的 admin 密碼」——$harbor_api_pass，
#    不管本機裝還是外部既有都一定要有，純粹是通行證，從頭到尾不存進
#    OpenBao。
# 2. 「新建的 ci-daemon robot 帳號自己的 secret」——這才是真正要交給
#    OpenBao 的東西，而且 OpenBao 從建立那一刻就是唯一真值來源：先問
#    OpenBao 要（它會生成並存好），拿到的值直接拿去建立 Harbor robot
#    帳號，不需要先建臨時值再事後輪替。
#
# ENCODE_OPENBAO 固定路徑——跟 ci-daemon-install.yml/k3s-install.yml 呼叫
# 同一支腳本。這裡用 sudo -u openbao（這支腳本要讀 openbao 這個使用者
# 擁有的 /srv/openbao/secrets/init.json）——apply.sh 自己已經是 root
# （最前面已經檢查過 id -u == 0），root 切到任何使用者本來就不需要額外
# 的 sudoers 授權，跟 ansible-runner 需要 ALL=(root) NOPASSWD 那組授權
# 是不同情境（那是給非 root 使用者的 delegate_to 呼叫用的）。
ENCODE_OPENBAO=/srv/scripts/encode/openbao.sh

# 先查 secret/harbor/local-robot 是否已經存在——這是比「每個子步驟各自
# 判斷」更可靠的「這整段流程是否已經做完」依據。實機撞過的真正問題：
# 本機裝分支重跑時，$harbor_admin_bootstrap_password 是空的（Harbor 早就
# 裝過），所以改向 OpenBao 要現有的正式密碼來用——這組密碼拿去authenticate
# 沒問題，但如果 project 存在、robot 不存在（例如上一輪執行到一半被中斷），
# 下面 ci-daemon 那段會直接 exit 1，導致整支 apply.sh 從此無法重跑：不管
# 重跑幾次，都會在同一個地方卡住，因為「project 已存在、robot 不存在」這
# 個狀態本身不會自己消失。加這一層查詢之後，只要 secret/harbor/local-robot
# 已經確實存在（代表上一輪真的完整跑完這整段——admin 密碼交接 + robot
# 建立都做完了），整段直接跳過，不會再去動 admin 密碼、也不會再嘗試建立
# robot；只有在這個 secret 真的還不存在時，才會進到下面的邏輯。
openbao_root_token=$(jq -r '.root_token' /srv/openbao/secrets/init.json)
harbor_local_robot_registered=$(curl -fsS -H "X-Vault-Token: ${openbao_root_token}" "http://127.0.0.1:${OPENBAO_API_PORT}/v1/secret/data/harbor/local-robot" 2>/dev/null) || true

if [ -n "$harbor_local_robot_registered" ]; then
  echo "==> secret/harbor/local-robot 已經存在，Harbor 帳密已經交給 OpenBao 管理過了，跳過整段（不重新换 admin 密碼、不重新建立 robot）..." >&2
else
  if [ "$INSTALL_HARBOR" = "true" ]; then
    harbor_api_base="http://127.0.0.1:${harbor_port}/api/v2.0"
    harbor_api_user="admin"
    harbor_api_pass="$harbor_admin_bootstrap_password"

    # $harbor_admin_bootstrap_password 只有「這次真的新裝了 Harbor」才非空
    # ——如果是重跑、Harbor 早就裝過，這裡沒有能力（也不該假設）知道目前
    # 真正的 admin 密碼是什麼；上面已經先排除過「secret/harbor/local-robot
    # 已存在」這個「整段早就做完」的情況，這裡會走到 else 分支，通常只發生
    # 在「admin 密碼已經交接過，但 robot 還沒建好就中斷」這種窄窗口。
    if [ -n "$harbor_api_pass" ]; then
      echo "==> 把 Harbor admin 密碼換成 OpenBao 管理的正式值..." >&2
      harbor_admin_password_real=$(sudo -u openbao "$ENCODE_OPENBAO" harbor/admin username=admin password=generate | jq -r '.password')
      curl -fsS -u "${harbor_api_user}:${harbor_api_pass}" -X PUT "${harbor_api_base}/users/1/password" \
        -H 'Content-Type: application/json' \
        -d "{\"old_password\":\"${harbor_api_pass}\",\"new_password\":\"${harbor_admin_password_real}\"}" >/dev/null

      # 换完之後，接下來所有呼叫都要改用正式值認證——舊的臨時值這個時間點
      # 已經失效，Harbor 不會再接受它。
      harbor_api_pass="$harbor_admin_password_real"
    else
      echo "==> Harbor admin 密碼這次沒有新的臨時值（重跑、admin 密碼早就交接過），改向 OpenBao 要現有的正式值..." >&2
      # 沒有臨時值，但下面「ci-daemon push 帳號」那一段還是需要一組能認證
      # 的 admin 密碼——這個時間點 OpenBao 裡已經是正式值了（上一輪成功
      # 執行過），直接問 OpenBao 要現有的值就有（encode.sh 本身是「不存在
      # 才生成，已存在就直接回傳現有值」，不會因為再呼叫一次而换掉）。
      harbor_api_pass=$(sudo -u openbao "$ENCODE_OPENBAO" harbor/admin username=admin password=generate | jq -r '.password')
    fi
  else
    harbor_api_base="https://${harbor_registry}/api/v2.0"
    harbor_api_user="$HARBOR_USERNAME"
    harbor_api_pass="$HARBOR_PASSWORD"
  fi

  # ────────────────────────── ci-daemon push 帳號：建立 + 交給 OpenBao ──────────────────────────
  # project（$HARBOR_LOCAL_PROJECT_NAME，bootstrap-services 表單問出來的）
  # 是使用者自己填的名稱，不是自動湊的尾碼——外部既有 Harbor 可能同時被
  # 多台 VM 接上，使用者自己決定要用的名字，比程式自動湊一個合不合適的
  # 尾碼更直接。robot 帳號名稱是這個 project 名稱再加上 harbor_local_account
  # （var/harbor.yaml 的固定字面值，描述用途，不是識別用）這個固定尾碼——
  # project 名稱本身已經保證全域唯一，不需要再疊一層識別碼。
  #
  # 檢查順序故意先查 robot、再查 project，不是反過來：robot 帳號名稱已經
  # 唯一，是真正可靠的等冪性判斷依據——理論上重跑這段時，上面
  # secret/harbor/local-robot 的查詢就會先擋掉，不會跑到這裡；這裡仍然
  # 保留這層檢查，是處理「admin 密碼已經交接過、但 robot 建立到一半被
  # 中斷，secret/harbor/local-robot 因此還不存在」這個窄窗口。只有在
  # robot 真的不存在、project 卻已經存在時，才代表狀態真的不明（這個
  # 名字可能已經被別的 VM 用掉，或者就是上面說的中斷情境），不該靜默
  # 沿用，直接 exit 1，請使用者重新跑 bootstrap-services 填一個沒人用過
  # 的名字（跟直接拿同一份 JSON 重跑 apply.sh 不一樣，同一個名字重跑
  # 一定再撞一次，必須換名字、必須整支表單重新跑過，見
  # bootstrap-services/main.go 那一題的說明）。
  harbor_local_account_base=$(yq '.harbor_local_account' /srv/ansible/var/harbor.yaml)
  harbor_local_account="${HARBOR_LOCAL_PROJECT_NAME}-${harbor_local_account_base}"
  harbor_local_robot_name="robot\$${harbor_local_account}"

  echo "==> 確認 Harbor（${harbor_api_base}）上有 local project robot 帳號（${harbor_local_robot_name}）..." >&2
  harbor_existing_robots=$(curl -fsS -u "${harbor_api_user}:${harbor_api_pass}" "${harbor_api_base}/robots?page_size=100")
  if jq -e --arg n "$harbor_local_robot_name" '[.[] | select(.name == $n)] | length > 0' <<<"$harbor_existing_robots" >/dev/null; then
    echo "==> ${harbor_local_robot_name} 已經存在，跳過建立..." >&2
  else
    echo "==> ${harbor_local_robot_name} 不存在，確認 local project（${HARBOR_LOCAL_PROJECT_NAME}）的狀態..." >&2
    harbor_existing_projects=$(curl -fsS -u "${harbor_api_user}:${harbor_api_pass}" "${harbor_api_base}/projects?page_size=100")
    if jq -e --arg n "$HARBOR_LOCAL_PROJECT_NAME" '[.[] | select(.name == $n)] | length > 0' <<<"$harbor_existing_projects" >/dev/null; then
      echo "錯誤：project「${HARBOR_LOCAL_PROJECT_NAME}」已經存在，但對應的 robot 帳號「${harbor_local_robot_name}」不存在——這個名字可能已經被接到同一個 Harbor 的別的 VM 用過，或是上次建立到一半被中斷。請用 sudo ~/bootstrap/bootstrap-services 重新填一個沒人用過的 local project 名稱，不要直接拿同一份 JSON 重跑 apply.sh（名字不變一定會再撞一次）" >&2
      exit 1
    fi

    echo "==> local project 不存在，建立（自製 image 用，不是 proxy-cache）..." >&2
    curl -fsS -u "${harbor_api_user}:${harbor_api_pass}" -X POST "${harbor_api_base}/projects" \
      -H 'Content-Type: application/json' \
      -d "{\"project_name\":\"${HARBOR_LOCAL_PROJECT_NAME}\",\"metadata\":{\"public\":\"false\",\"auto_scan\":\"true\"}}" >/dev/null

    echo "==> 向 OpenBao 要 ${harbor_local_robot_name} 的正式 secret..." >&2
    harbor_local_robot_secret=$(sudo -u openbao "$ENCODE_OPENBAO" harbor/local-robot account="$harbor_local_robot_name" secret=generate | jq -r '.secret')

    echo "==> 建立 ${harbor_local_robot_name}（repository push/pull/list + artifact/tag create，push+pull 共用一組——確認過這個 project 只有 ci-daemon 會碰，沒有另一個只需要唯讀的獨立消費者，分兩組沒有實際安全收益）..." >&2
    harbor_local_robot_create_body=$(jq -n \
      --arg name "$harbor_local_account" \
      --arg secret "$harbor_local_robot_secret" \
      --arg ns "$HARBOR_LOCAL_PROJECT_NAME" \
      '{
        name: $name,
        secret: $secret,
        duration: -1,
        level: "project",
        disable: false,
        description: "local project image push/pull account (ci-daemon)",
        permissions: [{
          kind: "project",
          namespace: $ns,
          access: [
            {resource: "repository", action: "pull"},
            {resource: "repository", action: "push"},
            {resource: "repository", action: "list"},
            {resource: "artifact", action: "create"},
            {resource: "artifact", action: "read"},
            {resource: "artifact", action: "list"},
            {resource: "tag", action: "create"},
            {resource: "tag", action: "list"}
          ]
        }]
      }')
    curl -fsS -u "${harbor_api_user}:${harbor_api_pass}" -X POST "${harbor_api_base}/robots" \
      -H 'Content-Type: application/json' -d "$harbor_local_robot_create_body" >/dev/null
  fi
fi

# 這裡曾經多一支 rclone.sh（apply.sh 在這條鏈裡順便寫一次
# /etc/rclone/rclone.conf）——已經整個拿掉了，不是遺漏：NAS 密碼現在完全
# 不落地成任何設定檔，/usr/local/bin/nas-clone 每次真的要備份時才現場向
# OpenBao 問一次目前的值（見該腳本、preseed.cfg.j2 裡 rclone-backup.service
# 那段的完整說明）。apply.sh 這條一次性的 bootstrap 鏈完全不需要替 rclone
# 預先做任何事——openbao.sh 已經把 secret/nas/rclone 存進 OpenBao 了
# （use_nas=true 時），剩下的事交給 rclone-backup.service 自己每次執行時
# 處理。

# forgejo.sh 排在 openbao.sh 之後——這個時間點 caddy-proxy 已經在跑、
# registries.conf.d mirror 也已經寫好了，OpenBao 也已經生好
# forgejo_admin_password 等著被要，forgejo-install.yml 自己內部處理
# 「向 OpenBao 要密碼 → 渲染 site → reload caddy-proxy → 健康檢查 → 建
# admin 帳號」整條流程，不需要像 harbor 那樣再拆一個 finalize 階段（見
# forgejo.sh 自己的說明）。強制功能，跟 caddy.sh 一樣直接執行、沒有函式
# 包裝。
"$SCRIPT_DIR/forgejo.sh"

# rustfs.sh 排在最後——RustFS 本身不依賴 Harbor/caddy-proxy/Forgejo 任何
# 東西（GUI 現在接了 caddy-proxy 的反代，但裝的順序不受影響，見
# rustfs-install.yml 開頭的說明），純粹是把新服務接在既有流程最後面，
# 不打擾既有那幾步互相依賴的順序，跟 forgejo.sh 當初接進來的理由一樣。
"$SCRIPT_DIR/rustfs.sh"

# ci-daemon.sh 排在最後——ci-daemon 不依賴 Harbor/caddy-proxy/Forgejo/
# RustFS 任何東西，純粹是把新服務接在既有流程最後面，不打擾既有那幾步
# 互相依賴的順序，跟 rustfs.sh/forgejo.sh 當初接進來的理由一樣。
"$SCRIPT_DIR/ci-daemon.sh"

# otel-collector.sh 排在 rustfs.sh/ci-daemon.sh 之後、prometheus.sh 之前
# ——otel-collector-install.yml 要向 RustFS 的 admin API 建 metrics-reader
# 這個使用者，RustFS 得先存在；排在 prometheus.sh 之前純粹是讓 Prometheus
# 啟動時 scrape 的兩個 target（otel-collector/rustfs-bucket-exporter）
# 已經先存在，不是必要條件（見 otel-collector.sh 開頭的完整說明）。
"$SCRIPT_DIR/otel-collector.sh"

# prometheus.sh/perses.sh 排在最後——這兩個不依賴 Harbor/caddy-proxy/
# OpenBao/Forgejo/RustFS/ci-daemon/otel-collector 任何東西（純粹監視這台
# VM 自己的主機資源），一樣是把新服務接在既有流程最後面，不打擾既有那
# 幾步互相依賴的順序。兩者之間有順序：perses.sh 要排在 prometheus.sh 之後
# ——Perses 的 datasource 連的是 Prometheus 發布在 127.0.0.1 的那個埠，
# Prometheus 得先存在（見 perses-install.yml 開頭的說明）。
"$SCRIPT_DIR/prometheus.sh"
"$SCRIPT_DIR/perses.sh"

# dex.sh 排在最後——Dex 不依賴 Prometheus/Perses/otel-collector 任何東西，
# 只依賴 caddy-proxy（渲染 dex.caddy、重啟讓它生效）/OpenBao（要
# email/password/client_secret），兩者都早就存在，純粹是把這個新服務接
# 在既有流程最後面，不打擾既有那幾步互相依賴的順序，跟 otel-collector.sh
# 當初接進來的理由一樣。
"$SCRIPT_DIR/dex.sh"

echo ""
echo "全部裝完了："
if [ "$INSTALL_HARBOR" = "true" ]; then
  echo "  Harbor：https://${harbor_registry}（admin/local-robot 密碼已交給 OpenBao 管理，sudo /srv/scripts/decode/openbao.sh 查）"
else
  echo "  已接上外部 Harbor：${harbor_registry}"
fi
echo "  Forgejo：https://${FORGEJO_HOSTNAME}"
# 不問使用者這個位址——直接查 wg-cluster 介面現在真正配到的值，跟
# dns-apply.sh 查 wg0（現在叫 wg-cluster）位址的做法同一個道理：這個值
# 永遠有真實來源可查，不需要表單多問一題、也不會有跟真實位址兜不起來的
# 風險（之前 bootstrap-services 表單有一題 WireguardVMAddress 就是問這個，
# 改成現場查之後整題拿掉了）。
wireguard_cluster_address=$(ip -4 -o addr show dev wg-cluster | grep -oP 'inet \K[0-9.]+')
echo "  caddy-proxy：https://${wireguard_cluster_address}:${CADDY_PROXY_HTTPS_PORT}"
echo "  RustFS：https://${RUSTFS_HOSTNAME}"
echo "  ci-daemon（buildkitd）：tcp://${wireguard_cluster_address}:${CADDY_PROXY_CI_DAEMON_PORT}（buildctl 另外要帶 --tlscacert 指到 caddy-proxy 的本地 CA；只有 wg-cluster 的 peer 能連，見 firewall.sh.j2）"
echo "  OpenBao：127.0.0.1:${OPENBAO_API_PORT}（不對外曝露，只能在 VM 本機用 sudo /srv/scripts/decode/openbao.sh 查任何密碼）"
echo "  Perses（主機資源 dashboard）：https://${PERSES_HOSTNAME}（免登入，存取控制交給網路層；Prometheus 本身只給 Perses 讀，沒有接 caddy-proxy）"
echo "  otel-collector/rustfs-bucket-exporter：127.0.0.1 only（接 RustFS 的 OTLP metrics，重新曝露成 Prometheus 格式，沒有接 caddy-proxy——純粹是 Prometheus 自己的 scrape target，不是給人看的服務）"
echo "  Dex（OIDC IdP，給之後的 Argo Workflows UI 用）：https://${DEX_HOSTNAME}（OIDC client id：argo-workflows；redirect URI 現在還是 PLACEHOLDER，等真的部署 Argo Workflows 時要回來改 /srv/dex/config.yaml 補上真正的值、重啟 dex.service；static password 帳密已交給 OpenBao 管理，sudo /srv/scripts/decode/openbao.sh 查）"
