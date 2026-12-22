#!/usr/bin/env bash
# No daemon required. The target Web image checks the real SM2 keys during preflight.
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/test_helper.sh"
cd "$TEST_ROOT"
export JS_CONFIG_DIR="$TEST_TMP_ROOT/tlcp-config"
export VOLUME_DIR="$TEST_TMP_ROOT/tlcp-data"
mkdir -p "$JS_CONFIG_DIR/nginx/gm_certs" "$VOLUME_DIR"
. ./scripts/utils.sh
export VERSION=v5.4.0-ee USE_XPACK=1 JUMPGATE_BUNDLED=1 WEB_GATEWAY=jumpgate HTTPS_PORT=443
touch "$CONFIG_FILE"
gm=$CONFIG_DIR/nginx/gm_certs
for n in server server_enc; do
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
    -subj "/CN=tlcp.test" -out "$gm/$n.crt" -keyout "$gm/$n.key" 2>/dev/null
done
ln -s server_enc.crt "$gm/server_enc.chain.crt"
python3 -B - "$CONFIG_DIR" "$VOLUME_DIR" <<'PY'
import hashlib
import os
from pathlib import Path
import runpy
import ssl
import sys
from unittest.mock import patch

sys.path.insert(0, "scripts")
import gateway_certificates as certs
methods = runpy.run_path("scripts/jumpgate-prepare.py")
publish = methods["publish_tlcp"]
config, volume = map(Path, sys.argv[1:])
source = config/"nginx/gm_certs"
bundle = certs.gm_bundle(config)
assert len(bundle) == 4
examples = tuple(hashlib.sha256(ssl.PEM_cert_to_DER_cert(leaf.decode())).hexdigest() for leaf in bundle[::2])
with patch.object(certs, "EXAMPLE_LEAVES", examples):
    assert certs.gm_bundle(config) is None
with patch.object(certs, "EXAMPLE_LEAVES", (examples[0], "mismatch")):
    try:
        certs.gm_bundle(config)
        raise AssertionError("mixed demo credentials accepted")
    except ValueError:
        pass
with patch.dict(publish.__globals__, SERVICE_ID=os.getegid()):
    publish(volume, bundle)
    link = volume/"tlcp"
    generation = link.resolve()
    assert generation.name == hashlib.sha256(b"\0".join(bundle)).hexdigest()
    for name, data in zip(certs.TLCP_FILES, bundle):
        assert (link/name).read_bytes() == data and (link/name).stat().st_mode & 0o777 == 0o640
    publish(volume, bundle)
    assert link.resolve() == generation
    (generation/"sign.key").write_bytes(b"modified")
    try:
        publish(volume, bundle)
        raise AssertionError("corrupt generation reused")
    except ValueError:
        pass
    publish(volume, bundle[::-1])
    assert link.resolve() != generation
assert (source/"server_enc.chain.crt").is_symlink()
PY
[[ "$(gateway_prepare_files --check-site '')" == tlcp ]]
for engine in nginx jumpgate; do
  if WEB_GATEWAY="$engine" HTTPS_PORT=0 gateway_prepare_files --check-site '' 2>/dev/null; then fail "accepted TLCP without HTTPS"; fi
done
if WEB_GATEWAY=nginx gateway_prepare_files --check-site '' 2>/dev/null; then fail 'silently removed TLCP on switch'; fi
mv "$gm/server.key" "$gm/partial"
if gateway_prepare_files --check-site '' 2>/dev/null; then fail 'partial credentials accepted'; fi
mv "$gm/partial" "$gm/server.key"
mv "$gm" "$CONFIG_DIR/archive"
[[ -z "$(gateway_prepare_files --check-site '')" ]]
mkdir -p "$VOLUME_DIR/jumpgate/config"
printf '[listener.tlcp]\n' >"$VOLUME_DIR/jumpgate/config/gateway.toml"
[[ "$(gateway_prepare_files --check-site '')" == tlcp ]]
export VERSION=v5.4.0-ce USE_XPACK=0
if gateway_enabled; then fail 'CE attempted to manage TLCP'; fi
printf 'PASS: TLCP sources, links, immutable generations, CE and engine boundaries\n'
