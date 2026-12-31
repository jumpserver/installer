import copy
import json
import runpy
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[2] / "scripts"
PREP = runpy.run_path(str(SCRIPTS / "prepare-private-access.py"))
EDGE = PREP["AUTH"]
PORTS = runpy.run_path(str(SCRIPTS / "check-private-access-ports.py"))
HEALTH = runpy.run_path(str(SCRIPTS / "private-access-health.py"))


class DeploymentTests(unittest.TestCase):
    def test_initial_network_override_preserves_host_settings(self):
        override = PREP["requested_network"]
        args = SimpleNamespace(check=False, refresh_auth=False, pool=None, udp_port=None,
                               endpoint="192.0.2.1:4443", trusted_proxies="", vip="10.25.1.1")
        self.assertIsNone(override(args))
        original = ("# local\nBUSINESS_CONTAINER=jms_web\nCORE_CONTAINER=jms_core\n"
                    "PEER_POOL=10.203.77.0/24\nSERVICE_VIP=10.203.77.1\nUDP_PORT=443\n")
        with patch.dict(override.__globals__, private_text=lambda _: original):
            args.pool, args.udp_port = "10.25.1.0/25", "4443"
            network = override(args)
            result = PREP["network_config"](original, network).decode()
            self.assertEqual(result, original.replace("10.203.77.0/24", args.pool)
                             .replace("10.203.77.1", args.vip).replace("443", "4443"))
            for changes in [dict(check=True), dict(refresh_auth=True), dict(udp_port="443"),
                            dict(pool="10.25.1.0/23"), dict(vip="10.25.2.1"),
                            dict(trusted_proxies="10.25.0.0/16"), dict(pool="10.25.1.0/25\nOTHER=1")]:
                with self.subTest(changes=changes), self.assertRaises(ValueError):
                    override(SimpleNamespace(**{**vars(args), **changes}))

    def test_private_guide_is_local_and_preserves_auth_contract(self):
        legacy = EDGE["render"]("login.example.org")
        guide = EDGE["render"]("login.example.org", guide=True)
        self.assertNotIn("private-access-guide", legacy)
        self.assertTrue(guide.startswith(legacy))
        extra = guide[len(legacy):]
        self.assertNotIn("upstream", extra)
        self.assertNotIn("/opt/download", extra)
        self.assertNotIn("spa = true", extra)
        self.assertIn('path_prefix = "/"\nexact_path = true', extra)
        self.assertIn('path_prefix = "/download/client"', extra)
        self.assertIn('name = "Content-Disposition", value = "attachment"', extra)
        self.assertIn('worker = "private_access_navigation"', extra)
        self.assertIn('Location: "/"', extra)
        self.assertIn("Sec-Fetch-Mode", extra)
        self.assertIn("Sec-WebSocket-Key", extra)
        self.assertIn("frame-ancestors 'none'", extra)
        self.assertIn(EDGE["STATIC_ROOTS"], (SCRIPTS.parent / "compose/private-only.yml").read_text())
        with patch("subprocess.check_output", side_effect=["\n", "0\n", "1\n"]):
            self.assertFalse(PREP["has_guide"]("legacy"))
            self.assertFalse(PREP["has_guide"]("disabled"))
            self.assertTrue(PREP["has_guide"]("new"))

    def test_upgrade_accepts_only_generated_auth_for_this_host(self):
        host = "login.example.org"
        old = EDGE["render"](host).encode()
        new = EDGE["render"](host, guide=True).encode()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "tls").mkdir()
            (root / "core.json").write_bytes(b"unchanged")
            files = {"auth.toml": (new, 0o640, 65534), "core.json": (b"unchanged", 0o600, 0)}
            lstat = Path.lstat

            def owner(path):
                if path.name not in files:
                    return lstat(path)
                mode, gid = files[path.name][1:]
                return SimpleNamespace(st_uid=0, st_gid=gid, st_mode=mode)

            with patch.object(Path, "lstat", owner):
                path = root / "auth.toml"
                for generated in (old, new):
                    path.write_bytes(generated)
                    self.assertEqual(PREP["validate_installed"](root, files, host), generated == old)
                    self.assertEqual(path.read_bytes(), generated)
                for altered in (old + b"\n# custom", EDGE["render"]("other.example.org").encode()):
                    path.write_bytes(altered)
                    with self.assertRaises(ValueError):
                        PREP["validate_installed"](root, files, host)
                path.write_bytes(old)
                (root / "core.json").write_bytes(b"changed")
                with self.assertRaises(ValueError):
                    PREP["validate_installed"](root, files, host)

    def test_manifest_requires_consistent_version_and_platforms(self):
        validate = HEALTH["guide_packages"]
        manifest = {"schema": 1, "channel": "release", "version": "5.4.0", "clients": []}
        self.assertEqual(validate(manifest), [])
        package = {"file": "Client.pkg", "platform": "macos-arm64", "sha256": "a" * 64, "bytes": 150}
        for changes in ({"version": None}, {"channel": "invalid"}, {"clients": [package, package]},
                        {"clients": [dict(package, file="../other.pkg")]},
                        {"clients": [dict(package, platform="windows-x64")]},
                        {"clients": [dict(package, sha256="invalid")]}):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                validate({**manifest, **changes})

    def test_health_requires_local_redirect_and_downloadable_package(self):
        location = "https://login.example.org/"
        package = {"file": "Client.pkg", "platform": "macos-arm64", "sha256": "a" * 64, "bytes": 150}

        def curl(command, **kwargs):
            path = command[-1].split("login.example.org", 1)[1]
            status, body, to = 200, b"asset", ""
            if "well-known" in path:
                body = b'{"private_access_version":1,"private_access_required":true}'
            elif path in ("/", "/core/download/"):
                body = b'<meta name="jms-private-access">'
            elif path == "/download/manifest.json":
                body = json.dumps({"schema": 1, "version": "dev", "channel": "preview", "clients": [package]}).encode()
            elif path == "/download/client/Client.pkg":
                self.assertIn("--head", command)
                body = b"Content-Disposition: attachment\r\nContent-Length: 150\r\n"
            elif path == "/ui/?test=private" and "Accept: text/html" in command:
                status, to = 302, location
            elif path.endswith("/lease/"):
                status = 401
            elif path not in ("/core/auth/login/", "/api/v1/settings/client/compatibility/",
                              "/download/guide.js", "/download/guide.css", "/download/languages.js"):
                status = 404
            return SimpleNamespace(stdout=body + f"\n{status}\n{to}".encode())

        def check():
            HEALTH["check_auth"]("login.example.org", "127.0.0.1:8443", "site.crt", True, guide=True)

        with patch("subprocess.run", side_effect=curl):
            check()
            package["bytes"] = 1
            with self.assertRaisesRegex(ValueError, "size"):
                check()
            package["bytes"] = 150
            location = "https://other.example.org/"
            with self.assertRaisesRegex(ValueError, "redirect"):
                check()

    def test_network_consistency(self):
        gw = {"PEER_POOL": "10.203.77.0/24", "SERVICE_VIP": "10.203.77.1", "UDP_PORT": "443"}
        validate = PREP["validate_network"]
        net, vip = validate(gw, "192.0.2.5:443")
        self.assertIn(vip, net)
        validate(gw, "192.0.2.5:443", "192.0.2.0/24,2001:db8::/64", str(vip))
        with self.assertRaises(ValueError):
            validate(gw, "192.0.2.5:443", "192.0.2.0/24,10.0.0.0/8")
        with self.assertRaises(ValueError):
            validate(gw, "192.0.2.5:443", expected_vip="10.203.77.4")
        for endpoint in ("example.test:443", "0.0.0.0:443", "0.1.2.3:443", "240.1.2.3:443",
                         "127.0.0.2:443", "169.254.25.9:443", "10.203.77.2:443", "192.0.2.5:0", "192.0.2.5:8443"):
            with self.subTest(endpoint=endpoint), self.assertRaises(ValueError):
                validate(gw, endpoint)
        for cidr in ("10.203.77.2/24", "10.203.77.0/31", "10.203.76.0/23", "10.203.78.0/24", "192.0.2.0/24"):
            with self.subTest(cidr=cidr), self.assertRaises(ValueError):
                validate({**gw, "PEER_POOL": cidr}, "192.0.2.5:443")

    def test_allowlist_is_exact_and_excludes_control_and_business_routes(self):
        render = EDGE["render"]
        for host in ("*.example.test", "public.example:8443", "a..b", "999.0.0.1", "invalid\nhost", "-example.test"):
            with self.subTest(host=host), self.assertRaises(ValueError):
                render(host)
        conf = render("access.example.test")
        ids = [line for line in conf.splitlines() if line.startswith("id = ")]
        self.assertEqual(len(ids), len(set(ids)))
        for blocked in ("worker =", "private-access/peers", 'path_prefix = "/"', "/jumpwaf/", "/api/v1/users/"):
            self.assertNotIn(blocked, conf)
        self.assertEqual(conf.count('upstream = "core"'), conf.count('op = "equals"'))
        self.assertEqual(conf.count('upstream = "core"'), conf.count("negate = true"))
        self.assertIn('value = "/core/jsi18n/"', conf)
        version = next(route for route in conf.split("[[routes]]")
                       if 'value = "/api/v1/settings/client/compatibility/"' in route)
        self.assertIn('allow_methods = ["GET"]', version)
        self.assertNotIn('path_prefix = "/api/v1/settings"', conf)
        self.assertIn('value = "/api/v1/authentication/private-access/lease/"', conf)
        self.assertIn('value = "/core/auth/login/mfa/"', conf)

    def test_only_authentication_and_loopback_database_may_publish_ports(self):
        auth_port = {"target": 8443, "published": "443", "protocol": "tcp"}
        services = {
            "web": {"image": "gateway"}, "koko": {}, "razor": {},
            "core": {"environment": {"JMS_PRIVATE_ACCESS_CONFIG": "/run/private-access/core.json"}},
            "private-auth": {"image": "gateway", "ports": [auth_port]},
            "postgresql": {"ports": [{"target": 5432, "published": "5432", "host_ip": "127.0.0.1"}]},
        }
        check = PORTS["check"]
        check(services)
        for name in ("web", "koko", "core", "razor", "minio", "xrdp"):
            with self.subTest(name=name), self.assertRaises(ValueError):
                check({**services, name: {**services.get(name, {}), "ports": [{"target": 1234}]}})
        for attr in ({"protocol": "udp"}, {"published": "8443"}, {"target": 443}):
            case = copy.deepcopy(services)
            case["private-auth"]["ports"][0].update(attr)
            with self.assertRaises(ValueError):
                check(case)
        with self.assertRaises(ValueError):
            check({**services, "other": {"network_mode": "host"}})

    def test_running_container_and_host_listener_are_checked_independently(self):
        check = PORTS["check_runtime"]
        listeners = 'LISTEN 0 1 172.17.0.1:9898 0.0.0.0:* users:(("jdmc",pid=1,fd=4))\n'
        def fake(target, public, port):
            return f"/{target}|jms_net|" + json.dumps({port + "/tcp": [{"HostIp": public, "HostPort": "443"}]})
        ok = fake("jms_private_auth", "0.0.0.0", "8443")
        with patch("subprocess.check_output", side_effect=["id", ok, listeners]):
            check("172.17.0.1")
        with patch("subprocess.check_output", side_effect=["id", ok, listeners.replace("172.17.0.1", "0.0.0.0")]):
            with self.assertRaises(ValueError):
                check("172.17.0.1")
        for name in ("jms_razor", "jms_nec", "jms_web", "jms_koko"):
            with patch("subprocess.check_output", side_effect=["id", fake(name, "0.0.0.0", "2222")]):
                with self.assertRaises(ValueError):
                    check("172.17.0.1")
