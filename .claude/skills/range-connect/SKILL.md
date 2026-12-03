---
name: range-connect
description: 當使用者要求連到本機 Vagrant/Hyper-V 靶場 VM（range VM）、或要求在那台 VM 上執行指令時使用這個 skill，例如「幫我連到 range VM」、「SSH 到 192.168.0.86」、「連一下靶場，查看 xxx」、「在 range VM 上跑 systemctl status xxx」。這台 VM 是拋棄式測試環境（`task range:build`/`vagrant up` 產生），IP 是 Hyper-V External Switch 配出來的 LAN DHCP IP，每次重建都可能換掉，所以呼叫這個 skill 一定要帶 IP 位址（使用者訊息裡提供，或是前一輪對話裡已經確認過的那個），不要自己亂猜或套用正式環境（10.105.0.1）的位址。
---

# 連到本機靶場 VM（range VM）

## 背景

正式的 `debian-vm` 走 WireGuard、位址固定是 `10.105.0.1`（`task ssh` 用的就是
這個）；**range VM 是完全不同的東西**——本機 Vagrant/Hyper-V 靶場，裝機邏輯
見 `custom/range/` 自己的說明，位址是 LAN DHCP 配出來的，每次
`vagrant destroy` + `up` 都可能換掉，不能假設跟上次一樣。

`custom/scripts/tasks/go-task/ssh.yaml` 裡的 `task ssh:range` 是給人類在終端機
互動用的版本（用 `gum input` 現場問 IP）——agent 沒有那個互動輸入通道，所以
這個 skill 改用一個接受 IP 參數的腳本，道理一樣，只是輸入方式換成參數。

連線參數（跟 `task ssh:range` 完全一致，不是另一套）：
- 身分：`charlie`
- 埠：`52222`
- 金鑰：`custom/range/generated/keys/ssh/charlie_ed25519`（靶場專用，跟正式
  環境的 `custom/generated/keys/ssh/charlie_ed25519` 是不同一把，不要混用）
- 不留 `known_hosts`：拋棄式環境，host key 常換，每次都 `accept-new`、不持久化

## 用法

```bash
.claude/skills/range-connect/scripts/connect.sh <range-vm-ip> <遠端指令>
```

一定要帶遠端指令，不要省略——agent 的 Bash 工具是一次性呼叫，不是長駐的
互動 shell，省略指令會嘗試開一個真正的互動 session，在這個情境下只會卡住
等輸入。

範例：

```bash
.claude/skills/range-connect/scripts/connect.sh 192.168.0.86 "systemctl status rclone-backup.service"
.claude/skills/range-connect/scripts/connect.sh 192.168.0.86 "sudo journalctl -u openbao -n 50 --no-pager"
```

多個指令可以用 `&&`/`;` 串在同一個字串裡，一樣當成一個遠端指令傳遞。

## 取得 IP

- 如果使用者這輪訊息裡已經給了 IP，直接用。
- 如果同一個對話裡前面已經問過/用過某個 IP，且使用者沒有說「VM 重建過了」
  之類的話，可以沿用，但如果連線失敗（例如 host key 换了、連不上），先
  懷疑是 IP 換了，向使用者確認目前的 IP，不要自己瞎猜。
- 不要去找 `custom/range/generated/` 底下任何檔案猜 IP——這個專案裡 range VM
  的 IP 從來不會被任何腳本、任何產物記錄下來（跟正式環境的 WireGuard 固定
  位址不一樣），唯一來源就是人類當下在 Hyper-V/路由器那邊看到的真實 DHCP
  租約。

## 找不到金鑰時

如果 `custom/range/generated/keys/ssh/charlie_ed25519` 不存在，代表還沒跑過
`task range:build`（會順便產生這把金鑰）——不要自己生一把新的或改用別的
身分，照腳本印出的錯誤訊息，請使用者先跑那個 task。

## Additional Resources

- `scripts/connect.sh`——實際連線用的腳本，用法見上面「用法」那一節。
