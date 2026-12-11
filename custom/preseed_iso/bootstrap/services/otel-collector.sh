#!/bin/bash
set -euo pipefail

# 裝 otel-collector + rustfs-bucket-exporter——跟 caddy.sh/rustfs.sh/
# ci-daemon.sh/prometheus.sh 一樣沒有條件判斷（otel-collector 是強制
# 功能），不需要任何表單值——沒有 hostname 這種要問的東西，
# otel-collector-install.yml 要用的值全部 build time 就原封不動複製進
# /srv/ansible/var/ 底下了（見 debian.yml「/srv/ansible/var/」那段的
# 完整說明）。apply.sh 排在 rustfs.sh 之後、prometheus.sh 之前才呼叫這支
# ——otel-collector-install.yml 要向 RustFS 的 admin API 建 metrics-reader
# 這個使用者，RustFS 得先存在；排在 prometheus.sh 之前，是讓 Prometheus
# 啟動時 scrape 的 otel-collector/rustfs-bucket-exporter 這兩個 target
# 已經先存在，不是必要條件（prometheus.yml 是靜態設定檔，target 還沒起來
# 也不會讓 Prometheus 啟動失敗），純粹是比較乾淨的順序。

# shellcheck source=/srv/ansible/config.sh
source /srv/ansible/config.sh

# /home/otel-collector 已經在 apply.sh 裡跟其他使用者一起集中建好了
# （ansible-navigator.yml 的 volume-mounts 是共用設定，驗證的是清單裡
# 全部的來源路徑，不只是這次用到的那一個），這裡不用再處理。

if [ -f "$OTEL_COLLECTOR_PLAYBOOK" ]; then
  # otelcol 本體的 image 透過 Harbor pull-through cache 拉（跟 forgejo.sh/
  # openbao.sh 同一個模式，完整理由見 openbao.sh 的說明）。
  otel_collector_image=$(yq '.otel_collector_image' /srv/ansible/var/images.yaml)
  pull_and_save_via_harbor "$otel_collector_image" /srv/podman-svc/images/otel-collector.tar

  # bucket-exporter 是本機 build 的（唯一一個不是拉現成 image 的服務）——
  # 它 Dockerfile 的兩個 FROM base image（digest 釘住的 golang:alpine、
  # gcr.io 的 distroless/static）原本由 rootless 服務使用者 build 時自己
  # 拉：沒憑證、打 mirror 401、靜默 fallback 直連上游。改成在這裡（root）
  # 用 build_and_save_via_harbor() 建——同一個 storage 裡 pull→build，
  # 完全繞開「digest 釘住的 FROM 經過 save/load 會丟 manifest digest」
  # 的問題，FROM 的拉取經 mirror 改寫 + mirror-puller authfile 認證走
  # Harbor（docker.io→dockerhub-proxy、gcr.io→gcr-proxy，proxy_map.json
  # 都有），見 config.sh 該函式自己的完整說明。otel-collector.sh 排在
  # harbor-secret-encode.yml 之後，authfile 這個時間點已經是 mirror-puller
  # 正式值。tar 已存在就跳過（go build 不便宜，重跑不用重建）。
  rustfs_bucket_exporter_image=$(yq '.rustfs_bucket_exporter_image' /srv/ansible/var/images.yaml)
  if [ ! -f /srv/podman-svc/images/rustfs-bucket-exporter.tar ]; then
    build_and_save_via_harbor /srv/otel-collector/bucket-exporter "$rustfs_bucket_exporter_image" /srv/podman-svc/images/rustfs-bucket-exporter.tar
  else
    echo "==> rustfs-bucket-exporter.tar 已存在（上一輪 build 好的），跳過重建..." >&2
  fi
  echo "==> 開始安裝 otel-collector（ansible-navigator run otel-collector-install.yml）..." >&2
  run_navigator "$OTEL_COLLECTOR_PLAYBOOK"
else
  # $OTEL_COLLECTOR_PLAYBOOK 跑完成功時會自刪自己（見該檔案結尾的說明）
  # ——不存在，代表上一次 apply.sh 呼叫鏈已經成功裝過一次，不用再重裝
  # 一次。跟 harbor.sh 的 harbor_install() 同一個理由。
  echo "==> $OTEL_COLLECTOR_PLAYBOOK 已經不存在（上次已經成功裝過 otel-collector），跳過重裝..." >&2
fi

# 沒有另外的獨立健康檢查——otel-collector-install.yml 自己那兩個 wait_for
# 已經 delegate_to: ansible_runner_host 量測過 TCP 狀態，跟 rustfs.sh/
# ci-daemon.sh/prometheus.sh 同一個理由，這裡不用再交叉驗證一次；裝過就
# 跳過重裝這件事本身也不額外驗證服務現在是不是真的活著，交給 playbook
# 自己的 wait_for 把關。
