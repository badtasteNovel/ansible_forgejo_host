#!/bin/bash
set -euo pipefail

# 把 OpenBao 裡的 k3s cluster token 換成一把全新的隨機值——這是
# encode/openbao.sh 刻意不做的事（那支的語意是「存在就不覆寫」，理由見
# 該檔案開頭），所以輪替需要自己這一支。只有 OpenBao 這一側會換；換完
# k3s 本體不會自動跟上，見最後印出的提醒。
#
# 用法：sudo -u openbao /srv/scripts/openbao/k3s/rotate-token.sh
#
# ⚠️ 換完之後：
#   - k3s server 的設定（{{ k3s_config_dir }}/config.yaml.d/，
#     k3s-install.yml 渲染的）還抱著舊值——要重跑
#     ~/bootstrap/k3s-install.sh 重新渲染並重啟 k3s，新值才真的生效。
#   - 已經加入的 agent 用舊 token 建立的身份不受影響（cluster token 只在
#     加入那一刻驗證），但**之後**要加入/重新加入的 agent 都要拿新值。
#   - 跟 show-ci-token.sh 一樣沒有自動撤銷/回滾——這個專案的立場是外部
#     系統的邊界手動處理（CLAUDE.md「manual boundary for external
#     systems」），不架常駐的 rotate 機制。

# 身份檢查要在 source decode/config.sh **之前**——那份檔案一被 source 就
# 會讀 init.json 做 sealed 檢查，身份不對會先炸一個 permission denied，
# 而不是下面這行友善訊息。
caller_user=$(id -un)
if [ "$caller_user" != "openbao" ] && [ "$caller_user" != "root" ]; then
  echo "錯誤：請用 sudo -u openbao 執行這支程式" >&2
  exit 1
fi

script_dir="$(dirname "${BASH_SOURCE[0]}")"
source "${script_dir}/config.sh"
# 連線常數（BAO_ADDR/root_token 讀法/sealed 自動 unseal）統一用
# decode/config.sh 那份，不自己再寫一份。
source "${script_dir}/../decode/config.sh"

root_token=$(openbao_root_token)

# 生成手法跟 encode/openbao.sh 一致——不能寫成 `tr ... | head -c 32`
# （head 提早關閉讀取端 → tr 吃 SIGPIPE → pipefail 把整支腳本炸掉，
# encode.sh 在 range VM 上實測踩過），用 process substitution 繞開。
new_token=$(head -c 32 < <(tr -dc 'A-Za-z0-9' </dev/urandom))

# KV v2 的 POST 本來就是「寫一個新版本」，直接覆寫即可；舊值還留在
# version history 裡（這是 OpenBao KV v2 的行為，不是這支腳本特別保留）。
curl -fsS -H "X-Vault-Token: ${root_token}" -X POST \
  -d "$(jq -n --arg t "$new_token" '{data: {token: $t}}')" \
  "${BAO_ADDR}/v1/secret/data/${K3S_CLUSTER_TOKEN_KV}" >/dev/null

# 輸出格式跟 generate-token.sh（= encode.sh）一致：單行 JSON。
jq -cn --arg t "$new_token" '{token: $t}'

echo "" >&2
echo "=== k3s cluster token 已在 OpenBao 換新（secret/${K3S_CLUSTER_TOKEN_KV}） ===" >&2
echo "k3s 本體還在用舊值：重跑 ~/bootstrap/k3s-install.sh 重新渲染設定並重啟 k3s。" >&2
echo "之後要加入的 agent 一律改用新值（sudo -u openbao $(dirname "${BASH_SOURCE[0]}")/show-token.sh 查）。" >&2
