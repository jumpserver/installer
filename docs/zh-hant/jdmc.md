# 企業版 JDMC

[English](../jdmc.md) · [简体中文](../zh-hans/jdmc.md) · [繁體中文](jdmc.md)

設定 `USE_XPACK=1` 的企業版節點透過主機 systemd 執行 `jdmc.service`。安裝器從對應版本的 JDMC 映像檔擷取 `/dist` 並執行安裝指令碼，企業版離線安裝包包含此映像檔。

安裝及升級時，安裝程式會檢查 `keepalived`、`ip` 和 `ping`，並透過主機的套件管理器補齊缺少的指令。離線節點可使用本機套件來源或預先安裝依賴。JDMC 負責自身 Keepalived 實例的啟停與主備切換。若依賴仍有缺漏，會顯示警告並繼續單機部署。

## 啟動與 Core 通訊

安裝器在 Core 資料庫遷移前啟動 JDMC。Core 尚未啟動或回呼憑證尚未就緒時，主機 root 仍可透過 PAM 登入。Core 透過 JDMC 的 HTTPS 管理連接埠（預設 `9898`）回呼，驗證伺服器憑證並使用 Bearer Token 認證。JDMC 使用本機節點金鑰簽署請求。每次建立連線時，JDMC 透過本機 Docker 通訊端查詢 `jms_core` 在 `jms_net` 上的目前位址，直接連線至容器的 `8080` 連接埠。

Core 和 Celery 將 `config/core/` 唯讀掛載到 `/run/jdmc-core/`。JDMC 在主機直接讀取相同的節點身分，回呼憑證和私鑰位於 `.installer/transport/callback/`。升級時沿用本節點的名稱、金鑰和 CA。變更 `JDMC_WEB_ADDR` 後執行 `./jmsctl.sh restart jdmc`，若回呼位址對應有變更，再重建 Core 和 Celery。

透過 `./jmsctl.sh start jdmc`、`restart jdmc`、`stop jdmc`、`status jdmc` 和 `tail jdmc` 管理主機服務。整組服務的啟停預設包含 JDMC，傳入 `--skip-jdmc` 可單獨操作業務服務。

## 資料與升級

JDMC 資料位於 `VOLUME_DIR` 同層的 `jdmc` 目錄。既有單機容器版切換時，安裝器先檢查主機安裝包和實際掛載路徑，停止舊容器，待 systemd 啟動主機服務後移除舊容器。獨立備份磁碟沿用原位置。在主機 JDMC 的 HA 頁面管理 VIP 選舉和主備交接。

## 服務準備

元件的目錄、權限和金鑰初始化統一由安裝器負責：

```bash
./jmsctl.sh prepare ansible-executor
./jmsctl.sh prepare --containers jms_ansible_executor
```

不指定服務時準備所有已啟用服務。`--containers` 必須指定已停止的容器，依容器實際使用的鏡像和執行使用者準備，適用於 JDMC 主備及元件修補後的啟動。此命令不啟動或重建業務容器，不改寫設定或執行資料庫操作。

## Video Worker

企業版採用與 Panda 相同的分發方式。主機把驗證過的映像檔儲存在 `$VOLUME_DIR/core/data/video-worker/`，不匯入 Docker，也不啟動 worker。社群版不包含此映像檔，並強制關閉 KoKo 投遞。

若舊站台已啟用錄影投遞，請先清空舊佇列。從**新版**安裝目錄執行以下指令，使用尚不存在的絕對路徑。匯出內容不包含 Core 金鑰或舊佇列。

```sh
./jmsctl.sh video-worker export /opt/video-worker-node
```

將目錄複製到相同架構的獨立 Linux 節點，準備 Docker Engine 和支援 `--wait` 的 Compose v2，依照目錄內的 `README.md` 操作。執行 `./workerctl.sh init`，在權限為 0600 的 `worker.env` 中填入唯一名稱、可連線的 Core 位址、私網 IPv4 和首次註冊權杖。執行 `./workerctl.sh install`，確認心跳後清空權杖並執行 `./workerctl.sh restart`。僅允許授權的 KoKo 或 Lion 存取 TCP 9000。

升級主機前在 `config.txt` 設定以下兩項，位址改成 KoKo 可存取的實際位址。

```ini
ENABLE_VIDEO_WORKER=true
VIDEO_WORKER_HOST=http://192.168.10.20:9000
```

預設不投遞。啟用後位址為空或仍指向舊容器時，預檢會在停止服務前中止。原 `VIDEO_WORKER_ENABLED` 已停用。升級保留舊 `$VOLUME_DIR/video-worker/data` 目錄。如需遷移資料和註冊身分，請先停止舊執行個體。工作節點的持久化目錄為 `/srv/jumpserver-video-worker/data`，擁有者和群組均為 10001。確認註冊和播放正常後再處理備份。使用 JDMC 從內建 worker 升級時，需使用能識別新版服務清單的升級套件。
