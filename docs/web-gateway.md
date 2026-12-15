# Enterprise Web gateway

[English](web-gateway.md) · [简体中文](zh-hans/web-gateway.md) · [繁體中文](zh-hant/web-gateway.md)

## Decide before upgrading

| Installation | Web behavior |
| --- | --- |
| Community or a package without the gateway manifest | The existing NGINX service stays in place. Stale enterprise settings cannot activate the gateway. |
| Bundled enterprise package, `WEB_GATEWAY=auto` or unset | Select JumpWAF for a standard Web installation. Preserve NGINX for the compatibility cases below. |
| Bundled enterprise package, `WEB_GATEWAY=nginx` | Keep NGINX until an explicit switch. |
| Bundled enterprise package, `WEB_GATEWAY=jumpwaf` | Require JumpWAF. Failure is reported without an automatic downgrade. |

The installer maintains both `.env` and `compose/.env` as links to the selected `config.txt`. Reusing an installer with a different `JS_CONFIG_DIR` repairs stale links. If either path is a regular file or directory, review and back it up, merge required settings into `config.txt`, and move the conflicting path aside before retrying.

The release needs both Web images from the same version. Check the package manifest for `jumpwaf_revision`. The installer validates the image revision and runs the actual gateway against a temporary configuration with networking disabled before the database migration. A node with `WEB_ENABLED=0` does not switch gateways. Keep application and database backups for a full release rollback.

Set the host's `config.txt` before upgrading. The default path is `/opt/jumpserver/config/config.txt`. Confirm the existing `HTTP_PORT`, `HTTPS_PORT`, `SSL_CERTIFICATE` and `SSL_CERTIFICATE_KEY`. Keep the certificate and key under `nginx/cert`. A missing configured pair stops activation. A bundled example key is replaced by a locally generated identity for JumpWAF. On a fresh EE installation, the installer generates a unique self-signed certificate for localhost and the IPv4 and IPv6 loopback addresses. Upgrades preserve existing certificate and key files. Supply your own trusted certificate for user traffic.

- When `USE_LB=0`, set `JUMPWAF_TRUSTED_PROXIES` to the actual immediate proxy CIDRs, for example `192.0.2.10/32,192.0.2.11/32`. Restrict network access to those load balancers. Avoid a catch-all network. With `USE_LB=1`, the gateway uses the direct peer.
- Automatic migration retains NGINX for missing LB trust, legacy basic authentication, GM/T certificates or an unavailable Python 3.8+ runtime. Explicit JumpWAF selection requires resolving these issues first. Review custom Web mounts, NGINX directives and pre-existing TCP listeners separately. The installer does not translate arbitrary directives.
- Schedule a maintenance window. Replacing Web disconnects active WebSockets. SSH, RDP, VNC, database and internal Docker port ownership stays with the existing services. An independent-data HA handoff remains under JDMC control.

When the upgrade selects JumpWAF, a failed database backup stops unattended upgrades, including JDMC. An empty answer or timeout also stops the upgrade. JDMC and virtual app files are updated only after the backup step has been accepted. Fix the backup first. If you have already verified an external restore point, you can explicitly confirm the prompt or use the existing `SKIP_BACKUP_DB=1` option. NGINX keeps its previous confirmation behavior.

New backup directories use mode `0700`. Configuration and database exports use `0600`, including compressed files. Existing directories and older files keep their permissions. Check historical backups and adjust backup-agent access if required. A duplicate name stops the export and preserves the existing file.

On a JumpWAF installation with Core and local Redis or a local database, a full stack shutdown first stops the enabled applications together. This keeps storage available while workers finish. If that step fails, inspect the application logs before retrying. The installer will leave storage running. A targeted service stop and `stop ignore_db` retain their existing behavior.

## Run and verify

From the new installer directory, use the standard upgrade sequence. For a fresh installation replace `upgrade` with `install`.

```sh
./jmsctl.sh upgrade
./jmsctl.sh start
./jmsctl.sh gateway status
./jmsctl.sh gateway ctl ready
```

Use the last command when JumpWAF is active. Verify the public origin, login, Web terminal, authorized recording download, JDMC and a representative asset session. Web access logs are under `$VOLUME_DIR/nginx/data/logs/jumpwaf/`. The health and rollback checks are local to Web.

On the first automatic migration from a recognized NGINX container, the installer records a one-time pending marker. A failed Web health check attempts to restore NGINX from the new release, reports a nonzero exit and keeps the gateway policy. An established JumpWAF installation or an explicitly required gateway stays on JumpWAF after failure. A failed preflight stops before the database migration.

On a full JumpWAF startup the installer waits up to `CONTAINER_HEALTH_TIMEOUT` seconds for the enabled local Core, KoKo, Kael and Razor endpoints. A timeout returns an error and keeps the gateway and its security policy in place. Starting only `web` checks the gateway itself.

After the services have started, check the final site origin through its public routes. Use the real host and HTTPS port. For a local test, override DNS without changing TLS or the Host header.

```sh
python3 scripts/check-web-gateway.py https://jms.example.org --connect-ip 127.0.0.1
```

Requires Python 3.8+ and curl. Use `--ca /path/to/ca.pem` for a private CA. Add `--sso` or `--razor` when enabled. Use `--no-kael` only for disabled Kael and `--no-koko` for a site without both services. A nonzero exit means at least one failed probe. The script checks Core, its database and Redis, KoKo, `/kael/health/ready`, UI entry points and anonymous API access. It sends no credentials. Verify a real sign-in, WebSocket, asset session and recording separately.

## Switch or recover

Switching to NGINX preserves the JumpWAF configuration on disk. It disables the JumpWAF rules and the console sign-in endpoint. Arrange equivalent protection or restrict access before switching if you rely on these rules.

```sh
./jmsctl.sh gateway nginx
./jmsctl.sh gateway status
WEB_GATEWAY=jumpwaf ./jmsctl.sh load_image
./jmsctl.sh gateway check
./jmsctl.sh gateway jumpwaf
```

Use the first two commands for a Web rollback. Use the last three for activation when the image was not loaded. A successful choice persists in `config.txt`. Switching also recreates Core if its ticket socket or configured origin changes. A Web rollback does not restore the database, previous software release or custom WAF rules in NGINX.

Before upgrades, archive `$VOLUME_DIR/jumpwaf` and the site's certificates securely. The installer saves the active configuration and its template baseline in a private `.conf.jumpwaf` directory beside the main config backup. It excludes the initial password file and the certificate store. A missing active policy with an existing baseline requires restoration. If both the policy and the installer template changed, compare `./jmsctl.sh gateway render` with `jumpwaf/config/gateway.toml.installer-defaults`, merge the intended changes into `gateway.toml`, then update the baseline with the clean template. Preserve owner and mode, run `gateway check` and retry. Do not replace a customized policy with the clean template.

## Enterprise console

Review membership of `rbac.view_jdmc` before enabling sign-in. The resulting gateway session can modify configuration, even though the permission name says “view”.

For managed sign-in, use matching enterprise Core, Web and Lina components on the same node. Configure one canonical HTTPS origin in `config.txt`, for example `JUMPWAF_SSO_ORIGIN=https://jumpserver.example.com`. Include a non-default port when used, omit port 443 and any path or trailing slash. Enable HTTPS locally or terminate TLS at a trusted load balancer. Run `./jmsctl.sh gateway check` and `./jmsctl.sh gateway jumpwaf`. Sign in to that exact JumpServer origin with an unlocked account granted `rbac.view_jdmc`. Open the gateway console from Settings. Core issues a short-lived, single-use ticket through a dedicated Unix socket. Remove the setting and reapply the gateway to turn off this entry.

For local maintenance, `./jmsctl.sh gateway console` starts a temporary password console on `127.0.0.1:39090` until interrupted. Use an SSH local forward for remote access. Read the first password as root from `$VOLUME_DIR/jumpwaf/bootstrap/initial-password`, store it securely and remove that handoff file. Do not publish the management port or mount the daemon socket into other services.
