#!/bin/bash
set -euo pipefail

# 放在 /srv/scripts/openbao/（OpenBao 管理工具的領域資料夾，encode/、
# decode/、k3s/ 的同一層）——原本叫 jobs/openbao/issue-k3s-token.sh，
# 2026-12-14 改名 show-ci-token.sh 搬到這裡：舊名的「k3s token」太容易跟
# k3s cluster token（openbao/k3s/ 那組，agent 加入 cluster 用的）混淆，
# 這支發的其實是「k3s 端 CI（argo-ci 的 buildctl 之類）讀 Harbor 憑證用
# 的 OpenBao 存取 token」，兩回事。名字用 show（對操作者而言是「給我一個
# 能用的 token 看」），但實作上每次執行都核發全新的一個、不是讀回既有值
# ——理由見下面「每次執行都會核發一個全新的 token」那段；k3s 端對這個
# token 也沒有任何 rotate 權限，到期/遺失一律回這台 VM 重跑這支。
#
# 背景：k3s cluster 之後會是 wg-cluster（網段是 build 表單填的）的 WireGuard
# peer（跟現在 Windows/WSL2 加入的方式一樣，見 playbook/windows/
# add-peer.yml），加入之後它自己的 CI pipeline（argo-ci 的 buildctl 之類）
# 需要讀 OpenBao 裡的一些 secret（目前已知的是 secret/harbor/local-robot
# 這組 Harbor push 憑證——ci-daemon-install.yml 已經先把這組憑證向 OpenBao
# 要過一次、存成自己的 podman secret，但 buildctl client 本身目前是自己
# 帶認證資訊，不是透過常駐的 buildkitd daemon 處理登入，所以 k3s 那邊
# 還是需要自己有辦法拿到這組憑證，見 ci-daemon-install.yml 自己的說明）。
#
# OpenBao 的 API 現在透過 caddy-proxy 多開了一個獨立埠對 wg-cluster 開放
# （caddy_proxy_openbao_port，見 var/caddy-proxy.yaml 的完整說明、
# sites.d/openbao.caddy.j2）——但光連得到這個埠不代表有權限做任何事，
# 這支腳本負責發一個**範圍受限**的 token 給 k3s 用，不是把 root_token
# 原封不動交出去（root_token 擁有這台 VM 所有服務的完整讀寫權限，k3s 只
# 需要讀 Harbor 這一組憑證，權限範圍差了一整個量級，交出 root_token 等於
# 把整個 OpenBao 的信任邊界都讓給 k3s）。
#
# 設計參考 /var/projects/lg-laravel 的 scripts/tasks/openbao.yaml——那份
# 檔案裡「cluster 內部的 agent 自己對 OpenBao 認證、換一個縮限 token」的
# seed-agent task，用的是 Kubernetes auth method（agent 拿自己 SA 的 JWT
# 去換 token，不需要人手動複製貼上任何密碼），比這裡的設計更進一步、也
# 更複雜——需要 OpenBao 能回頭呼叫 k3s API server 的 TokenReview 端點
# （auth/kubernetes/config 的 kubernetes_host）。這裡刻意先選簡單版本：
# 一次性手動核發一個固定 token，操作者自己把它貼進 k3s（例如存成一個
# Kubernetes Secret）——跟這個專案一路「不自己架一個額外的常駐 process
# 管身份/rotate」的立場一致（var/ci-daemon.yaml 開頭記的那次否決就是
# 同一個理由）。如果之後 k3s 真的常態運作、手動重新核發變成麻煩事，
# 再考慮往 Kubernetes auth method 那個方向補齊——不是做不到，是現在還
# 沒有真正的 k3s cluster 可以驗證這條路，先用最簡單的版本。
#
# 每次執行都會核發一個**全新**的 token（不是像 encode.sh 那樣查到既有值
# 就直接回傳）——這是故意的：這支腳本對應的是「k3s 要加入/重新加入」這個
# 事件本身，跟 add-peer.yml 每次呼叫都生一把全新的 WireGuard 身份是同一種
# 語意，不是「註冊一次、之後永遠讀同一個值」的 encode.sh 模式。重新執行
# 不會撤銷舊 token（跟 add-peer.yml 要求使用者自己先 wg set ... remove
# 舊 peer 不一樣，這裡沒有自動撤銷邏輯）——如果舊 token 不要了，到 OpenBao
# 自己清掉（見 decode.sh 旁邊，目前還沒有專門撤銷 token 的腳本）。
#
# policy 本身是冪等建立（存在就不重寫）——跟 encode.sh「已存在的值不覆寫」
# 同一個理由：這個 policy 的內容是固定的（讀 harbor/local-robot 這一組），
# 不需要每次呼叫都重新 PUT 一次。
#
# TTL：目前寫死 8760h（1 年）——**沒有實機驗證過 OpenBao 這個版本的
# sys/mounts/token 預設 max_lease_ttl 上限是多少**，如果系統預設上限比
# 這個值短（常見預設是 768h/32 天），OpenBao 會把這裡要求的 TTL 悄悄砍到
# 系統上限，不會報錯，核發出來的 token 實際有效期會比這裡印出來的訊息
# 短。之後真的拿實機測過再確認／調整（例如在 openbao-install.yml 裡用
# sys/mounts/token/tune 把 max_lease_ttl 明確調高）。不管实际多長，這個
# 專案沒有自動 renew/rotate 的常駐程式——token 過期後，k3s 那邊重新呼叫
# 這支腳本核發一個新的即可，跟 Harbor/ci-daemon 其他憑證「過期/需要時人
# 手動處理，不自動化」的待遇一致。
#
# 用法：sudo /srv/scripts/openbao/show-ci-token.sh

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 sudo 執行這支程式（例如：sudo /srv/scripts/openbao/show-ci-token.sh）" >&2
  exit 1
fi

# 連線常數（BAO_ADDR/root_token 讀法/sealed 自動 unseal）統一用
# decode/config.sh 那份，不自己再寫一份——原本這裡自己讀 init.json、
# 自己寫死 BAO_ADDR，搬進 openbao/ 之後跟其他腳本共用同一個來源。
source "$(dirname "${BASH_SOURCE[0]}")/decode/config.sh"
ROOT_TOKEN=$(openbao_root_token)
POLICY_NAME="k3s-ci-reader"

# 冪等建立 policy——用 GET 先查存不存在（200=存在，404=不存在），跟
# encode.sh「先查再決定要不要生成」同一個模式，不是每次都 PUT 覆寫一次。
policy_check_status=$(curl -s -o /dev/null -w '%{http_code}' \
  -H "X-Vault-Token: ${ROOT_TOKEN}" \
  "${BAO_ADDR}/v1/sys/policies/acl/${POLICY_NAME}")

if [ "$policy_check_status" != "200" ]; then
  echo "建立 ${POLICY_NAME} policy（唯讀 secret/data/harbor/local-robot）..." >&2
  # policy 內容用「加引號的 heredoc」（<<'POLICY_HCL'）存進變數——HCL 語法
  # 本身的雙引號不會被 bash 的引號規則解析，不用額外跳脫，跟 lg-laravel
  # 的 openbao.yaml 寫 policy HCL 同一個手法。
  policy_hcl=$(cat <<'POLICY_HCL'
path "secret/data/harbor/local-robot" {
  capabilities = ["read"]
}
path "secret/metadata/harbor/local-robot" {
  capabilities = ["read"]
}
POLICY_HCL
)
  curl -fsS -H "X-Vault-Token: ${ROOT_TOKEN}" -X PUT \
    -d "$(jq -n --arg p "$policy_hcl" '{policy: $p}')" \
    "${BAO_ADDR}/v1/sys/policies/acl/${POLICY_NAME}" >/dev/null
else
  echo "${POLICY_NAME} policy 已存在，沿用" >&2
fi

# 核發一個全新的 token（不是查既有值）——見本檔案開頭「每次執行都會核發
# 一個全新的 token」的說明。no_default_policy=true：不帶 OpenBao 預設的
# default policy（那個 policy 開放一些跟這裡用途無關的自助操作，例如改
# 自己密碼），只給 k3s-ci-reader 這一個 policy，範圍盡量窄。
token_response=$(curl -fsS -H "X-Vault-Token: ${ROOT_TOKEN}" -X POST \
  -d "$(jq -n --arg policy "$POLICY_NAME" '{policies: [$policy], no_default_policy: true, ttl: "8760h", display_name: "k3s-ci-reader"}')" \
  "${BAO_ADDR}/v1/auth/token/create")

k3s_token=$(echo "$token_response" | jq -r '.auth.client_token')
actual_ttl=$(echo "$token_response" | jq -r '.auth.lease_duration')

if [ -z "$k3s_token" ] || [ "$k3s_token" = "null" ]; then
  echo "錯誤：核發 token 失敗，OpenBao 原始回應：" >&2
  echo "$token_response" >&2
  exit 1
fi

echo ""
echo "=== k3s 用的 OpenBao token（只印這一次，不會存檔，請現在複製走） ==="
echo "連線位址：https://<這台 VM 的 wg-cluster 位址>:8445（k3s 加入 wg-cluster 後才摸得到，見 firewall.sh.j2）"
echo "CA 憑證：/srv/caddy/data/pki/authorities/local/root.crt（跟 buildctl 連 ci-daemon 用的是同一張，k3s 那端要先信任這張才能跟這個埠談 TLS）"
echo "權限範圍：只能讀 secret/harbor/local-robot（${POLICY_NAME} policy）"
echo "實際 TTL：${actual_ttl} 秒（如果跟上面要求的 8760h 不一致，代表被 OpenBao 系統上限砍過，見本腳本開頭的說明）"
echo "Token：${k3s_token}"
echo "讀取方式（k3s 那端）：curl --cacert <上面那張 CA> -H \"X-Vault-Token: <上面的 token>\" https://<wg-cluster 位址>:8445/v1/secret/data/harbor/local-robot"
