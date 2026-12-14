#!/bin/bash
set -euo pipefail

# 讀回 OpenBao 裡的 k3s cluster token——純讀取，不存在就讓 OpenBao 的
# 404 原樣往外拋（代表 generate-token.sh 還沒跑過），絕不順手生成一個。
# 本體就是通用的 decode/openbao-cli.sh，這支只負責把 KV 路徑固定成
# config.sh 裡的 K3S_CLUSTER_TOKEN_KV。
#
# 用途：agent 要加入 cluster 時，操作者查這個值帶過去（k3s server 端的
# config.yaml.d 是 k3s-install.yml 渲染的，裡面已經有同一個值）。
#
# 用法：sudo -u openbao /srv/scripts/openbao/k3s/show-token.sh
# （呼叫身份檢查在 decode/openbao-cli.sh 裡，openbao 或 root 都放行）

script_dir="$(dirname "${BASH_SOURCE[0]}")"
source "${script_dir}/config.sh"

exec "${script_dir}/../decode/openbao-cli.sh" "$K3S_CLUSTER_TOKEN_KV"
