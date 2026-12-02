# 企业版 JDMC

[English](../jdmc.md) · [简体中文](jdmc.md) · [繁體中文](../zh-hant/jdmc.md)

设置 `USE_XPACK=1` 的企业版节点通过宿主机 systemd 运行 `jdmc.service`。安装器从对应版本的 JDMC 镜像提取 `/dist` 并执行安装脚本，企业版离线包包含该镜像。

安装和升级时，安装器会检查 `keepalived`、`ip` 和 `ping`，并通过宿主机的软件包管理器补齐缺少的命令。离线节点可使用本地软件源或提前安装依赖。安装器保留已有的 Keepalived 配置，新装的系统服务保持禁用。依赖未补齐时会告警，单机部署继续。

## 启动与 Core 通信

安装器在 Core 数据库迁移前启动 JDMC。Core 未启动或回调证书未就绪时，宿主 root 仍可通过 PAM 登录。Core 通过 JDMC 的 HTTPS 管理端口（默认 `9898`）回调，校验服务端证书并使用 Bearer Token 认证。JDMC 使用本机节点密钥签名。每次建立连接时，JDMC 通过本机 Docker 套接字查询 `jms_core` 在 `jms_net` 上的当前地址，直连容器的 `8080` 端口。

Core 和 Celery 将 `config/core/` 只读挂载到 `/run/jdmc-core/`。JDMC 在宿主机直接读取同一份节点身份，回调证书和私钥位于 `.installer/transport/callback/`。升级时沿用本节点的名称、密钥和 CA。修改 `JDMC_WEB_ADDR` 后执行 `./jmsctl.sh restart jdmc`，如果回调地址映射有变化，再重建 Core 和 Celery。

使用 `./jmsctl.sh start jdmc`、`restart jdmc`、`stop jdmc`、`status jdmc` 和 `tail jdmc` 管理宿主服务。整套服务的启停默认包含 JDMC，传入 `--skip-jdmc` 可以单独操作业务服务。

## 数据与升级

JDMC 数据位于 `VOLUME_DIR` 同级的 `jdmc` 目录。已有单机容器版切换时，安装器先检查宿主安装包和实际挂载路径，停止旧容器，待 systemd 启动宿主服务后移除旧容器。独立备份盘沿用原位置。使用容器主备的节点应先完成交接并退出 VIP 选举。宿主机 JDMC 的 HA 页面负责 VIP 选举和主备交接。使用旧 HA 脚本的节点应先用原版本退出主备，再切换。

## 服务准备

组件的目录、权限和密钥初始化统一由安装器负责：

```bash
./jmsctl.sh prepare ansible-executor video-worker
./jmsctl.sh prepare --containers jms_ansible_executor jms_video-worker
```

不指定服务时准备所有已启用服务。`--containers` 必须指定已停止的容器，按容器实际使用的镜像和运行用户准备，适用于 JDMC 主备及组件补丁后的启动。此命令不启动或重建业务容器，不改写配置或执行数据库操作。

## Video Worker

video-worker 的 Compose service、容器名和配置键统一使用该名称。设置 `VIDEO_WORKER_ENABLED=0` 可禁用本地容器，但不会关闭 KoKo 的录像转码提交；还需要同时设置 `ENABLE_VIDEO_WORKER=true`，KoKo 才会提交录像。容器内默认地址为 `VIDEO_WORKER_HOST=http://video-worker:9000`。

如果 worker 独立部署，设置 `VIDEO_WORKER_ENABLED=0`、`ENABLE_VIDEO_WORKER=true`，并将 `VIDEO_WORKER_HOST` 设置为 KoKo 容器可访问的外部地址。安装器仅在 `USE_XPACK=1` 时启用此功能；`USE_XPACK=0` 时会强制关闭 KoKo 的 worker 投递。`USE_XPACK` 是组件部署模式，不代表许可证校验。旧版本的 `VIDEO_ENABLED`、`VIDEO_ENABLE` 以及 `${VOLUME_DIR}/video` 数据目录会在升级时迁移。

单独管理 worker：

```bash
./jmsctl.sh video-worker {start|stop|restart|status}
```
