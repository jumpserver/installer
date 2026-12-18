#!/usr/bin/env bash
# JDMC pipes its immutable list of previously running name/service pairs here.
# A failed upgrade must still use the original list, never this projection.
set -eo pipefail
base=$(cd "$(dirname "$0")" && pwd)
. "$base/utils.sh"
check_video_worker_destination
# Only name/service records belong on stdout, never installer diagnostics.
plan_web_gateway preflight >&2
prepare_video_worker_resource cache >&2
while read -r name service extra; do
  [[ "$name" =~ ^jms_[a-zA-Z0-9_.-]+$ && "$service" =~ ^[a-zA-Z0-9_.-]+$ && -z "$extra" ]] ||
    { log_error "Invalid running service entry"; exit 1; }
  case "$name:$service" in
    jms_celery:celery) name=jms_core; service=core ;;
    jms_kael:kael)
      case "$(get_config_or_env KAEL_ENABLED 1)" in
        0|false) log_error "KoKo must provide Kael before retiring its separate container"; exit 1 ;;
      esac
      name=jms_koko; service=koko ;;
    jms_chen:chen|jms_lion:lion) name=jms_koko; service=koko ;;
    jms_magnus:magnus|jms_nec:nec) name=jms_razor; service=razor ;;
    jms_video-worker:video-worker)
      # The old container is retired, not a requirement on the upgraded host.
      # A local-only delivery address has already failed preflight above.
      is_enterprise_edition || { log_error "Cannot retire an EE worker during an edition change"; exit 1; }
      continue ;;
  esac
  printf '%s %s\n' "$name" "$service"
done | sort -u
