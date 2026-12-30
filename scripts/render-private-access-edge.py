#!/usr/bin/env python3
"""Render an authentication-only JumpGate listener for desktop PKCE and local MFA."""
import argparse
import ipaddress
import json
import re


def render(host):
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
    return config


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("auth_host")
    print(render(parser.parse_args().auth_host), end="")
