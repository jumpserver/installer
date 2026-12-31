#!/usr/bin/env python3
"""Check the fully merged Compose model, including optional services."""
import ipaddress
import json
import runpy
import subprocess
import sys
from pathlib import Path


def validate_plan(services):
    check(services)
    web_env = services["web"]["environment"]
    core_env = services["core"]["environment"]
    auth = services["private-auth"]
    if (web_env.get("JMS_WEB_ENGINE") != "jumpgate" or core_env.get("JMS_PRIVATE_ACCESS_MODE") != "private"
            or not auth.get("read_only") or auth.get("entrypoint") !=
            ["/usr/local/bin/jumpgate", "serve", "/etc/jumpgate/auth.toml"]):
        raise ValueError("expected the isolated authentication listener and private JumpGate")
    vip = ipaddress.IPv4Address(web_env["JUMPGATE_SSO_ORIGIN"].removeprefix("https://"))
    if (core_env.get("JMS_JUMPGATE_SSO_ORIGIN") != f"https://{vip}" or not vip.is_private
            or core_env.get("JMS_PRIVATE_ACCESS_VIP") != str(vip)
            or core_env.get("JMS_PRIVATE_ACCESS_GATEWAY") != "jms_web"):
        raise ValueError("private Core and Web must agree on the VIP")
    access = runpy.run_path(str(Path(__file__).resolve().parents[1] / "assets/private-access/gateway.py"))
    access["service_ports"](json.loads(web_env["JUMPGATE_STREAMS"]), strict=True)


def check_runtime(bridge):
    # Configured ports and the running containers can disagree after a partial
    # update, in particular when a service was removed from a newer stack.
    ids = subprocess.check_output(["docker", "ps", "-q", "--filter", "label=com.docker.compose.project=jms"],
                                  text=True, timeout=15).split()
    found_auth = False
    if ids:
        fields = "{{.Name}}|{{.HostConfig.NetworkMode}}|{{json .NetworkSettings.Ports}}"
        rows = subprocess.check_output(["docker", "inspect", "-f", fields, *ids], text=True, timeout=15)
        for row in rows.splitlines():
            name, network, raw = row.split("|", 2)
            if network == "host":
                raise ValueError(f"host networking is not allowed for {name}")
            for target, bindings in (json.loads(raw) or {}).items():
                for binding in bindings or []:
                    if name == "/jms_private_auth" and target == "8443/tcp" and binding["HostPort"] == "443":
                        found_auth = True
                        continue
                    if name in ("/jms_core", "/jms_web", "/jms_koko", "/jms_razor", "/jms_xrdp", "/jms_private_auth") or not (
                        ipaddress.ip_address(binding["HostIp"]).is_loopback
                    ):
                        raise ValueError(f"stop {name} before switching to private access (published {target})")
    if not found_auth:
        raise ValueError("the public authentication container is missing its HTTPS mapping")
    # The JDMC service is a host process. Its callback listener is restricted
    # to the Docker bridge, independently of the management UI on loopback.
    listeners = subprocess.check_output(["ss", "-H", "-lntp"], text=True, timeout=5)
    for row in listeners.splitlines():
        if '"jdmc",' not in row:
            continue
        host = row.split()[3].rsplit(":", 1)[0].strip("[]")
        if host != bridge and not ipaddress.ip_address(host).is_loopback:
            raise ValueError("stop or reconfigure the external JDMC listener before switching to private access")


def check(services):
    for name in ("web", "core", "koko", "private-auth"):
        if name not in services:
            raise ValueError(f"required service {name} is missing")
    auth = services["private-auth"]
    ports = auth.get("ports", [])
    if (len(ports) != 1 or ports[0].get("protocol") != "tcp" or ports[0].get("target") != 8443
            or str(ports[0].get("published")) != "443" or ports[0].get("host_ip") not in (None, "", "0.0.0.0")):
        raise ValueError("expected one public authentication HTTPS mapping (443 to 8443)")
    if auth["image"] != services["web"]["image"]:
        raise ValueError("public authentication must use the same enterprise Web image as Web")
    if not services["core"].get("environment", {}).get("JMS_PRIVATE_ACCESS_CONFIG"):
        raise ValueError("Core is missing private access configuration")
    for service, config in services.items():
        if config.get("network_mode") == "host":
            raise ValueError(f"host networking is not allowed for {service}")
        if service == "private-auth":
            continue
        for port in config.get("ports", []):
            host = port.get("host_ip")
            if service in ("web", "core", "koko", "razor", "xrdp") or not host or not ipaddress.ip_address(host).is_loopback:
                raise ValueError(f"unexpected port mapping for {service}")


if __name__ == "__main__":
    try:
        if len(sys.argv) == 3 and sys.argv[1] == "--runtime":
            check_runtime(sys.argv[2])
        else:
            validate_plan(json.load(sys.stdin)["services"])
    except (KeyError, ValueError, TypeError, OSError, subprocess.SubprocessError) as error:
        sys.exit(f"Private access port check failed: {error}")
