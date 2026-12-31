#!/usr/bin/env python3
"""Build the EE Compose overrides and gateway listeners from one port plan."""
import argparse
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

from gateway_certificates import site_filename
from gateway_storage import gateway_dir

# Container ports never follow the host port. Only the consolidated application
# images participate. Database, cache, executor and host-management ports do not.
SERVICES = {
    "koko": [
        ("KOKO_SSH_PORT", 2222, "koko-ssh", "SSH 与 SFTP"),
        ("KOKO_WEB_PROXY_PORT", 5001, "koko-web-proxy", "KoKo 网页代理"),
    ],
    "razor": [
        ("RAZOR_RDP_PORT", 3389, "razor-rdp", "RDP 远程桌面"),
        ("MAGNUS_PORT", 5525, "magnus-database", "数据库协议网关"),
        ("NEC_VNC_PORT", 15900, "nec-vnc", "VNC 远程桌面"),
    ],
    "xrdp": [("XRDP_PORT", 3390, "xrdp", "XRDP 远程桌面")],
}
RECEIVERS = {"koko": 3, "razor": 4}
RESERVED = {name for rows in SERVICES.values() for _, _, name, _ in rows}
EXTRA_FIELDS = {"protocol", "published_address", "endpoints", "display_name", "allow_cidrs",
                "deny_cidrs", "idle_timeout_ms", "max_sessions"}


def settings(path):
    keys = {k for rows in SERVICES.values() for k, *_ in rows}
    keys.update(("SSL_CERTIFICATE", "SSL_CERTIFICATE_KEY", "PRIVATE_ACCESS_MODE"))
    keys.update(("USE_LB", "JUMPGATE_TRUSTED_PROXIES", "HTTP_PORT", "HTTPS_PORT", "JUMPGATE_CONSOLE_PORT", "JUMPGATE_STREAM_SUBNET", "DOCKER_SUBNET",
                 "DOCKER_EXECUTOR_SUBNET", "USE_IPV6", "JUMPGATE_TCP_PROXY_STREAMS",
                 "JUMPGATE_TCP_TRUSTED_PROXIES"))
    # Preserve explicit empty values. A deleted trust list must stay deleted.
    aliases = {k: k.replace("JUMPGATE_", "JUMPWAF_", 1) for k in keys if k.startswith("JUMPGATE_")}
    keys.update(aliases.values())
    values = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        key, eq, value = line.lstrip().partition("=")
        if eq and key in keys:
            values[key] = value.strip()
    for key in keys:
        # Publication policy must match config.txt and the selected Compose overlay.
        if key != "PRIVATE_ACCESS_MODE" and key in os.environ:
            values[key] = os.environ[key]
    for current, legacy in aliases.items():
        if legacy in values:
            values.setdefault(current, values.pop(legacy))
    return values


def port(value):
    if not re.fullmatch(r"[1-9][0-9]{0,4}", value) or int(value) > 65535:
        raise ValueError(f"expected a fixed port in 1..65535, got {value!r}")
    return int(value)


def publication(value):
    host, sep, number = value.rpartition(":")
    if not sep:
        return None, port(number)
    if host.startswith("[") and host.endswith("]"):
        host = host[1:-1]
    elif ":" in host:
        raise ValueError("use [IPv6]:port for a published IPv6 socket")
    ip = ipaddress.ip_address(host)
    if "%" in host or getattr(ip, "ipv4_mapped", None) or ip.is_multicast:
        raise ValueError(f"invalid host address {host}")
    return ip, port(number)


def socket_address(host, number):
    return f"[{host}]:{number}" if ":" in str(host) else f"{host}:{number}"


def receiver_network(cfg):
    net = ipaddress.ip_network(cfg.get("JUMPGATE_STREAM_SUBNET") or "172.30.255.248/29")
    if net.version != 4 or net.prefixlen != 29 or not any(net.subnet_of(ipaddress.ip_network(cidr))
            for cidr in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")):
        raise ValueError("JUMPGATE_STREAM_SUBNET must be an unused private IPv4 /29")
    for key, default in (("DOCKER_SUBNET", "192.168.250.0/24"), ("DOCKER_EXECUTOR_SUBNET", "192.168.252.0/24")):
        if net.overlaps(ipaddress.ip_network(cfg.get(key) or default)):
            raise ValueError(f"JUMPGATE_STREAM_SUBNET overlaps {key}")
    return net


def network_name(net):
    # Keep the network ID stable. A second bridge with the same CIDR conflicts.
    return f"jumpwaf_stream_{int(net.network_address):08x}"


def check_network(net):
    ids = subprocess.check_output(["docker", "network", "ls", "-q"], text=True).split()
    project = os.getenv("COMPOSE_PROJECT_NAME", "jms")
    owned_bridge = None
    networks = json.loads(subprocess.check_output(["docker", "network", "inspect", *ids])) if ids else []
    for current in networks:
        labels = current.get("Labels") or {}
        pools = [ipaddress.ip_network(p["Subnet"], strict=False)
                 for p in current["IPAM"].get("Config") or [] if p.get("Subnet")]
        if (current["Name"] == f"{project}_{network_name(net)}" and
                labels.get("com.docker.compose.project") == project and
                labels.get("com.docker.compose.network") == network_name(net) and
                current["Internal"] and pools == [net]):
            owned_bridge = "br-" + current["Id"][:12]
            continue
        if current["Name"] == f"{project}_{network_name(net)}" or any(
                p.version == 4 and net.overlaps(p) for p in pools):
            raise ValueError(f"JUMPGATE_STREAM_SUBNET {net} conflicts with Docker network {current['Name']}")
    # Installing a new bridge must not take over the host's existing LAN.
    if shutil.which("ip"):
        routes = json.loads(subprocess.check_output(["ip", "-j", "-4", "route", "show", "scope", "link"]))
        for route in routes:
            dst = route.get("dst")
            if dst and dst != "default" and (not owned_bridge or route.get("dev") != owned_bridge):
                if net.overlaps(ipaddress.ip_network(dst, strict=False)):
                    raise ValueError(f"JUMPGATE_STREAM_SUBNET {net} conflicts with connected host route {dst}")


def trusted_ingress(cfg, streams):
    def parts(key):
        return cfg.get(key, "").replace(",", " ").split()
    names, peers = parts("JUMPGATE_TCP_PROXY_STREAMS"), parts("JUMPGATE_TCP_TRUSTED_PROXIES")
    if bool(names) != bool(peers):
        raise ValueError("set JUMPGATE_TCP_PROXY_STREAMS and JUMPGATE_TCP_TRUSTED_PROXIES together")
    networks = []
    for peer in peers:
        net = ipaddress.ip_network(peer)
        if net.prefixlen == 0 or (net.version == 6 and net.overlaps(ipaddress.ip_network("::ffff:0:0/96"))):
            raise ValueError("trusted TCP proxies require specific native CIDRs")
        networks.append(str(net))
    if len(networks) > 64:
        raise ValueError("at most 64 trusted TCP proxy CIDRs")
    for name in names:
        if name not in streams or streams[name]["protocol"] != "tcp":
            raise ValueError(f"unknown or unpublished TCP stream {name}")
        streams[name].update(proxy_protocol_receive="auto", proxy_protocol_trusted_cidrs=networks)


def validate_extra(name, spec):
    if name in RESERVED or not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", name):
        raise ValueError(f"invalid or reserved stream name {name!r}")
    if (not isinstance(spec, dict) or set(spec) - EXTRA_FIELDS or spec.get("protocol") not in ("tcp", "udp")
            or not isinstance(spec.get("published_address"), str) or ":" not in spec["published_address"]):
        raise ValueError(f"invalid {name} stream, specify protocol and an explicit IP:port")
    if "display_name" in spec:
        label = spec["display_name"]
        if (not isinstance(label, str) or not label.strip() or len(label.encode()) > 128
                or not label.isprintable()):
            raise ValueError(f"invalid display_name for {name}")
    targets = spec.get("endpoints")
    if not isinstance(targets, list) or not 1 <= len(targets) <= 64:
        raise ValueError(f"{name} needs 1..64 endpoints")
    for endpoint in targets:
        if not isinstance(endpoint, str) or len(endpoint) > 270:
            raise ValueError(f"invalid endpoint for {name}")
        host, _, number = endpoint.rpartition(":")
        port(number)
        if not re.fullmatch(r"[A-Za-z0-9_.-]+", host):
            publication(endpoint)  # bracketed IPv6
        if host.lower().rstrip(".") in ("localhost", "web", "jms_web") or not host.strip("."):
            raise ValueError("use the actual upstream service name")
        try:
            address = ipaddress.ip_address(host.strip("[]"))
        except ValueError:
            continue
        if address.is_loopback or address.is_unspecified or address.is_multicast:
            raise ValueError("use a routable upstream address")
    for field, maximum in (("max_sessions", 8192), ("idle_timeout_ms", 86400000)):
        if field in spec and (type(spec[field]) is not int or not 1 <= spec[field] <= maximum):
            raise ValueError(f"invalid {field} for {name}")
    for field in ("allow_cidrs", "deny_cidrs"):
        if not isinstance(spec.get(field, []), list) or len(spec.get(field, [])) > 256:
            raise ValueError(f"invalid {field} for {name}")
        for cidr in spec.get(field, []):
            if not isinstance(cidr, str):
                raise ValueError(f"invalid {field} for {name}")
            ipaddress.ip_network(cidr)


def nginx_streams(streams):
    """Render only typed, validated fields. No display text or operator snippets."""
    out = ["resolver 127.0.0.11 valid=10s ipv6=off;", "resolver_timeout 5s;"]
    for i, spec in enumerate(streams.values()):
        pool = f"jms_pool_{i}"
        bind = spec["bind"]
        listen = bind + (" ipv6only=off" if bind.startswith("[") else "")
        if spec["protocol"] == "udp":
            listen += " udp reuseport"
        out += [f"upstream {pool} {{", f"    zone {pool} 64k;"]
        for endpoint in spec["endpoints"]:
            host = endpoint.rsplit(":", 1)[0].strip("[]")
            try:
                ipaddress.ip_address(host)
                resolve = ""
            except ValueError:
                resolve = " resolve"
            out.append(f"    server {endpoint}{resolve};")
        out += ["}", f"limit_conn_zone $server_port zone=jms_limit_{i}:64k;"]
        peers = spec.get("proxy_protocol_trusted_cidrs", [])
        if peers:
            # set_real_ip_from alone would still admit untrusted clients.
            # Preserve both checks: actual TCP peer and a required v1/v2 address.
            listen += " proxy_protocol"
            out += [f"geo $realip_remote_addr $jms_trusted_{i} {{", "    default 0;"]
            out += [f"    {peer} 1;" for peer in peers]
            out += ["}", f'map "$jms_trusted_{i}:$proxy_protocol_addr" $jms_dest_{i} {{',
                    '    default "";', f"    ~^1:.+ {pool};", "}"]
            pool = f"$jms_dest_{i}"
        out += ["server {", f"    listen {listen};",
                f"    limit_conn jms_limit_{i} {spec.get('max_sessions', 512)};",
                "    proxy_connect_timeout 5s;", f"    proxy_timeout {spec.get('idle_timeout_ms', 60000)}ms;"]
        out += [f"    set_real_ip_from {peer};" for peer in peers]
        for action in ("deny", "allow"):
            for cidr in spec.get(action + "_cidrs", []):
                out.append(f"    {action} {ipaddress.ip_network(cidr)};")
        if spec.get("allow_cidrs"):
            out.append("    deny all;")
        if spec.get("proxy_protocol") == "v1":
            out.append("    proxy_protocol on;")
        out += [f"    proxy_pass {pool};", "}"]
    return "\n".join(out)


def nginx_real_ip(cfg):
    if cfg.get("USE_LB") != "0":
        return ""
    peers = cfg.get("JUMPGATE_TRUSTED_PROXIES", "").replace(",", " ").split()
    if not 1 <= len(peers) <= 64:
        raise ValueError("USE_LB=0 requires 1..64 explicit JUMPGATE_TRUSTED_PROXIES CIDRs")
    lines = ["real_ip_header X-Forwarded-For;", "real_ip_recursive on;"]
    for peer in peers:
        net = ipaddress.ip_network(peer)
        if not net.prefixlen or net.is_loopback:
            raise ValueError("trusted HTTP proxies must be specific non-loopback networks")
        lines.append(f"set_real_ip_from {net};")
    return "\n".join(lines)


def nginx_listeners(streams):
    def read(path):
        return subprocess.check_output(["docker", "exec", "jms_web", "cat", path], text=True)
    if read("/etc/nginx/stream.d/jms.conf") != nginx_streams(streams) + "\n":
        raise ValueError("NGINX stream rules differ from the current port plan")
    listeners = {}
    for proto in ("tcp", "udp"):
        for suffix in ("", "6"):
            selected = {n: s for n, s in streams.items() if s["protocol"] == proto
                        and s["bind"].startswith("[") == bool(suffix)}
            if not selected:
                continue
            rows = read("/proc/net/" + proto + suffix).splitlines()[1:]
            sockets = {int(row[1].split(":")[1], 16) for row in map(str.split, rows)
                       if row[3] == ("0A" if proto == "tcp" else "07") and not int(row[1].split(":")[0], 16)}
            for name, want in selected.items():
                if publication(want["bind"])[1] in sockets:
                    listeners[name] = dict(want, configured_endpoints=want["endpoints"])
    return listeners


def plan(cfg, enabled, extras, nginx=False, config_dir=None):
    streams, ports, receivers, occupied = {}, [], {}, {}
    lan = "::" if cfg.get("USE_IPV6") == "1" else "0.0.0.0"

    def mapping(proto, value, target):
        host, number = publication(value)
        for peer in occupied.setdefault((proto, number), []):
            if host is None or peer is None or host == peer or (
                    host.version == peer.version and (host.is_unspecified or peer.is_unspecified)):
                raise ValueError(f"conflicting host {proto} publications on port {number}")
        occupied[proto, number].append(host)
        entry = dict(target=target, published=str(number), protocol=proto)
        if host is not None:
            entry["host_ip"] = str(host)
        return host, entry, socket_address(host or lan, number)

    for key, number in (("HTTP_PORT", 80), ("HTTPS_PORT", 443)):
        if cfg.get(key) not in (None, "", "0"):
            mapping("tcp", cfg[key], number)
    lines = ["services:"]
    for service, rows in SERVICES.items():
        if service not in enabled:
            continue
        retained = []
        for key, number, name, display in rows:
            host, spec, published = mapping("tcp", cfg.get(key) or str(number), number)
            if host is not None and host.is_loopback:
                retained.append(spec)
                continue
            upstream = service
            if service in RECEIVERS:
                receivers[service] = RECEIVERS[service]
                # Keep the original private DNS name in existing policy baselines.
                upstream += "-jumpwaf"
            streams[name] = dict(protocol="tcp", display_name=display, bind=socket_address(lan, number),
                                 published_address=published, endpoints=[f"{upstream}:{number}"],
                                 refresh_dns=True, idle_timeout_ms=86400000)
            if service in RECEIVERS:
                streams[name]["proxy_protocol"] = "v1"
            ports.append(spec)
        if len(retained) == len(rows):
            continue
        lines += [f"  {service}:", "    ports: " + ("!override " + json.dumps(retained) if retained else "!reset []")]
        if service in receivers:
            net = receiver_network(cfg)
            lines += ["    environment:", f'      TRUSTED_PROXY_CIDRS: "{net[2]}/32"',
                      "    networks:", "      net: {}", f"      {network_name(net)}:",
                      f"        ipv4_address: {net[receivers[service]]}", f"        aliases: [{service}-jumpgate, {service}-jumpwaf]"]
    reserved_tcp = {80, 443, 39090, 51980, port(cfg.get("JUMPGATE_CONSOLE_PORT") or "39090")}
    reserved_tcp.update(row[1] for rows in SERVICES.values() for row in rows)
    for name, extra in sorted(extras.items()):
        validate_extra(name, extra)
        proto, addr = extra["protocol"], extra["published_address"]
        _, number = publication(addr)
        if proto == "tcp" and number in reserved_tcp:
            raise ValueError(f"reserved gateway TCP port {number}")
        _, spec, published = mapping(proto, addr, number)
        streams[name] = dict(extra, bind=socket_address(lan, number), published_address=published, refresh_dns=True)
        ports.append(spec)
    trusted_ingress(cfg, streams)
    payload = json.dumps(streams, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    if len(payload.encode()) > 65536 or "$" in payload or len(streams) > 64:
        raise ValueError("invalid or oversized stream plan")
    lines += ["  web:", "    environment:"]
    # Persist overrides in the EE overlay so JDMC recreations and engine
    # switches use the same names as preflight without rewriting config.txt.
    if config_dir is not None and cfg.get("HTTPS_PORT") not in (None, "", "0"):
        for key in ("SSL_CERTIFICATE", "SSL_CERTIFICATE_KEY"):
            value = cfg.get(key, "")
            if value.startswith("/"):
                name = site_filename(config_dir, value, nginx)
                lines.append(f"      {key}: " + json.dumps(name.replace("$", "$$")))
    if nginx:
        # Compose interpolates dollar signs even in YAML strings.
        rules = nginx_streams(streams)
        if len(rules.encode()) > 98304:
            raise ValueError("oversized NGINX stream plan")
        lines += ["      JMS_NGINX_STREAMS: " + json.dumps(rules.replace("$", "$$")),
                  "      JMS_NGINX_REAL_IP: " + json.dumps(nginx_real_ip(cfg))]
    else:
        lines.append("      JUMPGATE_STREAMS: " + json.dumps(payload, ensure_ascii=False))
    if ports:
        lines += ["    ports: " + json.dumps(ports)]
    if receivers:
        lines += ["    networks:", "      net: {}", f"      {network_name(net)}:", f"        ipv4_address: {net[2]}",
                  "networks:", f"  {network_name(net)}:", "    internal: true", "    ipam:",
                  f'      config: [{{subnet: "{net}"}}]']
    return "\n".join(lines) + "\n", streams, receivers


def unique_object(pairs):
    result = {}
    for key, val in pairs:
        if key in result:
            raise ValueError(f"duplicate configuration key {key}")
        result[key] = val
    return result


def running_services():
    """Read port ownership and proxy trust without exporting container secrets."""
    project = os.getenv("COMPOSE_PROJECT_NAME", "jms")
    fmt = ('{{.Name}}|{{index .Config.Labels "com.docker.compose.project"}}|'
           '{{index .Config.Labels "com.docker.compose.service"}}|'
           '{{json .HostConfig.PortBindings}}|{{json .NetworkSettings.Networks}}|'
           '{{range .Config.Env}}{{if eq (index (split . "=") 0) "TRUSTED_PROXY_CIDRS"}}{{.}}{{end}}{{end}}')
    ids = subprocess.check_output(["docker", "ps", "-q", "--filter",
        "name=^/jms_(koko|razor|xrdp|web)$"], text=True).split()
    if not ids:
        return {}
    actual = {}
    for row in subprocess.check_output(["docker", "inspect", "-f", fmt, *ids], text=True).splitlines():
        name, owner, service, raw, networks, trust = row.split("|")
        if (owner != project or name != "/jms_" + service or
                service not in (*SERVICES, "web")):
            raise ValueError(f"refusing to transfer ports of an unrelated container {name}")
        ports = set()
        for key, bindings in (json.loads(raw) or {}).items():
            for item in bindings or []:
                ports.add((key, item.get("HostIp") or "", item["HostPort"]))
        actual[service] = (ports, json.loads(networks) or {}, trust)
    return actual


def handoff(enabled, cfg, streams, receivers, actual):
    project = os.getenv("COMPOSE_PROJECT_NAME", "jms")
    affected = []
    release_web = False
    web_ports = actual.get("web", (set(), {}, ""))[0]
    for service, rows in SERVICES.items():
        if service not in actual:
            continue
        ports, networks, trust = actual[service]
        if service not in enabled:
            if any(not ip or not ipaddress.ip_address(ip).is_loopback for _, ip, _ in ports):
                raise ValueError(f"disabled jms_{service} still publishes application ports")
            continue
        retained = set()
        for key, number, name, _ in rows:
            if name not in streams:
                host, external = publication(cfg[key])
                retained.add((f"{number}/tcp", str(host), str(external)))
        if service in receivers:
            net = receiver_network(cfg)
            current = networks.get(f"{project}_{network_name(net)}", {})
            matched = (current.get("IPAddress") == str(net[receivers[service]])
                       and trust == f"TRUSTED_PROXY_CIDRS={net[2]}/32")
        else:
            matched = not any(n.startswith(f"{project}_jumpwaf_stream_") for n in networks)
        if ports != retained or not matched:
            affected.append(service)
            # A previously public port can now be private. Stop the old Web
            # binding before re-creating that loopback publication.
            if any(p == old_port and key.endswith("/tcp")
                   for _, _, p in retained for key, _, old_port in web_ports):
                release_web = True
    return (["web"] if release_web else []) + affected


def verify_live(cfg, streams, receivers, actual, nginx=False):
    """Require both the real Docker publication and the daemon listener."""
    if "web" not in actual:
        raise ValueError("jms_web is not running")
    ports, networks, _ = actual["web"]
    if receivers:
        net = receiver_network(cfg)
        project = os.getenv("COMPOSE_PROJECT_NAME", "jms")
        private = networks.get(f"{project}_{network_name(net)}", {})
        if private.get("IPAddress") != str(net[2]):
            raise ValueError("jms_web is not on the configured PROXY sender address")
    if nginx:
        listeners = nginx_listeners(streams)
    else:
        topology = json.loads(subprocess.check_output([
            "docker", "exec", "-u", "65534:65534", "jms_web", "jumpgate", "ctl",
            "--socket", "/run/jumpgate/control.sock", "topology"]))
        listeners = {s["name"]: s for s in topology["streams"]}
    private_only = cfg.get("PRIVATE_ACCESS_MODE") == "private"
    if private_only and ports:
        raise ValueError("private Web must not publish host ports")
    rows = []
    for name, want in streams.items():
        proto = want["protocol"]
        host, external = publication(want["published_address"])
        target = publication(want["bind"])[1]
        listen = listeners.get(name, {})
        mapped = any(key == f"{target}/{proto}" and num == str(external)
                     and (ip == str(host) or not ip and host.is_unspecified) for key, ip, num in ports)
        if ((not private_only and not mapped)
                or any(listen.get(k) != want[k] for k in ("protocol", "bind", "published_address"))
                or ("proxy_protocol" in want and listen.get("proxy_protocol") != want["proxy_protocol"])):
            raise ValueError(f"gateway listener or Docker mapping missing or incorrect for {name}")
        address = f"VIP:{target}" if private_only else want['published_address']
        rows.append(f"{proto.upper()} {address} -> {name} -> "
                    + ", ".join(listen["configured_endpoints"]))
    return "\n".join(rows)


def overlay(config, enabled, verify=False, transfer=False, live=False, nginx=False):
    folder = gateway_dir(config.parent)
    directory = folder / "compose"
    extra = folder / "streams.json"
    if any(p.is_symlink() for p in (folder, directory, extra)):
        raise ValueError("unexpected symlink in JumpGate stream configuration")
    custom = {}
    if extra.exists():
        if not extra.is_file() or extra.stat().st_size > 131072:
            raise ValueError(f"invalid stream file {extra}")
        custom = json.loads(extra.read_text(encoding="utf-8"), object_pairs_hook=unique_object)
        if not isinstance(custom, dict):
            raise ValueError("streams.json must be an object keyed by service name")
    cfg = settings(config)
    text, streams, receivers = plan(cfg, enabled, custom, nginx, config.parent)
    if transfer or live:
        actual = running_services()
        changes = handoff(enabled, cfg, streams, receivers, actual)
        if transfer:
            return " ".join(changes)
        if changes:
            raise ValueError("backend port ownership or proxy trust differs for " + ", ".join(changes))
        return verify_live(cfg, streams, receivers, actual, nginx)
    if verify and receivers:
        check_network(receiver_network(cfg))
    # JDMC replays the exact Compose file list recorded by Docker. Do not
    # mutate a previous generation while preparing an upgrade or rollback.
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    target = directory / ("streams-" + hashlib.sha256(text.encode()).hexdigest() + ".yml")
    if target.is_symlink() or target.exists() and (not target.is_file() or target.read_text(encoding="utf-8") != text):
        raise ValueError(f"invalid generated port plan {target}")
    if not target.exists():
        with tempfile.NamedTemporaryFile(dir=directory, delete=False, mode="w", encoding="utf-8") as tmp:
            tmp.write(text)
        os.replace(tmp.name, target)
    return target


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("config", type=Path)
    parser.add_argument("--verify", action="store_true")
    parser.add_argument("--handoff", action="store_true")
    parser.add_argument("--nginx", action="store_true")
    parser.add_argument("--live", action="store_true")
    parser.add_argument("--services", nargs="*", required=True)
    args = parser.parse_args()
    try:
        print(overlay(args.config, args.services, args.verify, args.handoff, args.live, args.nginx))
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        sys.exit(f"JumpGate stream port plan: {exc}")
