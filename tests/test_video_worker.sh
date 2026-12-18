#!/usr/bin/env bash
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/test_helper.sh"
cd "$TEST_ROOT"
case_dir="$TEST_TMP_ROOT/remote-worker"
mkdir -p "$case_dir"
export JS_CONFIG_DIR="$case_dir/config"
mkdir -p "$JS_CONFIG_DIR"
cp config-example.txt "$JS_CONFIG_DIR/config.txt"
. ./scripts/7_upgrade.sh ''
export VERSION=v5.3.1-ee USE_XPACK=1 NAMESPACE=internal.example:5000/team KOKO_ENABLED=1
export VIDEO_WORKER_ENABLED=1 VIDEO_WORKER_RESOURCE=1
export OFFLINE_IMAGE_SERVICES=web,koko,video,video-worker,panda
worker="$NAMESPACE/video-worker:$VERSION"
manifest=$(get_offline_image_manifest)
for resource in panda video-worker; do
  assert_eq 1 "$(awk -v img="$NAMESPACE/$resource:$VERSION" '$2==img{n++} END{print n+0}' <<<"$manifest")"
  [[ "$(get_images)" != *"/$resource:"* ]] || fail "runtime imports $resource"
  [[ "$(get_enabled_services)" != *"$resource"* ]] || fail "runtime starts $resource"
done
for flags in 'v5.3.1-ce 0' 'v5.3.1-ce 1' 'v5.3.1-ee 0'; do
  (
    read -r VERSION USE_XPACK <<<"$flags"
    images=$(get_offline_image_manifest)
    [[ "$images" != *"/video-worker:"* && "$images" != *"/panda:"* ]] || fail "unexpected CE resource"
    set_config ENABLE_VIDEO_WORKER true
    gen_safe_config >/dev/null
    assert_contains "$(cat "$CONFIG_SAFE_FILE")" "ENABLE_VIDEO_WORKER=false"
    if export_video_worker export "$case_dir/ce" 2>/dev/null; then fail 'CE export'; fi
  )
done
printf 'PASS: one remote image in EE and no local or CE worker\n'

set_config ENABLE_VIDEO_WORKER true
for url in '' 'http://localhost' 'http://Video-Worker.:9000/' 'http://jms_video-worker:9000' \
           'http://127.0.0.2:9000' 'http://[::1]:9000' 'http://worker:0' 'https://worker:65536' \
           'https://user:password@worker' 'http://worker/path' 'http://worker:9000?x=1'; do
  set_config VIDEO_WORKER_HOST "$url"
  if check_video_worker_destination 2>/dev/null; then fail "permitted invalid worker destination: $url"; fi
done
for url in 'http://192.168.4.5:9000' '"https://worker.internal/"' 'http://[fd19::10]:9000'; do
  set_config VIDEO_WORKER_HOST "$url"
  check_video_worker_destination
done
set_config ENABLE_VIDEO_WORKER false
set_config VIDEO_WORKER_HOST http://video-worker:9000
check_video_worker_destination
set_config ENABLE_VIDEO_WORKER true
KOKO_ENABLED=0 check_video_worker_destination
set_config VIDEO_WORKER_HOST http://192.168.4.5:9000
set_config VIDEO_ENABLED 1
set_config VIDEO_WORKER_ENABLED 1
prepare_jmsctl() { :; }
migrate_config
assert_eq 0 "$(get_config VIDEO_WORKER_ENABLED)"
assert_eq 0 "$(has_config VIDEO_ENABLED)"
assert_eq true "$(get_config ENABLE_VIDEO_WORKER)"
assert_eq http://192.168.4.5:9000 "$(get_config VIDEO_WORKER_HOST)"
printf 'PASS: local delivery fails before cutover and migration preserves explicit remote delivery\n'

# Use an inert fixture, never a live Docker daemon.
SCRIPT_DIR="$case_dir/scripts"
mkdir -p "$SCRIPT_DIR/images"
cp -R "$TEST_ROOT/scripts/video-worker" "$TEST_ROOT/scripts/video-worker-resource.py" "$SCRIPT_DIR/"
set_config VOLUME_DIR "$case_dir/volume"
if prepare_video_worker_resource 2>/dev/null; then fail 'missing required image'; fi
VIDEO_WORKER_RESOURCE=0 prepare_video_worker_resource
base="$SCRIPT_DIR/images/video-worker:$VERSION"
resource_dir="$case_dir/volume/core/data/video-worker"
archive="$base.zst"
printf 'sha256:%064d\n' 1 >"$base.sha256"
printf 'sha256:%064d\n' 2 >"$base.config.sha256"
archive_version() {
  printf '%s\n' "$1" >"$archive"
  sha256sum "$archive" >"$archive.sha256"
  hash=$(awk '{print $1}' "$archive.sha256")
  retained="$resource_dir/video-worker-$hash.zst"
}
archive_version v1
prepare_video_worker_resource
cmp "$archive" "$retained"
cp "$resource_dir/manifest.json" "$case_dir/v1.json"
old="$retained"
archive_version v2
printf 'invalid' >>"$archive"
if prepare_video_worker_resource cache 2>/dev/null; then fail 'tampered image'; fi
cmp "$resource_dir/manifest.json" "$case_dir/v1.json"
[[ -f "$old" && ! -e "$retained" ]]
archive_version v2
prepare_video_worker_resource cache
cmp "$archive" "$retained"
cmp "$resource_dir/manifest.json" "$case_dir/v1.json"
inode=$(stat -c %i "$retained")
prepare_video_worker_resource cache
assert_eq "$inode" "$(stat -c %i "$retained")"
printf 'corrupt' >>"$retained"
if prepare_video_worker_resource publish 2>/dev/null; then fail 'tampered cache published'; fi
cmp "$resource_dir/manifest.json" "$case_dir/v1.json"
prepare_video_worker_resource cache
prepare_video_worker_resource publish
assert_contains "$(cat "$resource_dir/manifest.json")" "$hash"
[[ ! -e "$old" ]]
printf 'PASS: failed staging keeps the published resource intact, retry repairs it and retires only old archives\n'

target="$case_dir/export"
mv "$archive" "$case_dir/media"
export_video_worker export "$target"
if export_video_worker export "$target" 2>/dev/null; then fail 'export replaced a directory'; fi
cmp "$retained" "$target/images/${archive##*/}"
assert_eq "$worker" "$(cat "$target/image.txt")"
if [[ -e "$target/worker.env" || ! -x "$target/workerctl.sh" ]]; then fail 'unsafe export'; fi
(
  cd "$target"
  ./workerctl.sh verify
  ./workerctl.sh init
  assert_eq 600 "$(stat -c %a worker.env)"
  if ./workerctl.sh init 2>/dev/null; then fail 'configuration overwrite'; fi
  mkdir bin
  cat >bin/docker <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >>docker.calls
case "$*" in
  "image inspect --format {{.Id}} "*) cat images/*.config.sha256 ;;
  "image inspect -f {{.Os}}/{{.Architecture}} "*) cat platform.txt ;;
  "compose --env-file /dev/null "*)
    [[ "$WORKER_IMAGE" == "$(cat image.txt)" && "$BOOTSTRAP_TOKEN" == 'test-$token' ]] ;;
  *) exit 4 ;;
esac
MOCK
  chmod +x bin/docker
  export PATH="$PWD/bin:$PATH"
  for line in 'CORE_HOST=$(touch should-never-be-run)' 'CORE_HOST=http://name:65536' 'DOCKER_HOST=tcp://bad' \
              'VIDEO_WORKER_BIND_IP=0.0.0.0' 'VIDEO_WORKER_BIND_IP=192.168.1.500' 'VIDEO_WORKER_TASK_MODE=unknown'; do
    printf '%s\n' 'NAME=job' 'BOOTSTRAP_TOKEN=test-$token' 'VIDEO_WORKER_BIND_IP=192.168.4.5' \
      'CORE_HOST=https://core' | grep -v "^${line%%=*}=" >worker.env
    printf '%s\n' "$line" >>worker.env
    if ./workerctl.sh start 2>/dev/null; then fail "unexpected worker config $line"; fi
    [[ ! -e should-never-be-run && ! -e docker.calls ]]
  done
  printf '%s\n' 'NAME=job' 'BOOTSTRAP_TOKEN=test-$token' 'VIDEO_WORKER_BIND_IP=10.3.1.2' 'CORE_HOST=https://core' >worker.env
  chmod 644 worker.env
  if ./workerctl.sh start 2>/dev/null; then fail 'permitted readable credentials'; fi
  chmod 600 worker.env
  ./workerctl.sh restart
  assert_contains "$(cat docker.calls)" 'up -d --pull never --wait --wait-timeout 360 --force-recreate'
  printf 'bad' >>"images/${archive##*/}"
  if ./workerctl.sh verify >/dev/null 2>&1; then fail 'accepted changed media'; fi
)
printf 'PASS: independently verified export uses literal credentials, private binding and a local image only\n'

mv "$case_dir/media" "$archive"
ln -s "$resource_dir" "$case_dir/link"
if python3 "$SCRIPT_DIR/video-worker-resource.py" "$SCRIPT_DIR/images" "$case_dir/link" "$worker" amd64 stage 2>/dev/null; then
  fail 'followed a symlinked resource directory'
fi
printf 'PASS: worker refuses redirected resource paths\n'
