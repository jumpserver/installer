#!/usr/bin/env bash
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test_helper.sh"
. "${TEST_ROOT}/scripts/gists/common.sh"
. "${TEST_ROOT}/scripts/gists/conf.sh"
. "${TEST_ROOT}/scripts/gists/jdmc.sh"
. "${TEST_ROOT}/scripts/gists/web-gateway.sh"

export LC_ALL=C
# The installer runs as root. In CI, check ownership against the test user.
if (( EUID != 0 )); then
  find() {
    local args=() arg prev=''
    for arg in "$@"; do
      if [[ "$prev" == -uid && "$arg" == 0 ]]; then arg=$EUID; fi
      args+=("$arg")
      prev=$arg
    done
    command find "${args[@]}"
  }
fi

work=$(mktemp -d "$TEST_TMP_ROOT/jdmc.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
node="$work/jdmc/.installer"
mkdir -p "$node" "$work/config/core"
jdmc_prepare_transport "$node" "$work/config/core"

ca="$work/config/core/callback-ca.crt"
leaf="$node/transport/callback/server.crt"
cmp "$node/transport/ca.crt" "$ca"
# Older openssl verify versions can accept certificates with missing identifiers.
assert_contains "$(openssl x509 -in "$ca" -noout -text)" 'X509v3 Subject Key Identifier:'
assert_contains "$(openssl x509 -in "$leaf" -noout -text)" 'X509v3 Authority Key Identifier:'
openssl verify -x509_strict -purpose sslserver -verify_hostname jdmc.host.internal -CAfile "$ca" "$leaf"
printf 'PASS: new JDMC callback certificates contain the key identifiers required by Core\n'

# Capture the JDMC input to jumpgate-prepare.py without chown or Docker in CI.
CONFIG_DIR="$work/config"
CONFIG_FILE="$CONFIG_DIR/config.txt"
SCRIPT_DIR="$TEST_ROOT/scripts"
VOLUME_DIR="$work/jumpserver"
VERSION=v5.4.0-ee USE_XPACK=1 JUMPGATE_BUNDLED=1
unset JUMPGATE_JDMC_CERT JUMPWAF_JDMC_CERT JUMPGATE_JDMC_SERVER_NAME JUMPWAF_JDMC_SERVER_NAME
touch "$CONFIG_FILE"
gateway_trust() (
  python3() { printf '%s\n' "$9"; }
  WEB_GATEWAY=$1 gateway_prepare_files --prepare test/web
)

issuer="$node/transport/ca.crt"
assert_eq "$issuer" "$(gateway_trust nginx)" "NGINX needs JDMC's issuing CA"
openssl verify -purpose sslserver -verify_hostname jdmc.host.internal -trusted "$(gateway_trust nginx)" "$leaf"
assert_eq "$leaf" "$(gateway_trust jumpgate)" "JumpGate pins the callback leaf"
assert_eq "$issuer" "$(gateway_trust nginx)" "switching back must select the CA again"

# A damaged managed chain must fail before publishing a new trust file.
mv "$leaf" "$leaf.saved"
if gateway_trust nginx >/dev/null 2>&1; then fail 'missing callback certificate accepted'; fi
mv "$leaf.saved" "$leaf"
mv "$issuer" "$issuer.saved"
if gateway_trust nginx >"$work/errors" 2>&1; then fail 'missing node CA accepted'; fi
assert_contains "$(cat "$work/errors")" "Cannot verify the JDMC callback certificate"
openssl req -new -x509 -nodes -newkey rsa:2048 -subj '/CN=JumpServer JDMC node CA' \
  -keyout "$work/unrelated.key" -out "$issuer" >/dev/null 2>&1
if gateway_trust nginx >/dev/null 2>&1; then fail 'unrelated node CA accepted'; fi
assert_eq "$leaf" "$(gateway_trust jumpgate)"

# Overrides, including the original pilot variables, bypass managed selection.
printf 'JUMPWAF_JDMC_CERT=/custom/pilot.pem\n' >"$CONFIG_FILE"
assert_eq /custom/pilot.pem "$(gateway_trust nginx)"
printf 'JUMPGATE_JDMC_CERT=/custom/trust.pem\n' >>"$CONFIG_FILE"
for engine in nginx jumpgate; do
  assert_eq /custom/trust.pem "$(gateway_trust "$engine")"
done
printf 'JUMPGATE_JDMC_SERVER_NAME=jdmc.example.org\n' >"$CONFIG_FILE"
assert_eq '' "$(gateway_trust nginx)" "custom host must not use managed credentials"
: >"$CONFIG_FILE"
mv "$node/transport" "$work/previous"
for engine in nginx jumpgate; do
  assert_eq '' "$(gateway_trust "$engine")" "leave legacy self-signed discovery to the renderer"
done
printf 'PASS: Web gateways select JDMC trust per engine and preserve legacy settings\n'

# An unchanged Compose declaration otherwise leaves the old trust in memory.
(
  WEB_GATEWAY=nginx CORE_ENABLED=0
  tls="$VOLUME_DIR/nginx/data/tls"
  mkdir -p "$tls"
  cp "$work/previous/callback/server.crt" "$tls/jdmc.crt"
  get_docker_compose_cmd_line() { echo echo; }
  handoff_gateway_streams() { :; }
  check_gateway_health() { :; }
  prepare_web_gateway() { cp "$ca" "$tls/new" && mv "$tls/new" "$tls/jdmc.crt"; }
  assert_eq 'up -d --pull never --no-deps --force-recreate web' "$(apply_gateway)"
  prepare_web_gateway() { :; }
  assert_eq 'up -d --pull never --no-deps web' "$(apply_gateway)"
  WEB_GATEWAY=jumpgate
  assert_eq 'up -d --pull never --no-deps web' "$(apply_gateway)"
)
printf 'PASS: gateway apply refreshes NGINX only when JDMC trust changes\n'
