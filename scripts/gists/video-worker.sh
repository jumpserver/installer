#!/usr/bin/env bash
# VIDEO_WORKER_ENABLED used to start a local service. Only ENABLE_VIDEO_WORKER
# controls KoKo submission, independently of installation of the remote worker.
function check_video_worker_destination() {
  local enabled url host port
  is_enterprise_edition || return 0
  [[ "$(get_config_or_env KOKO_ENABLED 1)" != 0 ]] || return 0
  enabled=$(get_config ENABLE_VIDEO_WORKER false)
  enabled=${enabled%$'\r'}
  if [[ "${#enabled}" -ge 2 ]] && [[ "$enabled" == \"*\" || "$enabled" == \'*\' ]]; then enabled=${enabled:1:-1}; fi
  case "${enabled,,}" in
    0|false|no|off|f) return 0 ;;
    1|true|yes|on|t) ;;
    *) log_error "Invalid ENABLE_VIDEO_WORKER, expected true or false"; return 1 ;;
  esac
  url=$(get_config VIDEO_WORKER_HOST)
  url=${url%$'\r'}
  if [[ "${#url}" -ge 2 ]] && [[ "$url" == \"*\" || "$url" == \'*\' ]]; then url=${url:1:-1}; fi
  if [[ "$url" =~ ^https?://(\[[0-9A-Fa-f:]+\]|[a-zA-Z0-9_.-]+)(:[0-9]{1,5})?/?$ ]]; then
    host=${BASH_REMATCH[1],,}
    port=${BASH_REMATCH[2]#:}
    if [[ -n "$port" ]] && (( 10#$port < 1 || 10#$port > 65535 )); then
      log_error "Invalid port in VIDEO_WORKER_HOST"
      return 1
    fi
    case "${host%.}" in
      video|video-worker|jms_video|jms_video-worker|localhost|127.*|0.0.0.0|'[::]'|'[::1]') ;;
      *) return 0 ;;
    esac
  fi
  log_error "Video Worker now runs on a separate node. Drain the old queue, run ./jmsctl.sh video-worker export DIRECTORY, deploy it and set VIDEO_WORKER_HOST to the reachable URL. Use ENABLE_VIDEO_WORKER=false only to disable submission."
  return 1
}

function video_worker_resource() {
  local volume
  volume=$(get_config VOLUME_DIR)
  [[ "$volume" == /* ]] || { log_error 'VOLUME_DIR must be absolute'; return 1; }
  python3 "$SCRIPT_DIR/video-worker-resource.py" "$SCRIPT_DIR/images" \
    "$volume/core/data/video-worker" "$(get_image_namespace)/video-worker:$VERSION" "$ARCH" "$@"
}

function prepare_video_worker_resource() {
  local filename="video-worker:$VERSION.zst"
  is_enterprise_edition || return 0
  # An online install has no offline distribution files to refresh.
  if [[ ! -f "$SCRIPT_DIR/images/$filename" && ! -f "$SCRIPT_DIR/images/${filename/:/_}" ]]; then
    if [[ "${VIDEO_WORKER_RESOURCE:-0}" == 1 ]]; then
      log_error "Missing Video Worker archive: $filename"
      return 1
    fi
    return 0
  fi
  video_worker_resource "${1:-stage}"
}

function export_video_worker() {
  if ! is_enterprise_edition || [[ $# != 2 || "$1" != export || -z "$2" ]]; then
    log_error "EE usage: ./jmsctl.sh video-worker export DIRECTORY"
    return 2
  fi
  video_worker_resource export "$2"
}
