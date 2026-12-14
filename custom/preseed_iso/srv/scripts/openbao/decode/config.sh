# decode/openbao.sh（互動式 gum choose，給人手動 sudo 執行）跟
# decode/openbao-cli.sh（非互動式，給 playbook/其他腳本當呼叫用）共用的
# 連線常數——避免兩邊各自寫一份「init.json 放哪」「OpenBao API 聽哪個
# 埠」，之後這兩個值真的要改，只要改這裡一個地方。這份檔案本身不是拿來
# 執行的（沒有 shebang），純粹給上面兩支 source。
#
# root_token 包成函式、不是在這裡直接算成變數——init.json 的內容要等
# OpenBao 真的 init 過一次才存在，寫成函式讓呼叫端自己決定什麼時候真的
# 要去讀這個檔案，不是一 source 這份檔案就立刻觸發一次讀檔。
#
# unseal 檢查則刻意相反——是一 source 這份檔案就立刻執行，不包成函式讓
# 呼叫端自己決定要不要做。OpenBao 每次 container 重啟（重開機、podman
# 自己 restart、crash）都會回到 sealed 狀態，sealed 時任何 KV API 呼叫
# 一律 503——這個專案本來就用 shares=1/threshold=1 單一金鑰、
# unseal_key 明文存在跟 root_token 同一份 root-only init.json 裡（見
# openbao-install.yml 自己的說明），sealed 狀態在這個信任模型下不提供
# 額外保護，只會讓維運的人每次都先吃一次 503 才想起來要手動 unseal。
# 固定先確認、需要的話自動 unseal 一次，不留給每個呼叫端各自記得處理。

OPENBAO_INIT_JSON="/srv/openbao/secrets/init.json"
BAO_ADDR="http://127.0.0.1:8200"

openbao_root_token() {
  jq -r '.root_token' "$OPENBAO_INIT_JSON"
}

if [ "$(curl -fsS "${BAO_ADDR}/v1/sys/seal-status" | jq -r '.sealed')" = "true" ]; then
  curl -fsS --request POST \
    --data "{\"key\":\"$(jq -r '.unseal_key' "$OPENBAO_INIT_JSON")\"}" \
    "${BAO_ADDR}/v1/sys/unseal" >/dev/null
fi
