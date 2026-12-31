#!/usr/bin/env python3
"""Enforce short-lived WireGuard leases on a dedicated JumpGate business ingress."""
import argparse
import base64
import contextlib
import concurrent.futures
import datetime
import fcntl
import ipaddress
import json
import math
import os
import signal
import stat
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request
import uuid
from dataclasses import dataclass

IFACE = "jms-pa0"
TABLE = "jms_private_access"
OWNER = "jumpserver-private-access-v1"
POLL_SECONDS = 2
GUARD_SECONDS = 8
MAX_PEERS = 254
MAX_BODY = 256 * 1024
SNAPSHOT_PATH = "/api/v1/authentication/private-access/peers/"
STATUS_DIR = "/run/jumpwaf-vpn"
STATUS_NAME = "status.json"
CONSOLE_GID = 65534


def run(*args, stdin=None, check=True):
    return subprocess.run(args, input=stdin, text=True, stdin=None if stdin is not None else subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=check, timeout=5)


def log(event, **fields):
    print(json.dumps({"event": event, **fields}, separators=(",", ":")), flush=True)


def is_key(value):
    try:
        raw = base64.b64decode(value, validate=True)
        return len(raw) == 32 and any(raw) and base64.b64encode(raw).decode() == value
    except (TypeError, ValueError):
        return False


@dataclass(frozen=True)
class Peer:
    address: str
    key: str
    lease: str
    expiry: float

    @property
    def identity(self):
        return self.key, self.lease


def parse_snapshot(data, net, vip, now):
    rows = data["peers"]
    if not isinstance(rows, list) or len(rows) > MAX_PEERS:
        raise ValueError("invalid peer count")
    peers, keys, leases = {}, set(), set()
    for row in rows:
        addr = ipaddress.IPv4Interface(row["address"])
        key = row["public_key"]
        lease = str(uuid.UUID(row["lease_id"]))
        if (addr.network.prefixlen != 32 or addr.ip not in net or
                addr.ip in (net.network_address, net.broadcast_address, vip) or not is_key(key)):
            raise ValueError("invalid peer address or key")
        if str(addr.ip) in peers or key in keys or lease in leases:
            raise ValueError("duplicate peer identity")
        expiry = datetime.datetime.fromisoformat(row["expires_at"].replace("Z", "+00:00"))
        if expiry.tzinfo is None:
            raise ValueError("lease expiry requires time zone")
        keys.add(key)
        leases.add(lease)
        peers[str(addr.ip)] = Peer(str(addr.ip), key, lease, expiry.timestamp())
    return {addr: peer for addr, peer in peers.items() if peer.expiry - now >= 1}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise ValueError("snapshot endpoint redirected")


def snapshot_url(origin):
    p = urllib.parse.urlsplit(origin)
    if p.path not in ("", "/") or not p.hostname or p.username is not None or p.password is not None or p.query or p.fragment:
        raise ValueError("expected a Core origin without path, query or credentials")
    if p.scheme != "https":
        if p.scheme != "http":
            raise ValueError("unsupported Core scheme")
        ip = ipaddress.ip_address(p.hostname)
        networks = ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8", "::1/128")
        if not any(ip in ipaddress.ip_network(n) for n in networks):
            raise ValueError("cleartext Core origin must be a private or loopback IP")
    return origin.rstrip("/") + SNAPSHOT_PATH


def private_file(path):
    info = os.stat(path, follow_symlinks=False)
    if info.st_uid != 0 or info.st_mode & 0o077 or not stat.S_ISREG(info.st_mode):
        raise ValueError(f"{path} must be a root-owned private regular file")
    with open(path, encoding="ascii") as f:
        text = f.read(1025).strip()
    if not text or len(text) > 1024 or any(not 33 <= ord(c) <= 126 for c in text):
        raise ValueError(f"invalid credential file {path}")
    return text


def fetch(opener, url, token):
    req = urllib.request.Request(url, headers={"Authorization": "Bearer " + token,
                                               "Accept": "application/json", "Cache-Control": "no-store"})
    with opener.open(req, timeout=2) as response:
        if response.status != 200:
            raise ValueError("unexpected snapshot status")
        data = response.read(MAX_BODY + 1)
        if len(data) > MAX_BODY:
            raise ValueError("snapshot too large")
    return json.loads(data)


def fetch_local(container, token):
    # Pin this instance's network namespace. Recreating Core can change its
    # bridge IP, which could otherwise deliver the credential to a different
    # container. Run only the host's curl, without entering a container rootfs.
    fd = os.open(namespace_of(container), os.O_RDONLY)
    try:
        ns = f"/proc/{os.getpid()}/fd/{fd}"
        if os.path.samefile(ns, "/proc/self/ns/net"):
            raise ValueError("Core cannot share host networking")
        result = run("nsenter", "--net=" + ns, "--", "curl", "--disable", "--silent", "--fail",
                     "--noproxy", "*", "--max-time", "2", "--max-filesize", str(MAX_BODY),
                     "--header", "@-", "--write-out", "\n%{http_code}",
                     "http://127.0.0.1:8080" + SNAPSHOT_PATH,
                     stdin=f"Authorization: Bearer {token}\nAccept: application/json\nCache-Control: no-store\n")
    finally:
        os.close(fd)
    data, _, code = result.stdout.rpartition("\n")
    if code != "200" or len(data) > MAX_BODY:
        raise ValueError("unexpected local snapshot response")
    return json.loads(data)


# Keep the policy bounded even if a custom TCP stream happens to use a
# sensitive port. These are the service names and *internal* listeners used
# by jumpgate-streams.py. Host NAT mappings do not apply in the Web namespace.
SERVICE_PORTS = {
    "koko-ssh": 2222, "koko-web-proxy": 5001, "razor-rdp": 3389,
    "magnus-database": 5525, "nec-vnc": 15900, "xrdp": 3390,
}


def service_ports(streams, strict=False):
    if not isinstance(streams, dict):
        raise ValueError("expected JumpGate stream plan")
    result = {443}
    for name, route in streams.items():
        port = SERVICE_PORTS.get(name)
        if not port:
            if strict:
                raise ValueError(f"private-only mode cannot migrate custom stream {name}")
            continue
        if (route.get("protocol") != "tcp" or route.get("bind") not in
                (f"0.0.0.0:{port}", f"[::]:{port}") or route.get("proxy_protocol_receive")):
            raise ValueError(f"unsupported private listener for {name}")
        result.add(port)
    return tuple(sorted(result))


def container_ports(container):
    env = json.loads(run("docker", "inspect", "--type", "container", "-f",
                         "{{json .Config.Env}}", container).stdout)
    plans = [val.split("=", 1)[1] for val in env if val.startswith("JUMPGATE_STREAMS=")]
    if len(plans) != 1:
        raise ValueError("missing or ambiguous Web stream plan")
    return service_ports(json.loads(plans[0]))


def filter_rules(vip, replace, ports, net):
    allowed = ", ".join(map(str, ports))
    # Run before Docker's DNAT. Filter every packet, including established flows.
    prefix = f"delete table inet {TABLE}\n" if replace else ""
    return prefix + f'''table inet {TABLE} {{
      comment "{OWNER}"
      set live4 {{ type ipv4_addr; flags timeout; timeout {GUARD_SECONDS}s; }}
      chain ingress {{
        type filter hook prerouting priority -300; policy accept;
        iifname != "{IFACE}" ip daddr {vip} drop
        iifname != "{IFACE}" ip saddr {net} drop
        iifname "{IFACE}" ip saddr @live4 ip daddr {vip} tcp dport {{ {allowed} }} accept
        iifname "{IFACE}" drop
      }}
      chain forward {{
        type filter hook forward priority -300; policy accept;
        iifname "{IFACE}" drop
        oifname "{IFACE}" drop
      }}
      chain input {{
        type filter hook input priority -300; policy accept;
        iifname "{IFACE}" ip saddr @live4 ip daddr {vip} tcp dport {{ {allowed} }} accept
        iifname "{IFACE}" drop
      }}
      chain output {{
        type filter hook output priority -300; policy accept;
        oifname "{IFACE}" ip saddr {vip} tcp sport {{ {allowed} }} tcp flags & rst == rst accept
        oifname "{IFACE}" ip saddr {vip} ip daddr @live4 tcp sport {{ {allowed} }} accept
        oifname "{IFACE}" drop
      }}
    }}
'''


def live_elements(peers, now):
    commands = [f"flush set inet {TABLE} live4"]
    elements = []
    for peer in peers.values():
        seconds = min(GUARD_SECONDS, math.floor(peer.expiry - now))
        if seconds > 0:
            elements.append(f"{peer.address} timeout {seconds}s")
    if elements:
        commands.append(f"add element inet {TABLE} live4 {{ " + ", ".join(elements) + " }")
    return "\n".join(commands) + "\n"


def namespace_of(container):
    state = run("docker", "inspect", "--type", "container", "-f", "{{.State.Running}} {{.State.Pid}}", container)
    running, pid = state.stdout.strip().split()
    if running != "true" or not pid.isdecimal() or int(pid) < 2:
        raise RuntimeError("business container not running")
    return f"/proc/{pid}/ns/net"


class Gateway:
    def __init__(self, args, net, vip, netns, ports=(443,)):
        self.ports = ports
        self.args, self.net, self.vip, self.ns = args, net, vip, netns
        self.peers = {}
        self.table_owned = False
        self.link_owned = False
        self.fresh = False

    def cmd(self, *args, **kwargs):
        return run("nsenter", "--net=" + self.ns, "--", *args, **kwargs)

    def table_present(self):
        tables = json.loads(self.cmd("nft", "-j", "list", "tables").stdout)["nftables"]
        return any(row.get("table", {}).get("family") == "inet" and
                   row["table"]["name"] == TABLE for row in tables)

    def start(self):
        exists = self.table_present()
        if exists:
            desc = self.cmd("nft", "list", "table", "inet", TABLE).stdout
            if f'comment "{OWNER}"' not in desc:
                raise ValueError("nft table already in use")
        links = json.loads(self.cmd("ip", "-j", "link", "show").stdout)
        old = next((link for link in links if link["ifname"] == IFACE), None)
        if old and old.get("ifalias") != OWNER:
            raise ValueError("interface name already in use")
        routes = json.loads(self.cmd("ip", "-j", "-4", "route", "show", "table", "all").stdout)
        for row in routes:
            dst = row.get("dst", "default")
            if dst != "default" and row.get("dev") != IFACE and self.net.overlaps(ipaddress.IPv4Network(dst, strict=False)):
                raise ValueError("peer pool overlaps an existing business-container route")

        self.cmd("nft", "-f", "-", stdin=filter_rules(self.vip, exists, self.ports, self.net))
        self.table_owned = True
        if old:
            self.cmd("ip", "link", "del", "dev", IFACE)
        # The transmit socket belongs to the namespace where WireGuard is born.
        # Only its decrypted interface ever enters the business container.
        temp = "pa" + os.urandom(5).hex()
        run("ip", "link", "add", temp, "type", "wireguard")
        try:
            run("ip", "link", "set", "dev", temp, "alias", OWNER)
            run("ip", "link", "set", "dev", temp, "netns", self.ns, "name", IFACE)
        finally:
            run("ip", "link", "del", "dev", temp, check=False)
        self.link_owned = True
        self.cmd("ip", "-4", "address", "add", f"{self.vip}/{self.net.prefixlen}", "dev", IFACE)
        # Feed via a pipe. The Ubuntu wg profile restricts named key files.
        with open(self.args.key_file, encoding="ascii") as key:
            self.cmd("wg", "set", IFACE, "private-key", "/dev/stdin", "listen-port",
                     str(self.args.port), stdin=key.read(128))
        self.cmd("ip", "link", "set", "dev", IFACE, "mtu", "1380", "up")
        self.kill_sockets(str(self.net))
        self.fresh = True

    def kill_sockets(self, address):
        self.cmd("ss", "-Knt", "src", str(self.vip), "and", "dst", address)

    def reconcile(self, wanted):
        revoke = [old for ip, old in self.peers.items()
                  if ip not in wanted or old.identity != wanted[ip].identity]
        create = [peer for ip, peer in wanted.items()
                  if ip not in self.peers or peer.identity != self.peers[ip].identity]
        if revoke:
            # Quarantine reused addresses before the old key or socket can see a new flow.
            unchanged = {ip: old for ip, old in self.peers.items()
                         if ip in wanted and old.identity == wanted[ip].identity}
            self.cmd("nft", "-f", "-", stdin=live_elements(unchanged, time.time()))
            for old in revoke:
                self.kill_sockets(old.address)
                self.cmd("wg", "set", IFACE, "peer", old.key, "remove")
                log("lease_closed", lease_id=old.lease, address=old.address)
        for peer in create:
            self.cmd("wg", "set", IFACE, "peer", peer.key, "allowed-ips", peer.address + "/32")
            log("lease_opened", lease_id=peer.lease, address=peer.address)
        self.cmd("nft", "-f", "-", stdin=live_elements(wanted, time.time()))
        self.peers = wanted

    def close(self):
        # Removing the interface before filters avoids an unfiltered shutdown window.
        if self.link_owned:
            self.cmd("ip", "link", "del", "dev", IFACE)
        if self.fresh:
            self.kill_sockets(str(self.net))
        if self.table_owned:
            self.cmd("nft", "delete", "table", "inet", TABLE)


def numeric_peer_rows(output, columns):
    rows = {}
    for line in output.splitlines():
        key, *values = line.split()
        if (key in rows or len(values) != columns or not is_key(key) or
                not all(v.isascii() and v.isdecimal() for v in values)):
            raise ValueError("invalid WireGuard status")
        rows[key] = tuple(int(v) for v in values)
    return rows


def observe(gw, peers, synced):
    # Never request "dump": it includes interface private and peer preshared keys.
    if peers:
        handshake = numeric_peer_rows(gw.cmd("wg", "show", IFACE, "latest-handshakes").stdout, 1)
        transfer = numeric_peer_rows(gw.cmd("wg", "show", IFACE, "transfer").stdout, 2)
    now = time.time()
    rows = []
    for p in peers.values():
        if p.expiry <= now:
            continue
        # A reconcile may have removed this peer while the two reads were in progress.
        if p.key not in handshake or p.key not in transfer:
            raise ValueError("peer changed during observation")
        (last,) = handshake[p.key]
        rx, tx = transfer[p.key]
        rows.append({"address": p.address, "expires_at_ms": int(p.expiry * 1000),
                     "last_handshake_at_ms": last * 1000 if last else None,
                     "rx_bytes": rx, "tx_bytes": tx})
    return {"version": 1, "observed_at_ms": int(now * 1000), "interface": IFACE,
            "service_ip": str(gw.vip), "client_network": str(gw.net),
            "policy_synced": synced, "peers": rows}


def publish_status(directory, document):
    # Readers bind-mount the directory. rename gives them the complete old or new document.
    fd, tmp = tempfile.mkstemp(prefix=".status-", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="ascii") as f:
            json.dump(document, f, separators=(",", ":"), allow_nan=False)
            os.fchown(f.fileno(), -1, CONSOLE_GID)
            os.fchmod(f.fileno(), 0o640)
        os.replace(tmp, os.path.join(directory, STATUS_NAME))
    finally:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(tmp)


class Observer:
    """At most one best-effort sample; slow or broken telemetry never delays lease enforcement."""

    def __init__(self):
        self.pool = concurrent.futures.ThreadPoolExecutor(max_workers=1)
        self.pending = None
        self.error = False
        self.disabled = False

    def submit(self, gw, synced):
        if self.disabled:
            return
        if self.pending is not None:
            if not self.pending.done():
                return
            try:
                self.pending.result()
            except Exception as e:
                if not self.error:
                    log("observations_unavailable", error=type(e).__name__)
                self.error = True
            else:
                if self.error:
                    log("observations_recovered")
                self.error = False
        # reconcile replaces the mapping; Peer values are immutable.
        try:
            self.pending = self.pool.submit(self.sample, gw, gw.peers, synced)
        except RuntimeError:
            # Thread creation can fail under process limits; keep enforcing leases.
            self.disabled = True
            log("observations_unavailable", error="worker_unavailable")

    @staticmethod
    def sample(gw, peers, synced):
        publish_status(STATUS_DIR, observe(gw, peers, synced))

    def close(self):
        self.pool.shutdown(wait=True)
        with contextlib.suppress(FileNotFoundError):
            os.unlink(os.path.join(STATUS_DIR, STATUS_NAME))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--container", required=True)
    p.add_argument("--pool", required=True)
    p.add_argument("--vip", required=True)
    source = p.add_mutually_exclusive_group(required=True)
    source.add_argument("--core", help="explicit origin for a remote Core")
    source.add_argument("--core-container", help="local Core container with a private network namespace")
    p.add_argument("--port", type=int, default=443)
    p.add_argument("--key-file", required=True)
    p.add_argument("--token-file", required=True)
    p.add_argument("--publish-status", action="store_true",
                   help="publish redacted runtime VPN observations for the local console")
    args = p.parse_args()
    net, vip = ipaddress.IPv4Network(args.pool), ipaddress.IPv4Address(args.vip)
    private_nets = [ipaddress.IPv4Network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")]
    if (not any(net.subnet_of(n) for n in private_nets) or not 24 <= net.prefixlen <= 30 or
            vip not in net or vip in (net.network_address, net.broadcast_address) or not 1 <= args.port <= 65535):
        raise ValueError("invalid private access network or port")
    if not is_key(private_file(args.key_file)):
        raise ValueError("invalid server WireGuard key")
    url = snapshot_url(args.core) if args.core else None
    token = private_file(args.token_file)
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    with open("/run/jms-private-access/service.lock", "a") as lock, contextlib.ExitStack() as cleanup:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fd = os.open(namespace_of(args.container), os.O_RDONLY)
        cleanup.callback(os.close, fd)
        ns = f"/proc/{os.getpid()}/fd/{fd}"
        if os.path.samefile(ns, "/proc/self/ns/net"):
            raise ValueError("business container cannot share host networking")
        gw = Gateway(args, net, vip, ns, container_ports(args.container))
        observer = Observer() if args.publish_status else None
        if observer:
            cleanup.callback(observer.close)
        cleanup.callback(gw.close)
        gw.start()
        log("gateway_started", vip=str(vip), port=args.port, container=args.container)
        previous_error = None
        while os.path.samefile(ns, namespace_of(args.container)):
            try:
                data = fetch_local(args.core_container, token) if args.core_container else fetch(opener, url, token)
                wanted = parse_snapshot(data, net, vip, time.time())
            except (OSError, ValueError, KeyError, TypeError, AttributeError, RuntimeError, subprocess.SubprocessError) as e:
                wanted = {}
                error = type(e).__name__ + ":" + str(getattr(e, "code", ""))
                if error != previous_error:
                    log("snapshot_unavailable", error=error)
                previous_error = error
            else:
                if previous_error:
                    log("snapshot_recovered")
                previous_error = None
            gw.reconcile(wanted)
            if observer:
                observer.submit(gw, previous_error is None)
            time.sleep(POLL_SECONDS)
        raise RuntimeError("business container network namespace changed")


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as e:
        # Commands can include peer public keys. Private key and Bearer token contents are never arguments.
        print(e.stderr.strip() or f"command failed: {e.cmd[0]}", file=sys.stderr)
        sys.exit(1)
