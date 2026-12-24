#!/usr/bin/env bash
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/test_helper.sh"
cd "$TEST_ROOT"
export JS_CONFIG_DIR="$TEST_TMP_ROOT/site-config"
mkdir -p "$JS_CONFIG_DIR/nginx" "$TEST_TMP_ROOT/acme" "$TEST_TMP_ROOT/site-data"
. ./scripts/utils.sh
export VERSION=v5.4.0-ee USE_XPACK=1 JUMPGATE_BUNDLED=1
export HTTPS_PORT=443 VOLUME_DIR="$TEST_TMP_ROOT/site-data"
export SSL_CERTIFICATE=server.crt SSL_CERTIFICATE_KEY=server.key
touch "$CONFIG_FILE"
site="$CONFIG_DIR/nginx/cert"
acme="$TEST_TMP_ROOT/acme"
ln -s "$acme" "$site"
ln -s fullchain.cer "$acme/server.crt"
ln -s domain.key "$acme/server.key"
for n in old renewed; do
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
    -subj "/CN=$n.example" -out "$acme/$n.cer" -keyout "$acme/$n.key" 2>/dev/null
done
live_gateway() { echo absent; }
assert_rejected() {
  if plan_web_gateway preflight >"$TEST_TMP_ROOT/site-err" 2>&1; then fail "accepted $1"; fi
}
for WEB_GATEWAY in nginx jumpgate; do
  # Exercise both legacy prefixes without dereferencing the ACME directory
  # or stripping the subdirectory from a custom certificate name.
  mkdir -p "$acme/live"
  ln -sfn ../server.crt "$acme/live/custom.crt"
  ln -sfn ../server.key "$acme/live/custom.key"
  cp "$acme/old.cer" "$acme/fullchain.cer"
  cp "$acme/old.key" "$acme/domain.key"
  plan_web_gateway preflight
  SSL_CERTIFICATE="$site/server.crt" SSL_CERTIFICATE_KEY="$site/server.key" plan_web_gateway preflight
  SSL_CERTIFICATE="/etc/nginx/cert/live/custom.crt" SSL_CERTIFICATE_KEY="$site/live/custom.key" plan_web_gateway preflight
  for path in "$site-other/server.crt" /etc/nginx/cert2/server.crt "$site/../cert/server.crt" \
      "$site//server.crt" "$site/./server.crt" "$site/" /etc/nginx/cert/../../server.crt "$acme/server.crt"; do
    SSL_CERTIFICATE="$path" assert_rejected "legacy path outside mount or not canonical: $path"
  done
  SSL_CERTIFICATE_KEY=/tmp/server.key assert_rejected 'unrelated absolute key'
  cp "$acme/renewed.cer" "$acme/fullchain.cer"
  assert_rejected 'mismatched key'
  SSL_CERTIFICATE="$site/server.crt" SSL_CERTIFICATE_KEY=/etc/nginx/cert/server.key assert_rejected 'legacy mismatched key'
  cp "$acme/renewed.key" "$acme/domain.key"
  plan_web_gateway preflight
  # Exercise real preparation without a daemon or root-only chown.
  JMS_WEB_ENGINE="$WEB_GATEWAY" python3 -B - "$CONFIG_DIR" "$VOLUME_DIR" <<'PY'
import os
from contextlib import nullcontext
from pathlib import Path
import runpy
import sys
from unittest.mock import patch

sys.path.insert(0, "scripts")
prepare = runpy.run_path("scripts/jumpgate-prepare.py")["main"]
config, volume = map(Path, sys.argv[1:])
# Only the installer can assign the container's UID. CI runs as an ordinary
# user. Keep the actual ownership operations in the root integration run.
ownership = patch.object(os, "chown") if os.geteuid() else nullcontext()
with ownership, patch.dict(prepare.__globals__, SERVICE_ID=os.getgid(), publish_versions=lambda *_: None):
    prepare(volume, config, "unused", "443", str(config/"nginx/cert/live/custom.crt"),
            "/etc/nginx/cert/live/custom.key", "", "")
    if os.environ["JMS_WEB_ENGINE"] == "jumpgate":
        for name in ("server.crt", "server.key"):
            assert (volume/"jumpgate/tls"/name).read_bytes() == (config/"nginx/cert"/name).read_bytes()
PY
  [[ -L "$site" && -L "$site/server.crt" && -L "$site/server.key" ]] || fail 'replaced renewal links'
  for target in missing server.crt ../outside "$acme/fullchain.cer" .; do
    ln -sfn "$target" "$acme/server.crt"
    assert_rejected "unsafe link to $target"
  done
  ln -sfn fullchain.cer "$acme/server.crt"
  mv "$acme/fullchain.cer" "$TEST_TMP_ROOT/outside"
  ln -sfn ../outside "$acme/server.crt"
  assert_rejected 'valid certificate outside mount'
  SSL_CERTIFICATE="$site/server.crt" assert_rejected 'legacy symlink escaping the mount'
  ln -sfn fullchain.cer "$acme/server.crt"
  mv "$TEST_TMP_ROOT/outside" "$acme/fullchain.cer"
  ln -sfn "$acme/missing" "$site"
  assert_rejected 'broken directory link'
  ln -sfn "$acme" "$site"
  SSL_CERTIFICATE=../acme/renewed.cer assert_rejected 'parent path'
  truncate -s 262145 "$acme/large"
  SSL_CERTIFICATE=large assert_rejected 'oversize file'
  grep -q '256 KiB' "$TEST_TMP_ROOT/site-err"
  plan_web_gateway preflight
done
printf 'PASS: JDMC preflight, ACME links, renewal, site boundaries and both Web preparations\n'
