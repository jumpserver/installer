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
            raise ValueError("JUMPWAF_JDMC_CERT must contain a public PEM certificate")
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


def backup_policy(volume, destination):
    """Snapshot the exact editable policy and comparison baseline, never the bootstrap password."""
    volume, destination = Path(volume), Path(destination)
    active = volume/"jumpwaf/config"
    if not volume.is_absolute() or active.parent.is_symlink() or active.is_symlink():
        raise ValueError("unexpected JumpWAF configuration path")
    files = {}
    for name in ("gateway.toml", "gateway.toml.installer-defaults"):
        try:
            files[name] = read_regular(active/name, 4 * 1024 * 1024)
        except FileNotFoundError:
            continue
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


def publish_verification_files(data, public, legacy=False):
    # Mount only these three trees and verification files. Existing installations
    # may have a root-only Core data directory, which must remain root-only.
    directory(public, 0o755 if legacy else 0o750, 0, SERVICE_ID)
    for name in ("media", "static", ".well-known"):
        ensure_tree(data, name)
        ensure_tree(public, name)
    kept = set()
    for source in data.glob("WW_verify_*.txt"):
        if re.fullmatch(r"WW_verify_[A-Za-z0-9_-]+\.txt", source.name):
            replace(public/source.name, read_regular(source, 65536), 0o644 if legacy else 0o640, SERVICE_ID)
            kept.add(source.name)
    for path in public.glob("WW_verify_*.txt"):
        if path.name not in kept:
            path.unlink()


def prepare_nginx_public(volume):
    volume = Path(volume)
    if not volume.is_absolute():
        raise ValueError("VOLUME_DIR must be an absolute path")
    data = ensure_tree(volume, "core", "data")
    version = data/"version.txt"
    if version.is_symlink() or (version.exists() and not version.is_file()):
        raise ValueError(f"invalid version file: {version}")
    if not version.exists():
        replace(version, b"", 0o644, 0)
    public = ensure_tree(volume, "nginx", "data")/"public"
    publish_verification_files(data, public, legacy=True)
    # Docker needs an existing mountpoint below the read-only parent.
    replace(public/"version.txt", b"", 0o644, 0)


def check_migration(volume, config, image, https, cert, key, jdmc, server_names, render=False):
    # Use the exact Compose environment of Web, without other services' secrets.
    # Never mount a live writable volume, socket, or any Core data in a preflight.
    installer = Path(__file__).resolve().parent.parent
    compose = ["docker", "compose", "--env-file", str(config/"config.txt"),
               "-f", str(installer/"compose/network.yml"), "-f", str(installer/"compose/web.jumpwaf.yml")]
    if https and https != "0":
        compose.extend(["-f", str(installer/"compose/web.jumpwaf.https.yml")])
    if os.getenv("HTTP_PORT") not in (None, "", "0"):
        compose.extend(["-f", str(installer/"compose/web.http.yml")])
    service = json.loads(subprocess.check_output([*compose, "config", "--format", "json"]))["services"]["web"]
    if service["image"] != image:
        raise ValueError("Compose gateway image differs from the selected image")
    env = service["environment"]
    if env.get("JUMPWAF_SSO_ORIGIN") and https in ("", "0") and env.get("USE_LB") != "0":
        raise ValueError("console SSO needs HTTPS or a trusted TLS-terminating load balancer")
    if env.get("USE_LB") == "0" and not env.get("JUMPWAF_TRUSTED_PROXIES", "").strip():
        raise ValueError("set JUMPWAF_TRUSTED_PROXIES before enabling forwarded addresses")
    with tempfile.TemporaryDirectory(prefix="jms-gateway-") as tmp:
        stage = Path(tmp)
        conf = stage/"config"
        tls = stage/"tls"
        directory(conf, 0o700, SERVICE_ID, SERVICE_ID)
        directory(tls, 0o750, 0, SERVICE_ID)
        active = volume/"jumpwaf/config"
        if active.is_symlink() or active.parent.is_symlink():
            raise ValueError("unexpected symlink in JumpWAF configuration path")
        for name in ("gateway.toml", "gateway.toml.installer-defaults"):
            path = active/name
            if path.is_symlink() or path.exists():
                replace(conf/name, read_regular(path, 4 * 1024 * 1024), 0o640, SERVICE_ID)
        if https and https != "0":
            tls_pair(tls, config/"nginx/cert", cert, key, server_names)
        jdmc_certificate(config, tls, jdmc)
        args = ["docker", "run", "--rm", "--pull", "never", "--network", "none", "--read-only",
                "--cap-drop", "ALL", "--user", "65534:65534", "--security-opt", "no-new-privileges",
                "--tmpfs", "/tmp:rw,nosuid,nodev,mode=1777", "-v", f"{conf}:/etc/jumpwaf/config",
                "-v", f"{tls}:/var/lib/jumpwaf/tls:ro",
                "--tmpfs", "/var/log/jumpwaf:rw,nosuid,nodev,uid=65534,gid=65534,mode=0700",
                "--tmpfs", "/opt/jumpserver/data:rw,nosuid,nodev,uid=65534,gid=65534,mode=0700"]
        for host in ("core", "koko", "razor"):
            args.extend(["--add-host", f"{host}:127.0.0.1"])
        for key, value in env.items():
            if value is not None:
                args.extend(["-e", f"{key}={value}"])
        result = subprocess.run([*args, image, "render" if render else "check-migration"])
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
    if mode in ("--check", "--render"):
        return check_migration(volume, config, image, https, cert, key, jdmc, server_names, mode == "--render")
    if not volume.is_dir():
        raise ValueError("VOLUME_DIR must be an existing directory")
    # JDMC enumerates its existing web log tree. Only the new subdirectory
    # belongs to the gateway service; legacy files can have different owners.
    log_root = ensure_tree(volume, "nginx", "data", "logs")
    directory(log_root/"jumpwaf", 0o700, SERVICE_ID, SERVICE_ID)
    base = volume/"jumpwaf"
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
        if sys.argv[1] == "--nginx-public":
            prepare_nginx_public(sys.argv[2])
            sys.exit(0)
        if sys.argv[1] not in ("--check", "--render", "--prepare"):
            sys.exit("expected --check or --prepare")
        main(*sys.argv[2:], mode=sys.argv[1])
    except (OSError, ValueError, subprocess.CalledProcessError, KeyError) as exc:
        sys.exit(f"JumpWAF preparation failed: {exc}")
