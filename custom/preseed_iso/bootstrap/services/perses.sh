#!/bin/bash
set -euo pipefail

# 裝 Perses——跟 caddy.sh/rustfs.sh 一樣沒有條件判斷（Perses 是強制功能），
# 只有 perses_hostname 這一個表單問出來的值要傳進去（跟 forgejo.sh 傳
# forgejo_hostname 同一個模式）。apply.sh 排在 prometheus.sh 之後才呼叫
# 這支——Perses 的 datasource 要連的是 Prometheus 發布在 127.0.0.1 的那個
# 埠，Prometheus 得先存在。

# shellcheck source=/srv/ansible/config.sh
source /srv/ansible/config.sh

# /home/perses 已經在 apply.sh 裡跟其他使用者一起集中建好了
# （ansible-navigator.yml 的 volume-mounts 是共用設定，驗證的是清單裡
# 全部的來源路徑，不只是這次用到的那一個），這裡不用再處理。

if [ -f "$PERSES_PLAYBOOK" ]; then
  # image 透過 Harbor pull-through cache 拉（跟 forgejo.sh/openbao.sh
  # 同一個模式，完整理由見 openbao.sh 的說明）
  perses_image=$(yq '.perses_image' /srv/ansible/var/images.yaml)
  pull_and_save_via_harbor "$perses_image" /srv/podman-svc/images/perses.tar
  echo "==> 開始安裝 Perses（ansible-navigator run perses-install.yml）..." >&2
  # install_harbor：INSTALL_HARBOR 是 apply.sh 已經 export 的環境變數（這支
  # 腳本被 apply.sh 當子行程執行，直接繼承得到），perses.sh 排在呼叫鏈最
  # 後面，這時候 harbor_install() 早就跑完、答案已經確定，直接轉傳即可，
  # 不用重新問表單或重新解析 JSON——perses-install.yml 只在這個值是 true
  # 時才多寫一份 harbor.yaml 的分割區使用率 dashboard，見該檔案自己的說明。
  run_navigator "$PERSES_PLAYBOOK" --extra-vars "perses_hostname=$PERSES_HOSTNAME" --extra-vars "install_harbor=$INSTALL_HARBOR"
else
  # $PERSES_PLAYBOOK 跑完成功時會自刪自己（見該檔案結尾的說明）——不
  # 存在，代表上一次 apply.sh 呼叫鏈已經成功裝過一次，不用再重裝一次。
  # 跟 harbor.sh 的 harbor_install() 同一個理由。
  echo "==> $PERSES_PLAYBOOK 已經不存在（上次已經成功裝過 Perses），跳過重裝..." >&2
fi

# 沒有另外的獨立健康檢查——perses-install.yml 自己那個 wait_for 已經
# delegate_to: ansible_runner_host 量測過 TCP 狀態，跟 rustfs.sh 同一個
# 理由，這裡不用再交叉驗證一次；裝過就跳過重裝這件事本身也不額外驗證
# 服務現在是不是真的活著，交給 playbook 自己的 wait_for 把關。
