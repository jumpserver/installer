# 企業版 Web 閘道器

[English](../web-gateway.md) · [简体中文](../zh-hans/web-gateway.md) · [繁體中文](web-gateway.md)

## 透過 config.txt 切換引擎

編輯 `/opt/jumpserver/config/config.txt`。使用 `JS_CONFIG_DIR` 時編輯該目錄下的 `config.txt`。切換至原生 NGINX 請填寫 `WEB_GATEWAY=nginx`，恢復 JumpGate 請填寫 `WEB_GATEWAY=jumpgate`。儲存後在維護時段執行以下指令。

```sh
cd /opt/current/installer
./jmsctl.sh gateway check
./jmsctl.sh gateway apply
./jmsctl.sh gateway status
./jmsctl.sh gateway streams
```

手動切換引擎前，安裝程式先隔離啟動目標引擎並檢查就緒狀態，不占用主機連接埠。檢查時若未發現已發布的 TCP 代理工作階段，也沒有 UDP 對應，舊 Web 預設等待 3 秒結束。未完成的網頁請求和 WebSocket 可能中斷。可在 `config.txt` 設定 `WEB_GATEWAY_SWITCH_TIMEOUT=75` 保留完整等待時間，範圍為 1 至 75 秒。檢查僅反映取樣當下的狀態。有資產連線、UDP 對應或無法確認連線狀態時沿用原先的等待時間。一般停機與升級不受影響。

`check` 在獨立容器內預先檢查，`status` 分別顯示設定值與目前引擎。也可直接執行 `./jmsctl.sh gateway nginx` 或 `./jmsctl.sh gateway jumpgate`。快捷指令在目標引擎通過健康檢查後寫回同一設定。預檢失敗會保留目前的服務。替換後啟動失敗時，安裝程式會嘗試恢復原引擎並傳回錯誤。手動修改的設定會保留，請在下次重新啟動前核對。

兩種方式都使用本機映像檔，無須下載或遷移資料庫。使用支援動態偵測的企業版 Core 時，單純切換引擎只會重建 `jms_web`。現有的網頁、WebSocket 和 TCP 連線可能中斷。設定控制台單一登入後，Core 保留票證簽發目錄的唯讀掛載，依本機簽發服務的實際狀態顯示選單、開放新舊兩個單一登入介面。NGINX 無權存取該目錄。切換後請重新整理頁面。

舊版 Core 沿用原有的切換方式。啟用或停用單一登入、修改 `JUMPGATE_SSO_ORIGIN` 或修正掛載仍可能重建執行中的 Core，操作前請檢查現有連線和背景工作。

NGINX 保留安裝程式管理的連接埠和信任的代理伺服器，記錄寫入 `$VOLUME_DIR/nginx/data/logs/`。JumpGate 專屬路由、防護原則、Worker、通道和控制台均無法使用，切換前請確認存取控制需求。

## 企業版國密雙憑證

保留原有 `HTTPS_PORT`、`SSL_CERTIFICATE`、`SSL_CERTIFICATE_KEY` 與續期符號連結。`WEB_GATEWAY=jumpgate` 可在同一連接埠提供普通 HTTPS 與 TLCP 1.1。社群版和 NGINX 維持原有 HTTPS 行為。

- 使用 JDMC 時一次上傳兩組 SM2 憑證及私鑰。沿用 `$CONFIG_DIR/nginx/gm_certs/` 的簽章憑證鏈 `server.crt`、簽章私鑰 `server.key`、加密憑證鏈 `server_enc.chain.crt` 與加密私鑰 `server_enc.key`。更新連結來源後執行 `docker exec jms_web nginx -t && docker exec jms_web nginx -s reload`。
- 也可透過 JumpGate 的監聽與憑證頁面匯入並發佈。升級需保留設定、憑證儲存和 TLS 目錄。兩種管理方式互斥，JDMC 管理時 JumpGate 僅顯示狀態。
- 缺少整套檔案或只有舊版完整範例時不啟用 TLCP。預檢會在停機前載入目標映像，拒絕不完整、混用、過期或不匹配的憑證。請先執行 `./jmsctl.sh gateway check`。NGINX 無法提供 TLCP。決定只使用 HTTPS 時，請先備份並移出託管的國密來源檔案，切回時還原。

## 站台憑證路徑

新設定建議使用 `SSL_CERTIFICATE=server.crt` 和 `SSL_CERTIFICATE_KEY=server.key`。企業版升級也支援主機憑證目錄（預設 `/opt/jumpserver/config/nginx/cert/`）及舊容器掛載目錄 `/etc/nginx/cert/` 下的絕對路徑。安裝程式保留子目錄及自動續期的符號連結，向兩個 Web 引擎傳遞相對路徑，不改寫這兩個設定項目。其他絕對路徑及含 `..` 的設定會被拒絕。

## JDMC 憑證驗證

連線至 `jdmc.host.internal` 時，NGINX 信任 JDMC 節點 CA，JumpGate 核對回呼服務憑證。預設無須手動合併憑證。若受管理的憑證缺少其中一張或憑證鏈驗證失敗，NGINX 預先檢查會在替換 Web 前停止。請還原同一節點上配套的憑證，私密金鑰僅保留在 JDMC。

舊版仍可使用設定目錄下的 `nginx/tls/jdmc-selfsigned.crt`。僅當該自我簽署憑證能通過 `localhost` 驗證時，NGINX 才會使用這個 TLS 名稱，上游位址不變。手動指定的 `JUMPGATE_JDMC_CERT`、`JUMPGATE_JDMC_SERVER_NAME` 和舊版 `JUMPWAF_*` 對應設定優先。兩個引擎共用自訂 PEM 檔案時，請先放伺服器憑證，再放簽發該憑證的 CA 憑證。

切換前執行 `./jmsctl.sh gateway check nginx`。NGINX 信任檔案變更時，`gateway apply` 會重建 Web 並中斷現有連線。套用後請確認 `/jdmc/` 能正常開啟。

## 從 JumpWAF 試用版升級

新安裝使用 `jumpgate/`。安裝程式分別檢查資料和設定目錄。已有 `jumpwaf/` 的主機沿用原路徑，備份及 `streams.json` 也維持原位置。同一位置兩個目錄並存或有符號連結時，升級會停止。請核對備份後整理目錄，避免兩套閘道器同時接管連接埠。

新設定使用 `WEB_GATEWAY=jumpgate` 及 `JUMPGATE_*`。原選項和對應的 `JUMPWAF_*` 變數繼續有效，明確清空新變數會覆蓋舊值。滾動升級期間保留簽發通訊端、內部網橋和接收端別名。啟用單一登入時，舊 `/jumpwaf/` 入口透過同源 307 重新導向 `/jumpgate/`。關閉後兩個入口均回傳 404。

升級前備份原安裝程式、設定和資料卷。僅涉及名稱的範本變更可保留原自訂原則。受管路由有其他變更時，請先依候選檔案合併後再切換。如需回復，請還原完整的上一版本和設定快照。

## 升級前確認

| 部署條件 | Web 服務行為 |
| --- | --- |
| 社群版或沒有閘道器清單的安裝包 | 繼續使用 NGINX。舊配置中的企業版選項不會啟用閘道器。 |
| 帶閘道器清單的企業版 | `web:<版本>-ee` 內含兩個引擎。未設定或 `auto` 預設使用 JumpGate。升級保留明確選擇的 `nginx`。 |

安裝程式會將 `.env` 與 `compose/.env` 都連結到選定的 `config.txt`。更換 `JS_CONFIG_DIR` 後，安裝程式會修復舊連結。若其中一個路徑是一般檔案或目錄，請先核對與備份，將所需設定合入 `config.txt`，移走衝突檔案後再重試。

將新套件解壓至獨立目錄。保留 `/opt/current/installer` 指向的舊安裝目錄和原版映像檔。核對新版清單中的 `jumpgate_revision`。安裝器在資料庫遷移前驗證映像檔版本、提交編號和閘道器設定。`WEB_ENABLED=0` 的節點不啟用閘道器。舊環境使用本機 Video Worker 時，請先[部署獨立工作節點](jdmc.md#video-worker)。

升級前請備份應用資料、資料庫、站點證書和已有的 `$VOLUME_DIR/jumpgate` 目錄。檢查宿主機配置檔案，預設路徑為 `/opt/jumpserver/config/config.txt`。

- 核對 `HTTP_PORT`、`HTTPS_PORT`、`SSL_CERTIFICATE` 和 `SSL_CERTIFICATE_KEY`。證書和私鑰仍放在配置目錄下的 `nginx/cert`。指定的證書或金鑰缺失時預檢會停止。檢測到隨包示例金鑰時，JumpGate 會生成本機獨立證書。正式使用前請換成使用者信任的證書。
- 設定 `USE_LB=0` 時，將直接連線閘道器的負載均衡器地址寫入 `JUMPGATE_TRUSTED_PROXIES`，例如 `192.0.2.10/32,192.0.2.11/32`。限制入口只接受這些負載均衡器的流量，避免信任整個網路。`USE_LB=1` 使用直接連線方地址。
- 未設定負載平衡器信任網段、仍在使用舊版基本驗證或國密憑證不完整、發現不相容的 Web 掛載或缺少 Python 3.8 以上版本時，預檢會中止升級。原 NGINX 自訂指令和 TCP 連接埠需另行確認。
- 在維護時段操作。重建 Web 會中斷經過它的 WebSocket 和 TCP 連線，並清空 UDP 工作階段。請先確認沒有正在進行的資產操作。獨立資料高可用節點仍由 JDMC 控制切換和寫入。

升級雙引擎企業版時，資料庫備份失敗會停止無人值守升級，包括 JDMC 發起的升級。互動時直接按 Enter 或等待逾時也會停止。只有通過備份步驟後，安裝程式才會更新 JDMC 和虛擬應用程式資源。請先恢復備份能力。已驗證外部備份可還原時，可以明確確認繼續，或沿用 `SKIP_BACKUP_DB=1`。

新建備份目錄使用 `0700`，設定、資料庫和壓縮檔使用 `0600`。現有目錄與歷史備份權限保持不變，請檢查舊檔案權限和備份程式的讀取帳號。遇到同名檔案時會停止匯出並保留原件。

啟用了 Web、Core 和本機 Redis 或資料庫時，整套停機會先停止已啟用的應用程式，等背景工作退出後再關閉儲存服務。如果應用程式無法停止，安裝程式會保留儲存服務，請檢查應用程式日誌再重試。單獨停止某個服務和 `stop ignore_db` 的行為維持不變。

## TCP 與 UDP 入口

啟用企業版閘道的節點由 `jms_web` 統一發佈外部應用程式連接埠。只遷移已啟用的服務，XRDP 預設關閉。主機的原有位址與連接埠繼續生效，例如 `KOKO_SSH_PORT=10.20.30.40:22222`。容器內仍可直連原服務。僅繫結回送位址的連接埠、主機 SSH、本機資料庫與快取維持原路徑。社群版沿用原有連接埠對應。

| TCP | config.txt | Web | Docker |
| --- | --- | --- | --- |
| 2222 | `KOKO_SSH_PORT` | `koko-ssh` | `koko:2222` |
| 5001 | `KOKO_WEB_PROXY_PORT` | `koko-web-proxy` | `koko:5001` |
| 3389 | `RAZOR_RDP_PORT` | `razor-rdp` | `razor:3389` |
| 5525 | `MAGNUS_PORT` | `magnus-database` | `razor:5525` |
| 15900 | `NEC_VNC_PORT` | `nec-vnc` | `razor:15900` |
| 3390 | `XRDP_PORT` | `xrdp` | `xrdp:3390` |

閘道透過獨立的內部網路向 KoKo 和 Razor 傳送 PROXY v1。接收端只信任閘道在該網路上的單一 IPv4 位址。預設保留 `172.30.255.248/29`，若與現有網路衝突，請將 `JUMPGATE_STREAM_SUBNET` 設為未使用的私有 IPv4 /29。XRDP 使用原生通訊協定。

用戶端預設直接連線。只有前端負載平衡器確實傳送 PROXY 標頭時，才一起設定 `JUMPGATE_TCP_PROXY_STREAMS=koko-ssh,razor-rdp` 與 `JUMPGATE_TCP_TRUSTED_PROXIES=192.0.2.10/32`，換成實際的接聽名稱與信任來源。指定的入口要求信任來源傳送 PROXY v1 或 v2，其他來源和缺少標頭的連線均會遭到拒絕。HTTP 代理標頭的信任設定獨立管理。

預設不新增 UDP 連接埠。需要額外服務時，在 `config.txt` 同層目錄下建立 `jumpgate/streams.json`。請將範例位址換成主機的實際位址及閘道能存取的上游。TCP 和 UDP 可共用相同的連接埠號。UDP 依工作階段選擇上游，轉送原始資料包。上游看到閘道位址，原用戶端位址可從閘道日誌查看。

```json
{
  "branch-vpn": {
    "protocol": "udp",
    "published_address": "10.20.30.40:51820",
    "endpoints": ["vpn-a:51820", "vpn-b:51820"],
    "allow_cidrs": ["10.20.0.0/16"],
    "idle_timeout_ms": 60000,
    "max_sessions": 512
  }
}
```

安裝程式同時產生 Docker 對應與接聽設定。變更位址、通訊協定或連接埠後，請在維護時段依序執行下列命令。`streams` 會核對實際對應與執行中的接聽，再列出路徑。拓撲中的上游解析狀態與工作階段統計可協助排查。升級備份也會儲存 `streams.json`，整版還原時將該檔案還原至原設定目錄的 `jumpgate/` 子目錄。

```sh
./jmsctl.sh gateway check
./jmsctl.sh gateway apply
./jmsctl.sh gateway streams
./jmsctl.sh gateway ctl topology
./jmsctl.sh gateway ctl logs --protocol tcp --limit 20
./jmsctl.sh gateway ctl logs --protocol udp --limit 20
```

## 升級與驗證

在新安裝器目錄執行以下命令。首次安裝時將 `upgrade` 換成 `install`。

```sh
./jmsctl.sh upgrade
./jmsctl.sh start
./jmsctl.sh gateway status
./jmsctl.sh gateway streams
./jmsctl.sh gateway ctl ready
```

最後一條命令僅適用於執行中的 JumpGate。確認入口、登入、Web 終端、授權錄影下載、JDMC 和資產會話。Web 訪問日誌位於 `$VOLUME_DIR/nginx/data/logs/jumpgate/`。

執行中的單機站台會先核對上一版的 Web 映像檔，暫停業務寫入，再以實際連接埠驗證新閘道器，通過後才遷移資料庫。已停機、備機、相同版本重試和 PostgreSQL 跨主要版本升級使用隔離的啟動探測，不提前開放連接埠。兩種情況都應安排維護時段。

啟動整套服務時，安裝程式會等待本機已啟用的 Core、KoKo、Kael 和 Razor 就緒，最長等待 `CONTAINER_HEALTH_TIMEOUT` 秒。上游逾時會傳回失敗，保留已生效的 JumpGate 和防護策略。單獨啟動 `web` 只檢查閘道器本身。

服務啟動後，用最終站點的網域名稱和 HTTPS 連接埠驗證實際請求。以下指令將連線導向本機，保留原有 Host 和 TLS 驗證。

```sh
python3 scripts/check-web-gateway.py https://jms.example.org --connect-ip 127.0.0.1
```

需要 Python 3.8 或更高版本及 curl。使用私有 CA 時加 `--ca /path/to/ca.pem`。開啟控制檯單一登入或 Razor 時分別加 `--sso`、`--razor`。僅在停用 Kael 時加 `--no-kael`，站點同時不提供 KoKo 和 Kael 時加 `--no-koko`。指令碼檢查 Core、資料庫、Redis、KoKo、`/kael/health/ready`、頁面入口和匿名 API 權限，失敗時傳回非零結束代碼。指令碼不傳送登入憑證。請另外驗證實際登入、WebSocket、資產連線及錄影回放。

## 整版還原

- 預檢失敗時，維持原版本執行，依照錯誤提示修正後重新升級。
- 執行中的單機在資料庫遷移前啟用失敗時，安裝器會嘗試還原原始設定、閘道器原則和上一版執行中的服務。即使還原成功，升級仍會傳回失敗。請驗證版本號、容器健康狀態、登入、資產連線與錄影播放。JDMC 在允許還原時使用上一版安裝目錄和升級前的執行清單。
- 資料庫遷移開始後暫停寫入，優先重試相同版本。若需退回，請完整還原上一版安裝目錄、映像檔、設定、憑證、原則、應用程式資料與對應的資料庫備份。共用資料庫的節點須一併處理，禁止將舊應用程式直接連線到部分遷移的資料庫。

同版本可透過 `gateway apply` 切換引擎。啟動失敗不會自動停用 JumpGate 防護。版本還原仍需依照上述步驟完整復原。

備份配置時，安裝器在配置備份檔案旁的 `.conf.jumpgate` 私有目錄儲存生效策略和模板基線。該快照不含初始密碼交付檔案和證書庫。若只剩基線，請從備份恢復生效策略。若策略和模板同時變化，先用 `./jmsctl.sh gateway render` 檢視新模板，與 `jumpgate/config/gateway.toml.installer-defaults` 對比，將需要的改動合入 `gateway.toml`，再用乾淨的新模板更新基線。保留原有屬主和許可權，執行 `gateway check` 後重試。不要用新模板覆蓋已定製的策略。

## 企業版控制檯

啟用前請複核擁有 `rbac.view_jdmc` 的使用者和角色。此權限名稱中雖然有「檢視」，透過它進入的閘道工作階段可以修改設定。

使用配套的企業版 Core、Web 和 Lina，Core 與 Web 需要在同一臺主機。配置唯一的 HTTPS 來源，例如 `JUMPGATE_SSO_ORIGIN=https://jumpserver.example.com`。使用非預設埠時寫上埠號，預設 443 埠省略，末尾不加路徑和斜槓。在本機啟用 HTTPS 或透過可信負載均衡器終止 TLS。執行 `./jmsctl.sh gateway check` 和 `./jmsctl.sh gateway apply`。從該地址登入 JumpServer，已解鎖且擁有 `rbac.view_jdmc` 許可權的使用者可以從系統設定開啟閘道器控制檯。Core 透過獨立的 Unix 套接字申請短時一次性票據。刪除該配置並重新應用閘道器可關閉入口。

本地維護時執行 `./jmsctl.sh gateway console`。臨時密碼控制檯預設只監聽 `127.0.0.1:39090`，中斷命令後關閉。遠端維護請使用 SSH 本地轉發。首次密碼由 root 從 `$VOLUME_DIR/jumpgate/bootstrap/initial-password` 讀取，妥善儲存後刪除交付檔案。不要公開管理埠或向其他服務掛載閘道器管理套接字。
