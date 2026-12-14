#!/bin/bash
set -euo pipefail

# decode/openbao.sh（互動式 gum choose，給人手動 sudo 執行）的非互動版——
# 給 playbook/其他腳本當呼叫用，純讀取、不經過任何 gum 介面。
#
# 存在的理由：ci-daemon-install.yml 要讀回 Harbor 的 local-robot 帳密
# （openbao-install.yml 交接過去之後唯一還留著的副本，見該檔案開頭的
# 說明）——原本沒有專門的「讀」腳本，只能借用 /srv/scripts/openbao/
# encode/openbao.sh：那支是「沒有就生成，有就回傳既有值」的語意，呼叫端明明
# 只想讀一個已知一定存在的值，卻還要湊一套根本不會被用到的
# field=value 參數才符合它的呼叫語法，名實不符。這支才是語意正確的
# 「純讀取」：路徑不存在就讓 curl 的非 0 exit code（配本檔開頭的
# set -euo pipefail）直接中止、把 OpenBao 原始的 404 錯誤往外拋，不是
# 當成「空值」吞掉、也不會、也不能順手生成一個新值寫進去。
#
# 用法：openbao-cli.sh <category>/<key>
# 例如：sudo -u openbao /srv/scripts/openbao/decode/openbao-cli.sh harbor/local-robot
#
# 呼叫身份跟 encode.sh 一致（openbao 或 root）——道理相同：
# /srv/openbao/secrets/init.json 現在是 openbao:openbao 0600（見
# openbao-install.yml 寫那個檔案的 task 自己的說明），openbao 身份本來
# 就讀得到，不需要額外的 sudoers 窄授權；ansible-runner 既有的
# `ALL=(%podman-svc) NOPASSWD: ALL`（openbao 本身也是 podman-svc 成員）
# 就已經夠用，跟 forgejo-install.yml/rustfs-install.yml/
# ci-daemon-install.yml 呼叫 encode.sh 的方式（delegate_to:
# ansible_runner_host + sudo -u {{ openbao_user }}）完全同一套，playbook
# 要用這支不需要新增任何授權。

source "$(dirname "${BASH_SOURCE[0]}")/config.sh"

caller_user=$(id -un)
if [ "$caller_user" != "openbao" ] && [ "$caller_user" != "root" ]; then
  echo "錯誤：請用 sudo -u openbao 執行這支程式" >&2
  exit 1
fi

if [ "$#" -ne 1 ]; then
  echo "用法：openbao-cli.sh <category>/<key>" >&2
  exit 1
fi

kv_path="$1"
root_token=$(openbao_root_token)

curl -fsS -H "X-Vault-Token: ${root_token}" "${BAO_ADDR}/v1/secret/data/${kv_path}" | jq -c '.data.data'
