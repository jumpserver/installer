#!/usr/bin/env bash
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/test_helper.sh"
cd "$TEST_ROOT"
python3 - <<'PY'
import runpy
from unittest.mock import patch
from subprocess import CompletedProcess

main = runpy.run_path("scripts/check-web-gateway.py")["main"]
cases = {
    "/web/health/": (200, '{"status":"ok"}'),
    "/api/health/": (200, '{"status":true,"redis_status":true,"db_status":true}'),
    "/koko/health/": (200, '{"timestamp":"now","uptime":1}'),
    "/kael/health/ready": (200, '{"status":"ok"}'),
    "/razor/health/": (200, '{"timestamp":"now","uptime":1}'),
    "/api/v1/terminal/sessions/": (401, '{}'),
    "/api/v1/common/jumpgate/sso/": (404, '{}'),
}
origin = "https://test.example:8443"
requested = set()


def curl(cmd, **kwargs):
    assert cmd[:2] == ["curl", "--disable"]
    assert "--insecure" not in cmd and "--location" not in cmd
    assert "test.example:8443:127.0.0.1" in cmd
    assert cmd[-1].startswith(origin + "/")
    path = cmd[-1][len(origin):]
    requested.add(path)
    status, body = cases.get(path, (200, '<html>portal</html>'))
    kind = "text/html" if body.startswith("<") else "application/json; charset=utf-8"
    return CompletedProcess(cmd, 0, f"{body}\n{status}\t{kind}".encode())


def run(*args):
    requested.clear()
    with patch("sys.argv", ["probe", origin, "--connect-ip", "127.0.0.1", *args]), \
            patch("subprocess.run", curl), patch("builtins.print"):
        return main()


assert run() == 0 and "/kael/health/ready" in requested and "/razor/health/" not in requested
cases["/kael/health/ready"] = (200, "<html>fallback</html>")
assert run() != 0
assert run("--no-kael") == 0 and "/koko/health/" in requested
cases["/kael/health/ready"] = (502, "{}")
assert run() != 0
assert run("--no-koko") == 0 and "/kael/health/ready" not in requested
cases["/api/v1/common/jumpgate/sso/"] = (403, "{}")
cases["/jumpgate/api/v1/status"] = (401, "{}")
assert run("--no-kael", "--sso", "--razor") == 0 and "/razor/health/" in requested
assert run("--no-kael") != 0
cases["/jumpgate/api/v1/status"] = (200, "{}")
assert run("--no-kael", "--sso") != 0
cases["/jumpgate/api/v1/status"] = (403, "{}")
cases["/api/health/"] = (200, '{"status":true,"redis_status":true,"db_status":false}')
assert run("--no-kael", "--sso") != 0
PY
echo 'PASS: ingress probes detect unhealthy dependencies, HTML fallbacks and anonymous access'
