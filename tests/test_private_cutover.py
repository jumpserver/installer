"""No real Docker commands or external connections in these tests."""
import copy
import json
from pathlib import Path
import runpy
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parent.parent
scripts = ROOT / "scripts"
validate = runpy.run_path(str(scripts / "check-private-access-ports.py"))["validate_plan"]
snapshot = runpy.run_path(str(scripts / "private-access-health.py"))["check_snapshot"]
VIP = "10.203.77.1"


class CutoverTests(unittest.TestCase):
    def test_ordinary_upgrade_needs_no_private_service_or_image(self):
        script = """
            source scripts/gists/web-gateway.sh
            source scripts/gists/conf.sh
            CONFIG_DIR=$1; CONFIG_FILE=$1/config.txt; PROJECT_DIR=$1
            gateway_enabled() { return 1; }
            get_web_gateway() { echo nginx; }
            check_private_access_upgrade
        """
        with tempfile.TemporaryDirectory() as directory:
            for config in ("", "PRIVATE_ACCESS_MODE=", "PRIVATE_ACCESS_MODE=off"):
                with self.subTest(config=config):
                    (Path(directory) / "config.txt").write_text(config + "\n")
                    subprocess.run(["bash", "-c", script, "test", directory], cwd=ROOT, check=True)

    def test_no_silent_publication(self):
        model = {
            "private-auth": {
                "image": "ee", "read_only": True,
                "entrypoint": ["/usr/local/bin/jumpgate", "serve", "/etc/jumpgate/auth.toml"],
                "ports": [{"published": "443", "target": 8443, "protocol": "tcp"}],
            },
            "web": {"image": "ee", "environment": {
                "JMS_WEB_ENGINE": "jumpgate", "JUMPGATE_SSO_ORIGIN": f"https://{VIP}",
                "JUMPGATE_STREAMS": json.dumps({"koko-ssh": {"protocol": "tcp", "bind": "0.0.0.0:2222"}}),
            }},
            "core": {"environment": {
                "JMS_PRIVATE_ACCESS_CONFIG": "/run/private-access/core.json",
                "JMS_PRIVATE_ACCESS_VIP": VIP, "JMS_PRIVATE_ACCESS_GATEWAY": "jms_web",
                "JMS_PRIVATE_ACCESS_MODE": "private", "JMS_JUMPGATE_SSO_ORIGIN": f"https://{VIP}"}},
            "koko": {}, "razor": {}, "xrdp": {},
        }
        validate(model)
        for name in ("core", "web", "koko", "razor", "xrdp", "private-auth"):
            bad = copy.deepcopy(model)
            bad[name]["ports"] = [{"published": "8443", "target": 8443, "protocol": "tcp"}]
            with self.subTest(service=name), self.assertRaises(ValueError):
                validate(bad)
        for name, field, value in (
            ("core", "JMS_PRIVATE_ACCESS_MODE", "pilot"),
            ("core", "JMS_PRIVATE_ACCESS_VIP", "10.203.77.9"),
            ("core", "JMS_PRIVATE_ACCESS_GATEWAY", "public"),
            ("core", "JMS_JUMPGATE_SSO_ORIGIN", "https://public.example"),
            ("web", "JUMPGATE_STREAMS", '{"custom": {}}'),
            ("web", "JMS_WEB_ENGINE", "nginx"),
        ):
            bad = copy.deepcopy(model)
            bad[name]["environment"][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                validate(bad)

    def test_live_proof_must_postdate_cutover(self):
        now = int(time.time())
        peer = dict(last_handshake_at_ms=now*1000, rx_bytes=3000, tx_bytes=6000,
                    expires_at_ms=(now+120)*1000)
        state = dict(version=1, observed_at_ms=now*1000, policy_synced=True, service_ip=VIP, peers=[peer])
        snapshot(state, VIP, True, now-5)
        for changed in (dict(peers=[]), dict(policy_synced=False), dict(observed_at_ms=(now-10)*1000),
                        dict(peers=[dict(peer, tx_bytes=0)]), dict(peers=[dict(peer, expires_at_ms=0)]),
                        dict(peers=[dict(peer, last_handshake_at_ms=(now-10)*1000)])):
            with self.assertRaises(ValueError):
                snapshot({**state, **changed}, VIP, True, now-5)

    def test_upgrade_fails_closed_before_stopping(self):
        with tempfile.TemporaryDirectory() as d:
            base = Path(d) / "private-access"
            base.mkdir()
            (base / "active").touch()
            (base / "private-only").touch()
            def allowed(mode, engine):
                script = """
                    source scripts/gists/web-gateway.sh
                    source scripts/gists/conf.sh
                    CONFIG_DIR=$1; CONFIG_FILE=$1/config.txt; PROJECT_DIR=$PWD
                    log_error() { echo "$*" >&2; }
                    gateway_enabled() { return 0; }
                    chosen=$2
                    get_web_gateway() { echo "$chosen"; }
                    private_access_guard
                """
                (base.parent / "config.txt").write_text(f"PRIVATE_ACCESS_MODE={mode}\nHTTPS_PORT=443\n")
                return subprocess.run(["bash", "-c", script, "test", d, engine], cwd=ROOT,
                                      capture_output=True).returncode == 0
            self.assertTrue(allowed("private", "jumpgate"))
            self.assertFalse(allowed("private", "nginx"))
            for mode in ("off", "pilot", "unknown"):
                self.assertFalse(allowed(mode, "jumpgate"))
            (base / "pending").touch()
            self.assertFalse(allowed("private", "jumpgate"))
            (base / "pending").unlink()
            (base / "private-only").unlink()
            self.assertFalse(allowed("private", "jumpgate"))
            self.assertTrue(allowed("pilot", "jumpgate"))


if __name__ == "__main__":
    unittest.main()
