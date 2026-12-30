"""Acceptance checks for an auth-only origin and a short-lived WireGuard session."""
import argparse
import json
from pathlib import Path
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


def check_auth(host, target, cert, required):
    # No proxies, redirects, environment credentials or insecure TLS fallback.
    def get(path, expected):
        result = subprocess.run(["curl", "-q", "-sS", "--noproxy", "*", "--max-time", "6",
                                 "--connect-to", f"{host}:443:{target}", "--cacert", cert,
                                 "-w", "\\n%{http_code}", f"https://{host}{path}"],
                                check=True, stdout=subprocess.PIPE, timeout=8)
        body, _, code = result.stdout.rpartition(b"\n")
        if int(code) not in expected:
            raise ValueError(f"{path}: unexpected status {int(code)}")
        return body

    meta = json.loads(get("/core/auth/oauth2-provider/.well-known/oauth-authorization-server", (200,)))
    if meta.get("private_access_version") != 1 or meta.get("private_access_required") is not required:
        raise ValueError("Core does not advertise the selected desktop policy")
    get("/core/auth/login/", (200, 302))
    get("/api/v1/settings/client/compatibility/", (200,))
    get("/api/v1/authentication/private-access/lease/", (401, 403))
    for path in ("/", "/ui/", "/luna/", "/jumpgate/", "/jdmc/", "/koko/", "/ws/",
                 "/api/v1/users/profile/", "/api/v1/authentication/private-access/peers/",
                 "/core/auth/login/not-an-endpoint/"):
        get(path, (403, 404))


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--auth", nargs=3, metavar=("HOST", "TARGET", "CERT"))
    p.add_argument("--required", action="store_true")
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
            check_auth(*args.auth, args.required)
    except (KeyError, TypeError, ValueError, OSError, subprocess.SubprocessError) as exc:
        sys.exit(f"Private access health check failed: {exc}")
