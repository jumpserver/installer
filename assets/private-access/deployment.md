# 单机企业版私网接入试用

默认关闭。已有站点先在混合模式试连，验证后再切换到仅私网。混合模式仍保留原有公网映射。企业版单机支持此流程，社区版、集群和 NGINX 不启用此能力。

配套的宿主机 JDMC 提供「系统管理 → 网关接入」。先在「Web 网关」确认实际引擎为 JumpGate，再在「私网接入」按下述顺序试用、检查与切换。页面和命令行使用同一份配置。旧安装器沿用宿主机已有地址池、业务 IP 与 UDP 端口。

## 管理员

1. 准备同一版本的企业版 JumpGate Web、已完成认证迁移 `0017_private_access_lease` 的 Core 和含网络助手的 Luna macOS 客户端。启用 JumpGate 单点登录，先备份站点证书、配置与数据库，保留主机管理通道。
2. 宿主机需有 WireGuard 内核、wireguard-tools、iproute2、nftables、util-linux、systemd、Python、curl 和 Docker。安全组及 NAT 需支持 TCP 443、UDP 443。只在受控来源范围内开放。
3. 在默认组织选择一个用户组，或使用单用户试用命令。首次执行可能重建 Core 和 Web，应在维护窗口操作。密钥保存在宿主机，客户端不需要下载服务端私钥。
4. 检查站点 TLS。在此版本，公网和业务 VIP 共用 JumpGate HTTPS 监听器，证书需同时覆盖站点和 VIP。默认池为 10.203.77.0/24，VIP 为 10.203.77.1。需要调整时先运行 `sh assets/private-access/install.sh`，编辑 `/etc/jumpserver/private-access/gateway.env`，并复核客户端和容器的网段。证书用现有企业 CA 签发，终端与浏览器需要信任。配置文件中 SERVER_NAME 是认证站点，域名或 NAT 部署需额外提供数字 IPv4 端点。
5. 在当前安装目录执行以下命令中的一种。已有用户组由管理员在「用户管理 → 用户组」维护，移出组会撤回当前通道。试用组不自动授予资产权限。

```sh
./jmsctl.sh private-access setup --user admin
# 或使用已有用户组以及指定的公网端点
./jmsctl.sh private-access setup "$GROUP_UUID" 192.0.2.10:443
# 或者，仅在未启用时定制客户端网段、业务 IP 和监听端口
./jmsctl.sh private-access setup --network 10.205.80.0/24 10.205.80.1 4443 "$GROUP_UUID" 192.0.2.10:4443
```

使用自定义网段时，请选择没有冲突的私有 IPv4 /24 至 /30，业务 IP 必须是网段内的可用地址。证书需覆盖新的业务 IP，放行示例中的 UDP 4443，公网认证继续使用 TCP 443。更改已启用的网段需要先恢复混合模式并停用私网接入，请评估重新开放公网业务的影响。

## 用户

仅私网模式下，使用浏览器打开公网 HTTPS 站点或原有工作台书签，即可看到「私网接入」引导页。点击「下载客户端」，核对平台、版本和 SHA-256 后安装。也可直接打开 `/core/download/`。如果没有可用的安装包，请向管理员索取支持私网的版本。混合试点保留原有首页，试点客户端需要由管理员提前分发。

在带有私网接入功能的 macOS 客户端输入站点 HTTPS 地址，通过浏览器登录。新站点通过认证后提示确认端点和业务 IP。确认后按 macOS 提示安装网络助手。已由管理员预装的受信配置优先使用。如果系统代理接管整个设备导致 UDP 不通，可勾选仅隧道 UDP 使用物理网卡。该选项只影响本站点的外层 UDP 包。

连接成功后可在菜单栏的 JumpServer → 私网接入中查看地址和打开 Chrome。系统仅为业务 VIP 增加一条路由，其他目的地保持原网络。Chrome 有独立的 Web 登录会话。一次只能连接一个站点。普通浏览器、SSH 和其他应用均可使用该站点的私网地址。退出、锁定、断开或租约失效会关闭隧道。

## 验收与恢复

```sh
./jmsctl.sh private-access status
./jmsctl.sh private-access doctor
./jmsctl.sh private-access plan
journalctl -u jms-private-access.service -n 30 --no-pager
```

无设备连接时，peers 应为空。登录后，检查客户端的最近握手、收发字节及下一次续租。服务端每 2 秒核对一次 Core 的有效授权。客户端通常每 40 秒续租，默认租期为 120 秒。退出、锁定或移出授权组会撤销租约。租约和业务权限分别验证。

## 关闭公网业务

1. 保持一个可用的独立 SSH 或云控制台会话。确认公网和私网证书均受信任，私网地址未和本地网络冲突。准备能管理该站点的授权账号，核对原业务端口及现有会话。切换会重建 Core 和 Web，已有连接会中断。
2. 执行 `./jmsctl.sh private-access plan`。预检会验证目标镜像、最终 Compose 映射、身份入口的 HTTPS 响应以及公开路径范围。临时认证容器不发布端口。无法自动转换的自定义流代理或外层 PROXY 协议配置会阻止切换。
3. 保持一台已实际访问私网的客户端在线。在主机执行 `./jmsctl.sh private-access enforce --rollback-after 900`。参数为 300 至 1800 秒，表示明确同意在未确认时由独立 systemd 计时器恢复混合模式及此前的公网映射。计时从切换开始计算。主机关机后临时计时器不会跨重启恢复，需要通过独立主机通道确认或恢复。切换期间禁止修改配置。
4. 从外网验证业务端口已关闭。带引导页的公网入口保留桌面认证、引导页和指定客户端下载。用浏览器访问原有工作台书签，应跳转到公网首页。API 和 WebSocket 请求不应被重定向。重新打开桌面客户端，用公网地址完成全新登录，检查私网管理台、资产及会话。
5. 确认同一版本的配置、私网握手和公网隔离都正常后，在主机执行 `./jmsctl.sh private-access confirm`。只有确认后才结束试运行。确认后策略同步失败或进程重启不会自动重新发布公网业务。

| 服务 | VIP 上的 TCP 端口 |
| --- | --- |
| Web、API、WebSocket、JumpGate 与 JDMC | 443 |
| KoKo SSH / SFTP | 2222 |
| KoKo 网页代理 | 5001 |
| Razor RDP | 3389 |
| NEC VNC | 15900 |
| Magnus 数据库协议 | 5525 |
| 可选 XRDP | 3390 |

仅放行已启用的受管监听器。VIP 使用容器内端口，公网 NAT 端口不参与私网寻址。宿主机管理端口独立保留，回环数据库、容器网络和普通互联网访问保持原状。管理员还应核对外部负载均衡、额外引流和非 Compose 服务。

## 维护与恢复

- 仅带有 `org.jumpserver.private-access.guide=1` 标记的 Web 镜像启用引导页。旧镜像沿用原有认证路由，公网首页仍返回 404。升级预检会核对生成的路由、证书和文件权限，遇到手工修改的配置会停止，不会直接覆盖。正式切换只更新认证路由。
- 可在外网执行 `curl -sS -D - -o /dev/null -H 'Accept: text/html' https://站点域名/ui/` 检查临时跳转，预期为 302，目标为 `/`。普通的 API 请求、后台请求和 WebSocket 不应收到引导页。可用浏览器打开 `/download/manifest.json` 核对当前提供的包，不要将常规工具目录设为公开下载目录。
- 运行 `./jmsctl.sh private-access doctor` 检查策略时间、认证入口、实际发布端口和网关监听。运行 `./jmsctl.sh gateway check` 检查升级依赖。未结束试切、缺少租约接口、证书或端口冲突会拦截不兼容操作。
- 需要重新开放公网时，使用独立的主机管理通道执行 `./jmsctl.sh private-access rollback --restore-public`。它会撤下独立认证实例并恢复混合模式。
- 停用混合模式时执行 `./jmsctl.sh private-access rollback`。此操作停止隧道，保留密钥、授权组、迁移和证书。禁止直接编辑模式跳过保护。
- 使用具备此能力的配套 Core 与 installer 升级，先备份配置、主机私钥及数据库。仅在同一版本允许验证专用的 Core 镜像覆盖。正式升级会检查目标包的 Core 并移除旧覆盖。不要使用不识别私网模式的旧安装程序启动服务。
