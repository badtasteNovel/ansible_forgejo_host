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
# /etc/credstore 跟著一起建——ansible-navigator 容器啟動前驗證 volume-mounts
# 清單裡*全部*的來源路徑存在（上面同一個教訓），harbor-secret-encode.yml
# 要寫 authfile 需要這個目錄被掛進 EE 容器，第一次 run_navigator 之前就
# 得存在，不能等 harbor_finalize() 的 mkdir -p。
mkdir -p /home/harbor /home/caddy-proxy /home/forgejo /home/rustfs /home/ci-daemon /home/openbao /home/prometheus /home/perses /home/otel-collector /home/dex /etc/credstore

# 先宣告成空字串，純粹是給人看的文件（標示「這支腳本最後會用到這個變數」），
# 不影響行為——harbor_setup 執行完之後會直接覆寫成真正的值，沒有加這行
# 一樣會動，見前面測試過的「source/函式賦值不會因為重複宣告而衝突」。
harbor_registry=""

echo "==> 處理 Harbor（本機安裝或接外部既有的）..."
# shellcheck source=harbor.sh
source "$SCRIPT_DIR/harbor.sh"
harbor_install

# caddy-proxy 的 image 在這裡先透過 Harbor 拉好存 tar（caddy-proxy-install.yml
# 只 podman load）——必須在 caddy.sh 之前（它要用）、harbor_install 之後
# （Harbor 要先 healthy、admin bootstrap 密碼要在記憶體裡），見
# harbor.sh 裡這個函式自己的完整說明。
harbor_pull_caddy_image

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
# 實際的交接/建立邏輯整段搬進 harbor-secret-encode.yml（2026-12-11 使用者
# 要求：這段不要用 bash 寫在這裡，獨立成專責的 playbook，跟服務的
# install playbook 也徹底分開——除了 k3s-install.yml 因為要寫 containerd
# 的 registries.yaml auth 而自己讀 OpenBao 之外，其他 playbook 不再內嵌
# 任何 Harbor/OpenBao 憑證邏輯）。
#
# apply.sh 在這裡只剩一個責任：它是唯一持有那幾個**只活在記憶體裡的值**
# 的行程（harbor_admin_bootstrap_password 是 harbor.sh 在這個行程裡現場
# 生成的、HARBOR_USERNAME/PASSWORD 是 runtime.env 匯進來的環境變數、
# harbor_registry/harbor_port 是 harbor_install() 算出來留在這個作用域
# 的），用 --extra-vars 把它們傳進 playbook——這是唯一能跨過「bash 行程
# → ansible-navigator EE 容器」邊界又不落地檔案的管道，跟 harbor.sh 傳
# harbor_admin_password 給 harbor-install.yml 是同一個已接受的做法
# （引數在 /proc 短暫可見，跟 sshpass -e 同級的低風險取捨）。用 jq -n
# 組一包 JSON 當單一 --extra-vars 引數——逐一 key=value 的寫法會被值裡
# 的空白/引號弄壞，JSON 由 jq 正確轉義，什麼字元都安全。
#
# install_harbor 也一起傳——不管它是 true 還是 false 都要建 pull robot
# （使用者定案：每台 VM 都有自己獨立的 pull/push 憑證），但 admin 交接
# 只有本機裝分支要做（root 登入只存在於真正跑 Harbor 伺服器的那台 VM 的
# OpenBao），playbook 裡面還是需要這個值分流。
#
# harbor_port 只有本機裝分支有值（harbor_install() 的 if 分支才算），
# 外部分支傳空字串（playbook 的 harbor_api_base 只在本機分支用到它）。
harbor_secret_encode_vars=$(jq -n \
  --arg install_harbor "$INSTALL_HARBOR" \
  --arg harbor_registry "$harbor_registry" \
  --arg harbor_port "${harbor_port:-}" \
  --arg bootstrap "$harbor_admin_bootstrap_password" \
  --arg ext_user "$HARBOR_USERNAME" \
  --arg ext_pass "$HARBOR_PASSWORD" \
  --arg project "$HARBOR_LOCAL_PROJECT_NAME" \
  '{
    install_harbor: $install_harbor,
    harbor_registry: $harbor_registry,
    harbor_port: $harbor_port,
    harbor_admin_bootstrap_password: $bootstrap,
    external_admin_username: $ext_user,
    external_admin_password: $ext_pass,
    harbor_local_project_name: $project
  }')
run_navigator "$HARBOR_SECRET_ENCODE_PLAYBOOK" --extra-vars "$harbor_secret_encode_vars"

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
# 只依賴 caddy-proxy（渲染 dex.caddy）/OpenBao（要 email/password/
# client_secret），兩者都早就存在，純粹是把這個新服務接在既有流程最後面，
# 不打擾既有那幾步互相依賴的順序，跟 otel-collector.sh 當初接進來的理由
# 一樣。
"$SCRIPT_DIR/dex.sh"

# 統一啟動層——**無條件**跑，沒有任何 skip-if-done 守衛（playbook 不自
# 刪、這裡不做檔案存在判斷），這正是「caddy-proxy 的 restart 跟所有服務
# 的 start 在任何一次成功跑完的 apply.sh 裡都絕對不會漏」的保證機制：
# ci-daemon/prometheus/perses/otel-collector/dex 這幾支 install playbook
# 只落檔不啟動（安裝鏈裡沒有下游在安裝期依賴它們），hostname-routed 服務
# 渲染完 *.caddy 也不再各自重啟 caddy-proxy——start、整條鏈唯一的一次
# caddy restart、統一健康檢查（loopback + 穿過 caddy 的端到端）全部收斂
# 在這支 playbook，見它開頭的完整說明。全部服務都已裝好的純重跑裡，這步
# 的代價只是幾個 no-op start + 一次 caddy restart。
run_navigator "$ACTIVATE_SERVICES_PLAYBOOK"

echo ""
echo "全部裝完了："
if [ "$INSTALL_HARBOR" = "true" ]; then
  echo "  Harbor：https://${harbor_registry}（admin/local-robot 密碼已交給 OpenBao 管理，sudo /srv/scripts/openbao/decode/openbao.sh 查）"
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
echo "  OpenBao：127.0.0.1:${OPENBAO_API_PORT}（不對外曝露，只能在 VM 本機用 sudo /srv/scripts/openbao/decode/openbao.sh 查任何密碼）"
echo "  Perses（主機資源 dashboard）：https://${PERSES_HOSTNAME}（免登入，存取控制交給網路層；Prometheus 本身只給 Perses 讀，沒有接 caddy-proxy）"
echo "  otel-collector/rustfs-bucket-exporter：127.0.0.1 only（接 RustFS 的 OTLP metrics，重新曝露成 Prometheus 格式，沒有接 caddy-proxy——純粹是 Prometheus 自己的 scrape target，不是給人看的服務）"
echo "  Dex（OIDC IdP，給之後的 Argo Workflows UI 用）：https://${DEX_HOSTNAME}（OIDC client id：argo-workflows；redirect URI 現在還是 PLACEHOLDER，等真的部署 Argo Workflows 時要回來改 /srv/dex/config.yaml 補上真正的值、重啟 dex.service；static password 帳密已交給 OpenBao 管理，sudo /srv/scripts/openbao/decode/openbao.sh 查）"
