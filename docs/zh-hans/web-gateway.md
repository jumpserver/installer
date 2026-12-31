# 企业版 Web 网关

[English](../web-gateway.md) · [简体中文](web-gateway.md) · [繁體中文](../zh-hant/web-gateway.md)

## 通过 config.txt 切换引擎

编辑 `/opt/jumpserver/config/config.txt`。使用 `JS_CONFIG_DIR` 时编辑该目录下的 `config.txt`。切到原生 NGINX 填写 `WEB_GATEWAY=nginx`，恢复 JumpGate 填写 `WEB_GATEWAY=jumpgate`。保存后在维护窗口执行以下命令。

```sh
cd /opt/current/installer
./jmsctl.sh gateway check
./jmsctl.sh gateway apply
./jmsctl.sh gateway status
./jmsctl.sh gateway streams
```

显式切换引擎前，安装器先隔离启动目标引擎并检查就绪状态，不占用宿主机端口。检查时未发现已发布 TCP 代理端口的活跃会话、也没有 UDP 映射时，旧 Web 默认等待 3 秒退出。未完成的网页请求和 WebSocket 可能中断。可在 `config.txt` 中设置 `WEB_GATEWAY_SWITCH_TIMEOUT=75` 保留完整等待时间，范围为 1 至 75 秒。会话检查只反映采样时的状态。检测到资产连接、有 UDP 映射或无法判断连接状态时沿用原有等待时间。日常停机和版本升级不受此设置影响。

`check` 在独立容器内预检，`status` 分别显示配置值和当前引擎。也可直接执行 `./jmsctl.sh gateway nginx` 或 `./jmsctl.sh gateway jumpgate`。快捷命令在目标引擎通过健康检查后写回同一配置项。预检失败会保留正在运行的服务。替换后启动失败时，安装器会尝试恢复原引擎并返回错误。手工修改的配置会保留，请在下次重启前核对。

两种方式均使用本地镜像，无需拉取镜像或迁移数据库。在支持动态检测的企业版 Core 上，仅切换引擎时只重建 `jms_web`。已有的网页、WebSocket 和 TCP 连接可能中断。配置控制台单点登录后，Core 保留签票目录的只读挂载，按本机签票服务的实际状态显示菜单、开放新旧两个单点登录接口。NGINX 无权访问该目录。切换后请刷新页面。

旧版 Core 沿用原有切换方式。启停单点登录、修改 `JUMPGATE_SSO_ORIGIN` 或修正挂载仍可能重建运行中的 Core，操作前请检查活跃会话和后台任务。

NGINX 保留安装器管理的端口和可信代理，日志写入 `$VOLUME_DIR/nginx/data/logs/`。JumpGate 专属路由、防护策略、Worker、隧道和控制台均不可用，切换前请核对访问控制要求。

## 企业版国密双证书

保留现有 `HTTPS_PORT`、`SSL_CERTIFICATE`、`SSL_CERTIFICATE_KEY` 和自动续期软链接。选择 `WEB_GATEWAY=jumpgate` 时，普通 HTTPS 与 TLCP 1.1 共用站点端口，不新增端口。企业版 Web 镜像自带私有铜锁运行库。社区版和 NGINX 模式沿用原来的 HTTPS 能力。

- 由 JDMC 管理时，在证书管理页面一起上传两组 SM2 证书和私钥。旧版继续使用 `$CONFIG_DIR/nginx/gm_certs/` 下的签名证书链 `server.crt`、签名私钥 `server.key`、加密证书链 `server_enc.chain.crt`、加密私钥 `server_enc.key`。软链接由续期工具维护。更新后执行 `docker exec jms_web nginx -t && docker exec jms_web nginx -s reload` 校验并重载当前引擎。
- 由 JumpGate 管理时，在「监听与证书」导入双证书并发布。升级需保留原网关的配置、证书存储和 TLS 目录。两种管理方式互斥。JDMC 托管后，JumpGate 显示活动证书的域名、有效期和指纹，轮换由 JDMC 完成。
- 未放置国密文件或仅有旧版整套示例证书时，默认关闭 TLCP。缺件、混用示例证书、过期、密钥不匹配会中止升级。停服前，安装器会按需从离线包加载目标 Web 镜像并验证候选证书。维护前可执行 `./jmsctl.sh gateway check`。NGINX 无法接收 TLCP。确认仅需普通 HTTPS 时，先备份并移出托管的国密源文件，再显式切换到 NGINX。切回时恢复原文件。

## 站点证书路径

新配置建议使用 `SSL_CERTIFICATE=server.crt` 和 `SSL_CERTIFICATE_KEY=server.key`。企业版升级也支持宿主机证书目录（默认 `/opt/jumpserver/config/nginx/cert/`）和旧容器挂载目录 `/etc/nginx/cert/` 下的绝对路径。安装器保留子目录和续期软链接，向两个 Web 引擎传递相对路径，不改写这两个配置项。其他绝对路径和含 `..` 的配置会被拒绝。

## JDMC 证书校验

访问 `jdmc.host.internal` 时，NGINX 信任 JDMC 节点 CA，JumpGate 核对回调服务证书。默认无需手工拼接证书。若托管的证书缺少其中一张或证书链校验失败，NGINX 预检会在替换 Web 前停止。请恢复同一节点上配套的证书，私钥仅保留在 JDMC。

旧版仍可使用配置目录下的 `nginx/tls/jdmc-selfsigned.crt`。仅当该自签证书能通过 `localhost` 校验时，NGINX 才使用这个 TLS 名称，回源地址不变。手工设置的 `JUMPGATE_JDMC_CERT`、`JUMPGATE_JDMC_SERVER_NAME` 和旧版 `JUMPWAF_*` 对应配置优先。两个引擎共用自定义 PEM 文件时，先放服务证书，再放签发它的 CA 证书。

切换前执行 `./jmsctl.sh gateway check nginx`。NGINX 信任文件有变化时，`gateway apply` 会重建 Web 并断开现有会话。应用后请确认 `/jdmc/` 能正常打开。

## 从 JumpWAF 试用版升级

新装使用 `jumpgate/`。安装器分别检查数据目录和配置目录。已有 `jumpwaf/` 的机器继续使用原路径，备份和 `streams.json` 也沿用旧位置。同一位置两个目录并存或存在软链接时，升级停止。请核对备份后整理目录，避免两套网关同时接管端口。

新配置使用 `WEB_GATEWAY=jumpgate` 和 `JUMPGATE_*`。原选择项和对应的 `JUMPWAF_*` 变量继续有效，显式清空新变量会覆盖旧值。滚动升级期间保留签发套接字、内部网桥和接收端别名。启用单点登录时，旧的 `/jumpwaf/` 入口通过同源 307 跳转到 `/jumpgate/`。关闭后两个入口均返回 404。

升级前备份原安装器、配置和数据卷。仅涉及名称的模板变化可保留原自定义策略。受管路由有其他变更时，请先按候选文件合并后再切换。如需回退，恢复上一整版及其配置快照。

## 升级前确认

| 部署条件 | Web 服务行为 |
| --- | --- |
| 社区版或没有网关清单的安装包 | 继续使用 NGINX。旧配置中的企业版选项不会启用网关。 |
| 带网关清单的企业版 | `web:<版本>-ee` 内含两个引擎。未设置或 `auto` 默认使用 JumpGate。升级保留显式选择的 `nginx`。 |

安装器会把 `.env` 和 `compose/.env` 都链接到选定的 `config.txt`。更换 `JS_CONFIG_DIR` 后，安装器会修复旧链接。若其中一个路径是普通文件或目录，请先核对和备份，将所需设置合入 `config.txt`，移走冲突文件后再重试。

将新包解压到独立目录。保留 `/opt/current/installer` 指向的旧安装目录和原版镜像。核对新版清单中的 `jumpgate_revision`。安装器在数据库迁移前校验镜像版本、提交号和网关配置。`WEB_ENABLED=0` 的节点不启用网关。旧环境使用本地 Video Worker 时，请先[部署独立工作节点](jdmc.md#video-worker)。

升级前请备份应用数据、数据库、站点证书和已有的 `$VOLUME_DIR/jumpgate` 目录。检查宿主机配置文件，默认路径为 `/opt/jumpserver/config/config.txt`。

- 核对 `HTTP_PORT`、`HTTPS_PORT`、`SSL_CERTIFICATE` 和 `SSL_CERTIFICATE_KEY`。证书和私钥仍放在配置目录下的 `nginx/cert`。指定的证书或密钥缺失时预检会停止。检测到随包示例密钥时，JumpGate 会生成本机独立证书。正式使用前请换成用户信任的证书。
- 设置 `USE_LB=0` 时，将直接连接网关的负载均衡器地址写入 `JUMPGATE_TRUSTED_PROXIES`，例如 `192.0.2.10/32,192.0.2.11/32`。限制入口只接受这些负载均衡器的流量，避免信任整个网络。`USE_LB=1` 使用直接连接方地址。
- 未配置负载均衡器可信网段、仍在使用旧版基础认证或国密证书不完整、发现不兼容的 Web 挂载、缺少 Python 3.8 及以上版本时，预检会中止升级。原 NGINX 自定义指令和 TCP 端口需单独核对。
- 在维护窗口操作。重建 Web 会断开经过它的 WebSocket 和 TCP 会话，并清空 UDP 会话。请先确认没有正在进行的资产操作。独立数据高可用节点仍由 JDMC 控制切换和写入。

升级带双引擎的企业版时，数据库备份失败会停止无人值守升级，包括 JDMC 发起的升级。交互时直接回车或等待超时也会停止。只有通过备份步骤后，安装器才会更新 JDMC 和虚拟应用资源。请先恢复备份能力。已核验外部备份可恢复时，可以明确确认继续，或沿用 `SKIP_BACKUP_DB=1`。

新建备份目录使用 `0700`，配置、数据库和压缩文件使用 `0600`。已有目录与历史备份权限保持不变，请检查旧文件权限和备份程序的读取账号。遇到同名文件时会停止导出并保留原件。

启用了 Web、Core 和本机 Redis 或数据库时，整套停机先停止已启用的应用，等后台任务退出后再关闭存储。应用停止失败时，安装器会保持存储运行，请检查应用日志再重试。单独停止某个服务和 `stop ignore_db` 的行为保持不变。

## TCP 和 UDP 入口

启用企业版网关的节点由 `jms_web` 统一发布外部应用端口。只迁移已启用的服务，XRDP 默认关闭。已有宿主机地址和端口继续生效，例如 `KOKO_SSH_PORT=10.20.30.40:22222`。容器内部仍可直连原服务。仅绑定回环地址的应用端口、宿主机 SSH、本地数据库和缓存保持原路径。社区版沿用原有端口映射。

| TCP | config.txt | Web | Docker |
| --- | --- | --- | --- |
| 2222 | `KOKO_SSH_PORT` | `koko-ssh` | `koko:2222` |
| 5001 | `KOKO_WEB_PROXY_PORT` | `koko-web-proxy` | `koko:5001` |
| 3389 | `RAZOR_RDP_PORT` | `razor-rdp` | `razor:3389` |
| 5525 | `MAGNUS_PORT` | `magnus-database` | `razor:5525` |
| 15900 | `NEC_VNC_PORT` | `nec-vnc` | `razor:15900` |
| 3390 | `XRDP_PORT` | `xrdp` | `xrdp:3390` |

网关通过独立的内部网络向 KoKo 和 Razor 发送 PROXY v1。两个接收端只信任网关在该网络上的单个 IPv4 地址。默认预留 `172.30.255.248/29`，若与现有网络冲突，请将 `JUMPGATE_STREAM_SUBNET` 设置为未占用的私有 IPv4 /29。XRDP 使用原生协议。

客户端默认直连。只有前置负载均衡器确实发送 PROXY 头时，才一起设置 `JUMPGATE_TCP_PROXY_STREAMS=koko-ssh,razor-rdp` 和 `JUMPGATE_TCP_TRUSTED_PROXIES=192.0.2.10/32`，替换为实际监听名称和可信来源。被选中的入口要求可信来源发送 PROXY v1 或 v2，其他来源和缺少头的连接均拒绝。HTTP 代理头的信任配置单独管理。

默认不新增 UDP 端口。需要额外服务时，在 `config.txt` 同级目录下创建 `jumpgate/streams.json`。示例地址需要替换为本机实际拥有的地址和网关能访问的上游。TCP 和 UDP 可复用相同端口号。UDP 按会话选择上游，转发原始数据报，上游看到网关地址，原客户端地址可在网关日志中查看。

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

安装器同时生成 Docker 映射和监听配置。变更监听地址、协议或端口后，在维护窗口内按顺序执行以下命令。`streams` 会核对实际映射和运行中的监听，再输出链路。拓扑中的上游解析状态和会话统计可帮助定位故障。升级备份也会保存 `streams.json`，整版恢复时将该文件还原至原配置目录的 `jumpgate/` 子目录。

```sh
./jmsctl.sh gateway check
./jmsctl.sh gateway apply
./jmsctl.sh gateway streams
./jmsctl.sh gateway ctl topology
./jmsctl.sh gateway ctl logs --protocol tcp --limit 20
./jmsctl.sh gateway ctl logs --protocol udp --limit 20
```

## 升级与验证

在新安装器目录执行以下命令。首次安装时将 `upgrade` 换成 `install`。

```sh
./jmsctl.sh upgrade
./jmsctl.sh start
./jmsctl.sh gateway status
./jmsctl.sh gateway streams
./jmsctl.sh gateway ctl ready
```

最后一条命令仅适用于运行中的 JumpGate。确认入口、登录、Web 终端、授权录像下载、JDMC 和资产会话。JumpGate 访问日志位于 `$VOLUME_DIR/nginx/data/logs/jumpgate/`。

运行中的单机站点会先核对上一个版本的 Web 镜像，暂停业务写入，再用实际端口验证新网关，通过后才迁移数据库。已停机、备机、同版本重试和 PostgreSQL 跨大版本升级使用隔离的启动探测，不提前开放端口。两种情况都应安排维护窗口。

启动整套服务时，安装器会等待本机已启用的 Core、KoKo、Kael 和 Razor 就绪，最长等待 `CONTAINER_HEALTH_TIMEOUT` 秒。上游超时会返回失败，保留已生效的 当前 Web 引擎。单独启动 `web` 只检查网关本身。

服务启动后，用最终站点的域名和 HTTPS 端口验证实际请求。下面的命令将连接定向到本机，保留原有 Host 和 TLS 校验。

```sh
python3 scripts/check-web-gateway.py https://jms.example.org --connect-ip 127.0.0.1
```

需要 Python 3.8 或更高版本及 curl。使用私有 CA 时加 `--ca /path/to/ca.pem`。开启控制台单点登录或 Razor 时分别加 `--sso`、`--razor`。仅在禁用 Kael 时加 `--no-kael`，站点同时不提供 KoKo 和 Kael 时加 `--no-koko`。脚本检查 Core、数据库、Redis、KoKo、`/kael/health/ready`、页面入口和匿名 API 权限，失败时返回非零退出码。脚本不发送登录凭据。请另外验证实际登录、WebSocket、资产连接及录像回放。

## 整版恢复

- 预检失败时，保持原版本运行，按错误提示修正后重新升级。
- 运行中的单机在数据库迁移前激活失败时，安装器会尝试恢复原配置、网关策略和上一版运行中的服务。即使恢复成功，升级仍返回失败。请验证版本号、容器健康、登录、资产连接与回放。JDMC 在允许恢复时使用上一版安装目录和升级前的运行清单。
- 数据库迁移开始后保持停写，优先重试同一版本。需要退回时，将上一版安装目录、镜像、配置、证书、策略、应用数据和对应数据库备份成套还原。共享数据库的节点须统一操作，禁止将旧应用直接接到部分迁移的数据库上。

同版本内可通过 `gateway apply` 切换引擎。启动失败不会自动关闭 JumpGate 防护。版本回退仍需按上述步骤完整恢复。

备份配置时，安装器在配置备份文件旁的 `.conf.jumpgate` 私有目录保存生效策略和模板基线。该快照不含初始密码交付文件和证书库。若只剩基线，请从备份恢复生效策略。若策略和模板同时变化，先用 `./jmsctl.sh gateway render` 查看新模板，与 `jumpgate/config/gateway.toml.installer-defaults` 对比，将需要的改动合入 `gateway.toml`，再用干净的新模板更新基线。保留原有属主和权限，执行 `gateway check` 后重试。不要用新模板覆盖已定制的策略。

## 企业版控制台

启用前请复核拥有 `rbac.view_jdmc` 的用户和角色。此权限名称中虽然有“查看”，通过它进入的网关会话可以修改配置。

使用配套的企业版 Core、Web 和 Lina，Core 与 Web 需要在同一台主机。配置唯一的 HTTPS 来源，例如 `JUMPGATE_SSO_ORIGIN=https://jumpserver.example.com`。使用非默认端口时写上端口号，默认 443 端口省略，末尾不加路径和斜杠。在本机启用 HTTPS 或通过可信负载均衡器终止 TLS。执行 `./jmsctl.sh gateway check` 和 `./jmsctl.sh gateway apply`。从该地址登录 JumpServer，已解锁且拥有 `rbac.view_jdmc` 权限的用户可以从系统设置打开网关控制台。Core 通过独立的 Unix 套接字申请短时一次性票据。删除该配置并重新应用网关可关闭入口。

本地维护时执行 `./jmsctl.sh gateway console`。临时密码控制台默认只监听 `127.0.0.1:39090`，中断命令后关闭。远程维护请使用 SSH 本地转发。首次密码由 root 从 `$VOLUME_DIR/jumpgate/bootstrap/initial-password` 读取，妥善保存后删除交付文件。不要公开管理端口或向其他服务挂载网关管理套接字。
