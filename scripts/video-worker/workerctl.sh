#!/usr/bin/env bash
set -euo pipefail
umask 077
cd "$(dirname "$0")"
data=/srv/jumpserver-video-worker/data
image=$(cat image.txt)
platform=$(cat platform.txt)
base="images/${image##*/}"
fail() { echo "$*" >&2; exit 1; }

verify() {
  local hash
  [[ "$image" =~ ^[a-zA-Z0-9_.:/-]+/video-worker:[a-zA-Z0-9_.-]+-ee$ ]] || fail "Invalid worker image name"
  [[ "$platform" =~ ^linux/(amd64|arm64|loong64|s390x|ppc64le|ppc64)$ ]] || fail "Invalid worker platform"
  for file in "$base.sha256" "$base.config.sha256"; do
    [[ "$(cat "$file")" =~ ^sha256:[a-f0-9]{64}$ ]] || fail "Invalid image digest: $file"
  done
  hash=$(awk 'NR == 1 {print $1}' "$base.zst.sha256")
  [[ "$hash" =~ ^[a-f0-9]{64}$ ]] || fail "Invalid archive digest"
  printf '%s  %s\n' "$hash" "$base.zst" | sha256sum -c -
}

# Never evaluate a config file as a shell script or pass host Docker settings
# and unrelated application secrets through to the container.
read_config() {
  local line key value octet port
  [[ -f worker.env && ! -L worker.env && "$(stat -c %a worker.env)" == 600 ]] ||
    fail "Create worker.env with ./workerctl.sh init and use mode 0600"
  unset NAME CORE_HOST BOOTSTRAP_TOKEN VIDEO_WORKER_BIND_IP VIDEO_WORKER_TASK_MODE
  local -A seen=()
  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in ''|'#'*) continue ;; esac
    key=${line%%=*}
    value=${line#*=}
    [[ "$line" == *=* && "$value" != *$'\r'* ]] || fail "Expected KEY=value with Unix line endings"
    case "$key" in
      NAME|CORE_HOST|BOOTSTRAP_TOKEN|VIDEO_WORKER_BIND_IP|VIDEO_WORKER_TASK_MODE)
        [[ -z "${seen[$key]:-}" ]] || fail "Duplicate setting in worker.env: $key"
        seen[$key]=1
        export "$key=$value" ;;
      *) fail "Unexpected setting in worker.env" ;;
    esac
  done < worker.env
  [[ -n "${NAME:-}" && "${CORE_HOST:-}" =~ ^https?://(\[[0-9A-Fa-f:]+\]|[a-zA-Z0-9_.-]+)(:[0-9]{1,5})?/?$ ]] ||
    fail "Set NAME and CORE_HOST (http[s]://host[:port])"
  port=${BASH_REMATCH[2]#:}
  if [[ -n "$port" ]] && (( 10#$port < 1 || 10#$port > 65535 )); then
    fail "Invalid port in CORE_HOST"
  fi
  [[ "${VIDEO_WORKER_TASK_MODE:-full}" =~ ^(full|transcode_only)$ ]] || fail "Invalid worker mode"
  [[ "${VIDEO_WORKER_BIND_IP:-}" =~ ^(10\.[0-9]+|172\.(1[6-9]|2[0-9]|3[01])|192\.168)\.[0-9]+\.[0-9]+$ ||
     "${VIDEO_WORKER_BIND_IP:-}" == 127.0.0.1 ]] || fail "Use a private IPv4 address or loopback"
  for octet in ${VIDEO_WORKER_BIND_IP//./ }; do
    [[ "$octet" =~ ^(0|[1-9][0-9]{0,2})$ ]] && (( octet <= 255 )) || fail "Invalid IPv4 address"
  done
  export WORKER_IMAGE="$image"
}

compose() {
  local -a files=(-f compose.yml)
  if [[ -e core-ca.crt || -L core-ca.crt ]]; then
    [[ -f core-ca.crt && -s core-ca.crt && ! -L core-ca.crt ]] || fail "Invalid core-ca.crt"
    files+=(-f compose.ca.yml)
  fi
  docker compose --env-file /dev/null -p jumpserver-video-worker "${files[@]}" "$@"
}

matches_image() {
  local id
  id=$(docker image inspect --format '{{.Id}}' "$image" 2>/dev/null) || return 1
  [[ "$id" =~ ^sha256:[a-f0-9]{64}$ &&
     ( "$id" == "$(cat "$base.sha256")" || "$id" == "$(cat "$base.config.sha256")" ) ]]
}

case "${1:-}" in
  verify) verify ;;
  init)
    [[ ! -e worker.env && ! -L worker.env ]] || fail "Refusing to overwrite worker.env"
    ( set -C; cat worker.env.example > worker.env ) || fail "Refusing to overwrite worker.env"
    echo "Edit worker.env and run ./workerctl.sh install"
    ;;
  install|start|restart)
    [[ ! -L "$data" && ! -L "${data%/*}" ]] || fail "Refusing a symlinked data directory"
    read_config
    if [[ ! -s "$data/keys/.access_key" && -z "${BOOTSTRAP_TOKEN:-}" ]]; then
      fail "Set BOOTSTRAP_TOKEN for first registration"
    fi
    if [[ "$1" == install ]]; then
      verify
      if ! matches_image; then docker load < "$base.zst"; fi
      install -d -m 0700 -o 10001 -g 10001 "$data"
    fi
    matches_image || fail "Install the verified image with ./workerctl.sh install"
    [[ "$(docker image inspect -f '{{.Os}}/{{.Architecture}}' "$image")" == "$platform" ]] ||
      fail "Unexpected image architecture"
    args=()
    if [[ "$1" == restart ]]; then args+=(--force-recreate); fi
    compose up -d --pull never --wait --wait-timeout 360 "${args[@]}"
    echo "Check worker registration in Core. Once registered, clear BOOTSTRAP_TOKEN and restart."
    ;;
  stop|status)
    # Stop/inspect even if registration settings are temporarily unavailable.
    export NAME=unused CORE_HOST=http://localhost VIDEO_WORKER_BIND_IP=127.0.0.1 WORKER_IMAGE="$image"
    if [[ "$1" == stop ]]; then compose stop; else compose ps -a; fi
    ;;
  *) fail "Usage: ./workerctl.sh {init|verify|install|start|restart|status|stop}" ;;
esac
