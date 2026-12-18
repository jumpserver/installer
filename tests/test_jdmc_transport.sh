#!/usr/bin/env bash
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test_helper.sh"
. "${TEST_ROOT}/scripts/gists/jdmc.sh"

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
mkdir -p "$work/.installer" "$work/config/core"
jdmc_prepare_transport "$work/.installer" "$work/config/core"

ca="$work/config/core/callback-ca.crt"
leaf="$work/.installer/transport/callback/server.crt"
cmp "$work/.installer/transport/ca.crt" "$ca"
# Older openssl verify versions can accept certificates with missing identifiers.
assert_contains "$(openssl x509 -in "$ca" -noout -text)" 'X509v3 Subject Key Identifier:'
assert_contains "$(openssl x509 -in "$leaf" -noout -text)" 'X509v3 Authority Key Identifier:'
openssl verify -x509_strict -purpose sslserver -verify_hostname jdmc.host.internal -CAfile "$ca" "$leaf"
printf 'PASS: new JDMC callback certificates contain the key identifiers required by Core\n'
