"""Prepare bind mounts for the unprivileged JumpServer web gateway."""
import fcntl
import hashlib
import ipaddress
import json
import os
import re
import stat
import socket
from pathlib import Path
import ssl
import subprocess
import sys
import tempfile
import time

from gateway_storage import gateway_dir

SERVICE_ID = 65534


def directory(path, mode, uid, gid):
    if path.is_symlink():
        raise ValueError(f"refusing a symlink for {path}")
    path.mkdir(exist_ok=True, mode=mode)
    st = path.stat()
    if (st.st_uid, st.st_gid) != (uid, gid):
        os.chown(path, uid, gid)
    if st.st_mode & 0o7777 != mode:
        path.chmod(mode)


def replace(path, data, mode, gid):
    if not path.is_symlink() and path.is_file() and path.read_bytes() == data:
        st = path.stat()
        if st.st_gid == gid and st.st_mode & 0o7777 == mode:
            return
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        tmp = Path(f.name)
        try:
            f.write(data)
            f.flush()
            os.fchown(f.fileno(), -1, gid)
            os.fchmod(f.fileno(), mode)
            os.fsync(f.fileno())
            os.replace(tmp, path)
        finally:
            if tmp.exists():
                tmp.unlink()


def certificate_files(certs, cert_name, key_name):
    for name in (cert_name, key_name):
        if name and (Path(name).is_absolute() or ".." in Path(name).parts):
            raise ValueError("certificate paths must be relative to the configured certificate directory")
    cert = certs/(cert_name or "server.crt")
    key = certs/(key_name or "server.key")
    if not cert.exists() and not key.exists() and not cert_name and not key_name:
        return None
    if not cert.is_file() or not key.is_file():
        raise ValueError(f"configured HTTPS certificate or private key is missing under {certs}")
    for path in (cert, key):
        if certs.resolve() not in path.resolve().parents:
            raise ValueError("certificate links must resolve within the mounted certificate directory")
    ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(cert, key, password=b"")
    # This public example ships with a publicly available matching private key.
    pem = cert.read_text().split("-----END CERTIFICATE-----", 1)[0] + "-----END CERTIFICATE-----"
    digest = hashlib.sha256(ssl.PEM_cert_to_DER_cert(pem)).hexdigest()
    if digest == "57ade7a26129bef6dd57cb03a00e4a767469b8bded3cae148e163d71676f9d09":
        return None
    return cert, key


def local_certificate(dest, names):
    generated = dest/"selfsigned"
    if (generated/"server.crt").is_file() and (generated/"server.key").is_file():
        valid = subprocess.run(["openssl", "x509", "-checkend", "604800", "-noout", "-in",
                                str(generated/"server.crt")], stdout=subprocess.DEVNULL)
        if valid.returncode == 0:
            return [(generated/name).read_bytes() for name in ("server.crt", "server.key")]
    san = {"DNS:localhost", "IP:127.0.0.1"}
    for name in (names + " " + socket.gethostname()).split():
        try:
            san.add("IP:" + str(ipaddress.ip_address(name)))
        except ValueError:
            if re.fullmatch(r"(?:\*\.)?[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*", name):
                san.add("DNS:" + name)
    with tempfile.TemporaryDirectory(dir=dest) as tmp:
        crt, key = Path(tmp)/"server.crt", Path(tmp)/"server.key"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "365",
                        "-subj", "/CN=JumpServer local gateway", "-addext", "subjectAltName=" + ",".join(sorted(san)),
                        "-out", str(crt), "-keyout", str(key)], check=True, stderr=subprocess.DEVNULL)
        return [crt.read_bytes(), key.read_bytes()]


def tls_pair(dest, certs, cert_name, key_name, server_names):
    files = certificate_files(certs, cert_name, key_name)
    pair = [f.read_bytes() for f in files] if files else local_certificate(dest, server_names)
    revision = hashlib.sha256(pair[0] + b"\0" + pair[1]).hexdigest()
    generation = dest/revision
    directory(generation, 0o750, os.geteuid(), SERVICE_ID)
    for filename, pem in zip(("server.crt", "server.key"), pair):
        replace(generation/filename, pem, 0o640, SERVICE_ID)
    ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(generation/"server.crt", generation/"server.key", password=b"")
    for filename in ("server.crt", "server.key"):
        link = dest/filename
        expected = "current/" + filename
        if link.is_symlink() and os.readlink(link) != expected:
            raise ValueError(f"unexpected certificate link: {link}")
        if not link.is_symlink():
            link.symlink_to(expected)
    with tempfile.TemporaryDirectory(dir=dest) as tmp:
        for name in (("current",) if files else ("selfsigned", "current")):
            pointer = Path(tmp)/name
            pointer.symlink_to(revision)
            os.replace(pointer, dest/name)


def jdmc_certificate(config, tls, override):
    # On older JDMC installations without a separate callback identity,
    # pin the fallback certificate from its Web access directory.
    source = Path(override) if override else config/"nginx/tls/jdmc-selfsigned.crt"
    if override and not source.is_file():
        raise ValueError(f"configured JDMC public certificate missing: {source}")
    if source.is_file():
        data = source.read_bytes()
        if b"PRIVATE KEY" in data or b"-----BEGIN CERTIFICATE-----" not in data:
            raise ValueError("JUMPGATE_JDMC_CERT must contain a public PEM certificate")
        # Validate an actual public certificate before publishing the local pin.
        subprocess.run(["openssl", "x509", "-noout"], input=data, stdout=subprocess.DEVNULL, check=True)
        replace(tls/"jdmc.crt", data, 0o640, SERVICE_ID)
    else:
        (tls/"jdmc.crt").unlink(missing_ok=True)


def ensure_tree(parent, *names):
    """Never chown or create files through a symlink in a service-owned volume."""
    for name in names:
        parent = parent / name
        if parent.is_symlink():
            raise ValueError(f"refusing a symlink for {parent}")
        parent.mkdir(mode=0o755, exist_ok=True)
    return parent


def read_regular(path, limit):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as source:
        st = os.fstat(source.fileno())
        if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1 or st.st_size > limit:
            raise ValueError(f"expected a single regular file up to {limit} bytes: {path}")
        data = source.read(limit + 1)
        if len(data) > limit:
            raise ValueError(f"file too large: {path}")
        return data


def backup_policy(volume, destination, config=None):
    """Snapshot the exact editable policy and comparison baseline, never the bootstrap password."""
    volume, destination = Path(volume), Path(destination)
    active = gateway_dir(volume)/"config"
    if not volume.is_absolute() or active.parent.is_symlink() or active.is_symlink():
        raise ValueError("unexpected JumpGate configuration path")
    files = {}
    for name in ("gateway.toml", "gateway.toml.installer-defaults"):
        try:
            files[name] = read_regular(active/name, 4 * 1024 * 1024)
        except FileNotFoundError:
            continue
    if config:
        # User input is external to the daemon volume. No generated overlays
        # are needed for disaster recovery, and upgrades never edit this file.
        folder = gateway_dir(config)
        if folder.is_symlink():
            raise ValueError("unexpected link in stream configuration path")
        try:
            files["streams.json"] = read_regular(folder/"streams.json", 131072)
        except FileNotFoundError:
            pass
    if not files:
        return
    # A private sibling directory keeps the ordinary config backup format intact.
    with tempfile.TemporaryDirectory(dir=destination.parent) as tmp:
        folder = Path(tmp)/"snapshot"
        folder.mkdir(mode=0o700)
        for name, data in files.items():
            replace(folder/name, data, 0o600, os.getegid())
        os.rename(folder, destination)
    print(f"Gateway policy backup: {destination}")


def check_installer(folder):
    """Only execute the installed, root-controlled release, never a path from config.txt."""
    root = Path(folder)
    if not root.is_absolute() or root.resolve(strict=True) != root:
        raise ValueError("Invalid installed release path")
    for path in [*root.parents, root, root/"jmsctl.sh", root/"static.env", root/"scripts",
                 root/"compose", *(root/"scripts").rglob("*.sh"), *(root/"scripts").rglob("*.py"),
                 *(p for p in (root/"scripts").rglob("*") if p.is_dir() or p.is_symlink()),
                 *(root/"compose").glob("*.yml")]:
        info = path.lstat()
        if not (stat.S_ISREG(info.st_mode) or stat.S_ISDIR(info.st_mode)) or info.st_uid != 0:
            raise ValueError(f"Untrusted previous installer path: {path}")
        if info.st_mode & 0o002 or (info.st_gid != 0 and info.st_mode & 0o020):
            raise ValueError(f"Writable previous installer path: {path}")


def restore_policy(volume, source):
    active = gateway_dir(volume)/"config"
    source = Path(source)
    if not active.is_absolute() or active.parent.is_symlink() or active.is_symlink() or source.is_symlink():
        raise ValueError("Invalid policy restore path")
    for name in ("gateway.toml", "gateway.toml.installer-defaults"):
        if (source/name).exists():
            replace(active/name, read_regular(source/name, 4 * 1024 * 1024), 0o640, SERVICE_ID)
        elif (active/name).exists():
            (active/name).unlink()


def publish_verification_files(data, public, gid=SERVICE_ID):
    # Mount only these three trees and verification files. Existing installations
    # may have a root-only Core data directory, which must remain root-only.
    directory(public, 0o750, 0, gid)
    for name in ("media", "static", ".well-known"):
        ensure_tree(data, name)
        ensure_tree(public, name)
    kept = set()
    for source in data.glob("WW_verify_*.txt"):
        if re.fullmatch(r"WW_verify_[A-Za-z0-9_-]+\.txt", source.name):
            replace(public/source.name, read_regular(source, 65536), 0o640, gid)
            kept.add(source.name)
    for path in public.glob("WW_verify_*.txt"):
        if path.name not in kept:
            path.unlink()


def probe_startup(args, service):
    # Stopped/HA nodes must not publish host ports or join an existing network.
    # Exercise the packaged entrypoint and readiness command in disposable mounts.
    args = args.copy()
    args[args.index("--user") + 1] = service["user"]
    args += ["--cap-add", "SETUID", "--cap-add", "SETGID", "--sysctl", "net.ipv4.ip_unprivileged_port_start=0",
             "--tmpfs", "/run/jumpgate-bootstrap:rw,uid=0,gid=0,mode=0700"]
    for path in ("/run/jumpgate", "/run/jumpwaf-sso", "/var/lib/jumpgate"):
        args += ["--tmpfs", f"{path}:rw,nosuid,nodev,uid=65534,gid=65534,mode=0700"]
    check = service["healthcheck"]["test"]
    if check[0] != "CMD":
        raise ValueError("Expected a gateway readiness command")
    run_probe(args, service, check[1:])


def run_probe(args, service, check):
    cid = subprocess.check_output([*args, "-d", service["image"], *service["command"]], text=True).strip()
    try:
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            if subprocess.run(["docker", "exec", cid, *check], stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, timeout=6).returncode == 0:
                return
            if subprocess.check_output(["docker", "inspect", "-f", "{{.State.Running}}", cid]).strip() != b"true":
                break
            time.sleep(1)
        raise ValueError("Gateway runtime probe failed")
    finally:
        subprocess.run(["docker", "rm", "-f", cid], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def check_nginx(args, service, config, stage, https, cert, key, jdmc, mode):
    """Test the native entrypoint with a private copy of the site certificate."""
    env = service["environment"]
    if not re.fullmatch(r"[A-Za-z0-9.*_:,\[\] -]*", env.get("SERVER_NAME", "")):
        raise ValueError("invalid NGINX SERVER_NAME")
    if not re.fullmatch(r"\d+[kKmMgG]?", env["CLIENT_MAX_BODY_SIZE"]):
        raise ValueError("invalid NGINX CLIENT_MAX_BODY_SIZE")
    if https not in ("", "0"):
        port = https.rsplit(":", 1)[-1]
        if not port.isdigit() or not 1 <= int(port) <= 65535:
            raise ValueError("invalid NGINX HTTPS_PORT")
        pair = certificate_files(config/"nginx/cert", cert, key)
        if not pair:
            raise ValueError("NGINX requires a site-specific TLS certificate and key")
        for name, src in zip((cert or "server.crt", key or "server.key"), pair):
            if not re.fullmatch(r"[A-Za-z0-9_./-]+", name):
                raise ValueError("invalid NGINX certificate filename")
            copy = stage/"cert"/name
            copy.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            replace(copy, src.read_bytes(), 0o600, 0)
        args += ["-v", f"{stage}/cert:/etc/nginx/cert:ro"]
    tls = stage/"tls"
    directory(tls, 0o700, 0, 0)
    jdmc_certificate(config, tls, jdmc)
    args += ["-v", f"{tls}:/run/jms-tls:ro", "--add-host", "host.docker.internal:127.0.0.1"]
    if mode == "--probe":
        return run_probe(args, service, ["check", "http://localhost:51980/web/health/"])
    # nginx -T could print certificate locations and secrets. Render the port
    # plan only, after checking the complete configuration.
    subprocess.run([*args, service["image"], "nginx", "-t"], check=True, stdout=subprocess.DEVNULL)
    if mode == "--render":
        print(env["JMS_NGINX_STREAMS"])


def check_migration(volume, config, image, https, cert, key, jdmc, server_names, mode):
    # Use the exact Compose environment of Web, without other services' secrets.
    # Never mount a live writable volume, socket, or any Core data in a preflight.
    installer = Path(__file__).resolve().parent.parent
    nginx = os.getenv("JMS_WEB_ENGINE") == "nginx"
    if not nginx:
        os.environ["JMS_GATEWAY_DIR"] = gateway_dir(volume).name
    web = "web" if nginx else "web.jumpgate"
    compose = ["docker", "compose", "--env-file", str(config/"config.txt"),
               "-f", str(installer/"compose/network.yml"), "-f", str(installer/f"compose/{web}.yml")]
    if https and https != "0":
        compose.extend(["-f", str(installer/f"compose/{web}.https.yml")])
    if os.getenv("HTTP_PORT") not in (None, "", "0"):
        compose.extend(["-f", str(installer/"compose/web.http.yml")])
    if nginx:
        compose.extend(["-f", str(installer/"compose/web.nginx.yml")])
    overlay = os.environ.get("JUMPGATE_STREAM_OVERLAY")
    if overlay:
        compose.extend(["-f", overlay])
    # Only Web is part of this probe. Receiver overrides deliberately omit
    # their image and secrets. The complete model is checked by Compose.
    service = json.loads(subprocess.check_output(
        [*compose, "config", "--no-consistency", "--no-env-resolution", "--format", "json"]))["services"]["web"]
    if service["image"] != image:
        raise ValueError("Compose gateway image differs from the selected image")
    env = service["environment"]
    if nginx:
        # compose config re-escapes literal dollars for a second Compose
        # invocation. docker run consumes the value directly.
        env["JMS_NGINX_STREAMS"] = env["JMS_NGINX_STREAMS"].replace("$$", "$")
    if env.get("JUMPGATE_SSO_ORIGIN") and https in ("", "0") and env.get("USE_LB") != "0":
        raise ValueError("console SSO needs HTTPS or a trusted TLS-terminating load balancer")
    if env.get("USE_LB") == "0" and not env.get("JUMPGATE_TRUSTED_PROXIES", "").strip():
        raise ValueError("set JUMPGATE_TRUSTED_PROXIES before enabling forwarded addresses")
    with tempfile.TemporaryDirectory(prefix="jms-gateway-") as tmp:
        stage = Path(tmp)
        args = ["docker", "run", "--rm", "--pull", "never", "--network", "none",
                "--security-opt", "no-new-privileges"]
        for host in ("core", "koko", "razor", "koko-jumpwaf", "razor-jumpwaf", "xrdp"):
            args.extend(["--add-host", f"{host}:127.0.0.1"])
        for name, value in env.items():
            if value is not None:
                args.extend(["-e", f"{name}={value}"])
        if nginx:
            return check_nginx(args, service, config, stage, https, cert, key, jdmc, mode)
        conf = stage/"config"
        tls = stage/"tls"
        directory(conf, 0o700, SERVICE_ID, SERVICE_ID)
        directory(tls, 0o750, 0, SERVICE_ID)
        active = gateway_dir(volume)/"config"
        if active.is_symlink() or active.parent.is_symlink():
            raise ValueError("unexpected symlink in JumpGate configuration path")
        for name in ("gateway.toml", "gateway.toml.installer-defaults"):
            path = active/name
            if path.is_symlink() or path.exists():
                replace(conf/name, read_regular(path, 4 * 1024 * 1024), 0o640, SERVICE_ID)
        if https and https != "0":
            tls_pair(tls, config/"nginx/cert", cert, key, server_names)
        jdmc_certificate(config, tls, jdmc)
        args += ["--read-only", "--cap-drop", "ALL", "--user", "65534:65534",
                "--tmpfs", "/tmp:rw,nosuid,nodev,mode=1777", "-v", f"{conf}:/etc/jumpgate/config",
                "-v", f"{tls}:/var/lib/jumpgate/tls:ro",
                "--tmpfs", "/var/log/jumpgate:rw,nosuid,nodev,uid=65534,gid=65534,mode=0700",
                "--tmpfs", "/opt/jumpserver/data:rw,nosuid,nodev,uid=65534,gid=65534,mode=0700"]
        if mode == "--probe":
            return probe_startup(args, service)
        result = subprocess.run([*args, image, "render" if mode == "--render" else "check-migration"])
        if result.returncode:
            candidate = conf/"gateway.toml.installer-candidate"
            if candidate.is_file():
                # Emit no generated secrets. The candidate is only the clean
                # template and is never installed without an explicit merge.
                print("Review the new template with ./jmsctl.sh gateway render. "
                      "Merge into gateway.toml and update its .installer-defaults baseline.", file=sys.stderr)
            raise ValueError("the candidate gateway rejected the migration")


def main(volume, config, image, https, cert, key, jdmc, server_names, mode="--prepare"):
    volume, config = Path(volume), Path(config)
    if not volume.is_absolute() or not config.is_absolute():
        raise ValueError("VOLUME_DIR and CONFIG_DIR must be absolute paths")
    if mode in ("--check", "--render", "--probe"):
        return check_migration(volume, config, image, https, cert, key, jdmc, server_names, mode)
    if not volume.is_dir():
        raise ValueError("VOLUME_DIR must be an existing directory")
    # JDMC enumerates its existing web log tree. Only the new subdirectory
    # belongs to the gateway service; legacy files can have different owners.
    log_root = ensure_tree(volume, "nginx", "data", "logs")
    if os.getenv("JMS_WEB_ENGINE") == "nginx":
        # No gateway policy, key handoff, admin or issuer socket in this mode.
        # The version-matched CE image runs nginx workers as gid 101.
        base = log_root.parent
        data = ensure_tree(volume, "core", "data")
        publish_verification_files(data, base/"public", 101)
        ensure_tree(config, "nginx", "cert")
        tls = ensure_tree(base, "tls")
        jdmc_certificate(config, tls, jdmc)
        return publish_versions(data, base, image)
    base = gateway_dir(volume)
    directory(log_root/base.name, 0o700, SERVICE_ID, SERVICE_ID)
    directory(base, 0o750, os.geteuid(), SERVICE_ID)
    directory(base/"bootstrap", 0o700, 0, 0)
    data = ensure_tree(volume, "core", "data")
    publish_verification_files(data, base/"public")
    for name in ("config", "run", "state", "sso"):
        directory(base/name, 0o700, SERVICE_ID, SERVICE_ID)
    tls = base/"tls"
    directory(tls, 0o750, os.geteuid(), SERVICE_ID)
    nginx = config/"nginx"
    for source in ("cert", "gm_certs"):
        ensure_tree(config, "nginx", source)
    lock_fd = os.open(tls/".jdmc.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(lock_fd, "rb+") as lock:
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        if https and https != "0":
            tls_pair(tls, nginx/"cert", cert, key, server_names)
        jdmc_certificate(config, tls, jdmc)

    publish_versions(data, base, image)


def publish_versions(data, base, image):
    # Core reads the desktop client versions from its original volume.
    image_id = subprocess.check_output(["docker", "image", "inspect", "-f", "{{.Id}}", image]).strip()
    manifest = data/"version.txt"
    stamp = base/"versions.image"
    if manifest.is_file() and stamp.is_file() and stamp.read_bytes() == image_id:
        return
    result = subprocess.check_output(["docker", "run", "--rm", "--network", "none", "--read-only",
                                      "--entrypoint", "/bin/sh", image, "-ec",
                                      'if test -f /opt/download/versions.txt; then cat /opt/download/versions.txt; '
                                      'if test -f /opt/download/client-version.txt; then cat /opt/download/client-version.txt; fi; fi'])
    if result:
        replace(manifest, result, 0o644, os.getegid())
    replace(stamp, image_id, 0o600, os.getegid())


if __name__ == "__main__":
    try:
        if sys.argv[1] == "--backup":
            backup_policy(*sys.argv[2:])
            sys.exit(0)
        if sys.argv[1] == "--check-installer":
            check_installer(*sys.argv[2:])
            sys.exit(0)
        if sys.argv[1] == "--restore-policy":
            restore_policy(*sys.argv[2:])
            sys.exit(0)
        if sys.argv[1] not in ("--check", "--render", "--prepare", "--probe"):
            sys.exit("expected --check or --prepare")
        main(*sys.argv[2:], mode=sys.argv[1])
    except (OSError, ValueError, subprocess.SubprocessError, KeyError) as exc:
        sys.exit(f"JumpGate preparation failed: {exc}")
