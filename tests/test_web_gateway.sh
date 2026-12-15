#!/usr/bin/env bash
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test_helper.sh"
cd "$TEST_ROOT"
export JS_CONFIG_DIR="$TEST_TMP_ROOT/gateway-test"
mkdir -p "$JS_CONFIG_DIR"
cp config-example.txt "$JS_CONFIG_DIR/config.txt"
. ./scripts/utils.sh
set_config VOLUME_DIR "$JS_CONFIG_DIR/data"
set_config HTTP_PORT 19880
set_config HTTPS_PORT 19443
set_config CAP_ADDON 1
set_config JUMPWAF_SSO_ORIGIN https://gateway.example:19443
export VERSION=v5.3.0-ce USE_XPACK=0 JUMPWAF_BUNDLED=1 WEB_GATEWAY=jumpwaf
export NAMESPACE=offline/jms HOSTNAME=test-host
for edition in ce stale-ce flag-disabled old; do
  (
    case "$edition" in
      stale-ce) USE_XPACK=1 ;;
      flag-disabled) VERSION=v5.3.0-ee ;;
      old) VERSION=v5.2.0-ee USE_XPACK=1 JUMPWAF_BUNDLED=0 ;;
    esac
    assert_eq nginx "$(get_web_gateway)"
    cmd=$(get_docker_compose_cmd_line)
    assert_contains "$cmd" 'compose/web.yml'
    [[ "$cmd" != *jumpwaf* ]] || fail "$edition must ignore an EE gateway setting"
    images=$(OFFLINE_IMAGE_SERVICES=web,jumpwaf get_images)
    [[ "$images" != *jumpwaf* ]] || fail "$edition must never pull the private gateway"
  )
done
printf 'PASS: CE, stale EE settings and unbundled releases retain NGINX\n'

export VERSION=v5.3.0-rc.1-ee USE_XPACK=1
unset WEB_GATEWAY
assert_eq jumpwaf "$(get_web_gateway)"
cmd=$(get_docker_compose_cmd_line)
for overlay in web.jumpwaf.yml web.jumpwaf.https.yml web.http.yml core.jumpwaf.yml cap_addon.core.yml; do
  assert_contains "$cmd" "compose/$overlay"
done
[[ "$cmd" != *'compose/web.yml'* && "$cmd" != *'compose/web.https.yml'* ]] || fail 'two Web definitions'
images=$(OFFLINE_IMAGE_SERVICES='web,jumpwaf,web' get_images)
for service in web jumpwaf; do
  assert_eq 1 "$(tr ' ' '\n' <<<"$images" |grep -Fxc "offline/jms/$service:$VERSION")"
done
[[ "$(WEB_GATEWAY=nginx get_images)" != *jumpwaf* ]] || fail 'explicit NGINX must be recoverable without the gateway image'
[[ "$(WEB_ENABLED=0 get_docker_compose_cmd_line)" != *jumpwaf* ]] || fail 'disabled Web must not grant Core a socket'
[[ "$(JUMPWAF_BUNDLED=0 get_docker_compose_cmd_line)" != *jumpwaf* ]] || fail 'old package must not request overlay'
if (WEB_GATEWAY=invalid get_docker_compose_cmd_line) 2>/dev/null; then fail 'invalid explicit gateway'; fi

if docker compose version >/dev/null 2>&1; then
  gen_safe_config >/dev/null
  ${cmd} --env-file "$CONFIG_FILE" config --format json >"$JS_CONFIG_DIR/compose.json"
  python3 - "$JS_CONFIG_DIR/compose.json" <<'PY'
import json, sys
services = json.load(open(sys.argv[1]))['services']
web = services['web']
assert web['image'] == 'offline/jms/jumpwaf:v5.3.0-rc.1-ee'
assert sorted((int(p['published']), p['target']) for p in web['ports']) == [(19443, 443), (19880, 80)]
assert web['read_only'] and sorted(web['cap_add']) == ['SETGID', 'SETUID']
assert all(p['target'] not in ('/etc/nginx/cert', '/var/log/nginx') for p in web['volumes'])
assert services['core']['environment']['JMS_JUMPWAF_SSO_ORIGIN'] == 'https://gateway.example:19443'
for name, svc in services.items():
    destinations = {v['target']: v for v in svc.get('volumes', [])}
    if name == 'core':
        assert destinations['/run/jumpwaf-sso']['read_only']
    if name != 'web':
        assert not destinations.keys() & {'/run/jumpwaf', '/run/jumpwaf-bootstrap', '/etc/jumpwaf/config'}
    if name not in ('core', 'web'):
        assert '/run/jumpwaf-sso' not in destinations
PY
fi
printf 'PASS: EE package keeps the rollback image, ports and separate issuer socket\n'

remove_config JUMPWAF_SSO_ORIGIN
live_gateway() { echo nginx; }
docker() {
  [[ "$1" == inspect && "$4" == jms_web ]] || return 1
  echo /etc/nginx/cert
}
check_web_gateway() { [[ "$1" == nginx || "$1" == jumpwaf ]]; }
plan_web_gateway upgrade
assert_eq "$VERSION" "$pending_gateway"
assert_eq 0 "$(has_config WEB_GATEWAY)" 'preflight modified config'
plan_web_gateway install
assert_eq '' "$pending_gateway" 'fresh EE must never fall back silently'
USE_LB=0 plan_web_gateway upgrade >/dev/null
assert_eq nginx "$planned_gateway"
assert_eq '' "$pending_gateway"
USE_LB=0 JUMPWAF_TRUSTED_PROXIES=192.0.2.5/32 plan_web_gateway upgrade
assert_eq jumpwaf "$planned_gateway"
assert_eq "$VERSION" "$pending_gateway"
WEB_GATEWAY=jumpwaf plan_web_gateway upgrade
assert_eq '' "$pending_gateway" 'manual selection must never fall back silently'
plan_web_gateway upgrade
persist_web_gateway
assert_eq "$VERSION" "$(get_config WEB_GATEWAY_MIGRATION_PENDING)"
check_gateway_health() { return 1; }
apply_gateway() { echo "$1" >>"$JS_CONFIG_DIR/switches"; }
if finish_web_gateway 2>/dev/null; then fail 'a recovered migration must report failure'; fi
assert_eq nginx "$(get_config WEB_GATEWAY)"
assert_eq 0 "$(has_config WEB_GATEWAY_MIGRATION_PENDING)"
assert_eq nginx "$(cat "$JS_CONFIG_DIR/switches")"
set_config WEB_GATEWAY jumpwaf
set_config WEB_GATEWAY_MIGRATION_PENDING "$VERSION"
check_gateway_health() { return 0; }
finish_web_gateway
assert_eq 0 "$(has_config WEB_GATEWAY_MIGRATION_PENDING)"
check_gateway_health() { return 1; }
if finish_web_gateway; then fail 'failed established gateway must return nonzero'; fi
assert_eq jumpwaf "$(get_config WEB_GATEWAY)"
assert_eq nginx "$(cat "$JS_CONFIG_DIR/switches")" 'established WAF must never be downgraded automatically'
printf 'PASS: auto migration, manual selection and one-time health rollback\n'

# Multi-service Compose failures are not a reason to replace a running WAF.
set_config WEB_GATEWAY_MIGRATION_PENDING "$VERSION"
live_gateway() { echo jumpwaf; }
docker() { echo 'running|'; }
recover_first_gateway stack
assert_eq jumpwaf "$(get_config WEB_GATEWAY)"
docker() { echo 'created|unable to start Web'; }
recover_first_gateway stack 2>/dev/null
assert_eq nginx "$(get_config WEB_GATEWAY)"
assert_eq 0 "$(has_config WEB_GATEWAY_MIGRATION_PENDING)"
set_config WEB_GATEWAY jumpwaf
recover_first_gateway web
assert_eq jumpwaf "$(get_config WEB_GATEWAY)"
printf 'PASS: failed Web creation is distinct from unrelated Compose errors\n'

# Local application failures must never trigger an automatic NGINX downgrade.
(
  set_config WEB_GATEWAY_MIGRATION_PENDING "$VERSION"
  set_config CONTAINER_HEALTH_TIMEOUT 0
  : >"$JS_CONFIG_DIR/switches"
  check_gateway_health() { return 0; }
  docker() { [[ "$1" == inspect && "$4" != "$failed" ]] && echo healthy; }
  timeout() { [[ "$*" == '5 docker exec jms_koko check http://localhost:8083/kael/health/ready' && "$failed" != kael ]]; }
  for failed in jms_core jms_koko jms_razor kael; do
    if finish_web_gateway stack >/dev/null 2>&1; then fail "startup ignored $failed"; fi
    assert_eq jumpwaf "$(get_config WEB_GATEWAY)"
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
mkdir -p "$volume"/jumpwaf/{config,bootstrap}
printf 'active\n' >"$volume"/jumpwaf/config/gateway.toml
printf 'baseline\n' >"$volume"/jumpwaf/config/gateway.toml.installer-defaults
printf 'do-not-copy\n' >"$volume"/jumpwaf/bootstrap/initial-password
backup_config >/dev/null
snapshot=$backup_config_file.jumpwaf
file_mode() { python3 -c 'import os,stat,sys;print(format(stat.S_IMODE(os.stat(sys.argv[1]).st_mode),"o"))' "$1"; }
assert_eq 700 "$(file_mode "$snapshot")"
for filename in gateway.toml gateway.toml.installer-defaults; do
  assert_eq 600 "$(file_mode "$snapshot/$filename")"
  cmp "$snapshot/$filename" "$volume/jumpwaf/config/$filename"
done
assert_eq 2 "$(find "$snapshot" -type f | awk 'END {print NR}')"
ln -sf ../bootstrap/initial-password "$volume"/jumpwaf/config/gateway.toml
if python3 "$SCRIPT_DIR/jumpwaf-prepare.py" --backup "$volume" "$snapshot.bad" 2>/dev/null; then
  fail "gateway backups must not dereference a symlink"
fi
[[ ! -e "$snapshot.bad" ]] || fail "unexpected partial backup"
printf 'PASS: backup snapshots the active policy and baseline without following links\n'

(
  unset WEB_GATEWAY
  export VERSION=v5.3.0-ee USE_XPACK=1 JUMPWAF_BUNDLED=1
  set_config WEB_GATEWAY jumpwaf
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
