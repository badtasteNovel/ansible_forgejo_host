#!/bin/bash
set -euo pipefail

# 裝 Prometheus——跟 caddy.sh/rustfs.sh/ci-daemon.sh 一樣沒有條件判斷
# （Prometheus 是強制功能），不需要任何表單值——沒有 hostname 這種要問的
# 東西，prometheus-install.yml 要用的值全部 build time 就原封不動複製進
# /srv/ansible/var/ 底下了（見 debian.yml「/srv/ansible/var/」那段的
# 完整說明）。apply.sh 排在
# perses.sh 之前才呼叫這支——Perses 的 datasource 要連的是 Prometheus
# 發布在 127.0.0.1 的那個埠，Prometheus 得先存在。

# shellcheck source=/srv/ansible/config.sh
source /srv/ansible/config.sh

# /home/prometheus 已經在 apply.sh 裡跟其他使用者一起集中建好了
# （ansible-navigator.yml 的 volume-mounts 是共用設定，驗證的是清單裡
# 全部的來源路徑，不只是這次用到的那一個），這裡不用再處理。

if [ -f "$PROMETHEUS_PLAYBOOK" ]; then
  # 兩個 image 都透過 Harbor pull-through cache 拉（跟 forgejo.sh/
  # openbao.sh 同一個模式，完整理由見 openbao.sh 的說明）
  prometheus_image=$(yq '.prometheus_image' /srv/ansible/var/images.yaml)
  node_exporter_image=$(yq '.node_exporter_image' /srv/ansible/var/images.yaml)
  pull_and_save_via_harbor "$prometheus_image" /srv/podman-svc/images/prometheus.tar
  pull_and_save_via_harbor "$node_exporter_image" /srv/podman-svc/images/node-exporter.tar
  echo "==> 開始安裝 Prometheus（ansible-navigator run prometheus-install.yml）..." >&2
  run_navigator "$PROMETHEUS_PLAYBOOK"
else
  # $PROMETHEUS_PLAYBOOK 跑完成功時會自刪自己（見該檔案結尾的說明）——
  # 不存在，代表上一次 apply.sh 呼叫鏈已經成功裝過一次，不用再重裝一次。
  # 跟 harbor.sh 的 harbor_install() 同一個理由。
  echo "==> $PROMETHEUS_PLAYBOOK 已經不存在（上次已經成功裝過 Prometheus），跳過重裝..." >&2
fi

# 沒有另外的獨立健康檢查——prometheus-install.yml 自己那個 wait_for 已經
# delegate_to: ansible_runner_host 量測過 TCP 狀態，跟 rustfs.sh/ci-daemon.sh
# 同一個理由，這裡不用再交叉驗證一次；裝過就跳過重裝這件事本身也不額外
# 驗證服務現在是不是真的活著，交給 playbook 自己的 wait_for 把關。
