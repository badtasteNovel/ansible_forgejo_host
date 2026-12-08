---
name: range-connect
description: 當使用者要求連到本機靶場 VM（range VM）、或要求在那台 VM 上執行指令時使用這個 skill，例如「幫我連到 range VM」、「連一下靶場，查看 xxx」、「在 range VM 上跑 systemctl status xxx」。這台 VM 是拋棄式測試環境，用 `task range:build` + `task range:deploy` 在 WSL2 本機直接用 QEMU 開機（不是 Hyper-V/Vagrant），連線位址固定是 127.0.0.1:52222（QEMU 經 passt 轉發，不是 LAN DHCP IP，呼叫這個 skill 不需要、也不應該向使用者要 IP）。
---

# 連到本機靶場 VM（range VM）

## 背景

正式的 `debian-vm` 走 WireGuard，位址固定是 `10.105.0.1`（`task ssh` 用的就是
這個）。**range VM 是完全不同的東西**——直接在 WSL2 本機用 QEMU 開機（見
`custom/range/` 跟 `custom/scripts/tasks/go-task/range.yaml` 自己的說明），
透過 QEMU 的使用者空間網路後端（passt，`-t`/`-u` port-forward；原本是 QEMU
內建的 SLIRP + `hostfwd`，換過的理由見 `playbook/range/deploy.yml`）把 VM 的
SSH 轉發到本機的 `127.0.0.1:52222`——這個位址是固定的，不會因為重新 `task range:deploy`
而改變（跟以前 Hyper-V External Switch 配出來的、每次可能不一樣的 LAN DHCP
IP不同，不需要再向使用者詢問或猜測 IP）。

`custom/scripts/tasks/go-task/ssh.yaml` 裡的 `task ssh:range` 是給人類在終端機
互動用的版本——agent 改用一支不需要互動輸入的腳本，道理一樣。

連線參數（跟 `task ssh:range` 完全一致，不是另一套）：
- 位址：`127.0.0.1`，埠 `52222`
- 身分：`charlie`
- 金鑰：`custom/range/generated/keys/ssh/charlie_ed25519`（靶場專用，跟正式
  環境的 `custom/generated/keys/ssh/charlie_ed25519` 是不同一把，不要混用）
- 不留 `known_hosts`：拋棄式環境，每次 `task range:deploy` 都是一台全新的
  VM、host key 會換，每次都 `accept-new`、不持久化

## 用法

```bash
.claude/skills/range-connect/scripts/connect.sh <遠端指令>
```

一定要帶遠端指令，不要省略——agent 的 Bash 工具是一次性呼叫，不是長駐的
互動 shell，省略指令會嘗試開一個真正的互動 session，在這個情境下只會卡住
等輸入。

範例：

```bash
.claude/skills/range-connect/scripts/connect.sh "systemctl status rclone-backup.service"
.claude/skills/range-connect/scripts/connect.sh "sudo journalctl -u openbao -n 50 --no-pager"
```

多個指令可以用 `&&`/`;` 串在同一個字串裡，一樣當成一個遠端指令傳遞。

## 連不上時

先確認 VM 有沒有真的在跑——跑 `task range:deploy` 開機（如果還沒 build 過，
先跑 `task range:build`）。不要假設 IP 換了去問使用者 IP，這個路徑下連線
位址永遠是 `127.0.0.1:52222`，連不上通常是 VM 還沒開機，或者 QEMU process
已經停了。

## 找不到金鑰時

如果 `custom/range/generated/keys/ssh/charlie_ed25519` 不存在，代表還沒跑過
`task range:build`（會順便產生這把金鑰）——不要自己生一把新的或改用別的
身分，照腳本印出的錯誤訊息，請使用者先跑那個 task。

## Additional Resources

- `scripts/connect.sh`——實際連線用的腳本，用法見上面「用法」那一節。
