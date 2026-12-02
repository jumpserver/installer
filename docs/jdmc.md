# Enterprise edition: JDMC

[English](jdmc.md) · [简体中文](zh-hans/jdmc.md) · [繁體中文](zh-hant/jdmc.md)

Enterprise nodes with `USE_XPACK=1` run `jdmc.service` on the host. The installer extracts the matching JDMC image's `/dist` package and runs its installation script. The enterprise offline bundle includes the artifact.

During installation and upgrades, the installer checks for `keepalived`, `ip` and `ping` and installs missing commands through the host package manager. Offline nodes need a local package source or preinstalled tools. The installer preserves existing Keepalived configurations and leaves a newly installed system service disabled. If dependencies are missing, it warns and continues the standalone deployment.

## Startup and Core connectivity

The installer starts JDMC before the Core database migration. The host root account can sign in through PAM while Core is offline or its callback certificate is unavailable. Core calls JDMC over HTTPS on the management port (default `9898`), verifying the certificate and authenticating with a Bearer token. In the other direction, JDMC signs requests with the local node key and, for each connection, looks up the current `jms_core` address on `jms_net` through the local Docker socket. It connects directly to container port `8080`.

Core and Celery mount `config/core/` read-only at `/run/jdmc-core/`. JDMC reads the same files directly on the host and loads its callback certificate and private key from `.installer/transport/callback/`. Keep the existing node name, secret and CA across service upgrades. After changing `JDMC_WEB_ADDR`, run `./jmsctl.sh restart jdmc` and recreate Core and Celery if their callback host mapping changed.

Manage the service with `./jmsctl.sh start jdmc`, `restart jdmc`, `stop jdmc`, `status jdmc` and `tail jdmc`. Whole-stack operations include JDMC by default. Use `--skip-jdmc` to manage just the application stack.

## Data and upgrades

JDMC data lives in the sibling `jdmc` directory next to `VOLUME_DIR`. When switching from a standalone container, the installer validates the host package and the mounted data paths, stops the old runtime and removes it after systemd starts the new service. Dedicated backup storage stays in place. Finish any container HA handoff and leave the VIP election before switching. Administer VIP election and primary/standby handoff from the HA page of the host JDMC service. Retire any earlier script-managed HA before switching.

## Service preparation

Directories, permissions, and key initialization for all components are owned by the installer:

```bash
./jmsctl.sh prepare ansible-executor video-worker
./jmsctl.sh prepare --containers jms_ansible_executor jms_video-worker
```

Without a service list, all enabled services are prepared. `--containers` requires stopped containers and prepares them using the images and runtime users actually used by those containers; it suits JDMC primary/standby nodes and post-patch component starts. The command does not start or recreate business containers, rewrite configuration, or touch the database.

## Video worker

The video-worker Compose service, container name, and configuration keys all use the `video-worker` name. Set `VIDEO_WORKER_ENABLED=0` to disable the local container without disabling KoKo's recording-transcode submission. KoKo submits recordings only when `ENABLE_VIDEO_WORKER=true` is also set. The default in-container address is `VIDEO_WORKER_HOST=http://video-worker:9000`.

For an independently deployed worker, set `VIDEO_WORKER_ENABLED=0`, `ENABLE_VIDEO_WORKER=true`, and point `VIDEO_WORKER_HOST` at an address reachable from the KoKo container. The installer enables this feature only when `USE_XPACK=1`; with `USE_XPACK=0` it forces KoKo worker submission off. `USE_XPACK` selects the component deployment mode and is not license validation. Legacy `VIDEO_ENABLED`, `VIDEO_ENABLE`, and `${VOLUME_DIR}/video` data are migrated on upgrade.

Manage the worker separately with:

```bash
./jmsctl.sh video-worker {start|stop|restart|status}
```
