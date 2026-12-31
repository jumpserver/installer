import base64
import datetime as dt
import ipaddress
import json
import os
import tempfile
import threading
import unittest
import uuid
from pathlib import Path
from unittest.mock import Mock, patch

from gateway import (Gateway, GUARD_SECONDS, IFACE, Observer, Peer, STATUS_NAME, filter_rules,
                     fetch_local, is_key, live_elements, observe, parse_snapshot, publish_status, snapshot_url)


class GatewayTests(unittest.TestCase):
    def setUp(self):
        self.net = ipaddress.ip_network("10.203.77.0/24")
        self.vip = ipaddress.ip_address("10.203.77.1")
        self.now = dt.datetime.now(dt.timezone.utc)
        self.row = {"address": "10.203.77.2/32", "public_key": base64.b64encode(b"k" * 32).decode(),
                    "lease_id": str(uuid.uuid4()), "expires_at": (self.now + dt.timedelta(minutes=5)).isoformat()}

    def snapshot(self, *rows):
        return parse_snapshot({"peers": list(rows)}, self.net, self.vip, self.now.timestamp())

    def test_address_key_lease_validation(self):
        self.assertEqual(list(self.snapshot(self.row)), ["10.203.77.2"])
        for changes in ({"address": "10.203.77.1/32"}, {"address": "10.203.77.2/24"},
                        {"address": "10.203.78.2/32"}, {"address": "::1"},
                        {"public_key": "invalid"}, {"lease_id": "invalid"},
                        {"expires_at": "2026-01-01T00:00:00"}):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                self.snapshot({**self.row, **changes})
        with self.assertRaises(ValueError):
            self.snapshot(self.row, self.row)
        self.assertFalse(is_key(base64.b64encode(bytes(32)).decode()))

    def test_only_managed_and_enabled_services(self):
        from gateway import SERVICE_PORTS, service_ports
        routes = {name: dict(protocol="tcp", bind=f"0.0.0.0:{p}") for name, p in SERVICE_PORTS.items()}
        self.assertEqual(service_ports(routes), (443, 2222, 3389, 3390, 5001, 5525, 15900))
        self.assertEqual(service_ports({"koko-ssh": routes["koko-ssh"]}), (443, 2222))
        self.assertEqual(service_ports({"custom": {"bind": "0.0.0.0:39090"}}), (443,))
        for entry in ({"other": {}}, {"koko-ssh": dict(protocol="tcp", bind="0.0.0.0:39090")},
                      {"koko-ssh": dict(routes["koko-ssh"], proxy_protocol_receive="auto")}):
            with self.assertRaises(ValueError):
                service_ports(entry, strict=True)

    def test_expiry_and_kernel_timeout(self):
        self.assertEqual(self.snapshot({**self.row, "expires_at": self.now.isoformat()}), {})
        snapshot = self.snapshot(self.row)
        self.assertIn(f"timeout {GUARD_SECONDS}s", live_elements(snapshot, self.now.timestamp()))
        self.assertIn("timeout 2s", live_elements(snapshot, self.now.timestamp() + 297.5))
        self.assertNotIn("add element", live_elements(snapshot, self.now.timestamp() + 301))

    def test_snapshot_uses_pinned_core_network_and_stdin_only(self):
        with tempfile.NamedTemporaryFile() as ns, patch("gateway.namespace_of", return_value=ns.name), \
                patch("gateway.os.path.samefile", return_value=False), patch("gateway.run") as command:
            command.return_value.stdout = '{"peers":[]}\n200'
            self.assertEqual(fetch_local("jms_core", "test-credential"), {"peers": []})
            args, kwargs = command.call_args
            self.assertIn("nsenter", args)
            self.assertIn("http://127.0.0.1:8080/api/v1/authentication/private-access/peers/", args)
            self.assertNotIn("test-credential", " ".join(args))
            self.assertIn("Bearer test-credential", kwargs["stdin"])
            command.return_value.stdout = '{"peers":[]}\n302'
            with self.assertRaises(ValueError):
                fetch_local("jms_core", "test-credential")

    def test_fetch_origin_scope(self):
        for origin in ("https://example.test", "http://127.0.0.1:18080", "http://192.168.250.4:8080"):
            self.assertTrue(snapshot_url(origin).endswith("/private-access/peers/"))
        for invalid in ("http://8.8.8.8", "http://example.test", "https://x@host", "https://host/path",
                        "https://host/?secret=1", "file:///etc/hosts"):
            with self.assertRaises(ValueError):
                snapshot_url(invalid)

    def test_flip_lease_same_ip_closes_old_socket_before_open(self):
        p1, = self.snapshot(self.row).values()
        p2 = Peer(p1.address, p1.key, str(uuid.uuid4()), p1.expiry)
        gw = Gateway(None, self.net, self.vip, "fake")
        gw.peers = {p1.address: p1}
        gw.cmd = Mock()
        gw.reconcile({p2.address: p2})
        calls = gw.cmd.call_args_list
        self.assertNotIn("add element", calls[0].kwargs["stdin"])
        self.assertEqual(calls[1].args[0], "ss")
        self.assertEqual(calls[2].args[-1], "remove")
        self.assertEqual(calls[3].args[-2], "allowed-ips")
        self.assertIn("add element", calls[4].kwargs["stdin"])

    def test_filter_is_per_interface(self):
        rules = filter_rules(self.vip, False, (443, 2222), self.net)
        self.assertIn(f'iifname != "{IFACE}" ip saddr {self.net} drop', rules)
        self.assertIn('iifname "jms-pa0" drop', rules)
        self.assertIn('oifname "jms-pa0" drop', rules)
        self.assertIn('tcp dport { 443, 2222 }', rules)
        self.assertNotIn('ct state established accept', rules)
        self.assertNotIn('flush ruleset', rules)

    def test_status_joins_only_enforced_leases_with_real_kernel_data(self):
        gw = Gateway(None, self.net, self.vip, "fake")
        peers = self.snapshot(self.row)
        key = self.row["public_key"]
        gw.cmd = Mock(side_effect=[Mock(stdout=f"{key}\t0\n"), Mock(stdout=f"{key}\t0\t8\n")])
        status = observe(gw, peers, True)
        self.assertEqual(status["peers"], [{"address": "10.203.77.2", "expires_at_ms": int(peers["10.203.77.2"].expiry * 1000),
                                            "last_handshake_at_ms": None, "rx_bytes": 0, "tx_bytes": 8}])
        self.assertTrue(status["policy_synced"])
        self.assertEqual([c.args for c in gw.cmd.call_args_list],
                         [("wg", "show", IFACE, "latest-handshakes"), ("wg", "show", IFACE, "transfer")])
        self.assertNotIn(key, json.dumps(status))
        self.assertNotIn(self.row["lease_id"], json.dumps(status))
        gw.cmd = Mock(side_effect=[Mock(stdout=f"{key}\t123\n"), Mock(stdout=f"{key}\t10\t90\n")])
        self.assertEqual(observe(gw, peers, True)["peers"][0]["last_handshake_at_ms"], 123000)
        gw.cmd = Mock(return_value=Mock(stdout=""))
        with self.assertRaises(ValueError):
            observe(gw, peers, True)  # concurrent peer removal must not invent measurements
        self.assertEqual(observe(gw, {}, False)["peers"], [])
        self.assertFalse(observe(gw, {}, False)["policy_synced"])

    def test_status_file_replaced_as_a_whole_and_failures_keep_previous(self):
        with tempfile.TemporaryDirectory() as directory, patch("gateway.CONSOLE_GID", os.getegid()):
            path = Path(directory, STATUS_NAME)
            publish_status(directory, {"version": 1})
            with path.open() as previous:
                publish_status(directory, {"version": 2})
                self.assertEqual(json.load(previous), {"version": 1})
            with self.assertRaises(ValueError):
                publish_status(directory, {"bad": float("nan")})
            self.assertEqual(json.loads(path.read_text()), {"version": 2})
            self.assertEqual(path.stat().st_mode & 0o777, 0o640)
            self.assertEqual(list(Path(directory).iterdir()), [path])

    def test_blocked_observer_does_not_queue_reconciliations(self):
        gw = Gateway(None, self.net, self.vip, "fake")
        release = threading.Event()
        observer = Observer()
        with tempfile.TemporaryDirectory() as directory, patch("gateway.STATUS_DIR", directory):
            observer.sample = Mock(side_effect=lambda *_: release.wait(2))
            try:
                observer.submit(gw, True)
                first = observer.pending
                observer.submit(gw, True)
                self.assertIs(first, observer.pending)
            finally:
                release.set()
                observer.close()
            observer.sample.assert_called_once()


if __name__ == "__main__":
    unittest.main()
