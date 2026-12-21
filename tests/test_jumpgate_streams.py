"""Run without Docker, then verify the rendered Compose model in test_web_gateway.sh."""
import importlib.util
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"scripts"))
spec = importlib.util.spec_from_file_location(
    "stream_plan", Path(__file__).resolve().parents[1]/"scripts/jumpgate-streams.py")
gw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gw)

APPS = ["web", "koko", "razor"]
UDP = dict(protocol="udp", published_address="127.0.0.1:51820", endpoints=["vpn-a:51820", "vpn-b:51820"])


class StreamPlan(unittest.TestCase):
    def setUp(self):
        env = patch.dict(os.environ, {"COMPOSE_PROJECT_NAME": "jms"}, clear=True)
        env.start()
        self.addCleanup(env.stop)

    def test_default_direct_services_and_private_trust(self):
        text, streams, receivers = gw.plan({"POSTGRESQL_EXPOSE_PORT": "5432"}, APPS, {})
        self.assertEqual(len(streams), 5)
        self.assertEqual(receivers, {"koko": 3, "razor": 4})
        self.assertNotIn("5432", text)
        self.assertNotIn("udp", text)
        self.assertNotIn("proxy_protocol_receive", text)
        self.assertEqual(text.count("!reset []"), 2)
        self.assertEqual(text.count('TRUSTED_PROXY_CIDRS: "172.30.255.250/32"'), 2)
        self.assertTrue(all(s["proxy_protocol"] == "v1" for s in streams.values()))

    def test_nginx_keeps_acl_dns_and_trusted_proxy_boundary(self):
        cfg = {"USE_IPV6": "1", "USE_LB": "0", "JUMPGATE_TRUSTED_PROXIES": "192.0.2.2/32",
               "JUMPGATE_TCP_PROXY_STREAMS": "koko-ssh", "JUMPGATE_TCP_TRUSTED_PROXIES": "192.0.2.5/32"}
        extra = {"vpn": dict(UDP, allow_cidrs=["10.0.0.0/8"], deny_cidrs=["10.5.0.0/16"],
                             idle_timeout_ms=5000, max_sessions=12)}
        text, streams, rec = gw.plan(cfg, APPS, extra, nginx=True)
        self.assertEqual((streams, rec), gw.plan(cfg, APPS, extra)[1:])
        self.assertNotIn("JUMPGATE_STREAMS:", text)
        self.assertIn("set_real_ip_from 192.0.2.2/32;", text)
        rules = gw.nginx_streams(streams)
        self.assertIn("geo $realip_remote_addr", rules)
        self.assertIn('default "";', rules)
        self.assertIn("set_real_ip_from 192.0.2.5/32;", rules)
        self.assertIn("listen [::]:2222 ipv6only=off proxy_protocol;", rules)
        self.assertIn("listen [::]:51820 ipv6only=off udp reuseport;", rules)
        self.assertEqual(5, rules.count("proxy_protocol on;"))
        self.assertIn("deny 10.5.0.0/16;\n    allow 10.0.0.0/8;\n    deny all;", rules)
        self.assertIn("server vpn-b:51820 resolve;", rules)
        self.assertIn("proxy_timeout 5000ms;", rules)
        self.assertIn("limit_conn jms_limit_5 12;", rules)
        for bad in ("", "0.0.0.0/0", "192.0.2.2;"):
            with self.assertRaises(ValueError):
                gw.plan(dict(cfg, JUMPGATE_TRUSTED_PROXIES=bad), APPS, extra, nginx=True)

    def test_external_remap_and_loopback_retention(self):
        cfg = {"KOKO_SSH_PORT": "10.42.0.1:2022", "KOKO_WEB_PROXY_PORT": "127.0.0.1:15001"}
        text, streams, rec = gw.plan(cfg, ["koko"], {})
        self.assertEqual(list(streams), ["koko-ssh"])
        self.assertEqual(streams["koko-ssh"]["bind"], "0.0.0.0:2222")
        self.assertEqual(streams["koko-ssh"]["published_address"], "10.42.0.1:2022")
        self.assertIn('!override [{"target": 5001, "published": "15001"', text)
        self.assertIn('"host_ip": "127.0.0.1"', text)
        self.assertEqual(rec, {"koko": 3})
        cfg["KOKO_SSH_PORT"] = "[::1]:2222"
        text, streams, rec = gw.plan(cfg, ["koko"], {})
        self.assertEqual((streams, rec), ({}, {}))
        self.assertNotIn("koko:", text)

    def test_native_xrdp_and_ipv6(self):
        _, streams, receivers = gw.plan({"USE_IPV6": "1", "XRDP_PORT": "[2001:db8::8]:3391"}, ["xrdp"], {})
        self.assertEqual(receivers, {})
        self.assertEqual(streams["xrdp"]["published_address"], "[2001:db8::8]:3391")
        self.assertEqual(streams["xrdp"]["bind"], "[::]:3390")
        self.assertNotIn("proxy_protocol", streams["xrdp"])

    def test_tcp_udp_share_number_but_not_acl_or_proxy_header(self):
        tcp = dict(UDP, protocol="tcp", allow_cidrs=["10.0.0.0/8"])
        cfg = {"JUMPGATE_TCP_PROXY_STREAMS": "koko-ssh,t", "JUMPGATE_TCP_TRUSTED_PROXIES": "192.0.2.15/32"}
        _, streams, _ = gw.plan(cfg, APPS, {"u": UDP, "t": tcp})
        self.assertEqual(streams["u"]["bind"], streams["t"]["bind"])
        self.assertEqual(streams["u"]["endpoints"], UDP["endpoints"])
        self.assertNotIn("proxy_protocol_receive", streams["u"])
        self.assertNotIn("allow_cidrs", streams["u"])
        self.assertNotIn("proxy_protocol_receive", streams["razor-rdp"])
        self.assertEqual(streams["koko-ssh"]["proxy_protocol_receive"], "auto")
        self.assertEqual(streams["t"]["proxy_protocol_trusted_cidrs"], ["192.0.2.15/32"])
        self.assertEqual(streams["t"]["allow_cidrs"], ["10.0.0.0/8"])

    def test_collisions_invalid_ranges_and_unsafe_trust(self):
        for cfg in [
            {"KOKO_SSH_PORT": "0"}, {"KOKO_SSH_PORT": "bad:2222"}, {"KOKO_SSH_PORT": "2222-2224"},
            {"KOKO_SSH_PORT": "5001"}, {"HTTPS_PORT": "2222"}, {"JUMPGATE_STREAM_SUBNET": "10.0.0.0/30"},
            {"JUMPGATE_STREAM_SUBNET": "198.51.100.0/29"}, {"JUMPGATE_STREAM_SUBNET": "192.168.250.0/29"},
            {"JUMPGATE_TCP_PROXY_STREAMS": "koko-ssh"}, {"JUMPGATE_TCP_TRUSTED_PROXIES": "10.0.0.4/32"},
            {"JUMPGATE_TCP_PROXY_STREAMS": "u", "JUMPGATE_TCP_TRUSTED_PROXIES": "10.0.0.4/32"},
            {"JUMPGATE_TCP_PROXY_STREAMS": "koko-ssh", "JUMPGATE_TCP_TRUSTED_PROXIES": "0.0.0.0/0"},
        ]:
            with self.subTest(cfg=cfg), self.assertRaises(ValueError):
                gw.plan(cfg, APPS, {"u": UDP})

    def test_malformed_extras_fail_closed(self):
        for variant in [
            {"protocol": "icmp"}, {"published_address": "51820"}, {"endpoints": []},
            {"endpoints": ["127.0.0.1:80"]}, {"endpoints": ["web:80"]}, {"allow_cidrs": ["bad"]},
            {"display_name": 1}, {"display_name": "${SECRET_KEY}"}, {"proxy_protocol": "v1"},
            {"idle_timeout_ms": True}, {"max_sessions": 8193}, {"protocol": "tcp", "published_address": "0.0.0.0:443"},
        ]:
            with self.subTest(variant=variant), self.assertRaises(ValueError):
                gw.plan({}, APPS, {"test": dict(UDP, **variant)})
        for extras in ({"a": UDP, "b": UDP}, {"koko-ssh": UDP}, {"bad.name": UDP}):
            with self.assertRaises(ValueError):
                gw.plan({}, APPS, extras)

    def test_plan_is_immutable_and_rejects_links_and_duplicates(self):
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp)/"config.txt"
            config.write_text("OTHER=private\nKOKO_SSH_PORT=2022\n")
            first = gw.overlay(config, APPS)
            self.assertNotIn("private", first.read_text())
            self.assertEqual(first.stat().st_mode & 0o777, 0o600)
            self.assertEqual(first, gw.overlay(config, APPS))
            extra = Path(tmp)/"jumpgate/streams.json"
            extra.write_text(json.dumps({"branch": UDP}))
            self.assertNotEqual(first, gw.overlay(config, APPS))
            self.assertNotIn("branch", first.read_text())
            extra.write_text('{"a":{},"a":{}}')
            with self.assertRaises(ValueError):
                gw.overlay(config, APPS)
            extra.unlink()
            extra.symlink_to(config)
            with self.assertRaises(ValueError):
                gw.overlay(config, APPS)
            extra.unlink()
            first.write_text("tampered")
            with self.assertRaises(ValueError):
                gw.overlay(config, APPS)

    @patch.object(gw.shutil, "which", return_value="/bin/ip")
    @patch.object(gw.subprocess, "check_output")
    def test_network_conflict_and_reuse(self, command, _which):
        n = gw.receiver_network({})
        labels = {"com.docker.compose.project": "jms", "com.docker.compose.network": gw.network_name(n)}
        own = dict(Name="jms_"+gw.network_name(n), Labels=labels, Id="abcdef123456789", Internal=True,
                   IPAM={"Config": [{"Subnet": str(n)}]})
        route = {"dst": str(n), "dev": "br-abcdef123456"}
        command.side_effect = ["id", json.dumps([own]), json.dumps([route])]
        gw.check_network(n)
        command.side_effect = ["id", json.dumps([dict(own, Internal=False)])]
        with self.assertRaises(ValueError):
            gw.check_network(n)
        command.side_effect = ["", json.dumps([dict(route, dev="eth0")])]
        with self.assertRaises(ValueError):
            gw.check_network(n)

    def test_handoff_only_updates_running_receivers_and_releases_old_port_first(self):
        net = gw.receiver_network({})
        key = "jms_"+gw.network_name(net)
        trust = "TRUSTED_PROXY_CIDRS=172.30.255.250/32"
        cfg = {"KOKO_WEB_PROXY_PORT": "127.0.0.1:5001"}
        _, streams, receivers = gw.plan(cfg, APPS, {})
        actual = {"web": ({("5001/tcp", "", "5001")}, {key: {"IPAddress": str(net[2])}}, ""),
                  "koko": (set(), {key: {"IPAddress": str(net[3])}}, trust)}
        self.assertEqual(gw.handoff(APPS, cfg, streams, receivers, actual), ["web", "koko"])
        actual["web"][0].clear()
        actual["koko"][0].add(("5001/tcp", "127.0.0.1", "5001"))
        self.assertEqual(gw.handoff(APPS, cfg, streams, receivers, actual), [])
        actual["koko"] = (*actual["koko"][:2], "")
        self.assertEqual(gw.handoff(APPS, cfg, streams, receivers, actual), ["koko"])
        actual["koko"][0].add(("2222/tcp", "", "2222"))
        with self.assertRaises(ValueError):
            gw.handoff(["web"], {}, {}, {}, actual)

    @patch.object(gw.subprocess, "check_output")
    def test_live_requires_listener_and_real_publication(self, command):
        _, streams, receivers = gw.plan({}, ["web"], {"vpn": UDP})
        item = dict(streams["vpn"], name="vpn", configured_endpoints=UDP["endpoints"])
        command.return_value = json.dumps({"streams": [item]})
        actual = {"web": ({("51820/udp", "127.0.0.1", "51820")}, {}, "")}
        self.assertIn("vpn-b:51820", gw.verify_live({}, streams, receivers, actual))
        command.return_value = json.dumps({"streams": [dict(item, protocol="tcp")]})
        with self.assertRaises(ValueError):
            gw.verify_live({}, streams, receivers, actual)
        command.return_value = json.dumps({"streams": [item]})
        actual["web"][0].clear()
        with self.assertRaises(ValueError):
            gw.verify_live({}, streams, receivers, actual)


if __name__ == "__main__":
    unittest.main()
