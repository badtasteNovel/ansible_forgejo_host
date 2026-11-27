#!/bin/bash
set -euo pipefail

# 處理 Harbor：本機裝一份，或接一個已經存在的外部 Harbor。INSTALL_HARBOR/
# HARBOR_URL/HARBOR_USERNAME/HARBOR_PASSWORD 這四個環境變數由 apply.sh 設好
# 才呼叫這支——這支不重新剖析表單 JSON，呼叫端已經做過這件事、也已經確認
# 欄位填好了。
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

harbor_install() {
  if [ "$INSTALL_HARBOR" = "true" ]; then
    echo "==> 開始在本機安裝 Harbor（ansible-navigator run harbor-install.yml）..."

    # /home/harbor、/home/caddy-proxy 兩個目錄已經在 apply.sh 裡集中建好了
    # （ansible-navigator.yml 的 volume-mounts 是共用設定，驗證的是清單裡
    # 全部的來源路徑，不只是這次用到的那一個），這裡不用再處理。

    # --extra-vars 把表單填的 harbor_hostname 傳進去——harbor-install.yml
    # 開頭會用這個值 render harbor.yml/harbor.caddy 這兩個樣板，裝機前已經
    # 不會再渲染這兩個檔案了（見 control-panel/debian/debian.yml 的說明），這個值
    # 只能從這裡傳進去，沒有別的管道。
    run_navigator "$HARBOR_PLAYBOOK" --extra-vars "harbor_hostname=$HARBOR_HOSTNAME"

    # HARBOR_HOSTNAME 是 bootstrap-services 表單問出來的，由 apply.sh 設成
    # 環境變數傳進來，這支不重新問、不重新算。
    harbor_registry="${HARBOR_HOSTNAME}:${CADDY_PROXY_HTTPS_PORT}"

    # 不要再手動補 robot$ 前綴——實機撞過 "invalid username/password"：
    # harbor-install.yml 寫進 robot-name 檔案的那個值，來自 Harbor API
    # 建立 robot 之後回傳的 .json.name，Harbor 自己（src/controller/
    # robot/controller.go：robot.Name = fmt.Sprintf("%s%s",
    # config.RobotPrefix(ctx), r.Name)，RobotNamePrefix 預設值就是
    # "robot$"）早就把這個前綴加上去了，檔案裡存的已經是完整的
    # "robot$mirror-puller"，不是裸名字 "mirror-puller"。這裡再手動加
    # 一次 robot\$，兩個前綴疊在一起變成 "robot$robot$mirror-puller"，
    # 帳號名稱整個是錯的，podman login 自然回報帳密錯誤（不是密碼真的
    # 錯，是使用者名稱就對不上任何存在的帳號）。
    harbor_username=$(cat "$HARBOR_SECRETS_DIR/robot-name")
    harbor_password=$(cat "$HARBOR_SECRETS_DIR/robot-secret")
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

  echo "==> podman login ${harbor_registry}..."
  mkdir -p "$(dirname "$HARBOR_MIRROR_CREDENTIAL_PATH")"
  printf '%s' "$harbor_password" | podman login --authfile "$HARBOR_MIRROR_CREDENTIAL_PATH" --username "$harbor_username" --password-stdin "$harbor_registry"
  # root-only，不開任何群組——這份函式本身的工作到這裡就結束了，不會自己
  # 去 pull 任何 image。之後任何服務要用這份憑證拉 image，是透過
  # config.sh 的 pull_and_save_via_harbor()（systemd-run + LoadCredential=），
  # 不是直接讀這個檔案，所以不需要、也不該開放給任何使用者的 UID 直接讀，
  # 見該函式自己的說明。
  chown root:root "$HARBOR_MIRROR_CREDENTIAL_PATH"
  chmod 600 "$HARBOR_MIRROR_CREDENTIAL_PATH"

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
