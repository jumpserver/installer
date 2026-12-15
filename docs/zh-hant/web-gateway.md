# 企業版 Web 閘道器

[English](../web-gateway.md) · [简体中文](../zh-hans/web-gateway.md) · [繁體中文](web-gateway.md)

## 升級前確認

| 部署條件 | Web 服務行為 |
| --- | --- |
| 社群版或沒有閘道器清單的安裝包 | 繼續使用 NGINX。舊配置中的企業版選項不會啟用閘道器。 |
| 攜帶閘道器的企業版，未設定 `WEB_GATEWAY` 或設定為 `auto` | 標準部署自動啟用 JumpWAF，遇到下文的相容性問題時保留 NGINX。 |
| 攜帶閘道器的企業版，`WEB_GATEWAY=nginx` | 保留 NGINX，等待手動切換。 |
| 攜帶閘道器的企業版，`WEB_GATEWAY=jumpwaf` | 明確要求 JumpWAF，啟動失敗時報告錯誤，不自動降級。 |

安裝程式會將 `.env` 與 `compose/.env` 都連結到選定的 `config.txt`。更換 `JS_CONFIG_DIR` 後，安裝程式會修復舊連結。若其中一個路徑是一般檔案或目錄，請先核對與備份，將所需設定合入 `config.txt`，移走衝突檔案後再重試。

企業版離線包需要包含同版本的兩個 Web 映象，清單中應有 `jumpwaf_revision`。安裝器會核對映象版本和提交號，在資料庫遷移前使用臨時配置、禁用網路的容器和實際閘道器程式完成預檢。設定了 `WEB_ENABLED=0` 的節點不切換閘道器。

升級前請備份應用資料、資料庫、站點證書和已有的 `$VOLUME_DIR/jumpwaf` 目錄。檢查宿主機配置檔案，預設路徑為 `/opt/jumpserver/config/config.txt`。

- 核對 `HTTP_PORT`、`HTTPS_PORT`、`SSL_CERTIFICATE` 和 `SSL_CERTIFICATE_KEY`。證書和私鑰仍放在配置目錄下的 `nginx/cert`。指定的證書或金鑰缺失時預檢會停止。檢測到隨包示例金鑰時，JumpWAF 會生成本機獨立證書。正式使用前請換成使用者信任的證書。
- 設定 `USE_LB=0` 時，將直接連線閘道器的負載均衡器地址寫入 `JUMPWAF_TRUSTED_PROXIES`，例如 `192.0.2.10/32,192.0.2.11/32`。限制入口只接受這些負載均衡器的流量，避免信任整個網路。`USE_LB=1` 使用直接連線方地址。
- 自動遷移遇到未指定可信代理的負載均衡配置、舊版基礎認證、國密證書或缺少 Python 3.8 及以上版本時，會保留 NGINX。顯式啟用 JumpWAF 前需要解決這些問題。自定義掛載、NGINX 指令和已由舊閘道器接管的 TCP 埠需要單獨核對。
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

首次從已識別的 NGINX 自動遷移時，安裝器記錄一次性待確認狀態。若 Web 健康檢查失敗，安裝器會嘗試恢復新版本隨包提供的 NGINX，保留策略並以非零狀態退出。已啟用的 JumpWAF 或明確指定的 JumpWAF 出現故障時不會自動降級。預檢失敗時不會執行資料庫遷移。

啟動整套服務時，安裝程式會等待本機已啟用的 Core、KoKo、Kael 和 Razor 就緒，最長等待 `CONTAINER_HEALTH_TIMEOUT` 秒。上游逾時會傳回失敗，保留已生效的 JumpWAF 和防護策略。單獨啟動 `web` 只檢查閘道器本身。

服務啟動後，用最終站點的網域名稱和 HTTPS 連接埠驗證實際請求。以下指令將連線導向本機，保留原有 Host 和 TLS 驗證。

```sh
python3 scripts/check-web-gateway.py https://jms.example.org --connect-ip 127.0.0.1
```

需要 Python 3.8 或更高版本及 curl。使用私有 CA 時加 `--ca /path/to/ca.pem`。開啟控制檯單一登入或 Razor 時分別加 `--sso`、`--razor`。僅在停用 Kael 時加 `--no-kael`，站點同時不提供 KoKo 和 Kael 時加 `--no-koko`。指令碼檢查 Core、資料庫、Redis、KoKo、`/kael/health/ready`、頁面入口和匿名 API 權限，失敗時傳回非零結束代碼。指令碼不傳送登入憑證。請另外驗證實際登入、WebSocket、資產連線及錄影回放。

## 回退與重新啟用

切回 NGINX 後，JumpWAF 設定會保留在磁碟上，防護規則和控制檯單一登入暫停生效。依賴這些規則的站點應在切換前部署等效防護或限制存取。

```sh
./jmsctl.sh gateway nginx
./jmsctl.sh gateway status
WEB_GATEWAY=jumpwaf ./jmsctl.sh load_image
./jmsctl.sh gateway check
./jmsctl.sh gateway jumpwaf
```

前兩條命令用於回退 Web。後三條適用於映象尚未載入時啟用 JumpWAF。成功的選擇會寫回配置檔案。若票據套接字或登入來源變化，切換時會重建 Core。Web 回退不會恢復資料庫和舊軟體版本，NGINX 也不會執行 JumpWAF 的防護規則。

備份配置時，安裝器在配置備份檔案旁的 `.conf.jumpwaf` 私有目錄儲存生效策略和模板基線。該快照不含初始密碼交付檔案和證書庫。若只剩基線，請從備份恢復生效策略。若策略和模板同時變化，先用 `./jmsctl.sh gateway render` 檢視新模板，與 `jumpwaf/config/gateway.toml.installer-defaults` 對比，將需要的改動合入 `gateway.toml`，再用乾淨的新模板更新基線。保留原有屬主和許可權，執行 `gateway check` 後重試。不要用新模板覆蓋已定製的策略。

## 企業版控制檯

啟用前請複核擁有 `rbac.view_jdmc` 的使用者和角色。此權限名稱中雖然有「檢視」，透過它進入的閘道工作階段可以修改設定。

使用配套的企業版 Core、Web 和 Lina，Core 與 Web 需要在同一臺主機。配置唯一的 HTTPS 來源，例如 `JUMPWAF_SSO_ORIGIN=https://jumpserver.example.com`。使用非預設埠時寫上埠號，預設 443 埠省略，末尾不加路徑和斜槓。在本機啟用 HTTPS 或透過可信負載均衡器終止 TLS。執行 `./jmsctl.sh gateway check` 和 `./jmsctl.sh gateway jumpwaf`。從該地址登入 JumpServer，已解鎖且擁有 `rbac.view_jdmc` 許可權的使用者可以從系統設定開啟閘道器控制檯。Core 透過獨立的 Unix 套接字申請短時一次性票據。刪除該配置並重新應用閘道器可關閉入口。

本地維護時執行 `./jmsctl.sh gateway console`。臨時密碼控制檯預設只監聽 `127.0.0.1:39090`，中斷命令後關閉。遠端維護請使用 SSH 本地轉發。首次密碼由 root 從 `$VOLUME_DIR/jumpwaf/bootstrap/initial-password` 讀取，妥善儲存後刪除交付檔案。不要公開管理埠或向其他服務掛載閘道器管理套接字。
