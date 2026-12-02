# 企業版 JDMC

[English](../jdmc.md) · [简体中文](../zh-hans/jdmc.md) · [繁體中文](jdmc.md)

設定 `USE_XPACK=1` 的企業版節點透過主機 systemd 執行 `jdmc.service`。安裝器從對應版本的 JDMC 映像檔擷取 `/dist` 並執行安裝指令碼，企業版離線安裝包包含此映像檔。

安裝及升級時，安裝程式會檢查 `keepalived`、`ip` 和 `ping`，並透過主機的套件管理器補齊缺少的指令。離線節點可使用本機套件來源或預先安裝依賴。安裝程式會保留既有的 Keepalived 設定，新裝的系統服務保持停用。若依賴仍有缺漏，會顯示警告並繼續單機部署。

## 啟動與 Core 通訊

安裝器在 Core 資料庫遷移前啟動 JDMC。Core 尚未啟動或回呼憑證尚未就緒時，主機 root 仍可透過 PAM 登入。Core 透過 JDMC 的 HTTPS 管理連接埠（預設 `9898`）回呼，驗證伺服器憑證並使用 Bearer Token 認證。JDMC 使用本機節點金鑰簽署請求。每次建立連線時，JDMC 透過本機 Docker 通訊端查詢 `jms_core` 在 `jms_net` 上的目前位址，直接連線至容器的 `8080` 連接埠。

Core 和 Celery 將 `config/core/` 唯讀掛載到 `/run/jdmc-core/`。JDMC 在主機直接讀取相同的節點身分，回呼憑證和私鑰位於 `.installer/transport/callback/`。升級時沿用本節點的名稱、金鑰和 CA。變更 `JDMC_WEB_ADDR` 後執行 `./jmsctl.sh restart jdmc`，若回呼位址對應有變更，再重建 Core 和 Celery。

透過 `./jmsctl.sh start jdmc`、`restart jdmc`、`stop jdmc`、`status jdmc` 和 `tail jdmc` 管理主機服務。整組服務的啟停預設包含 JDMC，傳入 `--skip-jdmc` 可單獨操作業務服務。

## 資料與升級

JDMC 資料位於 `VOLUME_DIR` 同層的 `jdmc` 目錄。既有單機容器版切換時，安裝器先檢查主機安裝包和實際掛載路徑，停止舊容器，待 systemd 啟動主機服務後移除舊容器。獨立備份磁碟沿用原位置。使用容器主備的節點應先完成交接並退出 VIP 選舉。在主機 JDMC 的 HA 頁面管理 VIP 選舉和主備交接。使用舊 HA 指令碼的節點應先透過原版本退出主備，再切換。

## 服務準備

元件的目錄、權限和金鑰初始化統一由安裝器負責：

```bash
./jmsctl.sh prepare ansible-executor video-worker
./jmsctl.sh prepare --containers jms_ansible_executor jms_video-worker
```

不指定服務時準備所有已啟用服務。`--containers` 必須指定已停止的容器，依容器實際使用的鏡像和執行使用者準備，適用於 JDMC 主備及元件修補後的啟動。此命令不啟動或重建業務容器，不改寫設定或執行資料庫操作。

## Video Worker

video-worker 的 Compose service、容器名稱和設定鍵統一使用該名稱。設定 `VIDEO_WORKER_ENABLED=0` 可停用本機容器，但不會關閉 KoKo 的錄影轉碼提交；還需要同時設定 `ENABLE_VIDEO_WORKER=true`，KoKo 才會提交錄影。容器內預設位址為 `VIDEO_WORKER_HOST=http://video-worker:9000`。

如果 worker 獨立部署，設定 `VIDEO_WORKER_ENABLED=0`、`ENABLE_VIDEO_WORKER=true`，並將 `VIDEO_WORKER_HOST` 設定為 KoKo 容器可存取的外部位址。安裝器僅在 `USE_XPACK=1` 時啟用此功能；`USE_XPACK=0` 時會強制關閉 KoKo 的 worker 投遞。`USE_XPACK` 是元件部署模式，不代表授權驗證。舊版的 `VIDEO_ENABLED`、`VIDEO_ENABLE` 以及 `${VOLUME_DIR}/video` 資料目錄會在升級時遷移。

單獨管理 worker：

```bash
./jmsctl.sh video-worker {start|stop|restart|status}
```
