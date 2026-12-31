# JumpServer 私网接入预览

本目录包含企业版单机部署的 WireGuard 服务和测试。安装与退回普通入口的步骤见 [部署手册](deployment.md)。默认不启用，社区版沿用其现有入口。

## 链路和权限

1. 混合模式沿用原有公网访问。以下为仅私网模式的入口设计。独立的 JumpGate 认证 HTTPS 入口和 WireGuard UDP。认证域只映射 v5 桌面兼容性检查、桌面 PKCE、登录、指定 MFA、租约、锁定及注销等精确接口和登录静态资源。不会发布业务站点、控制台、资产接入或内部租约快照。
2. 用户通过桌面登录后，由 Core 验证有效会话和配置的用户组。每台获准设备取得独立短租约和一个 /32 IPv4 地址。客户端只安装到唯一业务 VIP 的路由。Web 仍须登录，SSH 仍须经过 KoKo 的资产授权。
3. 主机服务在宿主网络建立 WireGuard UDP socket，将解密接口放入 `jms_web` 网络命名空间。nftables 只允许活动租约访问 VIP 的 HTTPS 和当前启用的受管 TCP 服务，拒绝通过该接口转发和访问 IPv6。KoKo 通过受控的 PROXY v1 链路接收租约地址。会话记录中的地址是设备当时的租约 IP，公网出口 IP 可另与认证日志关联。
4. 服务通过 `nsenter` 在本机 `jms_core` 网络命名空间中请求回环地址上的快照，使用 root 管理的独立令牌。无需硬编码容器 IP。轮询间隔为 2 秒，实际撤销时间还受调度和请求耗时影响。快照失败清空允许列表，控制进程卡住时内核规则在上次刷新后至多 8 秒失效。撤销会移除 peer 并尝试关闭现有业务 TCP 连接。
5. 客户端断线或未续租时，Core 依据短租约到期时间收回授权。单纯有流量不等同于续租。Web 容器重建后 systemd 重新附着，旧 TCP 会话需要重连。

### 网关信任边界

私网配置会将 VIP 和直连服务名 `jms_web` 传给 Core。仅允许网关重写的 HTTPS 请求和有效的租约地址选择内部端口。请保留 Docker 服务名解析，避免对外发布 Core。旧版仅设置了配置文件的部署仍沿用 `jms_web`。

客户端池须独占，不能和 Docker 网络、可信代理网段重叠。外部负载均衡器应覆盖客户端传入的转发头，禁止使用隧道地址作为公网流量的来源。UDP 入口可以使用池外的内网或公网 IPv4，不能使用回环或链路本地地址。

## 观察

```sh
systemctl status jms-private-access.service
journalctl -u jms-private-access.service -n 30 --no-pager
./jmsctl.sh gateway check
./jmsctl.sh gateway status
```

`gateway_started` 表示接口及过滤已建立。`snapshot_unavailable` 时先检查 Core 健康和 `core.json` 与主机凭据是否一致。`lease_opened`、`lease_closed` 记录租约标识与私网地址。`/run/jumpwaf-vpn/status.json` 为运行时脱敏状态，仅只读挂载到业务网关与本地控制台。可通过获授权的企业版 SSO 或在服务器执行 `./jmsctl.sh gateway console` 后从本机查看。不要对外发布控制台端口。

## 验收清单

在安装包根目录运行 `bash tests/test_private_access.sh`。具备 WireGuard、nftables 及网络命名空间支持的 Linux 主机还可运行 `sudo env RUN_PRIVATE_ACCESS_NETNS=1 bash tests/test_private_access.sh`，在独立网络中验证握手、端口隔离、撤权和超时。

另在目标环境核实以下行为。

- 对照 Compose 最终展开结果、运行容器和宿主机监听列表。认证 HTTPS 之外的 Web、KoKo、Razor 和 XRDP 都没有对外发布，JDMC 只保留本地及受控内部回调。启用、停用可选服务各验一次。
- 在公网认证域访问业务 UI、业务 API 和快照均无法取得内容。使用普通账号、非授权组账号、已过期桌面会话及授权账号分别验证。
- 从外网客户端进行密码、TOTP、OAuth PKCE 登录。核实公网 UDP 的实际可达性、私网证书和唯一目标路由，访问其他网站仍走原网络。
- 核对 Web 与 KoKo 授权，私网普通用户无法打开网关控制台。锁定、用户撤权、租约到期、Core 快照异常及重建 Web 容器后检查通路和日志。
