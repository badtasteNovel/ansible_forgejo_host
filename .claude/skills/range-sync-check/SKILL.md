---
name: range-sync-check
description: 當使用者要求確認「這次對話的修改」是否能用 `task range:sync` 同步到靶場 VM 時使用這個 skill，例如使用者問「這次改動可以用 range:sync 同步嗎」、「這些修改需不需要重新 build ISO」、「task range:sync 吃得到這次的變更嗎」、「這次對話改的東西全部都能 sync 過去嗎」。這個 skill 會列出本次對話實際改動過的檔案，逐一比對 `task range:sync` 真正會同步的範圍，並標出「可同步」「不可同步，需要 range:build/build:debian」「可同步但需要額外動作才會真的生效」三種結果，而不是只給一句「可以/不可以」。
---

# Range Sync 範圍確認

## 背景

`task range:sync`（定義在 `custom/scripts/tasks/go-task/range.yaml`，實際邏輯在
`playbook/wsl/sync-range.yml`）只做一件事：把下面兩棵樹遞迴複製到一台已經開著的
本機靶場 VM，不重新封裝 ISO、不重開機：

- `custom/preseed_iso/bootstrap/` → `~charlie/bootstrap/`
- `custom/preseed_iso/srv/` → `/srv/`

除了這兩棵樹之外的任何修改，`range:sync` 完全不會碰到——要讓那些修改生效，
得重新跑 `task range:build`（重新封裝 ISO、Windows 側重新 packer build），
正式環境則是 `task build:debian`。

這個 skill 的工作：針對「這次對話實際改過的檔案」，逐一判斷能不能靠
`task range:sync` 同步過去，並點名「表面上在範圍內，但同步完也不會真的生效」
的例外情況——這一類例外才是真正容易讓人誤判的地方，單純的路徑比對騙不了人。

## 步驟

### 1. 列出要檢查的檔案

直接用 `git status --porcelain` 列出目前未提交的修改（含未追蹤的新檔），
取檔案路徑即可，不用去翻對話裡的工具呼叫紀錄、也不用比對兩份清單——
這個 skill 只確認「現在 working tree 上的這些改動」能不能用
`task range:sync` 同步過去，跟它們是不是這次對話改的、有沒有 commit
過都無關。

### 2. 用 scripts/classify.sh 做第一輪機械式分類

把檔案清單（repo 相對路徑，一行一個）餵給這個 skill 自帶的
`scripts/classify.sh`：

```bash
printf '%s\n' "${changed_files[@]}" | .claude/skills/range-sync-check/scripts/classify.sh
```

它只做最基本的路徑前綴判斷，加上兩個已知例外（`Containerfile`、
`*-install.yml`），輸出三種結果之一：`NO_SYNC`、`SYNC`、`SYNC_BUT_EXTRA`
（細節見腳本本身的註解）。這一步能抓到「完全不在範圍內」的大多數情況，
但抓不到下一步列的邊界案例——那些要靠人工補，腳本刻意不嘗試猜。

### 3. 人工覆核機械分類抓不到的例外

這幾種情況腳本抓不到，必須額外檢查：

- **原始碼在 `custom/preseed_iso/` 以外、但編譯產物會落在範圍內的檔案**：
  例如 `custom/scripts/bootstrap-services/main.go`、
  `custom/scripts/bootstrap-sudo/main.go`、
  `custom/scripts/vm-form/debian/main.go`。這些是裝機前用 `go build`
  編譯、產物才塞進 ISO（見 `playbook/control-panel/debian/debian.yml`
  裡 `go build -o {{ preseed_bootstrap_output_dir }}/...` 這幾個
  task）——改了 `.go` 原始碼，`task range:sync` 完全碰不到：原始碼本身
  就不在那兩棵樹底下，也沒有任何同步步驟會重新 `go build`。

- **`custom/preseed_iso/template/*.j2`**（`preseed.cfg.j2`、
  `debian.vmx.j2`）：雖然也在 `custom/preseed_iso/` 底下，但不在
  `bootstrap/` 或 `srv/` 裡——這兩個檔案只在裝機瞬間的
  `late_command`/VM 建立階段生效一次，不是 VM 開機後任何人、任何腳本
  會再去讀的執行期內容，改了必須整個重新 `range:build`。

- **某支 `*-install.yml` 用 `copy: content`/`template` 現場產生的
  下游檔案**（例如渲染過的 `harbor.caddy`/`forgejo.caddy`、
  systemd unit 內容）：只同步回 playbook 原始檔本身沒用，要等對應的
  安裝流程（`apply.sh`/`harbor.sh`/`forgejo.sh` 等）在 VM 上重新跑
  一次，才會重新產生/套用新內容。

- **`Containerfile`**：在 `srv/` 底下，檔案會被複製，但 EE image 有
  快取邏輯（`ensure_ee_image()`），同步完不會自動重 build image，
  需要額外手動觸發重建才會真的吃到新內容。

- **已經裝過、裝完會自我刪除或有「檔案存在即視為還沒裝過」判斷的
  install playbook**（目前已知的是 `harbor-install.yml`，見它最後
  那個刪除自己的 task，以及 `harbor.sh` 用這個檔案存不存在判斷要不要
  重裝）：同步回去會讓它在 VM 上「復活」，下次對應的安裝步驟會被
  判定成「還沒裝過」而重新觸發——這通常正好是測試這次修改想要的效果，
  但要明確講出來，不要讓使用者誤以為是意料之外的副作用。

### 4. 輸出結論

用一個檔案一行的表格列出每個檔案的判斷結果跟理由，最後給一句總結
（例如「全部可以直接 `task range:sync`」、「其中 N 個需要先
`task range:build`，剩下的可以 sync」、「可以 sync，但其中
harbor-install.yml 會讓 Harbor 在下次跑 bootstrap-services 時被當成
還沒裝過」）。不要只給「可以/不可以」就結束，每個不可同步或有額外
動作的檔案都要附一句理由。

## Additional Resources

- `scripts/classify.sh`——機械式路徑前綴分類工具，用法見步驟 2。
