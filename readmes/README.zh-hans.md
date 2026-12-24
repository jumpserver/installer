<div align="center">

# JumpServer Installer

使用 Docker Compose 部署和管理 [JumpServer](https://www.jumpserver.com/)。

[![Release](https://img.shields.io/github/v/release/jumpserver/installer?label=release)](https://github.com/jumpserver/installer/releases)
[![License](https://img.shields.io/badge/license-GPLv3-blue.svg)](../LICENSE)
[![Docs](https://img.shields.io/badge/docs-jumpserver.com-2f6feb.svg)](https://www.jumpserver.com/docs)
[![Quality](https://github.com/jumpserver/installer/actions/workflows/quality.yml/badge.svg)](https://github.com/jumpserver/installer/actions/workflows/quality.yml)

[English](../README.md) · [简体中文](README.zh-hans.md) · [繁體中文](README.zh-hant.md)

</div>

## 概览

JumpServer 是开源的堡垒机与特权访问管理（PAM）平台，为 SSH、RDP、Kubernetes、数据库、Web 站点、RemoteApp 和 VirtualApp 等资产提供带审计的、基于角色的访问控制。

本仓库是 JumpServer 官方安装器。它负责准备主机环境、在需要时安装 Docker 与 Docker Compose、生成 Compose 编排、加载镜像、迁移数据库结构，并通过 `jmsctl.sh` 管理部署的日常运维。

- 应用源码：[jumpserver/jumpserver](https://github.com/jumpserver/jumpserver)
- 官方文档：[jumpserver.com/docs](https://www.jumpserver.com/docs)
- 配置参数说明：[环境变量](https://docs.jumpserver.org/zh/v3/guide/env/)

## 目录

- [环境要求](#环境要求)
- [快速开始](#快速开始)
- [安装统计](#安装统计)
- [端口](#端口)
- [管理命令](#管理命令)
- [配置](#配置)
- [升级](#升级)
- [离线安装](#离线安装)
- [企业版 JDMC](#企业版-jdmc)
- [SSH Ansible 执行器](#ssh-ansible-执行器)
- [仓库结构](#仓库结构)
- [开发](#开发)
- [社区](#社区)
- [许可证](#许可证)

## 环境要求

| 项目 | 要求 |
| --- | --- |
| 操作系统 | 使用 systemd 的 Linux |
| 架构 | `x86_64` 或 `aarch64` |
| 内核 | 4.0 及以上 |
| 权限 | `root` 或具有 `sudo` 权限的用户 |
| 资源 | 小型生产部署建议从 4 vCPU、8 GiB 内存、100 GiB 磁盘起步 |
| 网络 | 可访问镜像仓库，或准备离线镜像包 |
| 时间 | 建议启用 NTP 时间同步 |

`./jmsctl.sh install` 会在缺失时安装 Docker 29.10.1 和 Docker Compose v2.40.3。如果主机无法使用 systemd，请先自行安装 Docker 与 Compose 插件，并在运行安装器时设置 `UNCHECK_DEPENDENCIES=1`。

## 快速开始

### 从 Release 压缩包安装（推荐）

```bash
# 将 vX.Y.Z 替换为 https://github.com/jumpserver/installer/releases 中的最新版本
VERSION=vX.Y.Z
curl -fLO "https://github.com/jumpserver/installer/releases/download/${VERSION}/jumpserver-installer-${VERSION}.tar.gz"
curl -fLO "https://github.com/jumpserver/installer/releases/download/${VERSION}/jumpserver-installer-${VERSION}.tar.gz.sha256"
sha256sum -c "jumpserver-installer-${VERSION}.tar.gz.sha256"
sudo sh -c 'umask 022; tar --no-same-owner --no-same-permissions -xzf "$1" -C /opt' sh "jumpserver-installer-${VERSION}.tar.gz"
cd "/opt/jumpserver-installer-${VERSION}"

sudo ./jmsctl.sh install
sudo ./jmsctl.sh start
```

`install` 会完成首次安装：

1. 在缺失时安装并配置 Docker 和 Docker Compose。
2. 收集配置并写入 `/opt/jumpserver/config/config.txt`。
3. 加载镜像，初始化或迁移数据库结构。
4. 在企业版中安装 JDMC。

`start` 完成后访问 `http://<主机地址>/`，配置了 TLS 时访问 HTTPS 地址。默认用户名为 `admin`，初始密码会在安装结束时输出，请在首次登录后立即修改。

### 从源码安装

```bash
VERSION=vX.Y.Z
sudo sh -c 'umask 022; git clone --branch "$1" --depth 1 https://github.com/jumpserver/installer.git "$2"' sh "$VERSION" "/opt/jumpserver-installer-${VERSION}"
cd "/opt/jumpserver-installer-${VERSION}"

sudo ./jmsctl.sh install
sudo ./jmsctl.sh start
```

> [!NOTE]
> 离线主机请先按[离线安装](#离线安装)准备镜像包，再执行 `install`。

## 安装统计

JumpServer 支持独立部署和离线安装。默认情况下，每次在线执行 `install` 成功后，安装器会向 `community.fit2cloud.com` 发送一次请求，用于统计各版本的安装次数。请求参数仅包含产品标识（`product=js`）、操作类型（`type=install`）和安装版本号（`version`）。离线安装、升级和卸载时均跳过该请求，安装器也不会定期上报。

如需关闭统计，请在安装前将 `config-example.txt` 中的 `INSTALLATION_TELEMETRY_ENABLED` 设为 `false`。如果已有 `config.txt`，请直接在该文件中设置。

## 端口

| 端口 | 默认用途 | 服务 | 说明 |
| --- | --- | --- | --- |
| `80` | HTTP | Web 控制台和 API | 设置 `HTTP_PORT=0` 可关闭 |
| `443` | HTTPS | Web 控制台和 API | 配置 `HTTPS_PORT` 和证书后使用 |
| `2222` | TCP | KoKo SSH | 连接资产的 SSH 与 SFTP 会话 |
| `5001` | TCP | KoKo Web 代理 | 会发布到宿主机，可通过 `WEB_PROXY_ALLOWED_HOSTS` 限制来源 |
| `3389` | TCP | Razor RDP | 企业版 |
| `3390` | TCP | XRDP | 企业版，默认关闭 |
| `5525` | TCP | Magnus | 企业版数据库代理 |
| `15900` | TCP | NEC | 企业版 VNC |

Docker 网络 `DOCKER_SUBNET`（默认 `192.168.250.0/24`）和 `DOCKER_EXECUTOR_SUBNET`（默认 `192.168.252.0/24`）不能与宿主机、资产、VPN 或其他 Docker 网段冲突。

## 管理命令

在安装器目录中执行 `sudo ./jmsctl.sh <命令>`。单独管理 JDMC 可使用 `start jdmc`、`stop jdmc`、`restart jdmc`、`status jdmc` 或 `tail jdmc`。

| 命令 | 说明 |
| --- | --- |
| `install` | 首次安装：配置 Docker、写入配置、加载镜像、初始化数据库；企业版还会安装 JDMC |
| `upgrade [版本]` | 升级到指定版本，或升级到安装器自带的版本 |
| `check_update` | 检查是否有新版本 |
| `config [ntp\|init\|port\|ssl\|env]` | 调整 NTP、配置、服务端口、TLS 或环境设置 |
| `start` | 启动所有已启用的服务 |
| `stop [服务]` | 停止并移除容器，`VOLUME_DIR` 中的数据会保留 |
| `restart [服务]` | 重启全部服务或单个服务 |
| `start celery`, `stop celery`, `restart celery` | 在运行中的 Core 容器内管理 Celery Worker 和 Beat |
| `start gunicorn`, `stop gunicorn`, `restart gunicorn` | 管理 Core 内的 HTTP 服务，不影响独立的 `web` 容器 |
| `status celery`, `status gunicorn` | 查看各进程状态和 PID，以及 Celery Worker 上次心跳距今的时间。存在已停止的进程时返回 3。 |
| `status` | 查看容器状态；企业版同时显示 JDMC 状态 |
| `close [服务]` | 停止应用容器，但保留数据库容器运行 |
| `down [服务]` | 停止并移除全部容器，或移除单个服务 |
| `prepare [服务 ...]` | 只准备目录、权限和密钥，不启动服务 |
| `prepare --containers <容器名 ...>` | 使用已安装的镜像准备已停止的容器 |
| `load_image` | 从离线镜像目录加载镜像 |
| `backup` | 备份配置文件和整个数据库 |
| `backup_db` | 全量备份数据库，包含审计数据 |
| `restore_db FILE [--confirm-target TARGET] [--reset-public]` | 从可信的单库全量备份恢复数据 |
| `tail [服务]` | 查看全部服务或单个服务的日志 |
| `raw <compose 参数...>` | 直接执行安装器生成的 `docker compose` 命令 |
| `video-worker export DIRECTORY` | 导出[企业版录像处理节点](../docs/zh-hans/jdmc.md#video-worker)离线部署目录 |
| `uninstall` | 移除容器和网络，并可选清理文件、镜像和 Docker 程序；破坏性步骤会先确认 |
| `version` | 显示当前安装版本 |

这两组命令需要配套的 Core 镜像。容器健康检查只检测 Core 的 HTTP 接口。停止 Celery 不影响健康检查，停止 Gunicorn 会导致检查失败。重启 Core 容器后，两组进程都会启动。

恢复会覆盖目标数据库。请核对并输入提示中的完整目标，例如 `mariadb@mysql:3306/jumpserver`。无人值守恢复时需用 `--confirm-target` 传入已核实的目标。恢复 PostgreSQL 自定义归档还需指定 `--reset-public`，这会删除并重建 `public` 模式。若导入或迁移失败，请保持业务停写，先检查 `/var/lib/jumpserver/dbctl-restore.pending` 再决定如何处理。

执行 `./jmsctl.sh --help` 可查看完整命令摘要。

## 配置

安装完成后，配置位于 `/opt/jumpserver/config`：

```text
/opt/jumpserver/config/
├── config.txt          # 主配置，会挂载到各个容器
├── nginx/
│   ├── cert/
│   │   ├── server.crt
│   │   └── server.key
│   ├── lb_http_server.conf
│   └── lb_ssh_server.conf
├── mysql/
│   └── my.cnf
├── mariadb/
│   └── mariadb.cnf
└── redis/
    └── redis.conf
```

`config.txt` 是所有容器共享的环境变量文件，因此 KoKo、Core 等组件不需要单独的配置文件。安装器还会生成受限的 `config_safe.txt`，只向需要的组件传递配置值。带注释的完整示例见 `config-example.txt`。

### 常用配置项

| 配置项 | 默认值 | 作用 |
| --- | --- | --- |
| `VOLUME_DIR` | `/data/jumpserver` | 持久化数据、录像、任务日志和备份 |
| `SECRET_KEY`、`BOOTSTRAP_TOKEN` | 自动生成 | 迁移环境时必须保留的密钥 |
| `HTTP_PORT`、`HTTPS_PORT` | `80`、`443` | Web 端口，设为 `0` 可关闭 |
| `SERVER_NAME`、`SSL_CERTIFICATE`、`SSL_CERTIFICATE_KEY` | 空 | 启用 HTTPS |
| `DB_ENGINE` | `postgresql` | 内置数据库类型 |
| `DB_HOST` | `postgresql` | 内置数据库使用 `postgresql` 或 `mysql`，也可填写外置数据库地址 |
| `DB_IMAGE` | 随版本而定 | 覆盖内置数据库镜像，例如 `mysql:8.0` |
| `REDIS_HOST`、`REDIS_PORT`、`REDIS_PASSWORD` | `redis`、`6379` | 内置 Redis 连接 |
| `DOCKER_SUBNET`、`DOCKER_EXECUTOR_SUBNET` | `192.168.250.0/24`、`192.168.252.0/24` | 容器网段 |
| `TZ` | `Asia/Shanghai` | 容器时区 |
| `IMAGE_PULL_PREFIX`、`NAMESPACE`、`IMAGE_PULL_SCOPE`、`IMAGE_PULL_POLICY` | 空、`jumpserver`、`jumpserver`、`Always` | 镜像来源与本地命名 |
| `USE_XPACK` | `0` | 部署 JDMC 等企业版组件 |
| `KOKO_SSH_PORT`、`RAZOR_RDP_PORT`、`MAGNUS_PORT`、`NEC_VNC_PORT` | `2222`、`3389`、`5525`、`15900` | 组件端口 |
| `ANSIBLE_EXECUTOR_*`、`CORE_PRIVILEGED` | 内置默认值 | 执行器部署与 Core 特权模式 |
| `*_ENABLED` | `1` | 设为 `0` 可关闭对应服务 |

### 内置数据库

新安装默认使用 PostgreSQL 18.7。如需使用内置 MySQL 8.0，请设置 `DB_ENGINE=mysql`、`DB_HOST=mysql` 和 `DB_IMAGE=mysql:8.0`；交互式安装也会询问内置数据库镜像。未设置 `DB_IMAGE` 时，新安装使用 MariaDB 10.6。

已有的 `VOLUME_DIR/mysql/data` 或 `VOLUME_DIR/mariadb/data` 决定继续使用原数据库。修改 `DB_IMAGE` 不会迁移已有数据。离线安装需要提供所选的内置数据库镜像。

## 升级

```bash
sudo ./jmsctl.sh upgrade
```

在线升级会拉取所需镜像，离线升级会从本地镜像包加载。升级前请备份环境，并保留 `VOLUME_DIR`、`SECRET_KEY` 和 `BOOTSTRAP_TOKEN`。

从 v5.3.0 起，KoKo 统一提供 Chen、Kael 和 Lion 的功能。升级前请结束进行中的 Chen 会话，等旧服务上传完待传的审计和录像。通过 jmsctl 启动或重启 KoKo 时，会先停止旧的独立容器并关闭它们的自动重启。执行 `jmsctl stop` 或 `jmsctl stop koko` 时，会在读取 Compose 配置前直接通过 Docker 停用这些旧容器。即使 Compose 不可用，也可以按名称单独停用，例如 `jmsctl stop chen`。执行升级时，这一步会在数据库迁移前完成。升级成功后会删除这些容器，保留挂载的数据。KoKo 直接复用 `${VOLUME_DIR}/kael/data`，默认将新的 Chen 状态写入 `${VOLUME_DIR}/koko/data/chen`。旧 Chen 数据目录会保留。原先单独部署 Chen、Kael 或 Lion 的节点，如需在本机继续提供这些功能，请启用 KoKo。新版工作台随 `KOKO_ENABLED` 启停，旧配置 `CHEN_ENABLED=0` 只适用于独立服务。

企业版的 Razor 镜像同时提供 RDP、Magnus 数据库代理和 NEC VNC 服务。此前仅部署 Magnus 或 NEC 的节点需要启用 Razor。`RAZOR_ENABLED` 统一控制容器及三个监听端口。升级沿用原有端口、数据目录和证书，并清理旧的独立容器。

### 升级时的数据库备份

离线包不额外打包外置数据库的客户端镜像。使用 `dbctl` 备份或恢复时，可手动拉取或导入匹配的镜像。自行备份的用户确认备份可恢复后，可跳过升级时的数据库备份。

PostgreSQL 备份和恢复要求客户端与服务端大版本相同。自定义归档的 `public` 重建与导入在同一事务执行。提交后单独执行 Core 迁移。

升级备份失败时，输入 `y` 继续或 `n` 中止。直接回车、30 秒超时或 `AUTO_INSTALL=1` 时采用提示中的默认值。普通升级默认继续，[企业版网关升级](../docs/zh-hans/web-gateway.md)默认中止。输入无效或输入流意外关闭时中止。

继续前请确认已有可恢复的独立备份。如需跳过本次备份及外置数据库客户端镜像准备，可执行以下命令。

```bash
SKIP_BACKUP_DB=1 ./jmsctl.sh upgrade
```

请通过命令环境传入 `SKIP_BACKUP_DB`。表结构迁移仍由 Core 执行。单独执行 `backup_db` 失败时返回非零状态，不触发升级确认。

内置 PostgreSQL 10 到 17 会在同一次维护中迁移到 PostgreSQL 18。迁移流程、空间要求、定制配置和 JDMC HA 升级限制见 [PostgreSQL 18 迁移](../docs/zh-hans/postgresql-18-upgrade.md)。

安装或升级不再创建 `/opt/jumpserver/data` 到宿主机数据目录的软链接；已有链接、目录和备份保持原状。配置文件、历史数据迁移及当前安装器路径使用的其他软链接保留。

## 离线安装

离线安装从 `scripts/images/` 加载镜像，而不是从镜像仓库拉取。该目录中的每个镜像都需要一个 `.zst` 归档和一个记录镜像 ID 的 `.sha256` 文件。

```bash
# 将离线镜像包复制到安装器目录后执行
sudo ./jmsctl.sh install
sudo ./jmsctl.sh load_image
```

`install` 和 `upgrade` 会自动识别镜像包，`load_image` 可显式加载。文件布局、镜像清单与仓库前缀设置见[离线安装](../docs/zh-hans/offline-installation.md)。

社区版使用 NGINX。企业版在 `config.txt` 设置 `WEB_GATEWAY=jumpgate` 或 `WEB_GATEWAY=nginx`，执行 `./jmsctl.sh gateway apply` 切换。详见[企业版 Web 网关](../docs/zh-hans/web-gateway.md)。

## 企业版 JDMC

设置 `USE_XPACK=1` 的企业版节点通过宿主机 systemd 服务运行 JDMC。社区版跳过 JDMC。连接方式、数据目录及宿主版迁移步骤见[企业版 JDMC](../docs/zh-hans/jdmc.md)。

## SSH Ansible 执行器

安装器会为 CE 和 EE 部署 `jumpserver/ansible-executor`。Core 和 Celery 复用 `ANSIBLE_DOCKER_ENABLED` 开关：开启时通过 SSH 使用常驻执行器，关闭时本地执行。

执行器在独立的 `executor` 网络中监听 2222，不发布宿主机端口，也不挂载 Core 数据或 Docker socket。首次启动会为每套安装生成密钥，重启和升级会保留密钥；请备份 `${CONFIG_DIR}/ansible-executor`。

网络、隔离、资源限制、外部执行器和 `CORE_PRIVILEGED` 的取舍见 [SSH Ansible 执行器](../docs/zh-hans/ansible-executor.md)。

## 仓库结构

| 路径 | 内容 |
| --- | --- |
| `jmsctl.sh` | 命令行入口 |
| `scripts/` | 按步骤拆分的安装、升级、备份、卸载脚本与共享函数 |
| `scripts/gists/` | 镜像、服务、数据库和 PostgreSQL 迁移辅助模块 |
| `compose/` | 按服务拆分的 Docker Compose 片段 |
| `config-example.txt` | 带注释的配置参考 |
| `config_init/` | MySQL、MariaDB、Redis、OpenBao、Loki 和执行器的初始配置模板 |
| `locale/` | `en`、`zh_CN` 和 `zh_Hant` 命令行翻译 |
| `tests/` | Bash 回归测试 |
| `docs/` | 英文、简体中文和繁体中文的专题文档 |
| `.github/workflows/` | 质量检查、OSS 镜像同步和 Release 草稿 |

## 开发

提交改动前请运行 Shell 语法检查和回归测试：

```bash
find . -type f -name '*.sh' -print0 | while IFS= read -r -d '' file; do
  bash -n "${file}"
done

bash tests/run.sh
```

Docker 与 Compose 二进制镜像的维护说明见 [Docker 与 Compose 镜像同步](../docs/zh-hans/docker-mirror.md)。

## 社区

- 文档：<https://www.jumpserver.com/docs>
- Releases：<https://github.com/jumpserver/installer/releases>
- Issues：<https://github.com/jumpserver/jumpserver/issues>
- Discord：<https://discord.gg/jumpserver>

## 许可证

Copyright (c) 2014-2026 FIT2CLOUD, All rights reserved.

本项目基于 GNU General Public License version 3（GPLv3）许可，与 [JumpServer 主仓库](https://github.com/jumpserver/jumpserver)一致。完整许可文本请参阅 [LICENSE](../LICENSE)。
