# 共用的環境設定——apply.sh/harbor.sh/caddy.sh、
# /srv/harbor/rotate/update.sh 這種日常維運腳本都在自己最前面 source 這份，不要
# 各自宣告一樣的路徑常數。這份檔案本身不是可執行腳本（沒有 shebang、沒有
# set -e），純粹是 source 進別人 shell 的設定/函式庫，被 source 進來的腳本
# 自己的 set -euo pipefail 照樣生效。
#
# ansible-navigator/Execution Environment 共用的那塊（PATH、ensure_navigator_tools/
# ensure_ee_image/run_navigator）直接寫在這支裡面，不拆成另一支 shell script
# ——這些工具相關的「值」（EE_DIR/EE_IMAGE）才拆成 /srv/ansible/ee.conf 這個
# 純資料的 .conf 檔，這支負責讀它；任何地方要用 ansible-navigator，一律只
# source 這一份 config.sh 就夠，不用另外多 source 別的東西。
source /srv/ansible/ee.conf

# 確認 ansible-navigator 可用——不負責安裝。這個工具不是在 late_command
# 裝的（pipx install 需要真實網路/完整使用者環境，late_command 的 d-i
# chroot 不保證——實機撞過，VM 開機後完全找不到這個指令），是 VM 真正
# 開機後由 /srv/init/software-install.sh 透過自己的 systemd unit
# 自動裝好（見該腳本自己的說明）；這支只檢查，缺了就直接報錯、不嘗試
# 現場補裝。裝的目的地是系統全域的 /usr/local/bin（pipx install
# --global），不是哪個使用者自己的 ~/.local/bin，不需要額外加 PATH——
# systemd service／互動式 shell 的預設 PATH 本來就含 /usr/local/bin。
ensure_navigator_tools() {
  if command -v ansible-navigator >/dev/null 2>&1; then
    return 0
  fi
  echo "錯誤：找不到 ansible-navigator" >&2
  exit 1
}

# 建 Execution Environment image——這次的 image pull 不透過 Harbor 快取
# （Harbor 這時可能還沒裝、或根本不存在，先有雞才有蛋的必要例外）。
#
# 不透過 ansible-builder 產生 Containerfile，是直接用 Containerfile（跟
# 這支同目錄）自己手寫、自己 podman build——ansible-builder 官方明確只
# 支援 RPM 系 base image（dnf/microdnf），Debian/Ubuntu 的 apt-get 不
# 支援、會直接 build 失敗（查過官方文件跟 GitHub issue #636，maintainer
# 原話："intentionally designed to work only with RHEL'ish images"，不是
# 設定錯誤，是這個工具本身的硬性限制）。舊版用 quay.io/ansible/creator-ee
# （Fedora 系）當 base image，撞到過一個實質的相容性問題：
# ansible-navigator.yml 把宿主機（Debian）整個 /etc 掛進容器，Debian
# 風格的 /etc/pam.d 蓋掉了容器自己原生的 Fedora PAM 設定，兩者不相容，
# 導致 sudo 的 PAM account 階段永遠拒絕（跟哪個帳號完全無關，連
# `sudo -n -u root id` 切給自己都失敗；拿掉整個 /etc 掛載、只用容器原生
# 環境測同一行指令，PAM 直接成功，兩邊對照確定是設定檔格式不相容，不是
# 帳號/密碼設定的問題）。改成手寫 Containerfile、base image 直接用
# debian:13-slim 之後，宿主機跟容器是同一個發行版，/etc 整個掛進去不會
# 再有這類跨發行版設定檔衝突，問題在根源上消失，不需要像之前那樣另外
# 存一份 image 原生 /etc/pam.d 蓋回去的繞路修法。quay.io/ansible/
# creator-ee 本身也已經封存不再維護（官方建議改用
# ghcr.io/ansible/community-ansible-dev-tools，但那個一樣是 Fedora 系，
# 換了也解決不了相容性問題，所以沒有採用），這個改動同時解決了「依賴一個
# 死專案」的問題。
ensure_ee_image() {
  if podman image exists "$EE_IMAGE"; then
    return 0
  fi
  echo "==> 建立 Execution Environment image（手寫 Containerfile，第一次會花比較久）..." >&2

  # base image（debian:13-slim）先在這裡拉好，不交給下面 podman build
  # 自己的 FROM 那一步去拉：這個專案的目標是「所有對外連線都要經過 squid
  # 稽核」，宿主機自己的 podman pull 不應該例外直接打外網。這裡用
  # https_proxy=http://127.0.0.1:3128 經過 squid.sh 裝好、也讓宿主機信任
  # 其 CA 的那個 squid（squid 監聽所有介面，天生就包含 127.0.0.1，不需要
  # 額外設定；squid.conf 的 acl localnet 已經多認了這個來源）。用
  # 127.0.0.1，不是 10.89.0.1：這裡是宿主機自己發起的連線，直接走
  # loopback 就好，10.89.0.1 是給 build container（ee-build-network）
  # 連回宿主機用的 bridge gateway，宿主機不需要、也不應該繞那條路連
  # 自己。docker.io 相關網域
  # 要先在 squid.sh 的白名單裡（見該腳本的說明）否則這裡會被 squid 自己
  # 的白名單擋下來。拉好之後，下面 podman build 的 FROM 那一步看到本機
  # 已經有這個 image，就不會再發起任何網路存取。
  if ! podman image exists debian:13-slim; then
    https_proxy="http://127.0.0.1:3128" podman pull debian:13-slim
  fi

  # --network 指到 /srv/init/podman-network.sh 建好的 ee-build-network
  # （不是 ansible-builder-network——這兩個現在是分開的兩個網路，後者
  # 改給 ansible-navigator 真正執行 playbook 時的 EE 容器用，見
  # ansible-navigator.yml 的 container-options，不再給 image build 用，
  # 見 podman-network.sh 自己的說明）；--build-arg 把 proxy 位址傳給
  # RUN 步驟（Containerfile 裡的 apt-get/pip 都要經過 squid，位址對應
  # ee-build-network 自己的 gateway 10.89.0.1，不是 10.90.0.1）。
  # http_proxy/https_proxy 故意用 --build-arg 傳，
  # 不是 export 成這支函式呼叫 podman build 的外層環境變數——外層環境
  # 變數會被 podman/skopeo 自己（不只是 RUN 步驟，連 FROM 的 registry
  # 存取都會讀到，Go 的 net/http 標準行為，不是 podman build 的
  # --http-proxy 選項控制的範圍）直接讀到；base image 已經在上面拉好、
  # FROM 這一步不會再碰網路，理論上用哪種傳法對 FROM 都沒差，但維持跟
  # 「外層行程的環境變數會被非預期的地方讀到」這個已經撞過一次的坑保持
  # 距離，不要在這裡重新引入同一種風險。--build-arg 傳的值只會透過
  # Containerfile 內部的 ARG/ENV 機制給 RUN 步驟（http_proxy/https_proxy
  # 屬於 Docker/buildah 內建的「predefined build args」清單，RUN 步驟
  # 不用在 Containerfile 裡額外寫 ARG 宣告就會自動拿到）。
  #
  # build context 給 /etc/squid/ssl_cert/（squid.sh 產生 CA 的那個目錄）
  # ，不是 $EE_DIR——Containerfile 裡的 COPY squidCA.crt 只能從 context
  # 讀，CA 憑證放在宿主機這個路徑，不在 $EE_DIR 底下。這個目錄裡還有
  # squidCA.key/squidCA.pem，COPY 只取 squidCA.crt 這一個檔案，其餘的
  # 檔案只是也一起被當成 context 送進 podman build（純本機操作，沒有
  # 遠端 daemon，不會被送到任何地方），不是風險。
  # DEBIAN_MIRROR_HOSTNAME（ee.conf 讀來的）跟 http_proxy/https_proxy
  # 同一個理由用 --build-arg 傳，不是寫死在 Containerfile 裡——這個值
  # 本身也是這台機器的環境事實（deb.debian.org 在這個網路環境速度太差，
  # 換成台灣鏡像站，見 Containerfile 裡的完整說明），跟 proxy 位址一樣
  # 屬於「呼叫端才知道的環境設定」，不是 Containerfile 本身該決定的事。
  podman build \
    --network ee-build-network \
    --build-arg http_proxy=http://10.89.0.1:3128 \
    --build-arg https_proxy=http://10.89.0.1:3128 \
    --build-arg DEBIAN_MIRROR_HOSTNAME="$DEBIAN_MIRROR_HOSTNAME" \
    -f "$EE_DIR/Containerfile" -t "$EE_IMAGE" /etc/squid/ssl_cert
}

# 用環境變數指定設定檔位置（ANSIBLE_NAVIGATOR_CONFIG），不是靠 ansible-navigator
# 自動從目前工作目錄找 ansible-navigator.yml——呼叫這個函式的腳本有可能從
# 任何目錄被呼叫，不應該依賴呼叫當下的 cwd 剛好是 EE_DIR。-m stdout 再帶
# 一次，跟設定檔裡的 mode: stdout 重複沒關係，只是多一層保險。
#
# -i /srv/ansible/inventory/ansible_runner.ini：讓 harbor-install.yml/
# caddy-proxy-install.yml 裡那些 become_user: harbor/caddy-proxy 的 task
# 可以用 delegate_to: ansible_runner_host 真的 SSH 回這台 VM 自己的
# 127.0.0.1 執行（見該 inventory 檔案自己的說明），不是繼續在容器內
# 直接執行、靠 bind mount 碰 host 狀態。原本沒有帶 -i，隱含用的是
# implicit localhost——這個 inventory 檔案只多定義一個額外的 host
# （ansible_runner_host），不影響其他沒用 delegate_to 的 task 原本
# 連 localhost 執行的行為，兩者並存。
#
# 這支函式本身故意不帶 </dev/null——那樣會讓以後任何呼叫端都自動套用
# 同一個行為，萬一哪天新增一個真的需要讀 stdin 的呼叫方式，會被這裡
# 波及卻很難想到要回來查這支共用函式。改成在每個呼叫點各自決定要不要
# 加 </dev/null（見 bootstrap/services/caddy.sh、harbor.sh、
# srv/harbor/rotate/update.sh 各自呼叫 run_navigator 那一行的說明）。
# 每次呼叫前先建一個 podman secret，把 /srv/podman/keys/ansible_runner_ed25519
# 這把私鑰餵進 EE 容器（見 ansible-navigator.yml 的 --secret 設定），呼叫
# 結束（不管成功還是失敗）都把這個 secret 刪掉——這把私鑰只在 playbook
# 真正執行的這段時間內，對容器來說是「存在」的，執行完就從容器可觸及的
# 範圍裡完全消失，不會變成一個長期留著的憑證。secret 本身只是私鑰內容的
# 一個暫時性容器內包裝，不是私鑰材料本身——/srv/podman/keys/ 底下那份
# 檔案是永久的（preseed 裝機時就放好了），每次呼叫只是重新把它包成一個
# secret 再拆掉，不會重新生成金鑰。
#
# 先嘗試刪除同名舊 secret（2>/dev/null || true 吞掉「本來就不存在」的
# 錯誤）：如果上一次呼叫中途被中斷（例如整支腳本被 kill），secret 可能
# 沒有被正常清掉，直接 create 會因為同名已存在而失敗，先清一次確保
# 這次一定是乾淨的。
#
# 用 && rc=0 || rc=$? 接住 ansible-navigator 的 exit code，不是切換
# set +e/set -e——同一件事兩種寫法都考慮過，這個不需要手動開關 -e，
# 少一個「忘記轉回來」的風險：&&/|| 串接的指令本身不會觸發 set -e
# （只看整條複合指令最終的結果），這支函式的呼叫端全部都開了
# set -euo pipefail，如果直接讓 ansible-navigator 失敗觸發 set -e，
# 會直接中止整支函式，下面清掉 secret 的那一行永遠不會執行到。
#
# 這只處理「指令回傳非 0」這一種失敗，另外用 trap ... EXIT 補上「整支
# 腳本被訊號直接砍掉」（例如執行到一半按 Ctrl+C、或 SSH session 斷線）
# 這一種——這種情況不是指令回傳值的問題，是行程本身被終止，set -e
# 完全管不到。EXIT 這個 trap 在 bash 裡不只在正常 return 時觸發，收到
# INT/TERM/HUP 這類可攔截的訊號導致行程終止時一樣會執行到，不需要
# 分別針對這幾個訊號各寫一次。唯一攔不到的是 SIGKILL（-9）——這是
# 作業系統層級的保證，任何行程、任何寫法都無法攔截，不是這支函式的
# 限制。trap 設定之後、函式正常結束前用 `trap - EXIT` 把它清掉，不讓
# 它一路留到呼叫端後續的程式碼還在生效（雖然留著也無害——podman
# secret rm 對一個已經不存在的 secret 是安全的 no-op，頂多清兩次）。
# 實機撞過：ansible_runner_host（delegate_to 用的那個連線，見 inventory/
# ansible_runner.ini）連 10.90.0.1:52222 時 "Connection refused"——
# ansible-builder-network 這個 podman network 的 bridge/gateway，是等
# 第一個 container 真正掛上去才會由 netavark 建出來，sshd 用傳統
# ListenAddress 的方式在系統開機那一刻去 bind 這個位址時，位址根本還不
# 存在，之後也不會回頭重試。這個問題最後不是在這支函式裡解的——改成讓
# sshd 走 systemd 的 socket activation（ssh.socket，openssh-server 套件
# 本身就隨附這個 unit）配 FreeBind，讓 bind 在位址還不存在時也能成功，
# 見 preseed.cfg.j2 裡 ssh.socket.d/override.conf 那段的完整說明。這支
# 函式本身不需要為這個問題做任何事。
# 這台 VM 自己的 wg-cluster CIDR（例如 10.105.0.1/24），下面
# wg_gateway_ip()/wg_cluster_peer_subnet() 共用同一次 ip addr 查詢結果，
# 避免兩個函式各自重複呼叫、也避免兩邊的正規表達式各自維護一份、可能
# 悄悄不一致。
wg_cluster_cidr() {
  ip -4 -o addr show dev wg-cluster | awk '{print $4}'
}
wg_gateway_ip() {
  wg_cluster_cidr | sed -E 's/\.[0-9]+\/[0-9]+$/.1/'
}
# wireguard_cluster_peer_subnet 跟 wireguard_cluster_vm_address
# （WIREGUARD_CLUSTER_VM_ADDRESS，見下面）本來都是
# playbook/control-panel/debian/var/global/wireguard.yaml 裡依 is_dev
# 決定的字面值，build time 就已經解析成固定答案、原封不動複製進
# /srv/ansible/var/global/wireguard.yaml——這份組態語言沒有「VM 開機後
# 現場查」這個概念，只能壓死成其中一個分支，實際上這兩個值從這台 VM
# 自己的 wg-cluster 介面現場就查得到、而且永遠正確，根本不需要在 build
# time 就先猜好答案。改成這裡現場查，run_navigator() 統一用
# --extra-vars 蓋掉（Ansible extra-vars 優先權最高，不管個別
# *-install.yml 的 vars_files 有沒有繼續載入那份檔案都一樣會被蓋掉），
# 之後 production/range 用的是不同網段也完全不用管，這裡從頭到尾沒有
# is_dev 這個概念。
wg_cluster_peer_subnet() {
  wg_cluster_cidr | sed -E 's/\.[0-9]+\/([0-9]+)$/.0\/\1/'
}
# is_basic_host 同一個毛病：原本是 var/global/wireguard.yaml 裡 build
# time 問表單決定的旗標，壓死成字面值複製進 VM，之後這台 VM 如果透過
# /srv/network/basic/join.sh 手動加入 wg-basic（見該腳本自己的說明），
# 這個被壓死的字面值永遠不會變成 true，即使這台 VM 現在真的是 wg-basic
# 的一個 peer 了。改成直接查 wg-basic 這個介面是不是真的存在/啟用中——
# 這是比 build time 那個旗標更準的 ground truth，不管是建置時就決定好、
# 還是之後才手動 join 的，這裡都會是對的答案。
is_basic_host_live() {
  ip link show wg-basic >/dev/null 2>&1 && echo true || echo false
}
run_navigator() {
  podman secret rm ansible_runner_ssh_key >/dev/null 2>&1 || true
  podman secret create ansible_runner_ssh_key /srv/podman/keys/ansible_runner_ed25519 >/dev/null

  # docker_auth/nas_auth——runtime.env 裡的五個真正外部憑證（Docker Hub
  # 帳密、NAS 帳密，build time 寫進 ISO 的，見 control-panel/debian/
  # debian.yml「寫 runtime.env」那個 task 的完整說明）。原本整批匯出成這個
  # shell process 的環境變數、靠 ansible-navigator.yml 的
  # environment-variables.pass 原封不動傳進 EE 容器——跟 ansible_runner_ssh_key
  # 那把私鑰的待遇不一致：env var 整個明文留在 `podman inspect`/容器裡
  # 任何行程的 `/proc/<pid>/environ`，私鑰反而刻意包成只在容器執行期間
  # 存在的 podman secret。這裡改成比照私鑰同一套模式——但不是五個值各包
  # 一個 secret：docker_account/docker_pat 是同一組 Docker Hub 登入、
  # nas_host/nas_username/nas_password 是同一組 NAS 登入，各自只在合在
  # 一起時才有意義，單獨一個欄位沒有獨立用途，跟 CLAUDE.md ci-daemon 那段
  # 「harbor_push_credential/harbor_pull_credential 一組憑證就是一個
  # secret，從不分開」同一個理由，所以只包兩個 secret（docker_auth、
  # nas_auth），各自裝一個小 JSON（{"account":...,"pat":...} /
  # {"host":...,"username":...,"password":...}），掛進容器的
  # /tmp/secrets/<name>（見 ansible-navigator.yml 的 --secret 設定），
  # var/harbor.yaml/var/rustfs.yaml 的求值方式也跟著從 lookup('env', ...)
  # 改成 lookup('file', ...) 讀這個掛載路徑再 | from_json 拆欄位。用
  # `podman secret create <name> -` 從 stdin 讀，不是先寫一個暫存檔案再
  # 指路徑——這五個值從頭到尾不落地成新檔案，runtime.env 本身才是唯一的
  # 永久來源（跟私鑰材料本身永遠放在 /srv/podman/keys/ 同一個道理，這裡的
  # secret 只是暫時性包裝，不是重新生成）。nas_* 在 use_nas=false 的
  # build 本來就可能是空字串（見 var/rustfs.yaml 自己的說明）——包進
  # JSON 不需要為這個狀況多做任何特殊處理，空字串本身就是合法的 JSON
  # 字串值。
  local nav_secrets=(docker_auth nas_auth)
  local s
  for s in "${nav_secrets[@]}"; do
    podman secret rm "$s" >/dev/null 2>&1 || true
  done
  trap '
    podman secret rm ansible_runner_ssh_key >/dev/null 2>&1 || true
    for s in docker_auth nas_auth; do
      podman secret rm "$s" >/dev/null 2>&1 || true
    done
  ' EXIT

  # shellcheck source=/srv/ansible/runtime.env
  source /srv/ansible/runtime.env
  jq -n --arg account "$DOCKER_ACCOUNT" --arg pat "$DOCKER_PAT" \
    '{account: $account, pat: $pat}' | podman secret create docker_auth - >/dev/null
  jq -n --arg host "$NAS_HOST" --arg username "$NAS_USERNAME" --arg password "$NAS_PASSWORD" \
    '{host: $host, username: $username, password: $password}' | podman secret create nas_auth - >/dev/null

  # wireguard_cluster_vm_address/wireguard_cluster_peer_subnet/
  # is_basic_host 統一在這裡現場查、無條件蓋給每一支 playbook——不是每個
  # 呼叫端 *.sh 各自決定要不要傳，見上面 wg_gateway_ip()/
  # wg_cluster_peer_subnet()/is_basic_host_live() 自己的完整說明。放在
  # "${@:2}" 之前：Ansible 同一個 key 多次 --extra-vars 以最後一個為準，
  # 這樣如果將來真的有哪支呼叫端想自己覆寫這幾個值，調用端傳的會贏，
  # 不是被這裡無條件蓋掉。
  local rc=0
  ANSIBLE_NAVIGATOR_CONFIG="$EE_DIR/ansible-navigator.yml" ansible-navigator run "$1" -m stdout \
    -i /srv/ansible/inventory/ansible_runner.ini \
    --extra-vars "wireguard_cluster_vm_address=$(wg_gateway_ip)" \
    --extra-vars "wireguard_cluster_peer_subnet=$(wg_cluster_peer_subnet)" \
    --extra-vars "is_basic_host=$(is_basic_host_live)" \
    "${@:2}" && rc=0 || rc=$?

  trap - EXIT
  podman secret rm ansible_runner_ssh_key >/dev/null 2>&1 || true
  for s in "${nav_secrets[@]}"; do
    podman secret rm "$s" >/dev/null 2>&1 || true
  done
  return "$rc"
}

PROXY_MAP_PATH=/srv/harbor/proxy_map.json
# 整台 VM 唯一對外開放的埠（單一埠 + hostname 分流，不是一個服務一個埠）
# ——寫死常數，不是裝機前渲染進來的值：control-panel/debian/debian.yml 自己也是
# 寫死 443，從來不是每台 VM 不一樣的東西，跟下面這些路徑常數待遇一樣，
# 不需要另外搞一份注入檔案來傳這一個數字。
CADDY_PROXY_HTTPS_PORT=443
# caddy-proxy 容器自己實際監聽/發布的埠跟它綁的那個 WireGuard 位址——
# 兩個都跟上面 CADDY_PROXY_HTTPS_PORT 同一個待遇，寫死常數，不是裝機前
# 渲染進來的值：caddy-proxy-install.yml 自己的 vars:/playbook/control-panel/
# debian/var/wireguard.yaml 都是同樣寫死這兩個值，從來不是每台 VM 不一樣
# 的東西。caddy.sh 的 caddy_healthcheck() 要用這兩個值組 curl 的網址，
# 改這兩個值要跟那三個地方一起改。
CADDY_PROXY_INTERNAL_PORT=8443
CADDY_PROXY_CI_DAEMON_PORT=8444 # ci-daemon（buildkitd）專用的埠，待遇跟上面 CADDY_PROXY_INTERNAL_PORT 一樣是寫死常數——apply.sh 最後印出來的那行訊息要用這個值，改這個值要跟 var/caddy-proxy.yaml 的 caddy_proxy_ci_daemon_port、caddy-proxy-install.yml/firewall.sh.j2 用到的同名常數一起改
OPENBAO_API_PORT=8200           # OpenBao 的 API 埠，待遇跟上面幾個一樣是寫死常數——只給 apply.sh 最後印出來的那行訊息用，真正的值集中宣告在 var/openbao.yaml 的 openbao_api_port
WIREGUARD_CLUSTER_VM_ADDRESS=$(wg_gateway_ip)
HARBOR_PLAYBOOK=/srv/ansible/playbook/harbor-install.yml
CADDY_PROXY_PLAYBOOK=/srv/ansible/playbook/caddy-proxy-install.yml
FORGEJO_PLAYBOOK=/srv/ansible/playbook/forgejo/forgejo-install.yml       # 這支 playbook 連同它自己的 var/volumes.yaml（named volume 名稱常數，見那份檔案自己的說明）放在獨立的 forgejo/ 子目錄底下，不是像 harbor-install.yml/caddy-proxy-install.yml 一樣直接跟其他檔案平放在 playbook/ 底下
RUSTFS_PLAYBOOK=/srv/ansible/playbook/rustfs-install.yml                 # 跟 harbor-install.yml/caddy-proxy-install.yml 一樣平放在 playbook/ 底下，沒有自己的子目錄——vars_files 讀的是 /srv/ansible/var/ 底下的共用檔案，不需要靠子目錄路徑才能被 ansible-runner 自動掛進去，見 debian.yml「/srv/ansible/var/」那段的完整說明
CI_DAEMON_PLAYBOOK=/srv/ansible/playbook/ci-daemon-install.yml           # 跟 rustfs-install.yml 一樣平放在 playbook/ 底下，沒有自己的子目錄，理由同上
OPENBAO_PLAYBOOK=/srv/ansible/playbook/openbao-install.yml               # 跟 rustfs-install.yml 一樣平放在 playbook/ 底下，沒有自己的子目錄，理由同上
PROMETHEUS_PLAYBOOK=/srv/ansible/playbook/prometheus-install.yml         # 跟 rustfs-install.yml 一樣平放在 playbook/ 底下，沒有自己的子目錄，理由同上
PERSES_PLAYBOOK=/srv/ansible/playbook/perses-install.yml                 # 跟 rustfs-install.yml 一樣平放在 playbook/ 底下，沒有自己的子目錄，理由同上
OTEL_COLLECTOR_PLAYBOOK=/srv/ansible/playbook/otel-collector-install.yml # 跟 rustfs-install.yml 一樣平放在 playbook/ 底下，沒有自己的子目錄，理由同上
DEX_PLAYBOOK=/srv/ansible/playbook/dex-install.yml                       # 跟 rustfs-install.yml 一樣平放在 playbook/ 底下，沒有自己的子目錄，理由同上
K3S_PLAYBOOK=/srv/ansible/playbook/k3s-install.yml                       # 跟 rustfs-install.yml 一樣平放在 playbook/ 底下，沒有自己的子目錄，理由同上
HARBOR_SECRET_ENCODE_PLAYBOOK=/srv/ansible/playbook/harbor-secret-encode.yml # Harbor 憑證交接/建立的專責 playbook（不是某個服務的 install playbook，跑完**不自刪**——重跑冪等靠 OpenBao guard，也留給之後手動輪替用），apply.sh 在 openbao.sh 之後呼叫，見該檔案開頭的完整說明
ACTIVATE_SERVICES_PLAYBOOK=/srv/ansible/playbook/activate-services.yml # 統一啟動層（跑完**不自刪**）——apply.sh 的最後一步無條件呼叫：所有 linger 服務使用者 daemon-reload + start、caddy-proxy 整條鏈唯一的一次 restart、統一健康檢查，見該檔案開頭的完整說明
LOCAL_HARBOR_CA_PATH=/srv/caddy/data/pki/authorities/local/root.crt # 本機裝 Harbor 時，caddy-proxy 的 CA——這不是裝機前簽好注入的東西，是 Caddy 自己用 tls internal 第一次處理 site 時才現場生成、寫進掛進去的 /data（見 caddy-proxy-install.yml），harbor.sh 要在 caddy-proxy-install.yml 跑完之後才會讀到這個檔案。路徑底下沒有多一層 caddy/——Caddyfile 的 `storage file_system /data` 就是直接指定 /data 本身當 storage 根目錄，不會再多一層；/data/caddy/ 這個目錄確實存在，但裡面只有 instance.uuid，跟這張 CA 無關，不要被名字騙了（caddy-proxy-install.yml 原本也多寫了這層，兩邊是同一個錯，一起修）
LOCAL_CA_TRUST_PATH=/usr/local/share/ca-certificates/bootstrap-services-local-harbor-ca.crt
EXTERNAL_CA_TRUST_PATH=/usr/local/share/ca-certificates/bootstrap-services-external-harbor-ca.crt
# harbor_finalize() 寫的 Harbor 登入憑證——root:root、0600，不開任何
# 群組權限。放在 /etc/credstore/（systemd 自己的慣例目錄，專門給
# LoadCredential= 當來源用，不是這個專案自創的路徑）。沒有任何使用者
# （包括 ansible-runner 自己）直接讀這個檔案——下面 pull_and_save_via_harbor()
# 用 systemd-run 的 LoadCredential= 機制取用，PID1（root）自己讀這個
# root-only 檔案，複製一份進 transient unit 專屬的 $CREDENTIALS_DIRECTORY
# 才交給 --uid= 指定的那個身份，見該函式自己的說明。
HARBOR_MIRROR_CREDENTIAL_PATH=/etc/credstore/harbor-mirror-auth.json
MIRROR_CONF_PATH=/etc/containers/registries.conf.d/harbor-mirror.conf

# harbor_registry（本機裝的 harbor_hostname:443，或外部既有的 HARBOR_URL
# ——harbor.sh 的 harbor_install() 算完就直接留在那個函式呼叫鏈自己的變數
# 空間裡，裝完就消失）持久化成一份獨立檔案——k3s-install.yml 是完全獨立
# 的另一次 ansible-navigator 呼叫（操作者另外手動跑 k3s-install.sh，不在
# apply.sh 這條鏈裡），沒有任何管道拿得到那個 bash 變數。DNS/harbor_hostname
# 的 /etc/hosts 項目不是這個問題的答案——那只解決「這個字串連不連得到」，
# 答案不了「這個字串本身是什麼」，不管內部裝的 hostname 還是外部填的 URL，
# 另一個行程都無從查起，只能靠寫一份單一來源的檔案。不是密碼，
# root:root 0644 即可——機密（robot secret 等）從來不落地成檔案，一律
# 只活在 OpenBao 或單一行程的記憶體裡，見 apply.sh mirror-puller 那段
# 的說明。
HARBOR_REGISTRY_LOCATION_PATH=/srv/harbor/registry-location

# 讓任何服務的 .sh 腳本（現在是 forgejo.sh，以後新服務一樣直接呼叫，
# 不需要碰 harbor.sh/harbor_finalize()）用 ansible-runner 的身份、透過
# Harbor 的 pull-through cache 拉一個 image、存成 tar 放進
# /srv/podman-svc/images/ 底下某個路徑。harbor_finalize() 只負責把
# $HARBOR_MIRROR_CREDENTIAL_PATH 這份憑證寫好——完全不知道、也不負責
# 任何服務要拉哪個 image；呼叫這個函式的時間點跟次數都是呼叫端自己決定，
# harbor_finalize() 執行完之後，隨時可以呼叫任意多次，不限定只能在
# harbor_finalize() 那次呼叫鏈裡面做，這樣以後第三、第四個服務要用
# Harbor 拉自己的 image，直接呼叫這個函式就好，不用回頭改 harbor.sh。
#
# 用 systemd-run（不是 sudo -u ansible-runner），是因為
# $HARBOR_MIRROR_CREDENTIAL_PATH 這個來源檔案故意是 root-only、0600，
# 不開任何群組權限——sudo -u ansible-runner 切換身份之後，ansible-runner
# 自己的 UID 完全讀不到這個檔案，這條路走不通。systemd-run 不一樣：
# 呼叫這個函式的行程本身已經是 root（apply.sh 整條呼叫鏈一開始就檢查
# id -u == 0），systemd-run 建立的 transient unit 交給 PID1（也是 root）
# 處理，LoadCredential= 這個機制是 PID1 自己先讀這個 root-only 檔案，
# 再把內容複製一份進這個 unit 專屬的 $CREDENTIALS_DIRECTORY（systemd
# 自動建、權限對應 --uid= 指定的那個使用者），ansible-runner 自己的
# 行程從頭到尾都沒有直接碰過原始的 root-only 檔案，只看得到這份已經
# 授權過的私有複本——跟 software-install.service 那幾行 `+`-prefixed
# ExecStart（同一個服務大部分以非特權身份跑、少數一兩步需要特權）是
# 同一種「特權讀取、交棒給非特權行程」的模式，只是 systemd 原生支援的
# 是「讀憑證」這個更窄的情境，不是整行指令。
#
# --wait --pipe：讓這個 transient unit 的行為跟一般同步執行的指令一樣
# ——呼叫端等它執行完、拿到真正的 exit code、stdout/stderr 直接接回來，
# 不是丟到背景跑完就不管。
#
# **實機撞過的真正 bug**：一開始猜測 ansible-runner 不需要 subuid/subgid
# ——以為它只是單純 pull/save/rmi，不像 harbor/caddy-proxy/forgejo 那樣要
# 真的「跑」容器，用不到那組給容器內部多 UID 檔案系統重新對應的範圍。
# 這個猜測是錯的：`podman pull` 自己在解壓 image 某一層時，如果那一層
# 裡有檔案的擁有者 UID/GID 超出目前這個使用者的「單一對應」範圍，一樣
# 需要 subuid/subgid 才能正確 lchown——實機撞到的案例是 forgejo 這個
# image 某一層的 /etc/shadow 擁有者是 0:42，沒有 subuid/subgid 直接噴
# `potentially insufficient UIDs or GIDs available in user namespace`、
# `unpacking failed`，整個 pull 失敗。修法：preseed.cfg.j2 的
# setup-rootless-users.sh 現在也幫 ansible-runner 分配了一段 subuid/
# subgid（跟 harbor/caddy-proxy/forgejo 同一套邏輯，見該檔案自己的說明）。
# cgroup_manager=cgroupfs/podman system migrate 這兩個當年的修法，目前
# 還沒有在這裡遇到對應的症狀——它們分別是為了「巢狀容器要碰 cgroup
# delegation」（這裡不跑巢狀容器）跟「EE 容器自己的 mount namespace
# 時機」（這裡不經過 EE 容器），兩個根因目前看起來都不適用，但這個函式
# 本身仍然沒有在實機完整驗證過，如果之後又撞到其中任何一個症狀，再補
# 對應的修法。
# 內部從 podman pull/save/rmi 三連發換成單一 skopeo copy（2026-12-14，
# 使用者提議）：skopeo 跟 podman 共用 containers/image 函式庫，一樣讀
# registries.conf.d 的 mirror 改寫、一樣吃 REGISTRY_AUTH_FILE，但
# docker-archive:<路徑>:<參照> 直接把 blob 串流落地成帶正式名字的 tar
# ——不經過 ansible-runner 的 containers-storage（瞬時磁碟占用砍半、
# 中斷零殘留、不用 rmi 清理），也不解壓 layer 到檔案系統（當年 forgejo
# image 某層的 /etc/shadow 擁有者 0:42 造成 ansible-runner 需要
# subuid/subgid 的那類 lchown 問題，對這條路徑整個消失——subuid 配置
# 本身保留，setup-rootless-users.sh 不動，多配無害）。systemd-run +
# LoadCredential 的最小權限架構不變，只換裡面的指令。
pull_and_save_via_harbor() {
  local image="$1"
  local dest_tar="$2"
  # tar 已存在就直接當 cache 用、整個跳過（2026-12-14 使用者定案，取代
  # 一度用過的「rm -f 後無條件重拉」）——會走到這裡而 tar 又已存在的情境
  # 只有「上一輪 pull 成功、但後面某步失敗後重跑」，tar 的內容就是同一個
  # 版本，重拉純粹浪費時間；版本過期的疑慮在拋棄式 VM 模型下不存在
  # （重建的 VM 這個目錄是空的）。注意 docker-archive 目的地本來就不允許
  # 覆寫既存檔案（skopeo 硬錯 "docker-archive doesn't support modifying
  # existing images"，實機撞過），cache 語意同時繞開了這個限制。
  if [ -f "$dest_tar" ]; then
    echo "==> ${dest_tar} 已存在（上一輪拉好的 cache），跳過重拉 ${image}..." >&2
    return 0
  fi
  # 寫到 .part 再原子 mv——skopeo 拉到一半被中斷（kill/斷線）留下的半成品
  # 不會頂著正式檔名被上面的 cache 判斷誤認成完整 tar；.part 殘骸下一輪
  # 開頭直接清掉重來。
  systemd-run --uid=ansible-runner --wait --pipe \
    --property="LoadCredential=harbor-auth:${HARBOR_MIRROR_CREDENTIAL_PATH}" \
    /bin/bash -c '
      set -euo pipefail
      export REGISTRY_AUTH_FILE="$CREDENTIALS_DIRECTORY/harbor-auth"
      rm -f "$2.part"
      skopeo copy "docker://$1" "docker-archive:$2.part:$1"
      mv "$2.part" "$2"
    ' _ "$image" "$dest_tar"
}

# 跟上面 pull_and_save_via_harbor() 同一族的「build 版」——給唯一一個
# 本機建置（不是從 registry 拉現成 image）的服務用：otel-collector 的
# rustfs-bucket-exporter（見 otel-collector.sh 的呼叫端說明）。存在的
# 理由：它 Dockerfile 的兩個 FROM base image（digest 釘住的
# docker.io golang:alpine、gcr.io 的 distroless/static，上游分別對應
# proxy_map.json 的 dockerhub-proxy/gcr-proxy）原本是 build 時由 rootless
# 服務使用者自己拉——沒有憑證、打 mirror 401、靜默 fallback 直連上游。
# 「先 pull_and_save 再 load 進服務使用者的 storage、讓 build 用現成的」
# 這招對 digest 釘住的 FROM 不成立（docker-archive 的 save/load 不保留
# manifest digest，load 回來的 image 對不上 FROM name@digest 的參照）；
# 改成**在同一個 storage 裡 pull→build**就完全沒有這個問題：這裡以 root
# 身份（呼叫端 apply.sh 鏈本來就是 root，root 直接 podman build 的先例
# 是 ensure_ee_image()）帶 REGISTRY_AUTH_FILE 跑 build，FROM 的拉取經過
# registries.conf.d 的 mirror 改寫 + mirror-puller 認證，digest 原封不動
# 由 Harbor proxy-cache 以同一個 digest 向上游取（proxy-cache 的
# digest-pull 行為沒有實機驗證過，跟這個專案的 Unverified 慣例一致）。
# build 完存 tar、刪掉建出來的 tag——服務的 install playbook 只 podman
# load，跟其他服務的 tar 同一個待遇；base image 留在 root 的 storage
# 當 build cache，不清。RUN 步驟自己的對外連線（go mod download）行為
# 跟原本 rootless build 一樣是直連，這個函式不改變它，也不假裝解決它。
# RUN 步驟的網路照 ensure_ee_image() 的同一個先例走 ee-build-network +
# squid（2026-12-14 實機撞過才補的：build 從 rootless 搬到 root 之後，
# RUN 步驟從 pasta「以 host 行程身分出網」變成預設 netavark bridge
# （10.88.0.0/16），容器的 DNS 要打 bridge gateway 的 aardvark-dns、
# 出網要過 FORWARD chain——兩條都被 ufw 的 default deny 擋死，
# go mod download 直接 "lookup proxy.golang.org: i/o timeout"）。
# --build-arg 的 http_proxy/https_proxy 是 predefined build arg，RUN 步驟
# 自動吃到、直接用 IP 打 squid（10.89.0.1:3128），容器內完全不需要 DNS；
# proxy.golang.org/sum.golang.org 要在 squid 白名單裡（見 squid.sh）。
# squid 是 full bump——build 容器（golang:alpine）本身不信任 squid 的
# CA，而 Dockerfile 是逐位元組複製、不能加 COPY，用 podman build 的
# -v 把 CA 掛進容器的 /etc/ssl/certs/（Go 在 Linux 會載入這個目錄裡的
# 全部憑證），不動 Dockerfile 一個位元組。FROM 的 image 拉取不受
# --network/-v 影響（那是 podman 自己在 host 側做的，走 mirror 改寫 +
# REGISTRY_AUTH_FILE）。
build_and_save_via_harbor() {
  local context_dir="$1"
  local image_ref="$2"
  local dest_tar="$3"
  REGISTRY_AUTH_FILE="$HARBOR_MIRROR_CREDENTIAL_PATH" podman build \
    --network ee-build-network \
    --build-arg http_proxy=http://10.89.0.1:3128 \
    --build-arg https_proxy=http://10.89.0.1:3128 \
    -v /etc/squid/ssl_cert/squidCA.crt:/etc/ssl/certs/squidCA.pem:ro \
    -t "$image_ref" "$context_dir"
  podman save -o "$dest_tar" "$image_ref"
  podman rmi "$image_ref"
}
