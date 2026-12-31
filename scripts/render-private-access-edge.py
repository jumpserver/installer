#!/usr/bin/env python3
"""Render the isolated pre-login listener. Business services stay private."""
import argparse
import ipaddress
import json
import re


STATIC_ROOTS = "/auth-static:/opt/private-access/guide:/opt/private-access/download:/opt/private-access/download/client"

# Retain the exact preview template only for migration of deployed guides.
PREVIEW_ACCEPT = r"""    const html = /(?:^|,)\s*(?:text\/html|application\/xhtml\+xml)\s*(?:[,;]|$)/i;
    if (!mode && !html.test(h.get("Accept") || "")) return "allow";"""
ACCEPT = r"""    if (!mode) {
        const html = (h.get("Accept") || "").split(",").some(value => {
            const [type, ...params] = value.split(";");
            return /^(text\/html|application\/xhtml\+xml)$/i.test(type.trim()) &&
                !params.some(p => /^\s*q\s*=\s*0(?:\.0*)?\s*$/i.test(p));
        });
        if (!html) return "allow";
    }"""

# Only unmatched requests reach this local route. The fallback has no upstream.
# Fetch metadata describes the type of response to send, never authorization.
NAVIGATION = r"""
[workers.private_access_navigation]
script = '''
function onRequest(req) {
    const h = req.headers;
    if (req.method !== "GET" || h.has("Upgrade") || h.has("Sec-WebSocket-Key") ||
        h.has("X-Requested-With") || /\/(api|ws|websocket|socket\.io)(\/|$)/i.test(req.path)) {
        return "allow";
    }
    const mode = h.get("Sec-Fetch-Mode");
    const dest = h.get("Sec-Fetch-Dest");
    if ((mode && mode !== "navigate") || (dest && dest !== "document")) return "allow";
""" + ACCEPT + r"""
    return new Response("", {status: 302, headers: {Location: "/"}});
}
'''
"""


def guide_routes(host):
    # None of these roots contains Core data, the general downloads directory,
    # or other site files. Never turn the root into a prefix or SPA fallback.
    routes = []
    for name, path, directory in (
        ("guide", "/", "guide"),
        ("download-page", "/core/download", "guide"),
        ("downloads", "/download", "download"),
        ("client", "/download/client", "download/client"),
    ):
        headers = {"X-Content-Type-Options": "nosniff", "Referrer-Policy": "no-referrer"}
        if directory == "guide":
            headers["Content-Security-Policy"] = (
                "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; "
                "connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
            )
        if name == "client":
            headers["Content-Disposition"] = "attachment"
        rules = ", ".join(f'{{action = "set", name = "{key}", value = "{val}"}}'
                          for key, val in headers.items())
        routes.append(f"""
[[routes]]
id = "private-access-{name}"
host = "{host}"
path_prefix = "{path}"
exact_path = {"true" if path == "/" else "false"}
allow_methods = ["GET", "HEAD"]
response_headers = [{rules}]
[routes.static_files]
root = "/opt/private-access/{directory}"
cache_control = "no-cache"
""")
    # Exact "/" and the specific authentication/static prefixes win over "/".
    # Keep API and WebSocket namespaces outside the navigation worker entirely.
    for path in ("api", "ws"):
        routes.append(f"""
[[routes]]
id = "private-access-no-{path}"
host = "{host}"
path_prefix = "/{path}"
response = {{status = 404}}
response_headers = [{{action = "set", name = "Cache-Control", value = "no-store"}}]
""")
    routes.append(f"""
[[routes]]
id = "private-access-navigation"
host = "{host}"
path_prefix = "/"
worker = "private_access_navigation"
response = {{status = 404}}
response_headers = [
    {{action = "set", name = "Cache-Control", value = "no-store"}},
    {{action = "set", name = "Referrer-Policy", value = "no-referrer"}},
]
""")
    return "".join(routes) + NAVIGATION


def render(host, guide=False):
    if len(host) > 253 or any(not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
                              for label in host.split(".")):
        raise ValueError("expected a lowercase auth hostname or IPv4 address")
    if re.fullmatch(r"[0-9.]+", host):
        ipaddress.IPv4Address(host)
    # This instance has no business routes. Grant only the exact methods used
    # before private connectivity is established (including desktop logout).
    endpoints = {
        "/api/v1/settings/client/compatibility/": ["GET"],
        "/core/auth/oauth2-provider/.well-known/oauth-authorization-server": ["GET"],
        "/core/auth/oauth2-provider/authorize/": ["GET", "POST"],
        "/core/auth/oauth2-provider/token/": ["POST"],
        "/core/auth/oauth2-provider/revoke/": ["POST"],
        "/core/auth/login/": ["GET", "POST"],
        "/core/jsi18n/": ["GET"],
        "/core/auth/login/guard/": ["GET"],
        "/core/auth/login/mfa/": ["GET", "POST"],
        "/api/v1/authentication/mfa/select/": ["POST"],
        "/api/v1/authentication/private-access/lease/": ["GET", "POST", "DELETE"],
        "/api/v1/authentication/client-login-session/lock/": ["POST"],
        "/api/v1/authentication/client-login-session/revoke/": ["POST"],
    }
    config = f"""[listener]
bind = "127.0.0.1:8080"
https_bind = "0.0.0.0:8443"
tls_cert = "/tls/server.crt"
tls_key = "/tls/server.key"

[access_log]
enabled = true
output = "stderr"

[upstreams.core]
endpoints = ["http://core:8080"]
refresh_dns = true

[[routes]]
id = "authentication-static"
host = "{host}"
path_prefix = "/static"
allow_methods = ["GET", "HEAD"]
[routes.static_files]
root = "/auth-static"
"""


    for path, methods in endpoints.items():
        # JumpGate prefixes have no trailing slash. Guard the normalized path so
        # /login/... cannot match /login/ except via another listed route.
        slug = path.rstrip("/").split("/")[-1]
        if "/client-login-session/" in path:
            slug = "session-" + slug
        config += f"""
[[routes]]
id = "desktop-{slug}"
host = "{host}"
path_prefix = "{path.rstrip('/')}"
upstream = "core"
allow_methods = {json.dumps(methods)}
[routes.policy]
max_body_bytes = 65536
rate_per_second = 20
burst = 50
[[routes.waf_rules]]
id = "only-{slug}"
action = "block"
conditions = [{{field = "path", op = "equals", value = "{path}", negate = true}}]
"""
    return config + (guide_routes(host) if guide else "")


def generated_configs(host):
    """Only exact, same-host installer output may be migrated."""
    guide = render(host, guide=True)
    return (render(host).encode(), guide.encode(), guide.replace(ACCEPT, PREVIEW_ACCEPT).encode())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("auth_host")
    parser.add_argument("--guide", action="store_true")
    args = parser.parse_args()
    print(render(args.auth_host, args.guide), end="")
