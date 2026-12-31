# Enterprise Web gateway

[English](web-gateway.md) · [简体中文](zh-hans/web-gateway.md) · [繁體中文](zh-hant/web-gateway.md)

## Switch engines in config.txt

Edit `/opt/jumpserver/config/config.txt` (or the file in `JS_CONFIG_DIR`). Set `WEB_GATEWAY=nginx` for native NGINX or `WEB_GATEWAY=jumpgate` to resume JumpGate. Apply the edit from the installed release during a maintenance window.

```sh
cd /opt/current/installer
./jmsctl.sh gateway check
./jmsctl.sh gateway apply
./jmsctl.sh gateway status
./jmsctl.sh gateway streams
```

For a manual switch between engines, the installer first starts the candidate with isolated mounts and no public ports. When there are no active published TCP streams and no UDP publications, Compose gives the old Web container 3 seconds to exit. Set `WEB_GATEWAY_SWITCH_TIMEOUT=75` in `config.txt` for the full grace period (allowed range 1–75 seconds). Active Web requests and WebSockets may be interrupted. The check is a snapshot. Active asset streams, unknown socket state, upgrades and ordinary stops keep the original timeout.

`check` validates the selected engine without stopping Web. `status` shows the configured and actual engine separately. The shortcuts `./jmsctl.sh gateway nginx` and `./jmsctl.sh gateway jumpgate` preflight the target and persist the same key after a healthy start. A failed preflight leaves the current service running. If activation fails after replacement, the installer attempts to restore the previous engine and reports failure. Fix any pending edits before the next restart.

Both commands use the installed image without a pull or a database migration. With a compatible EE Core, changing only the engine recreates just `jms_web`. Active Web, WebSocket and TCP connections can drop. When console SSO is configured, Core keeps a read-only mount of the issuer directory. The menu and both SSO endpoints follow the live local issuer. NGINX has no access to that directory. Reload the browser after a switch.

Older Core images retain the previous behavior. Changing `JUMPGATE_SSO_ORIGIN`, adding or removing SSO, or correcting a mismatched mount can still recreate a running Core. Check for active sessions and background jobs first.

NGINX retains the installer-managed ports and proxy trust, and writes logs under `$VOLUME_DIR/nginx/data/logs/`. JumpGate-only routes, security rules, Workers, tunnels and console access are unavailable. Check the site's access requirements before switching. Engine selection never rolls back a release.

## TLCP on the Enterprise HTTPS listener

Keep the existing `HTTPS_PORT`, `SSL_CERTIFICATE`, `SSL_CERTIFICATE_KEY` and renewal links. With `WEB_GATEWAY=jumpgate`, HTTPS and TLCP 1.1 share the site port. No new port is published. The EE package includes the private Tongsuo libraries. Community Edition and the NGINX engine retain their original HTTPS behavior.

- For a site managed by JDMC, upload both SM2 pairs in the certificate page. An existing installation keeps the four files under `$CONFIG_DIR/nginx/gm_certs/`. The signing chain and key are `server.crt` and `server.key`. The encryption chain and key are `server_enc.chain.crt` and `server_enc.key`. Renew linked files at their source, then run `docker exec jms_web nginx -t && docker exec jms_web nginx -s reload`. These commands validate and reload the active gateway.
- For a policy managed in JumpGate, import and publish under Listeners and certificates. Preserve the configuration, the certificate store and the TLS directory on upgrade. Do not set both sources. When JDMC owns a pair, the console displays the active certificates read-only.
- No GM files or the exact legacy example pair leave TLCP inactive. Incomplete, mixed, expired or mismatched credentials stop migration. The installer validates the actual candidate Web image before stopping services. This check may load the Web archive from the offline installer. Run `./jmsctl.sh gateway check` before a maintenance window. NGINX cannot serve TLCP. Back up and remove the managed source from the deployment before deliberately switching to HTTPS only. Restore the matching sources before switching back.

## Site certificates and ACME renewal

For new configurations use relative names such as `server.crt` and `server.key`. EE upgrades also accept absolute paths inside the configured host certificate directory (default `/opt/jumpserver/config/nginx/cert/`) or the legacy `/etc/nginx/cert/` container mount. The installer retains subdirectories and renewal links, and passes relative names to both Web engines without rewriting these settings. Other absolute paths and paths containing `..` are rejected.

Keep the existing `SSL_CERTIFICATE` and `SSL_CERTIFICATE_KEY` settings. Both engines use the site directory under `$CONFIG_DIR/nginx/cert`. It may point to a stable ACME domain directory. Inside the directory, use regular files or relative links whose targets stay inside that mount. For example, `server.crt` can point to `fullchain.cer` and `server.key` to `example.org.key`. The maximum size per file is 256 KiB.

Docker resolves the directory mount when the container starts. Renew by replacing files **inside** that directory. If a client keeps its archive outside the mount, use its installation hook to publish the full chain and key into the site directory. After both files have been installed, run this hook on the Web host.

```sh
docker exec jms_web nginx -t && docker exec jms_web nginx -s reload
```

Use the same hook with either engine. Do not edit the generated JumpGate TLS directory. A broken or escaping link, an invalid key pair or an unsupported site layout stops the upgrade before service shutdown. Run `./jmsctl.sh gateway check jumpgate` or `./jmsctl.sh gateway check nginx` after fixing the source.

## JDMC certificate verification

For `jdmc.host.internal`, NGINX trusts the JDMC node CA and JumpGate pins the callback server certificate. No manual bundle is needed. If either file is missing from a managed pair or the chain fails verification, the NGINX preflight stops before replacing Web. Restore the matching pair from the same node. Keep the private key on JDMC.

Older installations can still use `nginx/tls/jdmc-selfsigned.crt` under the configuration directory. NGINX uses `localhost` as the TLS name only if that certificate verifies for it. The upstream address stays the same. Explicit `JUMPGATE_JDMC_CERT` and `JUMPGATE_JDMC_SERVER_NAME` settings and their `JUMPWAF_*` aliases take precedence. If you provide a shared PEM file for both engines, put the server certificate first, followed by the issuing CA.

Run `./jmsctl.sh gateway check nginx` before switching. When the NGINX trust file changes, `gateway apply` recreates Web and disconnects active sessions. Verify that `/jdmc/` opens after the change.

## Upgrade from a JumpWAF pilot

A fresh install uses `jumpgate/`. For each of the data and configuration roots, the installer reuses an existing `jumpwaf/` directory in place. Keep the old path for backups and for `streams.json` on those hosts. If both directory names exist under the same root, or either is a symlink, the installer stops. Reconcile the directories from a verified backup before retrying. Never run both gateways on the same ports.

Use `WEB_GATEWAY=jumpgate` and `JUMPGATE_*` for new configuration. The previous selector and matching `JUMPWAF_*` settings continue to work. An explicitly empty new setting clears the corresponding old value. Keep the original issuer socket, private bridge and receiver aliases during a rolling upgrade. Old bookmarks under `/jumpwaf/` use a same-origin 307 when SSO is enabled. Both paths return 404 when it is disabled.

Back up the matching installer, its configuration and volume before upgrading. A renamed installer baseline can be adopted while preserving custom policy. Other concurrent edits to managed routes require a manual merge before switching. Recover with the previous complete release and its configuration snapshot if needed.

## Decide before upgrading

| Installation | Web behavior |
| --- | --- |
| Community or a package without the gateway manifest | The existing NGINX service stays in place. Stale enterprise settings cannot activate the gateway. |
| EE with the gateway manifest | `web:<version>-ee` contains both engines. An unset value or `auto` selects JumpGate. An explicit `nginx` survives upgrades. |

The installer maintains both `.env` and `compose/.env` as links to the selected `config.txt`. Reusing an installer with a different `JS_CONFIG_DIR` repairs stale links. If either path is a regular file or directory, review and back it up, merge required settings into `config.txt`, and move the conflicting path aside before retrying.

Unpack each version in a separate directory. Keep the previous installer at `/opt/current/installer`, its images, application data, policy, certificates and a restorable database backup. Check `jumpgate_revision` in the new package manifest. The installer verifies the image revision and configuration before migration. `WEB_ENABLED=0` skips gateway activation. If you use a local Video Worker, [prepare a separate node](jdmc.md#video-worker) first.

Set the host's `config.txt` before upgrading. The default path is `/opt/jumpserver/config/config.txt`. Confirm the existing `HTTP_PORT`, `HTTPS_PORT`, `SSL_CERTIFICATE` and `SSL_CERTIFICATE_KEY`. Keep the certificate and key under `nginx/cert`. A missing configured pair stops activation. A bundled example key is replaced by a locally generated identity for JumpGate. On a fresh EE installation, the installer generates a unique self-signed certificate for localhost and the IPv4 and IPv6 loopback addresses. Upgrades preserve existing certificate and key files. Supply your own trusted certificate for user traffic.

- When `USE_LB=0`, set `JUMPGATE_TRUSTED_PROXIES` to the actual immediate proxy CIDRs, for example `192.0.2.10/32,192.0.2.11/32`. Restrict network access to those load balancers. Avoid a catch-all network. With `USE_LB=1`, the gateway uses the direct peer.
- Resolve missing proxy trust, legacy basic authentication, incomplete GM/T certificate pairs, custom Web mounts and the Python 3.8+ prerequisite before upgrading. Incompatible settings stop the upgrade. Review custom NGINX directives and TCP entry points separately.
- Schedule a maintenance window and drain active sessions. Recreating Web interrupts WebSockets and TCP connections and clears UDP sessions. JDMC still controls the handoff and writes in independent-data HA.

For EE gateway upgrades, a failed database backup stops unattended upgrades, including JDMC. An empty answer or timeout also stops the upgrade. JDMC and virtual app files are updated only after the backup step has been accepted. Fix the backup first. If you have already verified an external restore point, you can explicitly confirm the prompt or use the existing `SKIP_BACKUP_DB=1` option.

New backup directories use mode `0700`. Configuration and database exports use `0600`, including compressed files. Existing directories and older files keep their permissions. Check historical backups and adjust backup-agent access if required. A duplicate name stops the export and preserves the existing file.

On a dual-engine installation with Core and local Redis or a local database, a full stack shutdown first stops the enabled applications together. This keeps storage available while workers finish. If that step fails, inspect the application logs before retrying. The installer will leave storage running. A targeted service stop and `stop ignore_db` retain their existing behavior.

## TCP and UDP listeners

With the enterprise gateway enabled, `jms_web` publishes the external ports of enabled applications. XRDP is disabled by default. Existing host IPs and port numbers still apply, including mappings such as `KOKO_SSH_PORT=10.20.30.40:22222`. Containers retain their original direct paths. Loopback-only application bindings, host SSH, local databases and caches retain their existing publishers. CE keeps its original port mappings.

| TCP | config.txt | Web | Docker |
| --- | --- | --- | --- |
| 2222 | `KOKO_SSH_PORT` | `koko-ssh` | `koko:2222` |
| 5001 | `KOKO_WEB_PROXY_PORT` | `koko-web-proxy` | `koko:5001` |
| 3389 | `RAZOR_RDP_PORT` | `razor-rdp` | `razor:3389` |
| 5525 | `MAGNUS_PORT` | `magnus-database` | `razor:5525` |
| 15900 | `NEC_VNC_PORT` | `nec-vnc` | `razor:15900` |
| 3390 | `XRDP_PORT` | `xrdp` | `xrdp:3390` |

KoKo and Razor receive PROXY v1 on an internal network and trust only the gateway's single IPv4 address there. Reserve `172.30.255.248/29` or set `JUMPGATE_STREAM_SUBNET` to another unused private IPv4 /29. XRDP uses its native protocol.

Clients connect directly by default. Only when a load balancer sends PROXY headers, set both `JUMPGATE_TCP_PROXY_STREAMS=koko-ssh,razor-rdp` and `JUMPGATE_TCP_TRUSTED_PROXIES=192.0.2.10/32` with the actual listeners and peer networks. Selected listeners require PROXY v1 or v2 from those trusted peers. They reject other peers and missing headers. HTTP forwarding trust is independent.

No extra UDP port opens by default. To publish additional services, create `jumpgate/streams.json` relative to the directory containing `config.txt`. Use an IP on this host and upstream addresses reachable from Web. TCP and UDP can use the same port number. UDP keeps each session on one upstream and relays the original datagrams. Upstreams see the gateway address. Consult gateway access logs for the original client address.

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

The installer generates the Compose publications and the listener configuration together. After changing a bind address, protocol or port, run the commands below in a maintenance window. The `streams` command compares actual publications and running listeners before printing the paths. Inspect topology for resolved endpoints and session counts. The upgrade snapshot includes `streams.json` when present. During full recovery restore that file under `jumpgate/` in the original configuration directory.

```sh
./jmsctl.sh gateway check
./jmsctl.sh gateway apply
./jmsctl.sh gateway streams
./jmsctl.sh gateway ctl topology
./jmsctl.sh gateway ctl logs --protocol tcp --limit 20
./jmsctl.sh gateway ctl logs --protocol udp --limit 20
```

## Run and verify

From the new installer directory, use the standard upgrade sequence. For a fresh installation replace `upgrade` with `install`.

```sh
./jmsctl.sh upgrade
./jmsctl.sh start
./jmsctl.sh gateway status
./jmsctl.sh gateway streams
./jmsctl.sh gateway ctl ready
```

Use the last command when JumpGate is active. Verify the public origin, login, Web terminal, authorized recording download, JDMC and a representative asset session. JumpGate access logs are under `$VOLUME_DIR/nginx/data/logs/jumpgate/`.

On a running standalone site the installer verifies the old image against the previous release, stops application writers and tests the new gateway on its actual ports before schema changes. Stopped sites, standby nodes, same-version retries and PostgreSQL major upgrades use an isolated startup probe without publishing ports. Schedule an outage for either path.

On a full EE startup the installer waits up to `CONTAINER_HEALTH_TIMEOUT` seconds for the enabled local Core, KoKo, Kael and Razor endpoints. A timeout returns an error and keeps the gateway and its security policy in place. Starting only `web` checks the gateway itself.

After the services have started, check the final site origin through its public routes. Use the real host and HTTPS port. For a local test, override DNS without changing TLS or the Host header.

```sh
python3 scripts/check-web-gateway.py https://jms.example.org --connect-ip 127.0.0.1
```

Requires Python 3.8+ and curl. Use `--ca /path/to/ca.pem` for a private CA. Add `--sso` or `--razor` when enabled. Use `--no-kael` only for disabled Kael and `--no-koko` for a site without both services. A nonzero exit means at least one failed probe. The script checks Core, its database and Redis, KoKo, `/kael/health/ready`, UI entry points and anonymous API access. It sends no credentials. Verify a real sign-in, WebSocket, asset session and recording separately.

## JumpGate health checks and optional policy files

With the RC8 EE Web image, enabled HTTP pools get active checks by default. The gateway checks endpoints every 10 seconds with a 3 second timeout. It removes a peer after three failures and reinstates it after two successes. These checks run independently of the installer startup checks. Inspect them under Upstreams or Network topology. A customized endpoint or an existing check is preserved during migration.

Single-file deployments need no changes. To separate WAF policy, create `waf.d/core.toml` beside the active `gateway.toml` in `$VOLUME_DIR/jumpgate/config` (or the existing `jumpwaf/config` directory). Put this line **before the first table** in the main file, or extend its existing list.

```toml
includes = ["waf.d/core.toml"]
```

Start the fragment with `[route_security.core-api]` to direct new Core API rules there. Keep the fragment directory and files writable by UID 65534, with modes 0700 and 0600 respectively. Leave the generated `.installer-defaults` file unchanged. Run `./jmsctl.sh gateway check` before applying the new layout. Web and CLI publications preserve the file owning each setting.

Preflight and upgrade backups include the main file, template baseline and selected fragments. Only one level of relative paths is supported, with up to 64 fragments and 256 KiB of merged input. Use plain quoted filenames or `waf.d/*.toml` for older Python hosts. An explicit missing file fails preflight. A wildcard can match an empty directory. Stop editing during upgrade. If rollback finds an unexpected wildcard file or an unfinished write, reconcile the directory with the saved configuration before retrying.

## Recover an installation

- If preflight fails, fix the reported issue and retry. The running version stays in place.
- If activation fails before migration on a running standalone site, the installer restores the configuration, policy and previously running services from the old release. The upgrade still exits with an error. Confirm the version, service health, login, workers and recordings. JDMC uses the previous installer and the original running-service list when recovery is safe.
- If migration has started, keep writes stopped. Retry the same release or restore the complete previous release, including its matching database, application data, configuration, policy, certificates and original images. On a shared database coordinate all nodes. Never start an older application against a partially migrated database.

Use `gateway apply` to switch engines within a working release. A failed startup never disables JumpGate protection automatically.

Before upgrades, archive `$VOLUME_DIR/jumpgate` and the site's certificates securely. The installer saves the active configuration and its template baseline in a private `.conf.jumpgate` directory beside the main config backup. It excludes the initial password file and the certificate store. A missing active policy with an existing baseline requires restoration. If both the policy and the installer template changed, compare `./jmsctl.sh gateway render` with `jumpgate/config/gateway.toml.installer-defaults`, merge the intended changes into `gateway.toml`, then update the baseline with the clean template. Preserve owner and mode, run `gateway check` and retry. Do not replace a customized policy with the clean template.

## Enterprise console

Review membership of `rbac.view_jdmc` before enabling sign-in. The resulting gateway session can modify configuration, even though the permission name says “view”.

For managed sign-in, use matching enterprise Core, Web and Lina components on the same node. Configure one canonical HTTPS origin in `config.txt`, for example `JUMPGATE_SSO_ORIGIN=https://jumpserver.example.com`. Include a non-default port when used, omit port 443 and any path or trailing slash. Enable HTTPS locally or terminate TLS at a trusted load balancer. Run `./jmsctl.sh gateway check` and `./jmsctl.sh gateway apply`. Sign in to that exact JumpServer origin with an unlocked account granted `rbac.view_jdmc`. Open the gateway console from Settings. Core issues a short-lived, single-use ticket through a dedicated Unix socket. Remove the setting and reapply the gateway to turn off this entry.

For local maintenance, `./jmsctl.sh gateway console` starts a temporary password console on `127.0.0.1:39090` until interrupted. Use an SSH local forward for remote access. Read the first password as root from `$VOLUME_DIR/jumpgate/bootstrap/initial-password`, store it securely and remove that handoff file. Do not publish the management port or mount the daemon socket into other services.
