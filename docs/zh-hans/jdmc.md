# 企业版 JDMC

[English](../jdmc.md) · [简体中文](jdmc.md) · [繁體中文](../zh-hant/jdmc.md)

设置 `USE_XPACK=1` 的企业版节点通过宿主机 systemd 运行 `jdmc.service`。安装器从对应版本的 JDMC 镜像提取 `/dist` 并执行安装脚本，企业版离线包包含该镜像。

安装和升级时，安装器会检查 `keepalived`、`ip` 和 `ping`，并通过宿主机的软件包管理器补齐缺少的命令。离线节点可使用本地软件源或提前安装依赖。JDMC 负责自身 Keepalived 实例的启停和主备切换。依赖未补齐时会告警，单机部署继续。

## 启动与 Core 通信

安装器在 Core 数据库迁移前启动 JDMC。Core 未启动或回调证书未就绪时，宿主 root 仍可通过 PAM 登录。Core 通过 JDMC 的 HTTPS 管理端口（默认 `9898`）回调，校验服务端证书并使用 Bearer Token 认证。JDMC 使用本机节点密钥签名。每次建立连接时，JDMC 通过本机 Docker 套接字查询 `jms_core` 在 `jms_net` 上的当前地址，直连容器的 `8080` 端口。

Core 和 Celery 将 `config/core/` 只读挂载到 `/run/jdmc-core/`。JDMC 在宿主机直接读取同一份节点身份，回调证书和私钥位于 `.installer/transport/callback/`。升级时沿用本节点的名称、密钥和 CA。修改 `JDMC_WEB_ADDR` 后执行 `./jmsctl.sh restart jdmc`，如果回调地址映射有变化，再重建 Core 和 Celery。

使用 `./jmsctl.sh start jdmc`、`restart jdmc`、`stop jdmc`、`status jdmc` 和 `tail jdmc` 管理宿主服务。整套服务的启停默认包含 JDMC，传入 `--skip-jdmc` 可以单独操作业务服务。

## 数据与升级

JDMC 数据位于 `VOLUME_DIR` 同级的 `jdmc` 目录。已有单机容器版切换时，安装器先检查宿主安装包和实际挂载路径，停止旧容器，待 systemd 启动宿主服务后移除旧容器。独立备份盘沿用原位置。宿主机 JDMC 的 HA 页面负责 VIP 选举和主备交接。

## 服务准备

组件的目录、权限和密钥初始化统一由安装器负责：

```bash
./jmsctl.sh prepare ansible-executor
./jmsctl.sh prepare --containers jms_ansible_executor
```

不指定服务时准备所有已启用服务。`--containers` 必须指定已停止的容器，按容器实际使用的镜像和运行用户准备，适用于 JDMC 主备及组件补丁后的启动。此命令不启动或重建业务容器，不改写配置或执行数据库操作。

## Video Worker

企业版采用与 Panda 相同的分发方式。主机把校验过的镜像存放在 `$VOLUME_DIR/core/data/video-worker/`，不导入 Docker，也不启动 worker。社区版不打包此镜像，强制关闭 KoKo 投递。

如果旧站点已启用录像投递，先排空旧队列。从**新版**安装目录执行以下命令，使用尚不存在的绝对路径。导出内容不包含 Core 的密钥或旧队列。

```sh
./jmsctl.sh video-worker export /opt/video-worker-node
```

把目录复制到同架构的独立 Linux 节点，准备 Docker Engine 和支持 `--wait` 的 Compose v2，按目录内的 `README.md` 操作。运行 `./workerctl.sh init`，在权限为 0600 的 `worker.env` 中填写唯一名称、可达的 Core 地址、私网 IPv4 和首次注册令牌。执行 `./workerctl.sh install`，确认心跳后清空令牌并执行 `./workerctl.sh restart`。仅允许经授权的 KoKo 或 Lion 访问 TCP 9000。

升级主机前在 `config.txt` 设置以下两项，地址换成 KoKo 能访问的实际地址。

```ini
ENABLE_VIDEO_WORKER=true
VIDEO_WORKER_HOST=http://192.168.10.20:9000
```

默认不投递。开启后地址为空或仍指向旧容器时，预检会在停服前中止。原 `VIDEO_WORKER_ENABLED` 已停用。升级保留旧 `$VOLUME_DIR/video-worker/data` 目录。如需迁移数据和注册身份，先停止旧实例。工作节点的持久化目录为 `/srv/jumpserver-video-worker/data`，属主和属组均为 10001。确认注册和回放正常后再处理备份。使用 JDMC 从旧版内置 worker 升级时，需使用能识别新版服务清单的升级包。
