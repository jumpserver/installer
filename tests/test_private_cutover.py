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
    def test_setup_network_is_transactional(self):
        """Exercise the real setup argument parser and EXIT traps with no host services."""
        group = "29ce16bb-dc50-46e8-a73b-682196f67ed9"
        options = ["--network", "10.25.1.0/24", "10.25.1.1", "4443"]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "private-access").mkdir()
            assets = root / "assets" / "private-access"
            assets.mkdir(parents=True)
            (assets / "install.sh").write_text("exit 0\n")
            (assets / "pilot_group.py").touch()
            script = (scripts / "private-access.sh").read_text()
            (root / "private-access.sh").write_text(
                script.replace("conf=/etc/jumpserver/private-access", 'conf="$CONFIG_DIR"'))
            (root / "utils.sh").write_text(r"""
PROJECT_DIR=$PWD; SCRIPT_DIR=$PWD; CONFIG_DIR=$PWD; CONFIG_FILE=$PWD/config.txt; VERSION=mock
gateway_enabled(){ :; }; gateway_lock(){ :; }; private_access_guard(){ :; }
gateway_core_issuer_mount(){ :; }; private_access_trusted_proxies(){ :; }
get_web_gateway(){ echo jumpgate; }; get_image_namespace(){ echo mock; }
get_config_or_env(){ echo "$PWD"; }; gateway_image(){ echo mock; }
get_config(){ case "$1" in
  CURRENT_VERSION) echo mock;; HTTPS_PORT) echo 443;; SERVER_NAME) echo 192.0.2.10;;
  PRIVATE_ACCESS_MODE) cat mode;; *) echo "${2:-}";; esac; }
set_config(){ echo "$1=$2" >> "$CONFIG_FILE"; }
docker(){ if [[ "$*" == *PILOT_USER=* ]]; then cat group; fi; }
systemctl(){ :; }
get_docker_compose_cmd_line(){ echo compose; }
compose(){ [[ ! -f fail-apply ]]; }
python3(){
  [[ "$1" == -c ]] && return 0
  echo "$@" > arguments
  if [[ "$*" == *--pool* ]]; then echo SERVICE_VIP=10.25.1.1 > "$conf/gateway.env"; fi
  [[ ! -f fail-prepare ]]
}
""")
            (root / "group").write_text(group)
            for failure in ("prepare", "apply", "pilot", "success", "legacy"):
                with self.subTest(failure=failure):
                    (root / "mode").write_text("pilot" if failure == "pilot" else "off")
                    (root / "config.txt").write_text("original\n")
                    (root / "gateway.env").write_text("SERVICE_VIP=10.203.77.1\n")
                    marker = root / ("fail-" + failure)
                    marker.touch()
                    args = [group] if failure == "legacy" else [
                        *options, "--user", "pilot", "192.0.2.10:4443"]
                    result = subprocess.run(["bash", "private-access.sh", "setup", *args],
                                            cwd=root, capture_output=True, timeout=10)
                    marker.unlink()
                    self.assertEqual(result.returncode == 0, failure in ("success", "legacy"), result.stderr)
                    if failure == "success":
                        self.assertIn("--vip 10.25.1.1 --pool 10.25.1.0/24 --udp-port 4443",
                                      (root / "arguments").read_text())
                        self.assertIn("PRIVATE_ACCESS_ENDPOINT=192.0.2.10:4443",
                                      (root / "config.txt").read_text())
                    elif failure == "legacy":
                        self.assertNotIn("--pool", (root / "arguments").read_text())
                    else:
                        self.assertEqual((root / "config.txt").read_text(), "original\n")
                    expected = "10.25.1.1" if failure == "success" else "10.203.77.1"
                    self.assertEqual((root / "gateway.env").read_text(), f"SERVICE_VIP={expected}\n")
                    self.assertFalse(list(root.glob(".gateway.env.*")))

    def test_only_upgrade_can_preflight_another_route_format(self):
        script = r"""
            set -e
            source scripts/gists/web-gateway.sh
            PROJECT_DIR=$PWD; SCRIPT_DIR=$PWD/scripts; VERSION=test
            private_access_guard(){ :; }; gateway_enabled(){ :; }
            live_gateway(){ echo jumpgate; }; get_web_gateway(){ echo jumpgate; }
            get_config(){ echo private; }; get_config_or_env(){ echo "$PWD"; }
            gateway_incompatibility(){ :; }; gateway_prepare_files(){ :; }
            get_docker_compose_cmd_line(){ echo compose; }
            compose(){ echo '{"services":{"core":{"image":"mock"}}}'; }
            sh(){ :; }; bash(){ :; }; docker(){ :; }
            private_access_auth_config(){ echo "$1"; return 1; }
            if plan_web_gateway "$1"; then exit 1; fi
        """
        for phase in ("", "install", "preflight", "upgrade"):
            result = subprocess.run(["bash", "-c", script, "test", phase], cwd=ROOT,
                                    capture_output=True, text=True, check=True)
            flag = "--check-upgrade" if phase in ("preflight", "upgrade") else "--check"
            self.assertEqual(result.stdout.strip(), flag)

    def test_failed_auth_check_keeps_trial_recovery(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            state = root / "private-access"
            state.mkdir()
            for name in ("pending", "pending.sha256", "private-only"):
                (state / name).write_text("trial")
            (root / "private-access.sh").write_bytes((scripts / "private-access.sh").read_bytes())
            (root / "utils.sh").write_text(r"""
CONFIG_DIR=$PWD; CONFIG_FILE=$PWD/config.txt; SCRIPT_DIR=$PWD; VERSION=test
gateway_enabled(){ :; }; gateway_lock(){ :; }; get_web_gateway(){ echo jumpgate; }
get_config_or_env(){ echo "$PWD"; }; get_docker_compose_cmd_line(){ echo true; }
get_config(){ case "$1" in CURRENT_VERSION) echo test;; PRIVATE_ACCESS_MODE) echo private;; esac; }
sha256sum(){ :; }; python3(){ :; }; docker(){ :; }
systemctl(){ if [[ "$1" == stop ]]; then touch stopped; fi; }
private_access_auth_config(){ echo "$1" > checked; return 1; }
""")
            for action in ("doctor", "confirm"):
                result = subprocess.run(["bash", "private-access.sh", action], cwd=root,
                                        timeout=5, capture_output=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual((root / "checked").read_text().strip(), "--check")
                (root / "checked").unlink()
                self.assertFalse((root / "stopped").exists())
                for name in ("pending", "pending.sha256", "private-only"):
                    self.assertEqual((state / name).read_text(), "trial")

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
