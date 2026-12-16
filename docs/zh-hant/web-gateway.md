# 企業版 Web 閘道器

[English](../web-gateway.md) · [简体中文](../zh-hans/web-gateway.md) · [繁體中文](web-gateway.md)

## 升級前確認

| 部署條件 | Web 服務行為 |
| --- | --- |
| 社群版或沒有閘道器清單的安裝包 | 繼續使用 NGINX。舊配置中的企業版選項不會啟用閘道器。 |
| 含閘道器清單的企業版 | 唯一的 Web 映像檔為 `jumpwaf:<版本>-ee`。預檢通過後，升級會將舊 `WEB_GATEWAY=nginx` 遷移為 `jumpwaf`。 |

安裝程式會將 `.env` 與 `compose/.env` 都連結到選定的 `config.txt`。更換 `JS_CONFIG_DIR` 後，安裝程式會修復舊連結。若其中一個路徑是一般檔案或目錄，請先核對與備份，將所需設定合入 `config.txt`，移走衝突檔案後再重試。

將新套件解壓至獨立目錄。保留 `/opt/current/installer` 指向的舊安裝目錄和原版映像檔。核對新版清單中的 `jumpwaf_revision`。安裝器在資料庫遷移前驗證映像檔版本、提交編號和閘道器設定。`WEB_ENABLED=0` 的節點不啟用閘道器。舊環境使用本機 Video Worker 時，請先[部署獨立工作節點](jdmc.md#video-worker)。

升級前請備份應用資料、資料庫、站點證書和已有的 `$VOLUME_DIR/jumpwaf` 目錄。檢查宿主機配置檔案，預設路徑為 `/opt/jumpserver/config/config.txt`。

- 核對 `HTTP_PORT`、`HTTPS_PORT`、`SSL_CERTIFICATE` 和 `SSL_CERTIFICATE_KEY`。證書和私鑰仍放在配置目錄下的 `nginx/cert`。指定的證書或金鑰缺失時預檢會停止。檢測到隨包示例金鑰時，JumpWAF 會生成本機獨立證書。正式使用前請換成使用者信任的證書。
- 設定 `USE_LB=0` 時，將直接連線閘道器的負載均衡器地址寫入 `JUMPWAF_TRUSTED_PROXIES`，例如 `192.0.2.10/32,192.0.2.11/32`。限制入口只接受這些負載均衡器的流量，避免信任整個網路。`USE_LB=1` 使用直接連線方地址。
- 未設定負載平衡器信任網段、仍在使用舊版基本驗證或國密憑證、發現不相容的 Web 掛載或缺少 Python 3.8 以上版本時，預檢會中止升級。原 NGINX 自訂指令和 TCP 連接埠需另行確認。
- 在維護視窗操作。替換 Web 會斷開已有 WebSocket 連線。SSH、RDP、VNC、資料庫和 Docker 內部埠仍由原服務負責。獨立資料高可用節點由 JDMC 控制切換和寫入。

當升級計畫使用 JumpWAF 時，資料庫備份失敗會停止無人值守升級，包括 JDMC 發起的升級。互動時直接按 Enter 或等待逾時也會停止。只有通過備份步驟後，安裝程式才會更新 JDMC 和虛擬應用程式資源。請先恢復備份能力。已驗證外部備份可還原時，可以明確確認繼續，或沿用 `SKIP_BACKUP_DB=1`。使用 NGINX 時保留原確認方式。

新建備份目錄使用 `0700`，設定、資料庫和壓縮檔使用 `0600`。現有目錄與歷史備份權限保持不變，請檢查舊檔案權限和備份程式的讀取帳號。遇到同名檔案時會停止匯出並保留原件。

啟用了 JumpWAF、Core 和本機 Redis 或資料庫時，整套停機會先停止已啟用的應用程式，等背景工作退出後再關閉儲存服務。如果應用程式無法停止，安裝程式會保留儲存服務，請檢查應用程式日誌再重試。單獨停止某個服務和 `stop ignore_db` 的行為維持不變。

## 升級與驗證

在新安裝器目錄執行以下命令。首次安裝時將 `upgrade` 換成 `install`。

```sh
./jmsctl.sh upgrade
./jmsctl.sh start
./jmsctl.sh gateway status
./jmsctl.sh gateway ctl ready
```

最後一條命令僅適用於執行中的 JumpWAF。確認入口、登入、Web 終端、授權錄影下載、JDMC 和資產會話。Web 訪問日誌位於 `$VOLUME_DIR/nginx/data/logs/jumpwaf/`。

執行中的單機站台會先核對上一版的 Web 映像檔，暫停業務寫入，再以實際連接埠驗證新閘道器，通過後才遷移資料庫。已停機、備機、相同版本重試和 PostgreSQL 跨主要版本升級使用隔離的啟動探測，不提前開放連接埠。兩種情況都應安排維護時段。

啟動整套服務時，安裝程式會等待本機已啟用的 Core、KoKo、Kael 和 Razor 就緒，最長等待 `CONTAINER_HEALTH_TIMEOUT` 秒。上游逾時會傳回失敗，保留已生效的 JumpWAF 和防護策略。單獨啟動 `web` 只檢查閘道器本身。

服務啟動後，用最終站點的網域名稱和 HTTPS 連接埠驗證實際請求。以下指令將連線導向本機，保留原有 Host 和 TLS 驗證。

```sh
python3 scripts/check-web-gateway.py https://jms.example.org --connect-ip 127.0.0.1
```

需要 Python 3.8 或更高版本及 curl。使用私有 CA 時加 `--ca /path/to/ca.pem`。開啟控制檯單一登入或 Razor 時分別加 `--sso`、`--razor`。僅在停用 Kael 時加 `--no-kael`，站點同時不提供 KoKo 和 Kael 時加 `--no-koko`。指令碼檢查 Core、資料庫、Redis、KoKo、`/kael/health/ready`、頁面入口和匿名 API 權限，失敗時傳回非零結束代碼。指令碼不傳送登入憑證。請另外驗證實際登入、WebSocket、資產連線及錄影回放。

## 整版還原

- 預檢失敗時，維持原版本執行，依照錯誤提示修正後重新升級。
- 執行中的單機在資料庫遷移前啟用失敗時，安裝器會嘗試還原原始設定、閘道器原則和上一版執行中的服務。即使還原成功，升級仍會傳回失敗。請驗證版本號、容器健康狀態、登入、資產連線與錄影播放。JDMC 在允許還原時使用上一版安裝目錄和升級前的執行清單。
- 資料庫遷移開始後暫停寫入，優先重試相同版本。若需退回，請完整還原上一版安裝目錄、映像檔、設定、憑證、原則、應用程式資料與對應的資料庫備份。共用資料庫的節點須一併處理，禁止將舊應用程式直接連線到部分遷移的資料庫。

企業版套件沒有切回同版本 NGINX 的指令。修改閘道器設定後先執行 `./jmsctl.sh gateway check`，再執行 `./jmsctl.sh gateway apply`。升級後啟動失敗時，依照記錄修正或執行整版還原。

備份配置時，安裝器在配置備份檔案旁的 `.conf.jumpwaf` 私有目錄儲存生效策略和模板基線。該快照不含初始密碼交付檔案和證書庫。若只剩基線，請從備份恢復生效策略。若策略和模板同時變化，先用 `./jmsctl.sh gateway render` 檢視新模板，與 `jumpwaf/config/gateway.toml.installer-defaults` 對比，將需要的改動合入 `gateway.toml`，再用乾淨的新模板更新基線。保留原有屬主和許可權，執行 `gateway check` 後重試。不要用新模板覆蓋已定製的策略。

## 企業版控制檯

啟用前請複核擁有 `rbac.view_jdmc` 的使用者和角色。此權限名稱中雖然有「檢視」，透過它進入的閘道工作階段可以修改設定。

使用配套的企業版 Core、Web 和 Lina，Core 與 Web 需要在同一臺主機。配置唯一的 HTTPS 來源，例如 `JUMPWAF_SSO_ORIGIN=https://jumpserver.example.com`。使用非預設埠時寫上埠號，預設 443 埠省略，末尾不加路徑和斜槓。在本機啟用 HTTPS 或透過可信負載均衡器終止 TLS。執行 `./jmsctl.sh gateway check` 和 `./jmsctl.sh gateway apply`。從該地址登入 JumpServer，已解鎖且擁有 `rbac.view_jdmc` 許可權的使用者可以從系統設定開啟閘道器控制檯。Core 透過獨立的 Unix 套接字申請短時一次性票據。刪除該配置並重新應用閘道器可關閉入口。

本地維護時執行 `./jmsctl.sh gateway console`。臨時密碼控制檯預設只監聽 `127.0.0.1:39090`，中斷命令後關閉。遠端維護請使用 SSH 本地轉發。首次密碼由 root 從 `$VOLUME_DIR/jumpwaf/bootstrap/initial-password` 讀取，妥善儲存後刪除交付檔案。不要公開管理埠或向其他服務掛載閘道器管理套接字。
