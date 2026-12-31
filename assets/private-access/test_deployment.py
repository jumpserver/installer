import copy
import json
import runpy
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[2] / "scripts"
PREP = runpy.run_path(str(SCRIPTS / "prepare-private-access.py"))
EDGE = PREP["AUTH"]
PORTS = runpy.run_path(str(SCRIPTS / "check-private-access-ports.py"))


class DeploymentTests(unittest.TestCase):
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
