"""Acceptance checks for an auth-only origin and a short-lived WireGuard session."""
import argparse
import json
from pathlib import Path
import re
import subprocess
import sys
import time


def check_snapshot(state, vip, connected=False, since=0):
    now = time.time() * 1000
    if (state["version"] != 1 or state["service_ip"] != vip or not state["policy_synced"]
            or abs(state["observed_at_ms"] - now) >= 8000):
        raise ValueError("Gateway snapshot is stale, has the wrong VIP or policy sync failed")
    if connected and not any(
            max(since * 1000, now - 180000) <= (row["last_handshake_at_ms"] or 0) <= now
            and row["expires_at_ms"] > now and row["rx_bytes"] and row["tx_bytes"]
            for row in state["peers"]):
        raise ValueError("Connect a client and verify private HTTPS before continuing")


def guide_packages(manifest):
    # The browser rejects the complete manifest if even one selectable package
    # is unusable. Empty lists are valid when no compatible client is bundled.
    formats = {"macos-arm64": ("dmg", "pkg"), "macos-x64": ("dmg",),
               "windows-x64": ("exe",), "linux-x64": ("deb",), "linux-arm64": ("deb",)}
    if (not isinstance(manifest, dict) or type(manifest.get("schema")) is not int
            or manifest["schema"] != 1 or manifest.get("channel") not in ("preview", "release")
            or not isinstance(manifest.get("version"), str)
            or not re.fullmatch(r"[A-Za-z0-9._+-]{1,80}", manifest["version"])
            or not isinstance(manifest.get("clients"), list) or len(manifest["clients"]) > len(formats)):
        raise ValueError("Invalid private access download manifest")
    seen = set()
    for client in manifest["clients"]:
        if (not isinstance(client, dict) or not isinstance(client.get("platform"), str)
                or client["platform"] in seen or not isinstance(client.get("file"), str)
                or not re.fullmatch(r"[A-Za-z0-9_+-][A-Za-z0-9_+.-]{0,254}", client["file"])
                or client["file"].rpartition(".")[2] not in formats.get(client["platform"], ())
                or not isinstance(client.get("sha256"), str) or not re.fullmatch(r"[0-9a-f]{64}", client["sha256"])
                or type(client.get("bytes")) is not int or not 0 < client["bytes"] < 2 ** 53):
            raise ValueError("Invalid private access package")
        seen.add(client["platform"])
    return manifest["clients"]


def check_auth(host, target, cert, required, guide=False):
    # No proxies, redirects, environment credentials or insecure TLS fallback.
    def get(path, expected, *, html=False, head=False, location=""):
        options = ["--head"] if head else []
        if html:
            options += ["-H", "Accept: text/html", "-H", "Sec-Fetch-Mode: navigate"]
        result = subprocess.run(["curl", "-q", "-sS", "--noproxy", "*", "--max-time", "6",
                                 "--connect-to", f"{host}:443:{target}", "--cacert", cert,
                                 *options, "-w", "\\n%{http_code}\\n%{redirect_url}", f"https://{host}{path}"],
                                check=True, stdout=subprocess.PIPE, timeout=8)
        body, code, redirect = result.stdout.rsplit(b"\n", 2)
        if int(code) not in expected:
            raise ValueError(f"{path}: unexpected status {int(code)}")
        if location and redirect != location.encode():
            raise ValueError(f"{path}: unexpected private access redirect")
        return body

    meta = json.loads(get("/core/auth/oauth2-provider/.well-known/oauth-authorization-server", (200,)))
    if meta.get("private_access_version") != 1 or meta.get("private_access_required") is not required:
        raise ValueError("Core does not advertise the selected desktop policy")
    get("/core/auth/login/", (200, 302))
    get("/api/v1/settings/client/compatibility/", (200,))
    get("/api/v1/authentication/private-access/lease/", (401, 403))
    if guide:
        for path in ("/", "/core/download/"):
            if b'name="jms-private-access"' not in get(path, (200,)):
                raise ValueError(f"{path}: expected the private access guide")
        for path in ("/download/guide.js", "/download/guide.css", "/download/languages.js"):
            if not get(path, (200,)):
                raise ValueError(f"{path}: missing private access resource")
        get("/ui/?test=private", (302,), html=True, location=f"https://{host}/")
        for path in ("/api/v1/users/profile/", "/ws/"):
            get(path, (403, 404), html=True)
        manifest = json.loads(get("/download/manifest.json", (200,)))
        for client in guide_packages(manifest):
            # Verify availability without downloading a full installer on every check.
            headers = get("/download/client/" + client["file"], (200,), head=True).lower().splitlines()
            if (f"content-length: {client['bytes']}".encode() not in headers
                    or b"content-disposition: attachment" not in headers):
                raise ValueError("Private access package has incorrect size or disposition")
    else:
        get("/", (403, 404))
    for path in ("/ui/", "/luna/", "/jumpgate/", "/jdmc/", "/koko/", "/ws/",
                 "/download/public/", "/download/versions.txt", "/download/client-version.txt",
                 "/api/v1/users/profile/", "/api/v1/authentication/private-access/peers/",
                 "/core/auth/login/not-an-endpoint/"):
        get(path, (403, 404))


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--auth", nargs=3, metavar=("HOST", "TARGET", "CERT"))
    p.add_argument("--required", action="store_true")
    p.add_argument("--guide", action="store_true")
    p.add_argument("--snapshot", nargs=2, metavar=("PATH", "VIP"))
    p.add_argument("--connected", action="store_true")
    p.add_argument("--since", type=int, default=0)
    p.add_argument("--print-state", action="store_true")
    args = p.parse_args()
    try:
        if args.snapshot:
            state = json.loads(Path(args.snapshot[0]).read_bytes())
            check_snapshot(state, args.snapshot[1], args.connected, args.since)
            if args.print_state:
                print(json.dumps(state, indent=2))
        if args.auth:
            check_auth(*args.auth, args.required, args.guide)
    except (KeyError, TypeError, ValueError, OSError, subprocess.SubprocessError) as exc:
        sys.exit(f"Private access health check failed: {exc}")
