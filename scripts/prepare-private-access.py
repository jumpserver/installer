#!/usr/bin/env python3
"""Create or verify a single-node private access deployment, without publishing a port."""
import argparse
import ipaddress
import json
import os
import re
import runpy
import stat
import subprocess
import sys
import tempfile
from pathlib import Path
from uuid import UUID

SCRIPTS = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS))
WEB = runpy.run_path(str(SCRIPTS / "jumpgate-prepare.py"))
AUTH = runpy.run_path(str(SCRIPTS / "render-private-access-edge.py"))
HEALTH = runpy.run_path(str(SCRIPTS / "private-access-health.py"))
LIMIT = 256 * 1024
RUN_ISOLATED = ["docker", "run", "--rm", "--pull", "never", "--network", "none", "--read-only",
                "--cap-drop", "ALL", "--security-opt", "no-new-privileges", "--user", "65534:65534"]
GID = WEB["SERVICE_ID"]
HOST = Path("/etc/jumpserver/private-access")
STATUS = Path("/run/jumpwaf-vpn")


def require(ok, message):
    if not ok:
        raise ValueError(message)


def private_text(path):
    info = path.lstat()
    require(info.st_uid == 0 and not info.st_mode & 0o077, f"expected root-only credentials at {path}")
    return WEB["read_regular"](path, 8192).decode("ascii").strip()


def gateway_settings(path):
    settings = {}
    allowed = {"PEER_POOL", "SERVICE_VIP", "UDP_PORT", "BUSINESS_CONTAINER", "CORE_CONTAINER"}
    for line in private_text(path).splitlines():
        if not line or line.startswith("#"):
            continue
        key, _, value = line.partition("=")
        require(key in allowed and key not in settings and value, "unexpected or duplicate gateway.env setting")
        settings[key] = value
    require(settings.keys() == allowed and settings["BUSINESS_CONTAINER"] == "jms_web"
            and settings["CORE_CONTAINER"] == "jms_core", "expected local jms_core and jms_web containers")
    return settings


def validate_network(gateway, endpoint, trusted_proxies="", expected_vip=None):
    net = ipaddress.IPv4Network(gateway["PEER_POOL"])
    vip = ipaddress.IPv4Address(gateway["SERVICE_VIP"])
    private = ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")
    require(str(net) == gateway["PEER_POOL"] and 24 <= net.prefixlen <= 30
            and any(net.subnet_of(ipaddress.IPv4Network(n)) for n in private)
            and vip in net and vip not in (net.network_address, net.broadcast_address),
            "expected a canonical private /24 through /30 and a usable VIP in that pool")
    host, port = endpoint.rsplit(":", 1)
    require(expected_vip is None or str(vip) == expected_vip, "private access VIP differs from the gateway")
    for cidr in trusted_proxies.replace(",", " ").split():
        proxy = ipaddress.ip_network(cidr)
        if proxy.version == 4:
            require(not net.overlaps(proxy), "the client pool overlaps a trusted proxy network")
    addr = ipaddress.IPv4Address(host)
    require(port == gateway["UDP_PORT"] and 1 <= int(port) <= 65535 and str(int(port)) == port
            and 0 < addr.packed[0] < 224 and not addr.is_loopback and not addr.is_link_local and addr not in net,
            "expected an external IPv4 endpoint with the gateway UDP port")
    return net, vip


def tls_pair(directory, host):
    cert = (directory / "server.crt").resolve(strict=True)
    key = (directory / "server.key").resolve(strict=True)
    require(cert.parent.is_relative_to(directory) and key.parent.is_relative_to(directory), "unexpected TLS path")
    import ssl
    ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(cert, key)
    check = "-verify_ip" if re.fullmatch(r"[0-9.]+", host) else "-verify_hostname"
    # Check identity, time validity, server usage and the matching key before any
    # changes. Clients remain responsible for validating the real chain of trust.
    result = subprocess.run(["openssl", "verify", "-trusted", str(cert), "-partial_chain",
                             "-purpose", "sslserver", check, host, str(cert)], capture_output=True, check=False)
    require(result.returncode == 0, f"expected a valid HTTPS certificate for {host}")
    return WEB["read_regular"](cert.resolve(), LIMIT), WEB["read_regular"](key.resolve(), LIMIT)


def encode(data):
    return (json.dumps(data, indent=2, sort_keys=True) + "\n").encode("utf-8")


def has_guide(image):
    # Older EE images have neither the guide nor a private-capable package.
    label = '{{if .Config.Labels}}{{index .Config.Labels "org.jumpserver.private-access.guide"}}{{end}}'
    return subprocess.check_output(["docker", "image", "inspect", "-f", label, image], text=True).strip() == "1"


def requested_network(args):
    if args.pool is None and args.udp_port is None:
        return None
    require(not args.check and not args.refresh_auth and args.pool and args.vip and args.udp_port,
            "provide a pool, service IP and UDP port together during setup")
    gateway = gateway_settings(HOST / "gateway.env")
    gateway.update(PEER_POOL=args.pool, SERVICE_VIP=args.vip, UDP_PORT=args.udp_port)
    validate_network(gateway, args.endpoint, args.trusted_proxies, args.vip)
    return gateway


def network_config(content, network):
    # Keep the deployment's comments and container assignments unchanged.
    lines = []
    for line in content.splitlines():
        key = line.partition("=")[0]
        if key in {"PEER_POOL", "SERVICE_VIP", "UDP_PORT"}:
            line = f"{key}={network[key]}"
        lines.append(line)
    return ("\n".join(lines) + "\n").encode("ascii")


def documents(args, network=None):
    root = args.config / "private-access"
    gateway = network or gateway_settings(HOST / "gateway.env")
    net, vip = validate_network(gateway, args.endpoint, args.trusted_proxies, args.vip)
    for subnet in args.subnet:
        if subnet:
            require(not net.overlaps(ipaddress.ip_network(subnet)), "the client pool overlaps a Docker network")
    require(30 <= args.seconds <= 300, "expected a 30-300 second lease")
    service = f"https://{vip}"
    auth = AUTH["render"](args.host, guide=has_guide(args.image)).encode("utf-8")
    token = private_text(HOST / "snapshot.token")
    require(re.fullmatch(r"[A-Za-z0-9_-]{32,256}", token), "invalid gateway credential")
    key = private_text(HOST / "wireguard.key")
    pub = subprocess.check_output(["wg", "pubkey"], input=key+"\n", text=True, stderr=subprocess.DEVNULL).strip()
    tls = WEB["gateway_dir"](args.volume) / "tls"
    public_cert, public_key = tls_pair(tls, args.host)
    tls_pair(tls, str(vip))
    core = {
        "group_id": str(UUID(args.group)), "server_public_key": pub, "endpoint": args.endpoint,
        "client_network": str(net), "service_ip": str(vip), "service_url": service,
        "gateway_token": token, "lease_seconds": args.seconds,
    }
    client = {
        "auth_origin": f"https://{args.host}", "service_origin": service, "endpoint": args.endpoint,
        "server_public_key": pub, "vip": str(vip), "client_pool": str(net),
    }
    return {
        "core.json": (encode(core), 0o600, 0),
        "client.json": (encode(client), 0o600, 0),
        "auth.toml": (auth, 0o640, GID),
        "tls/server.crt": (public_cert, 0o640, GID),
        "tls/server.key": (public_key, 0o640, GID),
    }


CHECK_GUIDE = """
for file in guide/index.html download/manifest.json download/guide.js download/guide.css \
            download/languages.js download/mark.svg download/network.svg; do
    test -r "$file" && test -s "$file" || exit 1
done
test -d download/client
while [ "$#" -gt 0 ]; do
    file="download/client/$1"
    if [ ! -f "$file" ] || [ ! -r "$file" ] || [ -L "$file" ] ||
       [ "$(stat -c %s "$file")" != "$2" ]; then
        echo "Missing or invalid private access package: $file" >&2
        exit 1
    fi
    shift 2
done
"""


def guide_arguments(image):
    # Read only the bounded index, without mounting any host files. Do not
    # copy potentially large packages out of the target image.
    data = subprocess.check_output([*RUN_ISOLATED, "--entrypoint", "/bin/sh", image, "-ec", """
        cd /opt/private-access/download
        test -f manifest.json
        test ! -L manifest.json
        test "$(stat -c %s manifest.json)" -le "$1"
        cat manifest.json
    """, "read-manifest", str(LIMIT)])
    require(len(data) <= LIMIT, "oversized private access download manifest")
    clients = HEALTH["guide_packages"](json.loads(data))
    return [arg for client in clients for arg in (client["file"], str(client["bytes"]))]


def verify_auth(image, files):
    # Give this container only the public listener's configuration and certificate.
    with tempfile.TemporaryDirectory(prefix="jms-auth-") as path:
        stage = Path(path)
        WEB["directory"](stage / "tls", 0o750, 0, GID)
        for name in ("auth.toml", "tls/server.crt", "tls/server.key"):
            WEB["replace"](stage / name, *files[name])
        command = ["/usr/local/bin/jumpgate", image, "check", "/auth.toml"]
        if b'id = "private-access-guide"' in files["auth.toml"][0]:
            # A label alone is insufficient. Check the artifacts as the runtime user.
            command = ["/bin/sh", image, "-ec",
                       "cd /opt/private-access\n" + CHECK_GUIDE + "exec /usr/local/bin/jumpgate check /auth.toml",
                       "check-packages", *guide_arguments(image)]
        subprocess.run([*RUN_ISOLATED,
                        "--add-host", "core:127.0.0.1", "--tmpfs", "/auth-static", "-e",
                        "JUMPGATE_STATIC_ROOTS=" + AUTH["STATIC_ROOTS"],
                        "-v", f"{stage}/auth.toml:/auth.toml:ro", "-v", f"{stage}/tls:/tls:ro",
                        "--entrypoint", *command], check=True)


def validate_installed(dest, files, host):
    """Validate all managed files and report whether the listener needs migration."""
    refresh = False
    for directory in (dest, dest / "tls"):
        require(directory.is_dir() and not directory.is_symlink(), "invalid private access directory")
    for name, (data, mode, gid) in files.items():
        path = dest / name
        info = path.lstat()
        require(info.st_uid == 0 and info.st_gid == gid and stat.S_IMODE(info.st_mode) == mode,
                f"unexpected private access ownership or permissions on {name}")
        current = WEB["read_regular"](path, LIMIT)
        # Accept only byte-for-byte installer-generated forms. An operator's
        # custom route or a change of host must still fail preflight.
        if name == "auth.toml" and current != data:
            require(current in AUTH["generated_configs"](host),
                    "inconsistent private access file auth.toml")
            refresh = True
        else:
            require(current == data, f"inconsistent private access file {name}, run jmsctl.sh private-access setup")
    return refresh


def prepare(args):
    require(os.geteuid() == 0, "private access preparation requires root")
    require(STATUS.is_dir() and not STATUS.is_symlink(), "install the host service and status directory first")
    network = requested_network(args)
    files = documents(args, network)
    base = WEB["gateway_dir"](args.volume)
    dest = base / "private-access"
    marker = args.config / "private-access/active"
    require(base.is_dir() and not base.is_symlink(), "install the enterprise Web gateway first")
    if args.check or args.refresh_auth:
        require(marker.is_file() and not marker.is_symlink(), "run jmsctl.sh private-access setup first")
        refresh = validate_installed(dest, files, args.host)
        if refresh and not (args.refresh_auth or args.check == "upgrade"):
            raise ValueError("auth.toml does not match the Web image. Restore the matching configuration "
                             "from backup or complete the release upgrade with jmsctl.sh upgrade.")
    verify_auth(args.image, files)
    if args.refresh_auth:
        if refresh:
            WEB["replace"](dest / "auth.toml", *files["auth.toml"])
    elif not args.check:
        marker.parent.mkdir(mode=0o700, exist_ok=True)
        WEB["directory"](dest, 0o700, 0, 0)
        WEB["directory"](dest / "tls", 0o750, 0, GID)
        for name, values in files.items():
            WEB["replace"](dest / name, *values)
        WEB["replace"](marker, b"private-access-v1\n", 0o600, 0)
        if network:
            path = HOST / "gateway.env"
            WEB["replace"](path, network_config(private_text(path), network), 0o600, 0)
        print("Staged private access files. Validate the full gateway before starting services.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--check", dest="check", action="store_const", const="installed")
    action.add_argument("--check-upgrade", dest="check", action="store_const", const="upgrade",
                        help="verify a planned upgrade without replacing generated auth routes")
    action.add_argument("--refresh-auth", action="store_true")
    parser.add_argument("--config", type=Path, required=True)
    parser.add_argument("--volume", type=Path, required=True)
    for field in ("image", "host", "endpoint", "group"):
        parser.add_argument("--" + field, required=True)
    parser.add_argument("--subnet", action="append", default=[])
    parser.add_argument("--trusted-proxies", default="")
    parser.add_argument("--vip")
    parser.add_argument("--pool")
    parser.add_argument("--udp-port")
    parser.add_argument("--seconds", type=int, default=120)
    prepare(parser.parse_args())


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.SubprocessError) as error:
        sys.exit(f"Private access preparation failed: {error}")
