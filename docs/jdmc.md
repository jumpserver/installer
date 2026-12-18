# Enterprise edition: JDMC

[English](jdmc.md) · [简体中文](zh-hans/jdmc.md) · [繁體中文](zh-hant/jdmc.md)

Enterprise nodes with `USE_XPACK=1` run `jdmc.service` on the host. The installer extracts the matching JDMC image's `/dist` package and runs its installation script. The enterprise offline bundle includes the artifact.

During installation and upgrades, the installer checks for `keepalived`, `ip` and `ping` and installs missing commands through the host package manager. Offline nodes need a local package source or preinstalled tools. JDMC manages its own Keepalived instance and handles HA failover. If dependencies are missing, it warns and continues the standalone deployment.

## Startup and Core connectivity

The installer starts JDMC before the Core database migration. The host root account can sign in through PAM while Core is offline or its callback certificate is unavailable. Core calls JDMC over HTTPS on the management port (default `9898`), verifying the certificate and authenticating with a Bearer token. In the other direction, JDMC signs requests with the local node key and, for each connection, looks up the current `jms_core` address on `jms_net` through the local Docker socket. It connects directly to container port `8080`.

Core and Celery mount `config/core/` read-only at `/run/jdmc-core/`. JDMC reads the same files directly on the host and loads its callback certificate and private key from `.installer/transport/callback/`. Keep the existing node name, secret and CA across service upgrades. After changing `JDMC_WEB_ADDR`, run `./jmsctl.sh restart jdmc` and recreate Core and Celery if their callback host mapping changed.

Manage the service with `./jmsctl.sh start jdmc`, `restart jdmc`, `stop jdmc`, `status jdmc` and `tail jdmc`. Whole-stack operations include JDMC by default. Use `--skip-jdmc` to manage just the application stack.

## Data and upgrades

JDMC data lives in the sibling `jdmc` directory next to `VOLUME_DIR`. When switching from a standalone container, the installer validates the host package and the mounted data paths, stops the old runtime and removes it after systemd starts the new service. Dedicated backup storage stays in place. Administer VIP election and primary/standby handoff from the HA page of the host JDMC service.

## Service preparation

Directories, permissions, and key initialization for all components are owned by the installer:

```bash
./jmsctl.sh prepare ansible-executor
./jmsctl.sh prepare --containers jms_ansible_executor
```

Without a service list, all enabled services are prepared. `--containers` requires stopped containers and prepares them using the images and runtime users actually used by those containers; it suits JDMC primary/standby nodes and post-patch component starts. The command does not start or recreate business containers, rewrite configuration, or touch the database.

## Video Worker

EE distributes Video Worker like Panda. The main host saves a verified offline archive in `$VOLUME_DIR/core/data/video-worker/`. It does not load the image or start a worker. Community packages omit it and disable KoKo submission.

Before upgrading a site that submits recordings, drain the old queue and run the export command from the **new** installer directory. Use a new absolute destination. No Core credentials or live queue data are copied.

```sh
./jmsctl.sh video-worker export /opt/video-worker-node
```

Copy this directory to a separate Linux node of the same architecture. Use Docker Engine and Compose v2 with `--wait` support. Follow the included `README.md`. Run `./workerctl.sh init` and configure `worker.env` (0600) with a unique name, reachable Core URL, private IPv4 address and one-time registration token. Run `./workerctl.sh install`. Check the worker heartbeat, remove the token, then run `./workerctl.sh restart`. Allow TCP 9000 only from authorized KoKo or Lion instances.

Set both values in the main host's `config.txt` before upgrading, using the actual address reachable from KoKo.

```ini
ENABLE_VIDEO_WORKER=true
VIDEO_WORKER_HOST=http://192.168.10.20:9000
```

Submission is off by default. When enabled, an empty address or an old Compose alias stops the upgrade before shutdown. The former `VIDEO_WORKER_ENABLED` switch is retired. Upgrade retains the old `$VOLUME_DIR/video-worker/data` directory. Stop the old worker before migrating that directory or its identity. On the worker, persist `/srv/jumpserver-video-worker/data` as UID/GID 10001. Verify registration and replay before retiring your backups. JDMC packages must use the updated service plan for upgrades from an installation with the local worker.
