#!/bin/bash
set -euo pipefail

# 處理 Harbor：本機裝一份，或接一個已經存在的外部 Harbor。INSTALL_HARBOR/
# HARBOR_URL/HARBOR_USERNAME/HARBOR_PASSWORD/HARBOR_LOCAL_PROJECT_NAME 這五個
# 環境變數由 apply.sh 設好才呼叫這支——這支不重新剖析表單 JSON，呼叫端已經
# 做過這件事、也已經確認欄位填好了。
#
# apply.sh 是用 source（不是直接執行）讀這支，跟 source config.sh 同一個
# 道理：source 進去只是「定義」harbor_install/harbor_finalize 這兩個函式，
# 不會自己跑，要呼叫端自己明確呼叫才會真的執行——跟 config.sh 的慣例一致
# （source 永遠只是載入定義，不會有副作用）。
#
# 故意拆成兩個函式、不是原來的一個 harbor_setup：本機裝 Harbor 的情境下，
# 「trust CA + podman login」這兩步需要 caddy-proxy 已經真的在監聽、而且
# Caddy 自己用 tls internal 生成的本地 CA 已經存在——但 caddy-proxy 要等
# harbor_install 把 harbor.caddy 這個 site 設定渲染出來之後才會啟動（見
# caddy-proxy-install.yml），caddy-proxy 啟動這件事又是 apply.sh 自己呼叫
# caddy.sh 才會做的，不在這支檔案裡。所以正確順序是：harbor_install（裝
# Harbor 本身、渲染 site 設定）→ caddy.sh（啟動 caddy-proxy，這時候 CA
# 才會真的存在）→ harbor_finalize（trust CA、login、寫 mirror 設定）。
# 原本單一函式版本把這些全部塞在一起，在 caddy-proxy 還沒裝的時候就想
# podman login，實機撞過 "dial tcp: lookup ... no such host"——不是
# hostname 寫錯，是反代根本還沒起來，不管 hostname 對不對都連不上。
#
# harbor_install/harbor_finalize 裡設的 harbor_registry/harbor_username/
# harbor_password 這幾個變數，函式跑完之後直接留在呼叫端的變數空間裡
# （bash 函式預設跟呼叫端共用作用域，除非變數宣告成 local），不需要透過
# stdout 或任何檔案傳回去：沒有人在「接」這支腳本的輸出，所以底下隨便
# echo 到哪裡都沒關係，不會污染任何東西（跟子行程執行、靠 $(...) 接最後
# 一行輸出的做法不一樣，那種做法只要哪一行 echo 忘記送 stderr，就會把值
# 弄錯）。

# shellcheck source=/srv/ansible/config.sh
source /srv/ansible/config.sh

# 先宣告成空字串，純粹是給人看的文件（標示這兩個函式會設這幾個變數），
# 不影響行為——跟 apply.sh 開頭那行一樣，重複宣告不會衝突，函式裡沒加
# local 的賦值一定會蓋過這裡。
harbor_registry=""
harbor_username=""
harbor_password=""

# 這組臨時值只活在這支腳本/apply.sh 這一個行程的記憶體裡，從頭到尾不
# 落地任何檔案——harbor_install() 跑完之後直接留在 apply.sh 自己的變數
# 空間裡（跟 harbor_registry 同一個模式），讓 apply.sh 自己在 openbao.sh
# 跑完之後，直接拿這個值去跟 Harbor API 認證、换成 OpenBao 生成的正式值
# （見 apply.sh 「Harbor 帳密交給 OpenBao 管理」那一段的完整說明——這整段
# 故意不寫進任何 Ansible playbook，是跨 Harbor/OpenBao 兩個服務的事，不
# 屬於任何一個服務自己的安裝範疇）。只有「這次真的新產生了這個臨時值」
# 才會非空。
harbor_admin_bootstrap_password=""

# 獨立於 harbor_install() 的健康檢查——故意不跟「要不要重裝」那段判斷
# 塞在一起：apply.sh 重跑時，如果 $HARBOR_PLAYBOOK 已經不存在（上次已經
# 成功裝過），下面 harbor_install() 會整段跳過 run_navigator，但這不代表
# Harbor 現在這一刻真的是活的——萬一上次裝完之後 Harbor 自己掛了，這裡
# 還是要抓出來，不能因為「檔案不存在＝裝過」就直接放行。
#
# 故意不用 systemctl --user is-active harbor.service 這種方式查：那只能
# 證明 podman-compose 本身還在跑，查不出 Harbor 自己裡面的服務（core/
# registry/db）有沒有真的準備好能回應 API——跟 harbor-install.yml 裡
# 「等 Harbor API healthy」那個 task 同一個邏輯，直接重用它查的那個端點
# 跟判斷條件（retries 60、delay 5、status 要是 "healthy"），只是搬到這裡
# 用 plain curl 做，不透過 ansible-navigator/EE 容器——這支腳本本來就是
# 直接跑在 VM 自己身上，127.0.0.1 直接連得到，不需要為了查一個健康狀態
# 就拉起整套 EE 容器機制。
#
# 吃一個參數：$1 是 Harbor API 的 base URL（不含 /api/v2.0），本機裝的
# 情境傳 http://127.0.0.1:<port>（caddy-proxy 這個時間點可能還沒部署，
# 不能透過它連，只能直連 loopback——這點完全正確，但只對「本機裝」這個
# 分支成立）；外部既有 Harbor 的情境傳 https://<harbor_registry>，不是
# 寫死 127.0.0.1——這個專案實際的部署情況，接外部既有 Harbor 反而是比較
# 常見的分支，healthcheck 不能假設 Harbor 一定在本機，兩條分支都要驗證
# Harbor 真的 healthy，不是只有本機裝的那條有檢查、外部那條只靠「抓 CA
# 憑證這個 curl 沒噴錯」當替代品（getcert 這個端點不等於 Harbor 真的
# healthy，只代表這一個端點回應了，跟 /health 回報的 "healthy" 狀態是
# 兩件事）。外部分支呼叫這支之前已經先 update-ca-certificates 信任過對方
# 的 CA 了，這裡不用加 -k。
harbor_healthcheck() {
  local base_url="$1"
  local status attempt
  echo "==> 確認 Harbor API healthy（${base_url}/api/v2.0/health）..."
  for attempt in $(seq 1 60); do
    # 用 || true 接住失敗：set -o pipefail 開著，Harbor 還沒起來（或外部
    # Harbor 一時連不上）時 curl 連不上（exit 7）會讓整條管線回傳非 0，
    # assignment 這個敘述本身不在 if/while 的條件判斷裡，set -e 會在這一行
    # 直接中斷整支腳本，重試迴圈永遠進不去（實測過：bash -euo pipefail
    # 直接驗證連不上時整個腳本 exit code 7，不會往下執行）——加 || true
    # 讓這個敘述本身永遠成功，連不上時 status 就是空字串，跟下面 "healthy"
    # 比較自然是 false，照常進下一輪重試。
    status=$(curl -fsS "${base_url}/api/v2.0/health" 2>/dev/null | jq -r '.status // empty') || true
    if [ "$status" = "healthy" ]; then
      return 0
    fi
    sleep 5
  done
  echo "錯誤：Harbor API（${base_url}）在 60 次重試（5 秒一次）之後仍未回報 healthy" >&2
  exit 1
}

harbor_install() {
  if [ "$INSTALL_HARBOR" = "true" ]; then
    # /home/harbor、/home/caddy-proxy 兩個目錄已經在 apply.sh 裡集中建好了
    # （ansible-navigator.yml 的 volume-mounts 是共用設定，驗證的是清單裡
    # 全部的來源路徑，不只是這次用到的那一個），這裡不用再處理。

    # harbor_port 不宣告成 local——apply.sh 在 openbao.sh 跑完之後要用這個
    # 值組 Harbor API 的 base url（見 apply.sh「Harbor 帳密交給 OpenBao
    # 管理」那一段的說明），跟 harbor_registry/harbor_username/harbor_password
    # 同一個模式，留在呼叫端（apply.sh）的變數空間裡，不管 $HARBOR_PLAYBOOK
    # 存不存在都要算這個值，所以放在 if/else 外面。
    harbor_port=$(yq '.harbor_internal_http_port' /srv/ansible/var/harbor.yaml)

    if [ -f "$HARBOR_PLAYBOOK" ]; then
      echo "==> 開始在本機安裝 Harbor（ansible-navigator run harbor-install.yml）..."

      # 臨時 admin 密碼改成在這裡用 openssl 現場生成（取代原本 Ansible 的
      # lookup('ansible.builtin.password', ...)），用 --extra-vars 傳進
      # harbor-install.yml——這支 bash 自己生成、自己持有這個值，才能在
      # apply.sh 呼叫完 openbao.sh 之後直接拿去跟 Harbor API 認證、换成
      # OpenBao 生成的正式值，全程不落地任何檔案，見本檔案開頭跟
      # harbor_admin_bootstrap_password 宣告處的完整說明。只在「真的要
      # 重裝」這個分支生成——如果是下面 else 的跳過重裝分支，代表上一輪
      # 已經成功裝過，Harbor 真實的 admin 密碼早就不是這裡能現場生成的
      # 任何值了（已經被 apply.sh 换成正式值，或者還在等那一步完成），
      # 這裡沒有能力、也不應該再假設一個值。
      harbor_admin_bootstrap_password=$(openssl rand -base64 24)

      # --extra-vars 把表單填的 harbor_hostname + 上面生成的臨時 admin
      # 密碼傳進去——harbor-install.yml 開頭會用 harbor_hostname render
      # harbor.yml 這個樣板，裝機前已經不會再渲染這個檔案了（見
      # control-panel/debian/debian.yml 的說明），這兩個值只能從這裡傳
      # 進去，沒有別的管道。harbor.caddy 不在這支裡渲染，見下面統一呼叫
      # harbor-reverse-proxy.yml 那一段的說明。
      run_navigator "$HARBOR_PLAYBOOK" --extra-vars "harbor_hostname=$HARBOR_HOSTNAME" --extra-vars "harbor_admin_password=$harbor_admin_bootstrap_password"
    else
      # $HARBOR_PLAYBOOK 跑完成功時會自刪自己（見該檔案結尾的說明）——不
      # 存在，代表上一次 apply.sh 呼叫鏈已經成功裝過一次，不用再重裝一次。
      # apply.sh 本身的設計就是「失敗後直接重跑，不用重填表單」，如果這裡
      # 沒有這個判斷，重跑到這一步一定會因為 harbor.yml.j2/harbor.caddy.j2
      # 這兩個一次性樣板已經被刪掉而失敗——不管失敗的其實是後面的 caddy/
      # forgejo 哪一段，Harbor 自己早就裝好了。
      echo "==> $HARBOR_PLAYBOOK 已經不存在（上次已經成功裝過 Harbor），跳過重裝..."
    fi

    harbor_healthcheck "http://127.0.0.1:${harbor_port}"

    # HARBOR_HOSTNAME 是 bootstrap-services 表單問出來的，由 apply.sh 設成
    # 環境變數傳進來，這支不重新問、不重新算。
    harbor_registry="${HARBOR_HOSTNAME}:${CADDY_PROXY_HTTPS_PORT}"

    # 這裡的登入身份是 admin（bootstrap 臨時密碼），不是 mirror-puller——
    # 2026-12-11 重構：mirror-puller robot 的建立整段搬到 apply.sh 的
    # post-openbao 區段（secret 由 OpenBao 生成、出生就由 OpenBao 持有，
    # 不再有 /srv/harbor/secrets/ 底下的 robot-name/robot-secret 檔案），
    # 所以 harbor_finalize() 執行的這個時間點 mirror-puller 根本還不存在。
    # 這個 authfile 在 openbao.sh 之前唯一的消費者是 OpenBao 自己的 image
    # pull（pull_and_save_via_harbor），admin 本來就能拉任何 project，用
    # 已經在記憶體裡的 bootstrap 臨時密碼撐過這個視窗就夠——不需要為
    # mirror-puller 再發明一個平行的臨時值。apply.sh 之後呼叫的
    # harbor-secret-encode.yml 建完 pull robot 之後會用它的正式值收斂這份
    # authfile（admin 密碼在同一支 playbook 開頭也會被輪替成 OpenBao
    # 正式值，這份 admin 臨時登入反正即將失效）。
    #
    # 重跑情境（harbor_admin_bootstrap_password 是空的——Harbor 早就裝過，
    # harbor_install() 沒有生成新的臨時值）：跳過登入。authfile 上一輪
    # 已經被 harbor-secret-encode.yml 收斂成 pull robot 的正式值了，動它
    # 反而會弄壞。
    harbor_username="admin"
    harbor_password="$harbor_admin_bootstrap_password"
  else
    if [ -z "$HARBOR_URL" ] || [ -z "$HARBOR_USERNAME" ] || [ -z "$HARBOR_PASSWORD" ]; then
      echo "錯誤：外部 Harbor 的網址/帳密沒填完整" >&2
      exit 1
    fi
    harbor_registry="$HARBOR_URL"
    harbor_username="$HARBOR_USERNAME"
    harbor_password="$HARBOR_PASSWORD"

    # 外部 Harbor 用的是它自己那台機器的反代，跟這台 VM 自己的 caddy-proxy
    # 完全無關，不需要等任何東西啟動，裝機過程中這個時間點抓、信任都沒問題。
    echo "==> 抓外部 Harbor 的 CA 憑證並信任它（第一次抓的當下系統還不認得對方的 CA，本來就沒辦法驗證，用 -k 是先有雞還是先有蛋的必要例外）..."
    curl -ksS "https://${harbor_registry}/api/v2.0/systeminfo/getcert" -o "$EXTERNAL_CA_TRUST_PATH"
    update-ca-certificates

    # CA 信任之後才驗證——這支外部 Harbor 不是本機裝的，沒有
    # harbor-install.yml 那套「渲染完就自刪」的裝機流程，上面抓 CA 那個
    # curl 成功只代表這一個端點回應了，不代表 Harbor 真的 healthy（跟
    # /health 回報的 "healthy" 狀態是兩件事），一樣要用同一套
    # harbor_healthcheck() 驗證，不能因為是外部服務就跳過。
    harbor_healthcheck "https://${harbor_registry}"
  fi

  # harbor_registry 到這裡已經確定（本機裝或外部既有，兩條分支都設好
  # 了）——持久化成一份獨立檔案，不是只留在這個函式呼叫鏈的變數空間裡：
  # k3s-install.yml 是完全獨立的另一個行程（操作者另外手動跑
  # k3s-install.sh，不在 apply.sh 這條鏈裡），沒有任何管道拿得到這個 bash
  # 變數。DNS/harbor_hostname 的 /etc/hosts 項目不是這個問題的答案——那
  # 只解決「這個字串連不連得到」，答案不了「這個字串本身是什麼」，見
  # config.sh 裡 HARBOR_REGISTRY_LOCATION_PATH 自己的完整說明。不是密碼，
  # root:root 0644 即可。
  printf '%s' "$harbor_registry" >"$HARBOR_REGISTRY_LOCATION_PATH"
  chown root:root "$HARBOR_REGISTRY_LOCATION_PATH"
  chmod 644 "$HARBOR_REGISTRY_LOCATION_PATH"

  # 渲染 harbor.caddy——不管上面走哪個分支都要做，所以放在 if/else 外面、
  # 兩邊共用，不是各自分支裡各寫一次。原本只有 install_harbor=true 這條
  # 路徑會做（藏在 harbor-install.yml 自己的 task 裡，裝機前本來渲染不到，
  # 只能等這支執行期才真正渲染），現在使用者質疑「caddy-proxy 完全不知道
  # 也不會反代外部 Harbor」之後，false 分支也要補一份等價的 site 設定，兩
  # 邊因此抽成一支共用的獨立 playbook（harbor-reverse-proxy.yml，不是
  # include_tasks——harbor-install.yml 本身只有 true 分支會執行，見該檔案
  # 開頭的完整說明），這裡統一呼叫。
  #
  # 故意在 harbor_install() 裡呼叫、不是放到 harbor_finalize()：這時候
  # caddy.sh 還沒跑，caddy-proxy 根本還沒啟動，Caddy 第一次啟動時會自己
  # import sites.d 裡所有 *.caddy，兩個分支都不需要之後再手動重啟
  # caddy-proxy——harbor_registry 在上面兩個分支都已經算好了，這裡呼叫
  # 不需要等到 harbor_finalize() 才有值可用。
  #
  # 用 harbor.caddy.j2 還存不存在判斷要不要再呼叫一次——跟 $HARBOR_PLAYBOOK
  # 同一個等冪性模式：這支 playbook 自己渲染完會把 .j2 刪掉，不存在代表
  # 上一輪已經成功渲染過，不用重渲染一次。
  if [ -f /srv/caddy/sites.d/harbor.caddy.j2 ]; then
    echo "==> 渲染 harbor.caddy（ansible-navigator run harbor-reverse-proxy.yml）..."
    if [ "$INSTALL_HARBOR" = "true" ]; then
      run_navigator /srv/ansible/playbook/harbor-reverse-proxy.yml --extra-vars "install_harbor=true harbor_hostname=$HARBOR_HOSTNAME"
    else
      run_navigator /srv/ansible/playbook/harbor-reverse-proxy.yml --extra-vars "install_harbor=false harbor_hostname=$HARBOR_HOSTNAME harbor_registry=$harbor_registry"
    fi
  else
    echo "==> harbor.caddy.j2 已經不存在（上次已經成功渲染過 harbor.caddy），跳過重渲染..."
  fi
}

# caddy-proxy 的 image 也走 Harbor 拉——2026-12-11 使用者點出這個「例外」
# 其實不成立：原本的理由是「pull-through cache 的 TLS 前端就是 caddy-proxy
# 自己，不能透過還不存在的自己拉自己」，但那只對「經過 TLS 前端」成立——
# 這個函式執行的時間點（apply.sh 在 harbor_install 之後、caddy.sh 之前
# 呼叫）：本機分支 Harbor 的 nginx 已經在 127.0.0.1:${harbor_port} 用明文
# HTTP 服務（healthcheck 剛過），admin bootstrap 密碼就在記憶體裡；外部
# 分支 https 可達、CA 已信任、runtime.env 憑證在手——兩個分支都能直接向
# Harbor 拉，完全不需要 TLS 前端。拉下來 retag 成 caddy_proxy_image、存
# tar，caddy-proxy-install.yml 只 podman load（跟其他服務同一個待遇）。
#
# 不用 pull_and_save_via_harbor()——那個走 authfile（mirror-puller），這個
# 時間點 authfile 根本還沒寫（harbor_finalize 都還沒跑），而且本機分支要
# 打的是明文 loopback 埠（--tls-verify=false），不是 mirror 改寫路徑。
#
# 重跑窄窗口：tar 已存在直接跳過（上一輪拉好的）。tar 不存在但 admin
# bootstrap 密碼是空的（Harbor 早裝過、這一步卻沒做完就中斷過）——這個
# 窄窗口沒有任何可用憑證（OpenBao 這個時間點還沒裝，mirror-puller 還不
# 存在），退回直連上游拉一次並印警告，不讓整條 bootstrap 卡死在一個
# 罕見的重跑路徑上。
harbor_pull_caddy_image() {
  local dest_tar=/srv/podman-svc/images/caddy-proxy.tar
  local image mirror_project mirror_path src
  image=$(yq '.caddy_proxy_image' /srv/ansible/var/images.yaml)

  if [ -f "$dest_tar" ]; then
    echo "==> ${dest_tar} 已存在（上一輪拉好的），跳過重拉 caddy-proxy image..."
    return 0
  fi

  # caddy_proxy_image 是 docker.io 上游（var/images.yaml），對應的
  # proxy-cache project 從 proxy_map.json 查，不寫死——跟
  # harbor_finalize() 寫 mirror 設定讀同一份對照。
  mirror_project=$(jq -r '.[] | select(.registry_host == "docker.io") | .project' "$PROXY_MAP_PATH")
  mirror_path="${image#docker.io/}"

  # 全部改用 skopeo copy 直接落地成 docker-archive（2026-12-14，實機撞到
  # podman pull 版本炸掉之後重寫）：`docker-archive:<路徑>:<參照>` 一步
  # 存成帶正式 image 名的 tar，podman load 回來就是 caddy_proxy_image，
  # 不經過 root 的 containers-storage、也不用 tag/rmi 的清理動作。
  #
  # **本機分支不能用 podman pull --tls-verify=false 直接拉——實機撞過**：
  # --tls-verify=false 只放行 registry 本體講明文 HTTP，但 Harbor 的
  # token 認證挑戰（WWW-Authenticate）裡宣告的 realm scheme 是跟著
  # harbor.yml 的 external_url（https://<hostname>:443）釘死成 https 的
  # ——host 跟著請求的 Host 走（所以是 127.0.0.1:<port>），client 乖乖
  # 用 HTTPS 去打一個只講 HTTP 的埠，直接噴 "server gave HTTP response
  # to HTTPS client"。那個 token 端點本身在明文埠上是活的（錯誤訊息
  # 本身就是證據：伺服器用 HTTP 回了），問題純粹是 client 盲目跟隨
  # 挑戰宣告的 scheme。解法：自己用 HTTP 把 token 要下來（basic auth =
  # admin + bootstrap 密碼），用 skopeo 的 --src-registry-token 直接
  # 塞進去，完全跳過 client 的 realm 解析。service=harbor-registry、
  # scope 的格式都取自實際錯誤訊息裡 Harbor 自己組出來的 query string，
  # 不是猜的。改 external_url 來遷就這條路是不可行的——那會弄壞所有
  # 真正走 caddy-proxy https 的 client 的 token 流程。
  if [ "$INSTALL_HARBOR" = "true" ]; then
    if [ -z "$harbor_admin_bootstrap_password" ]; then
      echo "⚠️  警告：重跑窄窗口（Harbor 早裝過、caddy image tar 卻不存在）——這個時間點沒有任何可用的 Harbor 憑證（OpenBao 還沒裝），caddy-proxy image 這一次退回直連上游拉取" >&2
      skopeo copy "docker://${image}" "docker-archive:${dest_tar}:${image}"
    else
      local repo token
      repo="${mirror_project}/${mirror_path%%:*}"
      echo "==> 向本機 Harbor 的明文 loopback 埠要 pull token（admin bootstrap 憑證，HTTP 直打 token 端點）..."
      token=$(curl -fsS -u "admin:${harbor_admin_bootstrap_password}" -G "http://127.0.0.1:${harbor_port}/service/token" \
        --data-urlencode "service=harbor-registry" \
        --data-urlencode "scope=repository:${repo}:pull" | jq -r '.token')
      echo "==> 透過本機 Harbor 拉 caddy-proxy image（127.0.0.1:${harbor_port}/${mirror_project}/${mirror_path}）..."
      skopeo copy --src-tls-verify=false --src-registry-token "$token" \
        "docker://127.0.0.1:${harbor_port}/${mirror_project}/${mirror_path}" \
        "docker-archive:${dest_tar}:${image}"
    fi
  else
    # 外部 Harbor：真實的 https、CA 已信任、realm 指向它自己真實可達的
    # 端點，正常的 token 流程就能走，不需要手動要 token。
    echo "==> 透過外部 Harbor 拉 caddy-proxy image（${harbor_registry}/${mirror_project}/${mirror_path}）..."
    skopeo copy --src-creds "${HARBOR_USERNAME}:${HARBOR_PASSWORD}" \
      "docker://${harbor_registry}/${mirror_project}/${mirror_path}" \
      "docker-archive:${dest_tar}:${image}"
  fi
}

harbor_finalize() {
  if [ "$INSTALL_HARBOR" = "true" ]; then
    # 要等這裡才能信任本機 Harbor 的 CA——caddy-proxy 這時候（apply.sh 已經
    # 呼叫過 caddy.sh）已經真的在跑，Caddy 自己用 tls internal 生成的本地
    # CA 才真正存在，見 LOCAL_HARBOR_CA_PATH 的說明。外部 Harbor 的 CA 已經
    # 在 harbor_install 裡抓過、信任過了，這裡不用重複。
    cp "$LOCAL_HARBOR_CA_PATH" "$LOCAL_CA_TRUST_PATH"
    update-ca-certificates
  fi

  # 外部 Harbor 的情境（install_harbor=false）原本在這裡用 heredoc 補一份
  # 等價的 Caddy site 設定——已經搬到 harbor_install() 裡統一呼叫
  # harbor-reverse-proxy.yml 處理（caddy.sh 跑之前就渲染好，不需要在這裡
  # 事後重啟 caddy-proxy），見該函式自己的說明，這裡不用再做任何事。

  # harbor_password 空字串 = 重跑情境（本機裝分支、Harbor 早就裝過，
  # harbor_install() 沒有生成新的 admin 臨時密碼）——跳過登入，authfile
  # 上一輪已經被 harbor-secret-encode.yml 收斂成 pull robot 的正式值，
  # 動它反而會弄壞。
  # 外部 Harbor 分支的 harbor_password 一律非空（runtime.env 的常設值），
  # 永遠會走到登入。
  if [ -n "$harbor_password" ]; then
    echo "==> podman login ${harbor_registry}（身份：${harbor_username}——兩個分支都是 admin 等級的過渡登入，只為了撐過 openbao.sh 自己的 image pull，harbor-secret-encode.yml 之後會把 authfile 收斂成 pull-only robot 的正式值）..."
    mkdir -p "$(dirname "$HARBOR_MIRROR_CREDENTIAL_PATH")"
    printf '%s' "$harbor_password" | podman login --authfile "$HARBOR_MIRROR_CREDENTIAL_PATH" --username "$harbor_username" --password-stdin "$harbor_registry"
    # root-only，不開任何群組——這份函式本身的工作到這裡就結束了，不會自己
    # 去 pull 任何 image。之後任何服務要用這份憑證拉 image，是透過
    # config.sh 的 pull_and_save_via_harbor()（systemd-run + LoadCredential=），
    # 不是直接讀這個檔案，所以不需要、也不該開放給任何使用者的 UID 直接讀，
    # 見該函式自己的說明。
    chown root:root "$HARBOR_MIRROR_CREDENTIAL_PATH"
    chmod 600 "$HARBOR_MIRROR_CREDENTIAL_PATH"
  else
    echo "==> 跳過 podman login（重跑情境：admin 臨時密碼不存在，authfile 已經是上一輪 harbor-secret-encode.yml 收斂好的 pull robot 正式值）..."
  fi

  # 把 proxy_map.json 的每一條上游對照，寫成 registries.conf.d 的 mirror 設定
  # ——寫完之後，任何 rootless 使用者 podman pull docker.io/... 之類的指令，
  # podman 自己會先試這裡設定的 mirror，有快取就不用再打上游。這是系統層級
  # 的設定，對所有使用者一視同仁，不管連的是本機裝的 Harbor 還是外部既有
  # 的，project 命名假設一致。
  echo "==> 已確認登入 ${harbor_registry}，寫 registries.conf.d mirror 設定..."
  mkdir -p "$(dirname "$MIRROR_CONF_PATH")"
  {
    echo "# 由 harbor.sh 自動產生，對應 $PROXY_MAP_PATH"
    jq -c '.[]' "$PROXY_MAP_PATH" | while read -r entry; do
      registry_host=$(jq -r '.registry_host' <<<"$entry")
      project=$(jq -r '.project' <<<"$entry")
      printf '[[registry]]\nlocation = "%s"\n\n[[registry.mirror]]\n  location = "%s/%s"\n\n' \
        "$registry_host" "$harbor_registry" "$project"
    done
  } >"$MIRROR_CONF_PATH"

  # harbor_finalize() 的工作到這裡就結束——只負責把憑證（上面的 podman
  # login）跟 registries.conf.d mirror 設定準備好，完全不會自己去 pull
  # 任何服務的 image。forgejo-install.yml 之後要用的 image，是 forgejo.sh
  # 自己呼叫 config.sh 的 pull_and_save_via_harbor() 去拉的，跟這支函式
  # 的執行時間點脫鉤——這個函式執行完之後，任何服務隨時都可以呼叫任意
  # 多次，不限定要在這次呼叫鏈裡面做完，見 pull_and_save_via_harbor()
  # 自己的說明。

  # 不 echo 任何東西出去——harbor_registry 這個變數就是這個函式要「回傳」的
  # 結果，呼叫端（apply.sh）呼叫完 harbor_finalize 之後，自己的作用域裡就
  # 直接看得到它。
}
