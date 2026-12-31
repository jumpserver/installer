#!/usr/bin/env bash
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test_helper.sh"
cd "$TEST_ROOT"
python3 -B tests/test_jumpgate_streams.py
python3 -B tests/test_gateway_fragments.py
python3 -B tests/test_gateway_drain.py
printf 'PASS: stream plans, backend handover, trust boundaries and live publication checks\n'
export JS_CONFIG_DIR="$TEST_TMP_ROOT/gateway-test"
mkdir -p "$JS_CONFIG_DIR"
cp config-example.txt "$JS_CONFIG_DIR/config.txt"
. ./scripts/utils.sh
set_config VOLUME_DIR "$JS_CONFIG_DIR/data"
set_config HTTP_PORT 19880
set_config HTTPS_PORT 19443
set_config CAP_ADDON 1
set_config JUMPGATE_SSO_ORIGIN https://gateway.example:19443
export VERSION=v5.3.0-ce USE_XPACK=0 JUMPGATE_BUNDLED=1 WEB_GATEWAY=jumpgate
export NAMESPACE=offline/jms HOSTNAME=test-host
for edition in ce stale-ce flag-disabled old; do
  (
    case "$edition" in
      stale-ce) USE_XPACK=1 ;;
      flag-disabled) VERSION=v5.3.0-ee ;;
      old) VERSION=v5.2.0-ee USE_XPACK=1 JUMPGATE_BUNDLED=0 ;;
    esac
    assert_eq nginx "$(get_web_gateway)"
    cmd=$(get_docker_compose_cmd_line)
    assert_contains "$cmd" 'compose/web.yml'
    [[ "$cmd" != *"compose/private-"* ]] || fail "unexpected private overlay for $edition"
    [[ "$cmd" != *jumpgate* ]] || fail "$edition must ignore an EE gateway setting"
    images=$(OFFLINE_IMAGE_SERVICES=web,jumpgate get_images)
    [[ "$images" != *jumpgate* ]] || fail "$edition must never pull the private gateway"
  )
done
printf 'PASS: CE, stale EE settings and unbundled releases retain NGINX\n'

export VERSION=v5.3.0-rc.1-ee USE_XPACK=1
unset WEB_GATEWAY
# The file supplied to Compose still contains the original host path. A
# subsequent JDMC replay must receive the same relative names as preflight.
(
  unset SSL_CERTIFICATE SSL_CERTIFICATE_KEY
  set_config SSL_CERTIFICATE "$CONFIG_DIR/nginx/cert/live/y5.crt"
  set_config SSL_CERTIFICATE_KEY "/etc/nginx/cert/live/y5.key"
  cp "$CONFIG_FILE" "$CONFIG_DIR/before"
  for engine in jumpgate nginx; do
    cmd=$(WEB_GATEWAY="$engine" get_docker_compose_cmd_line)
    [[ "$cmd" != *"compose/private-"* ]] || fail "unexpected private overlay for $engine"
    if docker compose version >/dev/null 2>&1; then
      gen_safe_config >/dev/null
      ${cmd} --env-file "$CONFIG_FILE" config --format json | python3 -c '
import json,sys
env = json.load(sys.stdin)["services"]["web"]["environment"]
assert env["SSL_CERTIFICATE"] == "live/y5.crt"
assert env["SSL_CERTIFICATE_KEY"] == "live/y5.key"
'
    fi
    cmp "$CONFIG_DIR/before" "$CONFIG_FILE"
  done
  remove_config SSL_CERTIFICATE
  remove_config SSL_CERTIFICATE_KEY
)
printf 'PASS: legacy TLS paths normalized in EE Web Compose and preserved in config.txt\n'
(
  export JS_CONFIG_DIR="$TEST_TMP_ROOT/private-gateway"
  export CONFIG_DIR="$JS_CONFIG_DIR" CONFIG_FILE="$JS_CONFIG_DIR/config.txt"
  export CONFIG_SAFE_FILE="$JS_CONFIG_DIR/config_safe.txt" COMPOSE_ENV_FILES="$CONFIG_FILE"
  mkdir -p "$CONFIG_DIR/private-access"
  cp config-example.txt "$CONFIG_FILE"
  set_config VOLUME_DIR "$CONFIG_DIR/data"
  set_config HTTPS_PORT 443
  set_config SERVER_NAME login.example.org
  set_config JUMPGATE_SSO_ORIGIN https://login.example.org
  set_config WEB_GATEWAY jumpgate
  set_config PRIVATE_ACCESS_VIP 10.203.77.1
  set_config CURRENT_VERSION "$VERSION"
  gen_safe_config >/dev/null
  # Shell overrides must not change the policy chosen by the installer.
  export PRIVATE_ACCESS_MODE=private
  ordinary=$(get_docker_compose_cmd_line)
  [[ "$ordinary" != *"compose/private-"* ]] || fail 'an export enabled private access'
  set_config PRIVATE_ACCESS_MODE pilot
  if get_docker_compose_cmd_line >/dev/null 2>&1; then fail 'unprovisioned pilot'; fi
  touch "$CONFIG_DIR/private-access/active"
  export PRIVATE_ACCESS_VIP=10.203.77.99
  pilot=$(get_docker_compose_cmd_line)
  assert_contains "$pilot" 'compose/private-access.yml'
  [[ "$pilot" != *'compose/private-only.yml'* ]] || fail 'pilot closed public ports'
  if WEB_GATEWAY=nginx get_docker_compose_cmd_line >/dev/null 2>&1; then fail 'pilot allowed nginx'; fi
  if docker compose version >/dev/null 2>&1; then
    ${ordinary} config --format json >"$CONFIG_DIR/ordinary.json"
    ${pilot} config --format json >"$CONFIG_DIR/pilot.json"
    python3 - "$CONFIG_DIR" <<'PY'
import json, sys
from pathlib import Path
base, pilot = [json.loads((Path(sys.argv[1]) / name).read_text())["services"]
               for name in ("ordinary.json", "pilot.json")]
assert base.keys() == pilot.keys() and "private-auth" not in pilot
assert base["core"]["image"] == pilot["core"]["image"]
assert "JMS_PRIVATE_ACCESS_CONFIG" not in base["core"]["environment"]
assert "JMS_PRIVATE_ACCESS_VIP" not in base["core"]["environment"]
assert "JMS_PRIVATE_ACCESS_GATEWAY" not in base["core"]["environment"]
assert pilot["core"]["environment"]["JMS_PRIVATE_ACCESS_MODE"] == "pilot"
assert pilot["core"]["environment"]["JMS_PRIVATE_ACCESS_VIP"] == "10.203.77.1"
assert pilot["core"]["environment"]["JMS_PRIVATE_ACCESS_GATEWAY"] == "jms_web"
assert all(base[k].get("ports") == pilot[k].get("ports") for k in base)
PY
    set_config PRIVATE_ACCESS_MODE private
    export PRIVATE_ACCESS_MODE=pilot
    if get_docker_compose_cmd_line >/dev/null 2>&1; then fail 'private-only without verification'; fi
    touch "$CONFIG_DIR/private-access/private-only"
    private=$(get_docker_compose_cmd_line)
    ${private} config --format json | python3 scripts/check-private-access-ports.py
    set_config PRIVATE_ACCESS_MODE off
    if get_docker_compose_cmd_line >/dev/null 2>&1; then fail 'silent public fallback'; fi
  fi
)
printf 'PASS: private access requires explicit activation and preserves ordinary mappings in pilot mode\n'
# A live pilot must retain its mounts and old variables on first upgrade.
(
  export JS_CONFIG_DIR="$TEST_TMP_ROOT/legacy-gateway"
  export CONFIG_DIR="$JS_CONFIG_DIR" CONFIG_FILE="$JS_CONFIG_DIR/config.txt"
  mkdir -p "$CONFIG_DIR/jumpwaf" "$CONFIG_DIR/data/jumpwaf/config"
  cp config-example.txt "$CONFIG_FILE"
  set_config VOLUME_DIR "$CONFIG_DIR/data"
  set_config WEB_GATEWAY jumpwaf
  set_config HTTPS_PORT 19443
  set_config JUMPWAF_SSO_ORIGIN https://legacy.example:19443
  set_config JUMPWAF_TRUSTED_PROXIES 192.0.2.50/32
  set_config JUMPWAF_LOG_RETENTION_DAYS 17
  set_config JUMPWAF_STREAM_SUBNET 172.30.253.248/29
  printf 'active-old\n' >"$CONFIG_DIR/data/jumpwaf/config/gateway.toml"
  printf 'defaults-old\n' >"$CONFIG_DIR/data/jumpwaf/config/gateway.toml.installer-defaults"
  printf '{}\n' >"$CONFIG_DIR/jumpwaf/streams.json"
  assert_eq jumpgate "$(get_web_gateway)"
  assert_eq jumpwaf "$(gateway_data_name)"
  assert_eq 192.0.2.50/32 "$(get_config_or_env JUMPGATE_TRUSTED_PROXIES)"
  assert_eq 192.0.2.50/32 "$(USE_LB=0 private_access_trusted_proxies)"
  assert_eq '' "$(USE_LB=1 private_access_trusted_proxies)"
  assert_eq '' "$(JUMPGATE_TRUSTED_PROXIES= get_config_or_env JUMPGATE_TRUSTED_PROXIES)"
  cmd=$(get_docker_compose_cmd_line)
  assert_contains "$cmd" "JMS_GATEWAY_DIR=jumpwaf"
  assert_contains "$cmd" "compose/core.jumpgate.yml"
  if docker compose version >/dev/null 2>&1; then
    gen_safe_config >/dev/null
    ${cmd} --env-file "$CONFIG_FILE" config --format json >"$CONFIG_DIR/old.json"
    python3 - "$CONFIG_DIR/old.json" <<'PY'
import json, os, sys
services = json.load(open(sys.argv[1]))["services"]
web = services["web"]
assert set(v["source"] for v in web["volumes"] if v["target"] == "/etc/jumpgate/config") == {
    os.environ["CONFIG_DIR"] + "/data/jumpwaf/config"}
assert web["environment"]["JUMPGATE_LOG_RETENTION_DAYS"] == "17"
assert web["environment"]["JUMPGATE_TRUSTED_PROXIES"] == "192.0.2.50/32"
assert services["core"]["environment"]["JMS_JUMPGATE_SSO_ORIGIN"] == "https://legacy.example:19443"
assert services["core"]["environment"]["JMS_JUMPWAF_SSO_ORIGIN"] == "https://legacy.example:19443"
assert services["koko"]["environment"]["TRUSTED_PROXY_CIDRS"] == "172.30.253.250/32"
PY
  fi
  printf 'JUMPGATE_TRUSTED_PROXIES=\nJUMPGATE_SSO_ORIGIN=\n' >>"$CONFIG_FILE"
  assert_eq '' "$(get_config_or_env JUMPGATE_TRUSTED_PROXIES)"
  [[ "$(get_docker_compose_cmd_line)" != *core.jumpgate.yml* ]] || fail 'old SSO value re-enabled'
  if docker compose version >/dev/null 2>&1; then
    cmd=$(get_docker_compose_cmd_line)
    ${cmd} --env-file "$CONFIG_FILE" config --format json >"$CONFIG_DIR/disabled.json"
    python3 - "$CONFIG_DIR/disabled.json" <<'PY'
import json, sys
services = json.load(open(sys.argv[1]))["services"]
assert not services["web"]["environment"]["JUMPGATE_TRUSTED_PROXIES"]
assert not services["web"]["environment"]["JUMPGATE_SSO_ORIGIN"]
assert not services["core"]["environment"].get("JMS_JUMPGATE_SSO_ORIGIN")
PY
  fi
  script=$SCRIPT_DIR/jumpgate-prepare.py
  python3 -B "$script" --backup "$CONFIG_DIR/data" "$CONFIG_DIR/snapshot" "$CONFIG_DIR"
  cmp "$CONFIG_DIR/snapshot/streams.json" "$CONFIG_DIR/jumpwaf/streams.json"
  printf 'changed\n' >"$CONFIG_DIR/data/jumpwaf/config/gateway.toml"
  if [[ $EUID == 0 ]]; then
    python3 -B "$script" --restore-policy "$CONFIG_DIR/data" "$CONFIG_DIR/snapshot"
    expected_group=65534
  else
    # Exercise the same restore code without requiring chown to a foreign group on CI.
    expected_group=$(id -g)
    python3 -B - "$script" "$CONFIG_DIR/data" "$CONFIG_DIR/snapshot" <<'PYTEST'
import importlib.util
import os
from pathlib import Path
import sys

sys.path.insert(0, str(Path(sys.argv[1]).resolve().parent))
spec = importlib.util.spec_from_file_location("prepare", sys.argv[1])
prepare = importlib.util.module_from_spec(spec)
spec.loader.exec_module(prepare)
prepare.SERVICE_ID = os.getegid()
prepare.restore_policy(sys.argv[2], sys.argv[3])
PYTEST
  fi
  assert_eq "640:$expected_group" "$(stat -c '%a:%g' "$CONFIG_DIR/data/jumpwaf/config/gateway.toml")"
  grep -qx active-old "$CONFIG_DIR/data/jumpwaf/config/gateway.toml"
  [[ ! -e "$CONFIG_DIR/data/jumpgate" && ! -e "$CONFIG_DIR/jumpgate" ]] || fail 'split state'
  mkdir "$CONFIG_DIR/data/jumpgate"
  if get_docker_compose_cmd_line >/dev/null 2>&1; then fail 'ambiguous storage accepted'; fi
  if python3 -B "$script" --backup "$CONFIG_DIR/data" "$CONFIG_DIR/unsafe" 2>/dev/null; then
    fail 'ambiguous backup accepted'
  fi
)
printf 'PASS: legacy JumpWAF names, Compose mounts, proxy trust, backup, recovery and conflicting storage\n'
assert_eq jumpgate "$(get_web_gateway)"
cmd=$(get_docker_compose_cmd_line)
for overlay in web.jumpgate.yml web.jumpgate.https.yml web.http.yml core.jumpgate.yml cap_addon.core.yml; do
  assert_contains "$cmd" "compose/$overlay"
done
[[ "$cmd" != *'compose/web.yml'* && "$cmd" != *'compose/web.https.yml'* ]] || fail 'two Web definitions'
images=$(OFFLINE_IMAGE_SERVICES='web,jumpgate,web' get_images)
assert_eq 1 "$(tr ' ' '\n' <<<"$images" | grep -Fxc "offline/jms/web:$VERSION")"
[[ "$images" != *'/jumpgate:'* ]] || fail 'EE must not pull a second gateway'
[[ "$(WEB_GATEWAY=nginx get_images)" == "$(get_images)" ]] || fail 'engine selection changed EE images'
nginx_cmd=$(WEB_GATEWAY=nginx get_docker_compose_cmd_line)
assert_contains "$nginx_cmd" "compose/web.nginx.yml"
[[ "$nginx_cmd" != *core.jumpgate.yml* ]] || fail 'legacy Core received a disabled issuer'
[[ "$(WEB_ENABLED=0 get_docker_compose_cmd_line)" != *jumpgate* ]] || fail 'disabled Web must not grant Core a socket'
[[ "$(JUMPGATE_BUNDLED=0 get_docker_compose_cmd_line)" != *jumpgate* ]] || fail 'old package must not request overlay'
if (WEB_GATEWAY=invalid get_docker_compose_cmd_line) 2>/dev/null; then fail 'invalid explicit gateway'; fi

(
  export WEB_GATEWAY=nginx
  docker() {
    if [[ "$1 $2" == "image inspect" && "$*" == *org.jumpserver.core.jumpgate-sso* ]]; then
      [[ "${!#}" == "offline/jms/core:$VERSION" ]] || return 1
      echo live-v1
    else
      command docker "$@"
    fi
  }
  dynamic=$(get_docker_compose_cmd_line)
  assert_contains "$dynamic" 'compose/core.jumpgate.yml'
  assert_contains "$dynamic" 'JMS_GATEWAY_DIR=jumpgate'
  [[ "$(JUMPGATE_SSO_ORIGIN= get_docker_compose_cmd_line)" != *core.jumpgate.yml* ]]
  [[ "$(CORE_ENABLED=0 get_docker_compose_cmd_line)" != *core.jumpgate.yml* ]]
  if docker compose version >/dev/null 2>&1; then
    gen_safe_config >/dev/null
    ${dynamic} --env-file "$CONFIG_FILE" config --format json >"$JS_CONFIG_DIR/dynamic.json"
    ${cmd} --env-file "$CONFIG_FILE" config --format json >"$JS_CONFIG_DIR/live.json"
    python3 - "$JS_CONFIG_DIR/dynamic.json" "$JS_CONFIG_DIR/live.json" <<'PY'
import json, sys
nginx, gate = [json.load(open(p))['services'] for p in sys.argv[1:]]
assert nginx['core'] == gate['core']
for name, service in nginx.items():
    mounts = [v for v in service.get('volumes', []) if v['target'] == '/run/jumpwaf-sso']
    if name == 'core':
        assert len(mounts) == 1 and mounts[0]['read_only']
    else:
        assert not mounts, name
PY
  fi
)
printf 'PASS: live issuer capability keeps the same Core while NGINX has no socket mount\n'

(
  volume=$(get_config VOLUME_DIR)
  mkdir -p "$volume/jumpwaf/sso"
  origin=$(get_config JUMPGATE_SSO_ORIGIN)
  mount="$volume/jumpwaf/sso:false"
  cap=live-v1
  running=sha256:running
  get_docker_compose_cmd_line() { echo echo; }
  handoff_gateway_streams() { :; }
  check_gateway_health() { :; }
  prepare_web_gateway() { :; }
  docker() {
    case "$*" in
      'image inspect '*org.jumpserver.core.jumpgate-sso*sha256:running) echo "$cap" ;;
      'inspect '*'.State.Running'*'jms_core') echo "$running" ;;
      'inspect '*'.Mounts'*'jms_core') echo "$mount" ;;
      'exec jms_core printenv JMS_JUMPGATE_SSO_ORIGIN') echo "$origin" ;;
      *) return 1 ;;
    esac
  }
  web_only='up -d --pull never --no-deps web'
  for WEB_GATEWAY in nginx jumpgate nginx; do
    assert_eq "$web_only" "$(apply_gateway)"
  done
  (
    python3() {
      if [[ "$2" == */gateway_drain.py ]]; then return "$busy"; fi
      command python3 "$@"
    }
    busy=0
    assert_contains "$(apply_gateway 3)" '--no-deps --timeout 3 web'
    busy=1
    assert_contains "$(apply_gateway 3)" "$web_only"
  )
  cap=''
  assert_contains "$(apply_gateway)" '--wait-timeout 180 core'
  mount=''
  assert_eq "$web_only" "$(apply_gateway)"
  WEB_GATEWAY=jumpgate
  assert_contains "$(apply_gateway)" '--wait-timeout 180 core'
  cap=live-v1
  mount="$volume/jumpwaf/sso:false"
  assert_contains "$(JUMPGATE_SSO_ORIGIN=https://new.example apply_gateway)" '--wait-timeout 180 core'
  assert_contains "$(JUMPGATE_SSO_ORIGIN= apply_gateway)" '--wait-timeout 180 core'
  mount="$volume/jumpwaf/sso:true"
  assert_contains "$(apply_gateway)" '--wait-timeout 180 core'
  mount="$volume/wrong/sso:false"
  assert_contains "$(apply_gateway)" '--wait-timeout 180 core'
  running=''
  assert_eq "$web_only" "$(apply_gateway)"
  rmdir "$volume/jumpwaf/sso" "$volume/jumpwaf"
)
printf 'PASS: engine-only switches, old Core, changed origin, disabled SSO, mount drift and stopped Core\n'

(
  export WEB_GATEWAY=nginx
  cert="$CONFIG_DIR/nginx/tls/jdmc-selfsigned.crt"
  mkdir -p "$(dirname "$cert")"
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=jdmc \
    -addext 'subjectAltName=DNS:localhost' -addext 'basicConstraints=critical,CA:FALSE' \
    -keyout "$JS_CONFIG_DIR/legacy.key" -out "$cert" >/dev/null 2>&1
  legacy_cmd=$(get_docker_compose_cmd_line)
  assert_contains "$legacy_cmd" 'JUMPGATE_JDMC_SERVER_NAME=localhost'
  [[ "$(JUMPWAF_JDMC_SERVER_NAME=custom.example get_docker_compose_cmd_line)" == "$nginx_cmd" ]]
  [[ "$(JUMPGATE_JDMC_CERT=/custom/trust.pem get_docker_compose_cmd_line)" == "$nginx_cmd" ]]
  [[ "$(WEB_GATEWAY=jumpgate get_docker_compose_cmd_line)" == "$cmd" ]]
  if docker compose version >/dev/null 2>&1; then
    ${legacy_cmd} --env-file "$CONFIG_FILE" config --format json >"$JS_CONFIG_DIR/legacy.json"
    python3 -c 'import json,sys; assert json.load(sys.stdin)["services"]["web"]["environment"]["JUMPGATE_JDMC_SERVER_NAME"] == "localhost"' <"$JS_CONFIG_DIR/legacy.json"
  fi
  python3() { printf '%s\n' "${JUMPGATE_JDMC_SERVER_NAME:-}"; }
  assert_eq localhost "$(gateway_prepare_files --prepare test/web)"
  rm -f "$cert"
)
printf 'PASS: legacy JDMC self-signed certificate uses the verified localhost SAN in NGINX only\n'

if docker compose version >/dev/null 2>&1; then
  gen_safe_config >/dev/null
  ${cmd} --env-file "$CONFIG_FILE" config --format json >"$JS_CONFIG_DIR/compose.json"
  ${nginx_cmd} --env-file "$CONFIG_FILE" config --format json >"$JS_CONFIG_DIR/nginx.json"
  python3 - "$JS_CONFIG_DIR/compose.json" "$JS_CONFIG_DIR/nginx.json" <<'PY'
import json, sys
services = json.load(open(sys.argv[1]))['services']
fallback = json.load(open(sys.argv[2]))['services']
web, nginx = services['web'], fallback['web']
assert web['image'] == nginx['image'] == 'offline/jms/web:v5.3.0-rc.1-ee'
assert web['ports'] == nginx['ports'] and web['networks'] == nginx['networks']
for name in ('koko', 'razor'):
    assert services[name] == fallback[name]
for service, engine in [(nginx, 'nginx'), (web, 'jumpgate')]:
    assert service['command'] == [engine]
    assert service['labels']['org.jumpserver.gateway'] == service['environment']['JMS_WEB_ENGINE'] == engine
assert 'JUMPGATE_STREAMS' not in nginx['environment']
assert nginx['environment']['JMS_NGINX_STREAMS'].count('proxy_protocol on;') == 5
assert all('jumpgate' not in p['target'] and 'jumpwaf' not in p['target'] for p in nginx['volumes'])
assert all(p.get('read_only') for p in nginx['volumes'] if p['target'] != '/var/log/nginx')
assert not fallback['core']['environment'].get('JMS_JUMPGATE_SSO_ORIGIN')
assert sorted((int(p['published']), p['target']) for p in web['ports']) == [
    (2222, 2222), (3389, 3389), (5001, 5001), (5525, 5525), (15900, 15900), (19443, 443), (19880, 80)]
listeners = json.loads(web['environment']['JUMPGATE_STREAMS'])
for backend in ('koko', 'razor'):
    assert not services[backend].get('ports')
    assert services[backend]['environment']['TRUSTED_PROXY_CIDRS'] == '172.30.255.250/32'
assert len(listeners) == 5
assert all(v['proxy_protocol'] == 'v1' for v in listeners.values())
assert listeners['magnus-database']['endpoints'] == ['razor-jumpwaf:5525']
assert listeners['nec-vnc']['endpoints'] == ['razor-jumpwaf:15900']
assert web['read_only'] and sorted(web['cap_add']) == ['SETGID', 'SETUID']
assert all(p['target'] not in ('/etc/nginx/cert', '/var/log/nginx') for p in web['volumes'])
assert services['core']['environment']['JMS_JUMPGATE_SSO_ORIGIN'] == 'https://gateway.example:19443'
for name, svc in services.items():
    destinations = {v['target']: v for v in svc.get('volumes', [])}
    if name == 'core':
        assert destinations['/run/jumpwaf-sso']['read_only']
    if name != 'web':
        assert not destinations.keys() & {'/run/jumpgate', '/run/jumpgate-bootstrap', '/etc/jumpgate/config'}
    if name not in ('core', 'web'):
        assert '/run/jumpwaf-sso' not in destinations
PY
  (
    set_config KOKO_WEB_PROXY_PORT 127.0.0.1:15001
    set_config KOKO_SSH_PORT 192.0.2.10:22222
    set_config RAZOR_ENABLED 0
    cat >"$JS_CONFIG_DIR/jumpgate/streams.json" <<'JSON'
{"mesh":{"protocol":"udp","published_address":"192.0.2.10:22222","endpoints":["node-a:51820","node-b:51820"]}}
JSON
    cmd=$(get_docker_compose_cmd_line)
    ${cmd} --env-file "$CONFIG_FILE" config --format json >"$JS_CONFIG_DIR/split.json"
    python3 - "$JS_CONFIG_DIR/split.json" <<'PY'
import json, sys
services = json.load(open(sys.argv[1]))["services"]
def publications(service):
    return {(p.get("host_ip"), int(p["published"]), p["protocol"], p["target"]) for p in services[service].get("ports", [])}
assert "razor" not in services
assert publications("koko") == {("127.0.0.1", 15001, "tcp", 5001)}
assert ("192.0.2.10", 22222, "tcp", 2222) in publications("web")
assert ("192.0.2.10", 22222, "udp", 22222) in publications("web")
listeners = json.loads(services["web"]["environment"]["JUMPGATE_STREAMS"])
assert sorted(listeners) == ["koko-ssh", "mesh"]
assert listeners["mesh"]["endpoints"] == ["node-a:51820", "node-b:51820"]
PY
  )
  set_config KOKO_SSH_PORT 2222
  set_config KOKO_WEB_PROXY_PORT 5001
  remove_config RAZOR_ENABLED
  printf 'PASS: loopback isolation, host IP retention, disabled services and shared TCP/UDP numbers\n'
fi
printf 'PASS: single-gateway EE package keeps ports and separate issuer socket\n'

remove_config JUMPGATE_SSO_ORIGIN
live_gateway() { echo nginx; }
docker() {
  if [[ "$1" == image && "$2" == inspect || "$1" == inspect && "$3" == '{{.Image}}' ]]; then
    echo sha256:fixture
    return
  fi
  [[ "$1" == inspect && "$4" == jms_web ]] || return 1
  echo /etc/nginx/cert
}
if USE_LB=0 plan_web_gateway upgrade >/dev/null 2>&1; then fail 'missing trust must block before shutdown'; fi
assert_eq auto "$(get_config WEB_GATEWAY)" 'preflight modified config'
check_web_gateway() { [[ -z "$(gateway_incompatibility)" ]]; }
USE_LB=0 JUMPGATE_TRUSTED_PROXIES=192.0.2.5/32 plan_web_gateway upgrade
assert_eq jumpgate "$planned_gateway"
set_config WEB_GATEWAY nginx
set_config WEB_GATEWAY_MIGRATION_PENDING "$VERSION"
plan_web_gateway upgrade
persist_web_gateway
assert_eq nginx "$(get_config WEB_GATEWAY)"
assert_eq 0 "$(has_config WEB_GATEWAY_MIGRATION_PENDING)"
set_config CURRENT_VERSION "$VERSION"
check_gateway_health() { return 1; }
gateway_prepare_files() { [[ "$1" == --probe && "${probe_fail:-0}" == 0 ]]; }
apply_gateway() { get_web_gateway >>"$JS_CONFIG_DIR/switches"; [[ "$WEB_GATEWAY" != "$fail_engine" ]]; }
if finish_web_gateway 2>/dev/null; then fail 'failed Web health was accepted'; fi
[[ ! -e "$JS_CONFIG_DIR/switches" ]] || fail 'failed start changed gateway'
fail_engine=jumpgate
if probe_fail=1 manage_web_gateway jumpgate >/dev/null 2>&1; then fail 'failed candidate was accepted'; fi
for invalid in 0 -1 03 76 1s; do
  set_config WEB_GATEWAY_SWITCH_TIMEOUT "$invalid"
  if manage_web_gateway jumpgate >/dev/null 2>&1; then fail 'invalid timeout accepted'; fi
done
remove_config WEB_GATEWAY_SWITCH_TIMEOUT
[[ ! -e "$JS_CONFIG_DIR/switches" ]] || fail 'preflight failure stopped the live engine'
if manage_web_gateway jumpgate >/dev/null 2>&1; then fail 'unhealthy switch was accepted'; fi
assert_eq nginx "$(get_config WEB_GATEWAY)"
assert_eq $'jumpgate\nnginx' "$(cat "$JS_CONFIG_DIR/switches")"
fail_engine=none
set_config WEB_GATEWAY jumpgate
manage_web_gateway apply >/dev/null
assert_eq jumpgate "$(get_config WEB_GATEWAY)"
live_gateway() { echo jumpgate; }
set_config WEB_GATEWAY nginx
manage_web_gateway apply >/dev/null
assert_eq nginx "$(get_config WEB_GATEWAY)"
live_gateway() { echo nginx; }
set_config CURRENT_VERSION old-ee
if manage_web_gateway jumpgate >/dev/null 2>&1; then fail 'changed a different release'; fi
assert_eq nginx "$(get_config WEB_GATEWAY)"
set_config CURRENT_VERSION "$VERSION"
manage_web_gateway jumpwaf >/dev/null
assert_eq jumpgate "$(get_config WEB_GATEWAY)"
printf 'PASS: explicit engine selection, persistence and failed-switch restoration\n'

(
  set_config CONTAINER_HEALTH_TIMEOUT 0
  : >"$JS_CONFIG_DIR/switches"
  check_gateway_health() { return 0; }
  docker() { [[ "$1" == inspect && "$4" != "$failed" ]] && echo healthy; }
  timeout() { [[ "$*" == '5 docker exec jms_koko check http://localhost:8083/kael/health/ready' && "$failed" != kael ]]; }
  for failed in jms_core jms_koko jms_razor kael; do
    if finish_web_gateway stack >/dev/null 2>&1; then fail "startup ignored $failed"; fi
    assert_eq jumpgate "$(get_config WEB_GATEWAY)"
    assert_eq 0 "$(has_config WEB_GATEWAY_MIGRATION_PENDING)"
    [[ ! -s "$JS_CONFIG_DIR/switches" ]] || fail 'application failure triggered another switch'
    finish_web_gateway web
  done
  KAEL_ENABLED=0 finish_web_gateway stack
  failed=jms_koko
  KOKO_ENABLED=0 finish_web_gateway stack
  failed=jms_razor
  RAZOR_ENABLED=0 finish_web_gateway stack
  failed=''
  finish_web_gateway stack
)
printf 'PASS: full EE startup waits for local HTTP upstreams without rolling back a healthy gateway\n'

# Preserve policies separately from the main config, with no credential handoff.
set_config CURRENT_VERSION v5.3.0-ee
volume=$(get_config VOLUME_DIR)
mkdir -p "$volume"/jumpgate/{config,bootstrap}
printf 'active\n' >"$volume"/jumpgate/config/gateway.toml
printf 'baseline\n' >"$volume"/jumpgate/config/gateway.toml.installer-defaults
printf 'do-not-copy\n' >"$volume"/jumpgate/bootstrap/initial-password
mkdir -p "$JS_CONFIG_DIR/jumpgate"
printf '{}\n' >"$JS_CONFIG_DIR/jumpgate/streams.json"
backup_config >/dev/null
snapshot=$backup_config_file.jumpgate
file_mode() { python3 -c 'import os,stat,sys;print(format(stat.S_IMODE(os.stat(sys.argv[1]).st_mode),"o"))' "$1"; }
assert_eq 700 "$(file_mode "$snapshot")"
for filename in gateway.toml gateway.toml.installer-defaults; do
  assert_eq 600 "$(file_mode "$snapshot/$filename")"
  cmp "$snapshot/$filename" "$volume/jumpgate/config/$filename"
done
assert_eq 3 "$(find "$snapshot" -type f | awk 'END {print NR}')"
assert_eq 600 "$(file_mode "$snapshot/streams.json")"
cmp "$snapshot/streams.json" "$JS_CONFIG_DIR/jumpgate/streams.json"
ln -sf ../bootstrap/initial-password "$volume"/jumpgate/config/gateway.toml
if python3 "$SCRIPT_DIR/jumpgate-prepare.py" --backup "$volume" "$snapshot.bad" 2>/dev/null; then
  fail "gateway backups must not dereference a symlink"
fi
[[ ! -e "$snapshot.bad" ]] || fail "unexpected partial backup"
printf 'PASS: backup snapshots the active policy and baseline without following links\n'

(
  unset WEB_GATEWAY
  export VERSION=v5.3.0-ee USE_XPACK=1 JUMPGATE_BUNDLED=1
  set_config WEB_GATEWAY jumpgate
  cert_dir="$TEST_TMP_ROOT/initial-certificate"
  mkdir -p "$cert_dir"
  for n in 1 2; do
    generate_initial_web_certificate "$cert_dir/$n.pem" "$cert_dir/$n.key" 2>/dev/null
    openssl verify -CAfile "$cert_dir/$n.pem" -verify_hostname localhost "$cert_dir/$n.pem" >/dev/null
    for address in 127.0.0.1 ::1; do
      openssl verify -CAfile "$cert_dir/$n.pem" -verify_ip "$address" "$cert_dir/$n.pem" >/dev/null
    done
  done
  if cmp -s "$cert_dir/1.key" "$cert_dir/2.key"; then fail 'reused the initial TLS key'; fi
)
printf 'PASS: new EE installations get independent TLS identities for local verification\n'
