# JumpServer Video Worker 独立离线安装

这个包只运行录像转换与分析组件。准备同架构的 Linux、Docker Engine 和支持 `--wait` 的 Compose v2。升级前先暂停新任务，确认队列已经排空，备份旧数据目录。禁止两个 worker 同时写同一目录。

1. 从可信渠道核对安装包 SHA-256，在私网主机解压。进入目录，以 root 执行 `./workerctl.sh verify` 和 `./workerctl.sh init`。
2. 编辑权限为 0600 的 `worker.env`，填写唯一的 `NAME`、容器能够访问的 `CORE_HOST`、本机私网地址 `VIDEO_WORKER_BIND_IP`。使用 Core 的 `BOOTSTRAP_TOKEN` 完成首次注册。每行 `KEY=value`，不加引号。默认只监听回环地址，正式使用必须填写 KoKo 或 Lion 可达的私网 IPv4。防火墙仅允许这些服务访问 TCP 9000。若 Core 使用私有 CA，请将可信 CA 公钥证书以 `core-ca.crt` 存在本目录，权限 0644。地址应与证书匹配，且在容器内可以解析。不要复制私钥。
3. 执行 `./workerctl.sh install`。脚本会校验并导入本地镜像，使用独立的 Compose 项目启动，等待健康检查。默认开启组件认证，关闭独立管理页面。`full` 包含 OCR，`transcode_only` 仅转码。
4. 运行 `./workerctl.sh status`，在 Core 组件监控确认注册和心跳。确认 `/srv/jumpserver-video-worker/data/keys/.access_key` 已生成后，清空 `worker.env` 中的 `BOOTSTRAP_TOKEN`，执行 `./workerctl.sh restart`。持久化整个 data 目录，包含注册身份、任务队列和索引。升级时将原配置安全复制到新目录，保留 data，执行新版本 `./workerctl.sh install`。
5. 从 KoKo 或 Lion 所在网络确认 `http://<worker-private-ip>:9000/video-worker/health/` 可用。在 JumpServer 的 `config.txt` 中设置以下选项，重启 KoKo。单独部署的 Lion 也需配置投递地址。完成一次录像并确认回放正常后再处理旧环境。

```ini
VIDEO_WORKER_ENABLED=0
ENABLE_VIDEO_WORKER=true
VIDEO_WORKER_HOST=http://<worker-private-ip>:9000
```

旧版安装器中的 `VIDEO_WORKER_ENABLED` 仅控制内置容器。不要在新旧两端同时使用同一注册身份。迁移既有队列时，应先停旧实例，完整复制原 `VOLUME_DIR/video-worker/data` 到独立主机的上述目录，并保留 UID/GID 10001:10001 和文件权限。已有注册密钥时无需再次填写注册令牌。

使用 `./workerctl.sh stop` 和 `./workerctl.sh start` 独立管理，停止不会删除数据。主程序升级、启停与卸载都不会管理独立项目。
