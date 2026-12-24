#!/usr/bin/env bash
set -o pipefail

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd -P)"
. "${BASE_DIR}/utils.sh"

DBCTL_STARTED=()
CORE_WAS_RUNNING=0
WEB_WAS_RUNNING=0
CORE_ID=
CORE_POLICY=
RESTORE_PHASE=checking

restore_mark() {
  local phase=$1 tmp
  tmp=$(mktemp "$DBCTL_PENDING.XXXXXX") || return 1
  if ! printf '{"task_id":"%s","phase":"%s","sha256":"%s","file_id":"%s","core_running":%s,"web_running":%s,"core_id":"%s","restart":"%s"}\n' \
      "$DBCTL_RESTORE_ID" "$phase" "$DB_DIGEST" "$DB_FILE_ID" "$CORE_WAS_RUNNING" "$WEB_WAS_RUNNING" "$CORE_ID" "$CORE_POLICY" >"$tmp" ||
      ! sync "$tmp" || ! mv -f "$tmp" "$DBCTL_PENDING" || ! sync "${DBCTL_PENDING%/*}"; then
    rm -f "$tmp"
    return 1
  fi
}

stop_jms_core() {
  retire_merged_services stop core || return 1
  if [[ -n "$CORE_ID" ]]; then
    # A daemon restart must not revive a business writer during import.
    docker update --restart=no "$CORE_ID" >/dev/null || return 1
    if [[ "$CORE_WAS_RUNNING" == 1 ]]; then docker stop "$CORE_ID" >/dev/null || return 1; fi
  fi
  dbctl_state core && [[ "$DBCTL_RUNNING" == false && "$DBCTL_ID" == "$CORE_ID" ]] || return 1
  dbctl_state celery && [[ "$DBCTL_RUNNING" == false ]]
}

start_jms_core() {
  local cmd
  if [[ -n "$CORE_ID" && -n "$CORE_POLICY" ]]; then
    dbctl_state core && [[ "$DBCTL_ID" == "$CORE_ID" ]] || return 1
    docker update --restart="$CORE_POLICY" "$CORE_ID" >/dev/null || return 1
  fi
  [[ "$CORE_WAS_RUNNING" == 1 ]] || return 0
  cmd=$(get_docker_compose_cmd_line) || return 1
  ${cmd} up -d --pull never core || return 1
  remove_stopped_openbao_init_container || return 1
  wait_container_healthy jms_core || return 1
  if [[ "$WEB_WAS_RUNNING" == 1 ]]; then
    dbctl_state core || return 1
    local gateway
    gateway=$(live_gateway) || return 1
    case "$gateway" in
      nginx)
        if [[ "$DBCTL_ID" != "$CORE_ID" ]]; then docker exec jms_web nginx -s reload || return 1; fi ;;
      jumpgate|jumpwaf) wait_container_healthy jms_web || return 1 ;;
      *) return 1 ;;
    esac
  fi
}

cleanup_restore() {
  local status=$? service_failed=0
  trap - EXIT
  case "$RESTORE_PHASE" in
    checking) ;;
    stopping|not_started|migrated)
      start_jms_core || service_failed=1
      if [[ "$service_failed" == 1 ]]; then
        log_error "Database phase: $RESTORE_PHASE. Restore services manually. Do not repeat the import."
        status=1
      fi
      if [[ "$service_failed" == 0 || "$RESTORE_PHASE" == migrated ]]; then
        rm -f "$DBCTL_PENDING" || status=1
      fi
      ;;
    *)
      log_error "Database phase: $RESTORE_PHASE. Keep writers stopped and inspect $DBCTL_PENDING before recovery."
      status=1 ;;
  esac
  dbctl_release_dependencies || status=1
  if [[ "$status" == 0 ]]; then log_success "$(gettext 'Database recovered successfully')!"; fi
  exit "$status"
}

main() {
  local file=${1:-} format target instance confirmed='' reset='' status=0 result
  [[ -n "$file" && -f "$file" && ! -L "$file" ]] || {
    log_error "Usage: ./jmsctl.sh restore_db FILE --confirm-target PRODUCT@HOST:PORT/DATABASE [--reset-public]"
    return 1
  }
  shift
  while (( $# )); do
    case "$1" in
      --confirm-target) [[ $# -ge 2 ]] || return 1; confirmed=$2; shift 2 ;;
      --reset-public) reset=1; shift ;;
      *) log_error "Unexpected restore argument"; return 1 ;;
    esac
  done
  dbctl_reserve restore_db || return 1
  dbctl check --offline --config "$CONFIG_FILE" --require restore || return 1
  file=$(readlink -f -- "$file") || return 1
  dbctl_prepare restore || return 1
  result=$(dbctl verify --config "$CONFIG_FILE" --file "$file" --quiet) || return 1
  IFS=$'\t' read -r DB_DIGEST DB_FILE_ID format target instance <<<"$result" || return 1
  [[ "$DB_DIGEST" =~ ^[0-9a-f]{64}$ && "$DB_FILE_ID" =~ ^[0-9]+:[0-9]+:[0-9]+:-?[0-9]+:-?[0-9]+$ ]] || return 1
  [[ -n "$target" && -n "$instance" && -n "$format" && "$result" != *$'\n'* ]] || return 1
  if [[ -z "$confirmed" && -t 0 ]]; then
    printf 'Restore overwrites existing data. Enter the exact target %s to continue: ' "$target" >&2
    read -r -t 60 confirmed || return 1
  fi
  [[ "$confirmed" == "$target" ]] || { log_error "Confirm the actual restore target: $target"; return 1; }
  if [[ "$format" == postgres_custom && -z "$reset" ]]; then
    log_error "Restoring a custom PostgreSQL backup requires explicit --reset-public on a dedicated target"
    return 1
  fi
  if [[ -n "$reset" && "$format" != postgres_custom ]]; then
    log_error "Reset requires a PostgreSQL custom backup"
    return 1
  fi
  dbctl_state web || return 1
  if [[ "$DBCTL_RUNNING" == true ]]; then WEB_WAS_RUNNING=1; fi
  dbctl_state core || return 1
  CORE_ID=$DBCTL_ID
  if [[ "$DBCTL_RUNNING" == true ]]; then CORE_WAS_RUNNING=1; fi
  if [[ -n "$CORE_ID" ]]; then
    CORE_POLICY=$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}{{if .HostConfig.RestartPolicy.MaximumRetryCount}}:{{.HostConfig.RestartPolicy.MaximumRetryCount}}{{end}}' "$CORE_ID") || return 1
    [[ "$CORE_POLICY" =~ ^[a-z-]+(:[0-9]+)?$ ]] || return 1
  fi
  dbctl_private_dir "${DBCTL_PENDING%/*}" || return 1
  DBCTL_RESTORE_ID=$(cat /proc/sys/kernel/random/uuid) || return 1
  export DBCTL_RESTORE_ID
  restore_mark stopping || return 1
  RESTORE_PHASE=stopping
  stop_jms_core || return 1

  restore_mark importing || return 1
  RESTORE_PHASE=importing
  result=$(dbctl restore --config "$CONFIG_FILE" --file "$file" --confirm-target "$target" \
    --instance "$instance" --sha256 "$DB_DIGEST" ${reset:+--reset-public} --quiet) || status=$?
  if [[ "$status" != 0 || "$result" != imported ]]; then
    if [[ "$status" == 1 && "$result" == not_started ]]; then RESTORE_PHASE=not_started; fi
    return 1
  fi
  RESTORE_PHASE=imported
  restore_mark imported || return 1
  result=$(dbctl check --config "$CONFIG_FILE" --quiet) || return 1
  [[ "$result" == "$target"$'\t'"$instance" ]] || {
    log_error "Database target or instance changed before migration"; return 1;
  }
  dbctl_migrate || return 1
  restore_mark migrated || return 1
  RESTORE_PHASE=migrated
  return 0
}

if [[ "$0" == "${BASH_SOURCE[0]}" ]]; then
  if [[ -z "${DBCTL_LOCK_FD:-}" ]]; then
    exec bash "$PROJECT_DIR/jmsctl.sh" restore_db "$@"
  fi
  trap cleanup_restore EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  main "$@"
fi
