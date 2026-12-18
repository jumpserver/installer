#!/usr/bin/env python3
"""Read-only probes for the actual HTTP ingress after installation or upgrade."""
import argparse
import ipaddress
import json
import subprocess
import sys
from urllib.parse import urlsplit


def check_response(path, status, content_type, body, sso):
    kind = content_type.partition(";")[0].strip().lower()
    if path == "/api/v1/terminal/sessions/":
        return status in (401, 403) and kind == "application/json"
    if path == "/api/v1/common/jumpgate/sso/":
        return status in (401, 403, 405) if sso else status == 404
    if path == "/jumpgate/api/v1/status":
        if sso:
            return status in (401, 403)
        # NGINX may serve the Lina history fallback on unknown paths.
        return status == 404 or (status == 200 and kind == "text/html")
    if status != 200:
        return False
    if path in ("/ui/", "/luna/", "/player/", "/core/auth/login/"):
        return kind == "text/html" and b"<html" in body.lower()
    if kind != "application/json":
        return False
    data = json.loads(body)
    if not isinstance(data, dict):
        return False
    if path == "/api/health/":
        return all(data.get(key) is True for key in ("status", "db_status", "redis_status"))
    if path in ("/web/health/", "/kael/health/ready"):
        return data.get("status") == "ok"
    if path in ("/koko/health/", "/razor/health/"):
        return bool(data.get("timestamp")) and "uptime" in data
    return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("origin", help="Final HTTP(S) origin without a path, e.g. https://jms.example.org")
    parser.add_argument("--connect-ip", type=ipaddress.ip_address, help="Override DNS while retaining Host and TLS SNI")
    parser.add_argument("--ca", help="PEM file for a private CA")
    parser.add_argument("--sso", action="store_true", help="Expect JumpGate SSO enabled")
    parser.add_argument("--razor", action="store_true", help="Include the optional Razor service")
    parser.add_argument("--no-koko", action="store_true", help="Skip both KoKo and Kael on a split deployment")
    parser.add_argument("--no-kael", action="store_true", help="Skip Kael if disabled")
    args = parser.parse_args()
    try:
        url = urlsplit(args.origin)
        port = url.port or (443 if url.scheme == "https" else 80)
    except ValueError:
        parser.error("Invalid origin")
    if (url.scheme not in ("http", "https") or not url.hostname or url.username is not None
            or url.path not in ("", "/") or url.query or url.fragment or url.port == 0):
        parser.error("Expected a single HTTP(S) origin without credentials, path or query")
    if args.sso and url.scheme != "https":
        parser.error("Check SSO through the HTTPS origin")
    # No .curlrc, redirects, system proxies, cookie files or authorization headers.
    cmd = ["curl", "--disable", "--globoff", "--silent", "--show-error", "--noproxy", "*",
           "--connect-timeout", "4", "--max-time", "10", "--max-filesize", "1048576",
           "--write-out", "\n%{http_code}\t%{content_type}"]
    if args.ca:
        cmd.extend(["--cacert", args.ca])
    if args.connect_ip:
        ip = str(args.connect_ip)
        if args.connect_ip.version == 6:
            ip = "[" + ip + "]"
        cmd.extend(["--resolve", f"{url.hostname}:{port}:{ip}"])
    paths = ["/ui/", "/luna/", "/player/", "/web/health/", "/core/auth/login/", "/api/health/",
             "/api/v1/terminal/sessions/", "/api/v1/common/jumpgate/sso/", "/jumpgate/api/v1/status"]
    if not args.no_koko:
        paths.append("/koko/health/")
        if not args.no_kael:
            paths.append("/kael/health/ready")
    if args.razor:
        paths.append("/razor/health/")
    failed = 0
    for path in paths:
        passed = False
        info = "request failed"
        try:
            result = subprocess.run([*cmd, "--", args.origin.rstrip("/") + path],
                                    stdout=subprocess.PIPE, check=True, timeout=12)
            body, meta = result.stdout.rsplit(b"\n", 1)
            code, content_type = meta.decode("ascii").split("\t", 1)
            info = "HTTP " + code
            passed = check_response(path, int(code), content_type, body, args.sso)
        except (OSError, subprocess.SubprocessError, ValueError, RecursionError) as error:
            info += " (" + type(error).__name__ + ")"
        print("PASS" if passed else "FAIL", path, info)
        failed += int(not passed)
    return int(failed != 0)


if __name__ == "__main__":
    sys.exit(main())
