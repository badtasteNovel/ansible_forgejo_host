# k3s cluster token 在 OpenBao KV 裡的固定路徑——generate-token.sh/
# rotate-token.sh/show-token.sh 三支共用的唯一定義，k3s-install.yml 透過
# generate-token.sh 間接使用同一個值，不自己寫字面值。這個路徑要是改了，
# 只改這裡一個地方（decode/openbao.sh 互動選單的 k3s 分類是另一份人用的
# 寫死清單，見該檔案自己的說明）。
#
# 跟 decode/config.sh 是兩回事：那份放的是「怎麼連 OpenBao」（API 位址、
# root_token 怎麼讀、sealed 自動 unseal），這份放的是「k3s 這個領域用哪個
# KV 路徑」。需要連線常數的腳本自己另外 source decode/config.sh。
#
# 這份檔案本身不是拿來執行的（沒有 shebang），純粹給同目錄的腳本 source。

K3S_CLUSTER_TOKEN_KV="k3s/cluster-token"
