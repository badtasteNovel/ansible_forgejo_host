#!/bin/bash
set -euo pipefail

# 向 OpenBao 要 k3s cluster token——第一次呼叫才現場生成，之後重跑一律
# 讀回同一個值（agent 加入 cluster 要用同一把，不能每次都變）。本體就是
# 通用的 encode/openbao.sh，這支只負責把 KV 路徑固定成 config.sh 裡的
# K3S_CLUSTER_TOKEN_KV，讓 k3s-install.yml 跟人工操作都走同一個入口、
# 不用各自記 "k3s/cluster-token token=generate" 這串呼叫慣例。
#
# 輸出格式跟 encode.sh 一致：單行 JSON（{"token":"..."}），k3s-install.yml
# 用 `.stdout | from_json` 解析。
#
# 用法：sudo -u openbao /srv/scripts/openbao/k3s/generate-token.sh
# （呼叫身份檢查在 encode/openbao.sh 裡，openbao 或 root 都放行）
#
# 要換一把新的 token 用 rotate-token.sh——encode.sh 的語意是「存在就不
# 覆寫」，這支永遠不會蓋掉既有值。

script_dir="$(dirname "${BASH_SOURCE[0]}")"
source "${script_dir}/config.sh"

exec "${script_dir}/../encode/openbao.sh" "$K3S_CLUSTER_TOKEN_KV" token=generate
