#!/bin/bash
set -euo pipefail

# 裝 OpenBao——跟 caddy.sh/forgejo.sh/rustfs.sh/ci-daemon.sh 一樣沒有條件
# 判斷（OpenBao 是強制功能），不需要任何表單值。apply.sh 排在 caddy.sh 之後、
# forgejo.sh 之前才呼叫這支——順序理由見 var/openbao.yaml 開頭的完整說明：
# Forgejo/RustFS 之後的帳密改成向 OpenBao 現場要，OpenBao 自己得先存在。
#
# Harbor admin/local-robot 密碼從臨時值換成 OpenBao 管理的正式值，不在
# openbao-install.yml 裡做，也不是這支腳本的事——那件事本質上是跨
# Harbor/OpenBao 兩個服務的事，整段搬到 apply.sh 自己的流程裡了，排在
# 這支（也就是呼叫這支）之後，見 apply.sh「Harbor 帳密交給 OpenBao
# 管理」那一段的完整說明。這支單純只負責把 OpenBao 本身裝起來。

# shellcheck source=/srv/ansible/config.sh
source /srv/ansible/config.sh

# /home/openbao 已經在 apply.sh 裡跟其他五個使用者一起集中建好了
# （ansible-navigator.yml 的 volume-mounts 是共用設定，驗證的是清單裡
# 全部的來源路徑，不只是這次用到的那一個），這裡不用再處理。

if [ -f "$OPENBAO_PLAYBOOK" ]; then
  # image 改走 Harbor pull-through cache（2026-12-11 使用者要求：除了
  # Harbor 自己（offline installer，沒有 pull）跟 caddy-proxy（TLS 反代
  # 還沒起來前就得先拉自己，見 caddy-proxy-install.yml 的說明）之外，
  # 所有服務的 image 一律透過 Harbor 拉）——跟 forgejo.sh 同一個模式：
  # ansible-runner 身份 + root-only authfile（pull_and_save_via_harbor），
  # 存成 tar，playbook 只 podman load，服務使用者自己完全不碰網路/憑證。
  # 注意這個時間點 authfile 裡還是 harbor_finalize() 寫的 admin 臨時登入
  # （mirror-puller robot 要等 apply.sh 在這之後的 post-openbao 區段才
  # 建立），admin 一樣拉得動任何 project，不影響。
  openbao_image=$(yq '.openbao_image' /srv/ansible/var/images.yaml)
  pull_and_save_via_harbor "$openbao_image" /srv/podman-svc/images/openbao.tar
  echo "==> 開始安裝 OpenBao（ansible-navigator run openbao-install.yml）..." >&2
  run_navigator "$OPENBAO_PLAYBOOK"
else
  # $OPENBAO_PLAYBOOK 跑完成功時會自刪自己（見該檔案結尾的說明）——
  # 不存在，代表上一次 apply.sh 呼叫鏈已經成功裝過一次，不用再重裝一次。
  # 跟 harbor.sh 的 harbor_install() 同一個理由。
  echo "==> $OPENBAO_PLAYBOOK 已經不存在（上次已經成功裝過 OpenBao），跳過重裝..." >&2
fi

# 沒有另外的獨立健康檢查——openbao-install.yml 自己那個 wait_for 已經
# delegate_to: ansible_runner_host 量測過 TCP 狀態，跟 rustfs.sh/
# ci-daemon.sh 同一個理由，這裡不用再交叉驗證一次；裝過就跳過重裝這件事
# 本身也不額外驗證服務現在是不是真的活著——playbook 自己的 wait_for 已經
# 把關過，不交給外部輪詢重複確認（跟 harbor.sh/caddy.sh 的獨立健康檢查
# 不同調，是刻意的選擇，不是遺漏）。
