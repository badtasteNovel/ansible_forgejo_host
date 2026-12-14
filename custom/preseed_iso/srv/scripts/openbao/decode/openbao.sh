#!/bin/bash
set -euo pipefail

# 互動式讀回存在 OpenBao KV 裡的任一密碼——跟 custom/scripts/tasks/go-task/
# decode.yaml 的 decode:forgejo（讀 podman secret store 那幾個值）是兩套
# 獨立的機制，互不取代：那支讀的是從頭到尾只活在 podman secret store 裡
# 的值（SECRET_KEY/forgejo_db_password，見該檔案自己的說明）；這支讀的是
# OpenBao 現在管理的那些值（harbor_admin_password、forgejo_admin_password、
# rustfs_access_key/secret_key……，見 openbao-install.yml 的完整說明）。
#
# 這支本來就假設是在 VM 本機上執行（使用者自己先登進 VM，再跑這支），跟
# decode.yaml 開頭說明的理由一致，刻意不包 SSH。要 sudo（不是單純
# charlie 的身份就夠）——root_token 存在 /srv/openbao/secrets/init.json，
# root:root 0600，只有真正的 root 才讀得到（見 openbao-install.yml 開頭
# 「這份機密沒有任何上層系統能保護它」的說明），這支腳本本身不需要、也
# 刻意不放寬那份檔案的權限讓別的身份也能讀。
#
# 分類清單是寫死的（不是現場查 OpenBao `sys/mounts`/`kv list` 動態列出來
# ——這個專案的 KV 佈局是固定、已知的小集合，見 openbao-install.yml 寫進
# 去的那幾個路徑，寫死清單比較簡單，也不用處理「harbor 分類在
# install_harbor=false 時其實是空的」這種動態情況）。harbor 底下的
# admin/local-robot 兩個 key 在 install_harbor=false 時查不到值，curl 會
# 印出 OpenBao 的 404 JSON——這是預期行為，不是這支腳本的 bug，使用者看
# 得出來是「這個分類沒有東西」不是「腳本壞了」。
#
# BAO_ADDR/root_token 的讀取邏輯搬進同目錄的 config.sh 了——這支
# （互動式，給人手動執行）跟 decode/openbao-cli.sh（非互動式，給
# playbook/其他腳本當呼叫用，見該檔案自己的說明）共用同一份，不是各自
# 維護一份。

source "$(dirname "${BASH_SOURCE[0]}")/config.sh"

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請用 sudo 執行這支程式（例如：sudo /srv/scripts/openbao/decode/openbao.sh）" >&2
  exit 1
fi

ROOT_TOKEN=$(openbao_root_token)

# 2026-12-11 清單補齊：nas（use_nas=true 的 VM 才有值，false 的 VM 查
# 到 404 是正常的）、dex（dex-install.yml 的 argo-workflow 那組）、
# harbor 多了 mirror-puller（harbor-secret-encode.yml 建的 pull robot）、
# rustfs 多了 metrics-reader（otel-collector 的 bucket-exporter 用）——
# 原本的清單停在四類，後來新增的 KV 路徑在這裡查不到，看起來像「沒存」
# 其實只是選單過時。2026-12-14 補 k3s（cluster-token，generate-token.sh/
# k3s-install.yml 寫進去的那把；專用的查詢入口是 openbao/k3s/
# show-token.sh，這裡只是讓「任何密碼都查得到」的承諾不漏這一格）。
category=$(printf '%s\n' harbor forgejo rustfs docker nas dex k3s | gum choose --header "選擇類別：")
[ -z "$category" ] && exit 0

case "$category" in
  harbor) key=$(printf '%s\n' admin local-robot mirror-puller | gum choose --header "選擇 secret：") ;;
  forgejo) key=admin ;;
  rustfs) key=$(printf '%s\n' root metrics-reader | gum choose --header "選擇 secret：") ;;
  docker) key=hub ;;
  nas) key=rclone ;;
  dex) key=argo-workflow ;;
  k3s) key=cluster-token ;;
  *) echo "錯誤：不認得的類別 ${category}" >&2; exit 1 ;;
esac
[ -z "${key:-}" ] && exit 0

echo "=== secret/${category}/${key} ==="
curl -fsS -H "X-Vault-Token: ${ROOT_TOKEN}" "${BAO_ADDR}/v1/secret/data/${category}/${key}" | jq '.data.data'
