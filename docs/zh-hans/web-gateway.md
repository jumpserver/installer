# 企业版 Web 网关

[English](../web-gateway.md) · [简体中文](web-gateway.md) · [繁體中文](../zh-hant/web-gateway.md)

## 升级前确认

| 部署条件 | Web 服务行为 |
| --- | --- |
| 社区版或没有网关清单的安装包 | 继续使用 NGINX。旧配置中的企业版选项不会启用网关。 |
| 携带网关的企业版，未设置 `WEB_GATEWAY` 或设置为 `auto` | 标准部署自动启用 JumpWAF，遇到下文的兼容性问题时保留 NGINX。 |
| 携带网关的企业版，`WEB_GATEWAY=nginx` | 保留 NGINX，等待手动切换。 |
| 携带网关的企业版，`WEB_GATEWAY=jumpwaf` | 明确要求 JumpWAF，启动失败时报告错误，不自动降级。 |

安装器会把 `.env` 和 `compose/.env` 都链接到选定的 `config.txt`。更换 `JS_CONFIG_DIR` 后，安装器会修复旧链接。若其中一个路径是普通文件或目录，请先核对和备份，将所需设置合入 `config.txt`，移走冲突文件后再重试。

企业版离线包需要包含同版本的两个 Web 镜像，清单中应有 `jumpwaf_revision`。安装器会核对镜像版本和提交号，在数据库迁移前使用临时配置、禁用网络的容器和实际网关程序完成预检。设置了 `WEB_ENABLED=0` 的节点不切换网关。

升级前请备份应用数据、数据库、站点证书和已有的 `$VOLUME_DIR/jumpwaf` 目录。检查宿主机配置文件，默认路径为 `/opt/jumpserver/config/config.txt`。

- 核对 `HTTP_PORT`、`HTTPS_PORT`、`SSL_CERTIFICATE` 和 `SSL_CERTIFICATE_KEY`。证书和私钥仍放在配置目录下的 `nginx/cert`。指定的证书或密钥缺失时预检会停止。检测到随包示例密钥时，JumpWAF 会生成本机独立证书。正式使用前请换成用户信任的证书。
- 设置 `USE_LB=0` 时，将直接连接网关的负载均衡器地址写入 `JUMPWAF_TRUSTED_PROXIES`，例如 `192.0.2.10/32,192.0.2.11/32`。限制入口只接受这些负载均衡器的流量，避免信任整个网络。`USE_LB=1` 使用直接连接方地址。
- 自动迁移遇到未指定可信代理的负载均衡配置、旧版基础认证、国密证书或缺少 Python 3.8 及以上版本时，会保留 NGINX。显式启用 JumpWAF 前需要解决这些问题。自定义挂载、NGINX 指令和已由旧网关接管的 TCP 端口需要单独核对。
- 在维护窗口操作。替换 Web 会断开已有 WebSocket 连接。SSH、RDP、VNC、数据库和 Docker 内部端口仍由原服务负责。独立数据高可用节点由 JDMC 控制切换和写入。

当升级计划使用 JumpWAF 时，数据库备份失败会停止无人值守升级，包括 JDMC 发起的升级。交互时直接回车或等待超时也会停止。只有通过备份步骤后，安装器才会更新 JDMC 和虚拟应用资源。请先恢复备份能力。已核验外部备份可恢复时，可以明确确认继续，或沿用 `SKIP_BACKUP_DB=1`。使用 NGINX 时保留原确认方式。

新建备份目录使用 `0700`，配置、数据库和压缩文件使用 `0600`。已有目录与历史备份权限保持不变，请检查旧文件权限和备份程序的读取账号。遇到同名文件时会停止导出并保留原件。

启用了 JumpWAF、Core 和本机 Redis 或数据库时，整套停机先停止已启用的应用，等后台任务退出后再关闭存储。应用停止失败时，安装器会保持存储运行，请检查应用日志再重试。单独停止某个服务和 `stop ignore_db` 的行为保持不变。

## 升级与验证

在新安装器目录执行以下命令。首次安装时将 `upgrade` 换成 `install`。

```sh
./jmsctl.sh upgrade
./jmsctl.sh start
./jmsctl.sh gateway status
./jmsctl.sh gateway ctl ready
```

最后一条命令仅适用于运行中的 JumpWAF。确认入口、登录、Web 终端、授权录像下载、JDMC 和资产会话。Web 访问日志位于 `$VOLUME_DIR/nginx/data/logs/jumpwaf/`。

首次从已识别的 NGINX 自动迁移时，安装器记录一次性待确认状态。若 Web 健康检查失败，安装器会尝试恢复新版本随包提供的 NGINX，保留策略并以非零状态退出。已启用的 JumpWAF 或明确指定的 JumpWAF 出现故障时不会自动降级。预检失败时不会执行数据库迁移。

启动整套服务时，安装器会等待本机已启用的 Core、KoKo、Kael 和 Razor 就绪，最长等待 `CONTAINER_HEALTH_TIMEOUT` 秒。上游超时会返回失败，保留已生效的 JumpWAF 和防护策略。单独启动 `web` 只检查网关本身。

服务启动后，用最终站点的域名和 HTTPS 端口验证实际请求。下面的命令将连接定向到本机，保留原有 Host 和 TLS 校验。

```sh
python3 scripts/check-web-gateway.py https://jms.example.org --connect-ip 127.0.0.1
```

需要 Python 3.8 或更高版本及 curl。使用私有 CA 时加 `--ca /path/to/ca.pem`。开启控制台单点登录或 Razor 时分别加 `--sso`、`--razor`。仅在禁用 Kael 时加 `--no-kael`，站点同时不提供 KoKo 和 Kael 时加 `--no-koko`。脚本检查 Core、数据库、Redis、KoKo、`/kael/health/ready`、页面入口和匿名 API 权限，失败时返回非零退出码。脚本不发送登录凭据。请另外验证实际登录、WebSocket、资产连接及录像回放。

## 回退与重新启用

回切 NGINX 后，JumpWAF 配置保留在磁盘上，防护规则和控制台单点登录暂停生效。依赖这些规则的站点应在切换前部署等效防护或限制访问。

```sh
./jmsctl.sh gateway nginx
./jmsctl.sh gateway status
WEB_GATEWAY=jumpwaf ./jmsctl.sh load_image
./jmsctl.sh gateway check
./jmsctl.sh gateway jumpwaf
```

前两条命令用于回退 Web。后三条适用于镜像尚未加载时启用 JumpWAF。成功的选择会写回配置文件。若票据套接字或登录来源变化，切换时会重建 Core。Web 回退不会恢复数据库和旧软件版本，NGINX 也不会执行 JumpWAF 的防护规则。

备份配置时，安装器在配置备份文件旁的 `.conf.jumpwaf` 私有目录保存生效策略和模板基线。该快照不含初始密码交付文件和证书库。若只剩基线，请从备份恢复生效策略。若策略和模板同时变化，先用 `./jmsctl.sh gateway render` 查看新模板，与 `jumpwaf/config/gateway.toml.installer-defaults` 对比，将需要的改动合入 `gateway.toml`，再用干净的新模板更新基线。保留原有属主和权限，执行 `gateway check` 后重试。不要用新模板覆盖已定制的策略。

## 企业版控制台

启用前请复核拥有 `rbac.view_jdmc` 的用户和角色。此权限名称中虽然有“查看”，通过它进入的网关会话可以修改配置。

使用配套的企业版 Core、Web 和 Lina，Core 与 Web 需要在同一台主机。配置唯一的 HTTPS 来源，例如 `JUMPWAF_SSO_ORIGIN=https://jumpserver.example.com`。使用非默认端口时写上端口号，默认 443 端口省略，末尾不加路径和斜杠。在本机启用 HTTPS 或通过可信负载均衡器终止 TLS。执行 `./jmsctl.sh gateway check` 和 `./jmsctl.sh gateway jumpwaf`。从该地址登录 JumpServer，已解锁且拥有 `rbac.view_jdmc` 权限的用户可以从系统设置打开网关控制台。Core 通过独立的 Unix 套接字申请短时一次性票据。删除该配置并重新应用网关可关闭入口。

本地维护时执行 `./jmsctl.sh gateway console`。临时密码控制台默认只监听 `127.0.0.1:39090`，中断命令后关闭。远程维护请使用 SSH 本地转发。首次密码由 root 从 `$VOLUME_DIR/jumpwaf/bootstrap/initial-password` 读取，妥善保存后删除交付文件。不要公开管理端口或向其他服务挂载网关管理套接字。
