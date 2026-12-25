# dbctl 数据库适配包

CE 和 EE 都使用 installer 自带的 `scripts/dbctl.py`，优先使用 Python 3，兼容 Python 2.7。只用标准库，数据库客户端运行在本地 Docker 镜像中。每种产品交付一个目录，其中只有 `adapter.json` 和 `adapter.sh`。用本目录的 [MySQL](mysql/adapter.sh)、[MariaDB](mariadb/adapter.sh) 或 [PostgreSQL](postgresql/adapter.sh) 作为参考。适配者无需 JDMC 源码。

## 接入外置数据库

1. 确认 Core 已支持目标引擎。以 `vastbase` 为例，由管理员将两个文件放到 `/etc/jumpserver/dbctl/adapters/vastbase/`。目录和文件应由管理员持有，禁止组或其他用户写入，禁止软链接。第三方包不得覆盖随 installer 发布的官方产品。
2. 设置 `DB_ENGINE=vastbase` 和外置库连接信息。预先核准脚本和客户端镜像，确认两种架构可用。在线安装按清单准备首选镜像，离线环境预载镜像。dbctl 运行时只用本地镜像。
3. 在 installer 根目录执行 `python3 -ESB scripts/dbctl.py check --offline --config /opt/jumpserver/config/config.txt`，通过后去掉 `--offline` 测试连接。在隔离的测试库中通过 `jmsctl.sh backup_db` 和 `jmsctl.sh restore_db` 验证完整流程。

单独检查历史全量备份可以执行 `python3 -ESB scripts/dbctl.py verify --file FILE --json`。加 `--config CONFIG` 时还会检查目标数据库和客户端。PostgreSQL custom 归档只在实际恢复时由 `pg_restore` 解码。只有 Python 2.7 的主机用 `python2.7` 替换 `python3`。

日常备份和恢复通过 jmsctl 或 JDMC 执行，由调用方管理依赖、停服和迁移。JDMC 直接调用同一脚本的 `--json` 接口，成功从标准输出读取结果，失败从标准错误读取错误码。恢复仅在明确返回 `not_started` 时可按未写入处理，写入状态不明时保留现场，禁止自动重试。

## 清单

以下是只支持连接测试的示意值。实际端口、镜像、工具和版本范围以厂商验证为准。

```json
{
  "api_version": 1,
  "engine": "vastbase",
  "product": "vastbase",
  "default_port": 5432,
  "images": ["registry.example.com/vendor/client:1.0"],
  "capabilities": ["check"]
}
```

- `product` 等于目录名和 `engine`，MariaDB 特例使用 `engine=mysql`。名称以小写字母开头，只含小写字母、数字和下划线，最长 32 字符。配置里的 `DB_PORT` 优先。
- `images` 按优先级排列，必须带明确的版本标签，镜像内需有 `/bin/sh` 和对应工具。`check` 必选，`tls`、`backup`、`verify`、`restore` 按实声明。备份和恢复均要求声明 `verify`。
- 声明 `verify` 时提供 `formats`，首项用于导出，其他项只读。格式名规则同产品名，最长 64 字符。保留 `mysql_sql`、`mariadb_sql`、`postgres_custom` 和 `postgres_sql`。新产品由平台统一封装为单个 `.dbctl` 文件。

## 四个动作

dbctl 在临时客户端容器内执行 `/bin/sh /run/dbctl/adapter.sh ACTION`。脚本成功返回 0，失败返回非零，标准错误只输出一行错误标识，如 `connect`、`tls`、`client_version`、`format`、`version` 或 `unsupported`。禁止输出密码、SQL 和业务内容到日志。

| 动作 | 调用约定 |
| --- | --- |
| `check` | 实测产品、版本、库名、稳定实例标识和 TLS。只输出一行 JSON，例如 `{"product":"vastbase","version":"1.0","database":"jumpserver","instance_id":"node1/db1","tls":true}` |
| `backup` | 只向标准输出写单库全量原生数据流。压缩、摘要、文件名和发布由 dbctl 处理 |
| `verify` | 断网，无密码和 CA。只读标准输入中的原生流，校验格式、完整性和目标版本，禁止执行 SQL |
| `restore` | 从标准输入导入已确认的库，遇错即停，禁止重试。仅 PostgreSQL custom 在 `DBCTL_RESET_PUBLIC=1` 时允许重建 public |

联网动作接收 `DB_HOST`、`DB_PORT`、`DB_USER`、`DB_NAME` 和 `DB_USE_SSL`（0 或 1）。从只读文件 `/run/dbctl/password` 读取无尾换行的原文密码，禁止通过参数或环境变量传递密码。TLS 必须按配置生效，有 `/run/dbctl/ca.pem` 时必须校验 CA。

官方适配包的 `verify` 只接收最多 64 KiB 文件头。dbctl 负责检查 SQL 全文。第三方原生格式的 `verify` 接收完整数据流。每次恢复只执行一次完整校验，`restore` 从标准输入流式导入，无需再次调用 `verify`。

运行 `check` 时，`DBCTL_ACTION` 表示本次操作。校验和恢复还会传入从文件头识别的 `DBCTL_FORMAT`。只检查本次操作需要的工具，版本不兼容时返回 `client_version`，dbctl 会尝试下一个本地候选镜像。

数据动作接收 `DBCTL_FORMAT` 和 `DBCTL_TARGET_VERSION`。校验和恢复还会收到 `DBCTL_SOURCE_VERSION`，历史文件可能为空。脚本不负责锁、服务启停、Core 迁移或 HA。
