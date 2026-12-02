# Enterprise edition: JDMC

[English](jdmc.md) · [简体中文](zh-hans/jdmc.md) · [繁體中文](zh-hant/jdmc.md)

On enterprise nodes with `USE_XPACK=1`, the installer extracts the Compose files from the matching JDMC runtime image and starts a separate `jdmc` project. The enterprise offline bundle includes the image. Community packages skip JDMC and preserve existing JDMC and KOTL data on uninstall.

## Startup and Core connectivity

The installer starts JDMC before the Core database migration. The host root account can sign in through PAM while Core is offline or its callback certificate is unavailable. Core calls JDMC over HTTPS on the management port (default `9898`), verifying the certificate and authenticating with a Bearer token. In the other direction, JDMC signs requests with the local node key and, for each connection, looks up the current `jms_core` address on `jms_net` through the local Docker socket. It connects directly to container port `8080`.

The node name, secret and callback configuration are mounted read-only into JDMC and the Core processes. To rotate the key, keep `node-name` and atomically replace `config/core/enrollment-secret` with a root-owned file of mode `0400`. After changing `JDMC_WEB_ADDR`, run `./jmsctl.sh start jdmc` to publish the callback port. Each HA node uses its own identity and local Core.

Use `./jmsctl.sh status jdmc` or `./jmsctl.sh tail jdmc` to inspect JDMC. Stopping the application stack with `./jmsctl.sh stop` leaves JDMC available. Use `./jmsctl.sh stop jdmc` to stop it explicitly. Docker restores previously running containers at boot with `unless-stopped`. JDMC uses the host Docker socket, configurable with `JDMC_DOCKER_SOCK`.

## Data and upgrades

The host stores JDMC data in a `jdmc` directory alongside `VOLUME_DIR`. The `config`, `state`, `management`, and `backup` directories are mounted under `/data/jdmc` in the container. Include `config/core/` and `.installer/` when backing up node identity and TLS material. Existing dedicated backup disks remain mounted in place.

Existing container installations reuse their verified persistent mounts and node identity. For a single-node native JDMC or v4 KOTL installation, the installer checks the image and Compose configuration, stops the old service, and backs up its data under `jdmc/.installer/migration-backup-*/data/`. The new release starts on its standard directories. If the directory backup fails, the installer warns, keeps the original files in place, and proceeds with startup. If clearing the old directories fails after a successful backup, the installer attempts to put the moved files back. It reports any restore failure with the backup path and still starts JDMC. A retry preserves data written by the new release. Back up and retire a legacy host HA cluster with its original installer before deploying container HA.

Restore or reconfigure legacy settings, licenses, SFTP credentials, backup schedules and history as needed. Import a V5 license after upgrading from V4. Specify custom log and replay directories with `JDMC_HOST_BACKUP_LOG_DIRS` and `JDMC_HOST_BACKUP_REPLAY_DIRS` as comma-separated absolute paths.

### Recover legacy installer permissions

If JDMC reports a group-writable installer input, check the original release archive against its published SHA-256. Extract the same release as root into an empty directory with `umask 022` and GNU tar's `--no-same-owner --no-same-permissions`. Compare the names, types and contents of `jmsctl.sh`, `static.env`, `scripts/`, `compose/` and `config_init/` with the installed tree. Both installed environment links (`.env` and `compose/.env`) must point to `/opt/jumpserver/config/config.txt`.

For a root-owned installation where the only differences are legacy root:root modes `0664` or `0775`, remove the group-write bit (`chmod g-w`) from the verified regular files and directories during a maintenance window. Include the installer directory itself if affected. Skip symbolic links. A mode-only repair takes effect immediately on JDMC's read-only bind mount. Run the status and version tasks from JDMC to verify. If ownership, contents or file types differ, investigate and restore the affected inputs from the verified release.

## Service preparation

Directories, permissions, and key initialization for all components are owned by the installer:

```bash
./jmsctl.sh prepare ansible-executor video-worker
./jmsctl.sh prepare --containers jms_ansible_executor jms_video-worker
```

Without a service list, all enabled services are prepared. `--containers` requires stopped containers and prepares them using the images and runtime users actually used by those containers; it suits JDMC primary/standby nodes and post-patch component starts. The command does not start or recreate business containers, rewrite configuration, or touch the database. JDMC calls it on both nodes before maintenance upgrades and before bringing the application back, and remains responsible for primary/standby start and stop.

## Video worker

The video-worker Compose service, container name, and configuration keys all use the `video-worker` name. Set `VIDEO_WORKER_ENABLED=0` to disable the local container without disabling KoKo's recording-transcode submission. KoKo submits recordings only when `ENABLE_VIDEO_WORKER=true` is also set. The default in-container address is `VIDEO_WORKER_HOST=http://video-worker:9000`.

For an independently deployed worker, set `VIDEO_WORKER_ENABLED=0`, `ENABLE_VIDEO_WORKER=true`, and point `VIDEO_WORKER_HOST` at an address reachable from the KoKo container. The installer enables this feature only when `USE_XPACK=1`; with `USE_XPACK=0` it forces KoKo worker submission off. `USE_XPACK` selects the component deployment mode and is not license validation. Legacy `VIDEO_ENABLED`, `VIDEO_ENABLE`, and `${VOLUME_DIR}/video` data are migrated on upgrade.

Manage the worker separately with:

```bash
./jmsctl.sh video-worker {start|stop|restart|status}
```
