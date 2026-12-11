# decode/openbao.sh（互動式 gum choose，給人手動 sudo 執行）跟
# decode/openbao-cli.sh（非互動式，給 playbook/其他腳本當呼叫用）共用的
# 連線常數——避免兩邊各自寫一份「init.json 放哪」「OpenBao API 聽哪個
# 埠」，之後這兩個值真的要改，只要改這裡一個地方。這份檔案本身不是拿來
# 執行的（沒有 shebang），純粹給上面兩支 source。
#
# root_token 包成函式、不是在這裡直接算成變數——init.json 的內容要等
# OpenBao 真的 init 過一次才存在，寫成函式讓呼叫端自己決定什麼時候真的
# 要去讀這個檔案，不是一 source 這份檔案就立刻觸發一次讀檔。

OPENBAO_INIT_JSON="/srv/openbao/secrets/init.json"
BAO_ADDR="http://127.0.0.1:8200"

openbao_root_token() {
  jq -r '.root_token' "$OPENBAO_INIT_JSON"
}
