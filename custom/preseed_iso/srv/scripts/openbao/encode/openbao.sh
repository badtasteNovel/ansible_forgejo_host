#!/bin/bash
set -euo pipefail

# 通用的「向 OpenBao 要一組帳密，沒有就現場生成、有就直接回傳既有值」
# 腳本——forgejo-install.yml/rustfs-install.yml/ci-daemon-install.yml 各自
# 執行期透過 delegate_to: ansible_runner_host 呼叫這支（`sudo -u
# {{ openbao_user }}` 執行，不是 sudo 預設切到 root），不是由
# openbao-install.yml 一次把每個服務以後會用到的密碼都預先生好。切到
# openbao 身份、不是 root——ansible-runner 本來就已經有
# `ALL=(%podman-svc) NOPASSWD: ALL` 這條既有授權（openbao 這個使用者也是
# podman-svc 群組成員，跟 harbor/caddy-proxy 一樣），不需要再為這支腳本
# 另開一條窄範圍 root 授權；/srv/openbao/secrets/init.json 也配合改成
# openbao:openbao 擁有（見 openbao-install.yml 寫這個檔案那個 task 的
# 說明），openbao 身份本來就讀得到，不需要 root。
#
# 這樣分開的理由：openbao-install.yml 只負責「把 OpenBao 架起來」這件事
# 本身（init/unseal/啟用 KV），不應該連帶知道「forgejo 需要 admin
# 帳密」「rustfs 需要 access/secret key」這種屬於*別的服務*的知識——每多
# 一個新服務要用 OpenBao 存密碼，只要新服務自己呼叫這支腳本就好，不用
# 回頭改 openbao-install.yml。openbao-install.yml 現在唯一還留著的「幫
# 別人生密碼」邏輯是 Harbor 的 admin/local-robot 交接（見該檔案開頭的
# 說明）——那是因為 Harbor 已經有一組臨時值在跑、需要「交接」而不是單純
# 「生一組全新的」，跟這支腳本處理的情況本質不同，不適用同一套機制。
#
# 冪等（idempotent）——同一個 KV 路徑第二次呼叫不會覆蓋、不會重新生成：
# 已經存在的帳密代表某個服務已經在用這組值（Forgejo 真的建了這個 admin
# 帳號、RustFS 容器真的用這組 key 啟動過），事後再換一組新的，服務本身
# 不會跟著變，只會讓 OpenBao 裡的值跟服務實際在用的值兜不起來。
#
# 用法：encode.sh <category>/<key> field=value_or_literal [field=... ...]
# ——value 填字面上的 "generate" 代表「這個欄位要現場生成一組隨機值」，
# 不是這個字面字串本身當密碼用；其他字串原封不動當成這個欄位的值（例如
# forgejo 的 username 固定是 administrator，不需要生成）。
#
# 範例：
#   sudo -u openbao /srv/scripts/openbao/encode/openbao.sh forgejo/admin username=administrator password=generate
#   sudo -u openbao /srv/scripts/openbao/encode/openbao.sh rustfs/root access_key=generate secret_key=generate
#
# **引號/特殊字元安全在這裡不是這支腳本內部的問題**：下面迴圈用
# `jq --arg f "$field" --arg v "$value"` 組 JSON，只要 $value 真的是
# 「一個完整的 argv 元素」（不管內容是什麼字元），jq --arg 本身就會正確
# JSON-encode，跟內容有沒有引號/$/反引號無關。真正需要小心的是**呼叫端
# 怎麼把每個 field=value 組成這行指令**——例如把一份 .env 逐行轉成
# `KEY=value` 參數餵給這支腳本時，每一段都要整段用單引號包住、值內部的
# 單引號自己再轉成 '\''（標準 POSIX 寫法），不能直接把原始字串接進指令
# 字串裡，否則值裡的引號/$ 會被 shell 重新解析一次。這是呼叫端（例如
# 以後真的要處理一份外部 .env 檔案時）的責任，不是這支腳本要解決的事。

# 不再要求一定是 root（UID 0）——init.json 現在是 openbao:openbao 擁有，
# 正常呼叫方式是 `sudo -u openbao`，這裡用使用者名稱而不是 UID 判斷
# （openbao 的 UID 是 useradd --system 動態分配出來的，不是固定數字）；
# root 自己（例如人手動除錯）一樣讀得到 init.json，所以也放行。
caller_user=$(id -un)
if [ "$caller_user" != "openbao" ] && [ "$caller_user" != "root" ]; then
  echo "錯誤：請用 sudo -u openbao 執行這支程式" >&2
  exit 1
fi

if [ "$#" -lt 2 ]; then
  echo "用法：encode.sh <category>/<key> field=value_or_literal [field=... ...]" >&2
  exit 1
fi

kv_path="$1"
shift

# 連線常數（BAO_ADDR/root_token 讀法/sealed 自動 unseal）統一用
# decode/config.sh——這支原本自己寫死 ROOT_TOKEN/BAO_ADDR，是整個
# openbao/ 家族裡唯一沒接上自動 unseal 的漏網之魚：OpenBao container
# 一重啟就回到 sealed，任何 KV API 一律 503，下面的存在性檢查又被
# || true 吞掉，最後在 POST 那步才爆一個無脈絡的 curl (22)（real bug：
# 任何服務呼叫這支腳本時，如果 OpenBao 剛好是 sealed 狀態就會踩到）。
# source 要放在上面的身份檢查之後——decode/config.sh 一被 source 就會
# 立刻打 API（見該檔案自己的說明），應該等呼叫者身份確認過了才觸發。
source "$(dirname "${BASH_SOURCE[0]}")/../decode/config.sh"
ROOT_TOKEN=$(openbao_root_token)

# 先查這個路徑是不是已經有值——有的話直接印出既有資料、不生成、不覆寫。
# curl -fsS 在 404（路徑不存在）時會直接失敗（非 0 exit），用 || true 接住，
# existing 留空字串，往下走「生成新值」那條路。
existing=$(curl -fsS -H "X-Vault-Token: ${ROOT_TOKEN}" "${BAO_ADDR}/v1/secret/data/${kv_path}" 2>/dev/null) || true
if [ -n "$existing" ]; then
  echo "$existing" | jq -c '.data.data'
  exit 0
fi

# 組 JSON body：欄位值是 "generate" 的現場生成一組隨機字串（32 字元，
# 大小寫字母+數字），其他欄位原封不動當字面值用。
body='{}'
for pair in "$@"; do
  field="${pair%%=*}"
  value="${pair#*=}"
  if [ "$value" = "generate" ]; then
    # 不能寫成 `tr ... | head -c 32`——head 拿到 32 bytes 就提早關閉讀取端，
    # 還在寫的 tr 因此收到 SIGPIPE（exit 141），本檔開頭 set -euo pipefail
    # 的 pipefail 會把這個 141 當成整條管線的退出碼，-e 立刻中止整支腳本。
    # 改用 process substitution：head 從一個獨立的子行程讀，不是跟 tr 同一條
    # `|` pipeline，SIGPIPE 不會被 pipefail 量到、也不會觸發 -e。
    # 這不是理論上的風險——第一次有服務（forgejo-install.yml）真的呼叫到
    # password=generate 時，在 range VM 上實測踩到過。
    value=$(head -c 32 < <(tr -dc 'A-Za-z0-9' </dev/urandom))
  fi
  body=$(jq --arg f "$field" --arg v "$value" '. + {($f): $v}' <<<"$body")
done

curl -fsS -H "X-Vault-Token: ${ROOT_TOKEN}" -X POST \
  -d "{\"data\": ${body}}" \
  "${BAO_ADDR}/v1/secret/data/${kv_path}" >/dev/null

# 生成完直接印出剛寫入的資料，跟上面「已經存在」那條路徑的輸出格式一致
# ——沒有這一行，第一次呼叫（真正生成新值）整支腳本不會印任何東西到
# stdout，呼叫端（forgejo-install.yml 的 `.stdout | from_json` 之類）會
# 拿到空字串、from_json 直接失敗或產生不可預期的結果。body 本身就是這次
# 寫進 OpenBao 的那份資料，不需要再重新查一次 API。
echo "$body"
