#!/usr/bin/env bash
#
export SHELLOPTS

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd -P)"

cd "${PROJECT_DIR}" || exit 1

. "${PROJECT_DIR}/scripts/utils.sh"

function check_config_file() {
  if [[ ! -f "${CONFIG_FILE}" ]]; then
    echo "$(gettext 'Configuration file not found'): ${CONFIG_FILE}"
    echo "$(gettext 'If you are upgrading from v1.5.x, please copy the config.txt To') ${CONFIG_FILE}"
    return 3
  fi
  ensure_config_env_links || return 1
  gen_safe_config >/dev/null
}

function usage() {
  echo "$(gettext 'JumpServer Deployment Management Script')"
  echo
  echo "Usage: "
  echo "  ./jmsctl.sh [COMMAND] [ARGS...]"
  echo "  ./jmsctl.sh --help"
  echo
  echo "Installation Commands: "
  echo "  install           $(gettext 'Install JumpServer')"
  echo "  upgrade           $(gettext 'Upgrade JumpServer')"
  echo
  echo "Management Commands: "
  if gateway_bundled; then
    echo "  private-access setup|doctor|status|plan|enforce|confirm|rollback   Manage private access"
    echo "  gateway status|streams|check [nginx|jumpgate]|render|apply|console|ctl   Manage EE Web"
    echo "  gateway nginx|jumpgate   Switch engines in the installed Web image"
  fi
  if is_enterprise_edition; then
    echo "  video-worker export DIRECTORY   Prepare an offline worker for a separate node"
  fi
  echo "  config            $(gettext 'Configuration  Tools')"
  echo "  start [service|--skip-jdmc]   $(gettext 'Start     JumpServer')"
  echo "  stop [service|--skip-jdmc]    $(gettext 'Stop      JumpServer')"
  echo "  restart [service|--skip-jdmc] $(gettext 'Restart   JumpServer')"
  echo "  {start|stop|restart|status} celery    Manage Core's Celery workers and Beat in place"
  echo "  {start|stop|restart|status} gunicorn  Manage Core's HTTP server in place"
  echo "  status [celery|gunicorn|--skip-jdmc]  $(gettext 'Check     JumpServer')"
  echo "  down              $(gettext 'Offline   JumpServer')"
  echo "  uninstall         $(gettext 'Uninstall JumpServer')"
  echo
  echo "More Commands: "
  echo "  prepare [service ...]  Prepare service files and permissions without starting services"
  echo "  prepare --containers <container ...>  Prepare stopped containers using their installed images"
  echo "  load_image        $(gettext 'Loading docker image')"
  echo "  backup            $(gettext 'Backup Configuration File') + $(gettext 'Backup database')"
  echo "  backup_db         $(gettext 'Backup database')"
  echo "  restore_db FILE [--confirm-target TARGET] [--reset-public]        $(gettext 'Data recovery through database backup file')"
  echo "  raw               $(gettext 'Execute the original docker compose command')"
  echo "  tail [service]    $(gettext 'View log')"
  echo
}

# Stop retired workers and listeners before starting their replacements.
function start_compose_services() {
  local service=$1 compose_cmd=$2
  shift 2
  if [[ ( -z "$service" || "$service" == core ) && "$(get_config_or_env CORE_ENABLED)" != 0 ]]; then
    retire_merged_services stop core || return 1
  fi
  if [[ ( -z "$service" || "$service" == koko ) && "$(get_config_or_env KOKO_ENABLED)" != 0 ]]; then
    retire_merged_services stop koko || return 1
  fi
  if [[ ( -z "$service" || "$service" == razor ) && "$(get_config_or_env USE_XPACK)" == 1 && "$(get_config_or_env RAZOR_ENABLED)" != 0 ]]; then
    retire_merged_services stop razor || return 1
  fi
  ${compose_cmd} "$@"
}

# The executor must be ready before any services that use it are started.
function up_application_stack() {
  local compose_cmd=$1 operation=$2 enabled service
  local -a up_args=("${@:3}") remaining=()
  if [[ "$(get_config_or_env ANSIBLE_EXECUTOR_ENABLED)" == 0 ]]; then
    start_compose_services "" "$compose_cmd" "${up_args[@]}"
    return
  fi
  ${compose_cmd} "${up_args[@]}" --wait --wait-timeout 60 ansible-executor || return 1
  if [[ "$operation" == start ]]; then
    start_compose_services "" "$compose_cmd" "${up_args[@]}"
    return
  fi

  # The executor has already been rebuilt. Recreate each remaining service once.
  enabled=$(${compose_cmd} config --services) || return 1
  [[ -n "$enabled" ]] || return 1
  while IFS= read -r service; do
    [[ "$service" == ansible-executor ]] || remaining+=("$service")
  done <<<"$enabled"
  if (( ${#remaining[@]} )); then
    start_compose_services "" "$compose_cmd" "${up_args[@]}" --no-deps "${remaining[@]}"
  fi
}

function start_applications() {
  local operation=$1 service=${2:-} compose_cmd
  local -a flags=(up -d)
  # Recovery must not fetch replacement images, even for Web.
  if [[ -n "${DBCTL_RESTORE_ID:-}" ]]; then flags+=(--pull never); fi
  if [[ "$operation" == restart && -z "$service" ]]; then flags+=(--force-recreate); fi
  if [[ -z "$service" ]]; then
    postgresql_upgrade_start_guard || return 1
    set_openbao || return 1
    gen_safe_config >/dev/null || return 1
  fi
  compose_cmd=$(get_docker_compose_cmd_line) || return 1
  if [[ -z "$service" || "$service" == web ]]; then
    # A port handoff can stop Web or recreate a receiver before Compose up.
    if [[ "${gateway_prepared:-0}" != 1 ]] && gateway_enabled; then
      prepare_web_gateway || return 1
      gateway_prepared=1
    fi
    handoff_gateway_streams "$compose_cmd" || return 1
  fi
  if [[ -n "$service" ]]; then
    [[ "$service" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || return 2
    if [[ "$operation" == restart ]]; then
      ${compose_cmd} stop "$service" && ${compose_cmd} rm -f "$service" || return 1
    fi
    prepare_services_for_start "$service" || return 1
    start_compose_services "$service" "$compose_cmd" "${flags[@]}" "$service" || return 1
  else
    prepare_services_for_start || return 1
    up_application_stack "$compose_cmd" "$operation" "${flags[@]}" || return 1
  fi
  remove_stopped_openbao_init_container || return 1
  if [[ -z "$service" || "$service" == web ]]; then finish_web_gateway "${service:-stack}" || return 1; fi
}

function manage_core_processes() {
  local compose_cmd
  compose_cmd=$(get_docker_compose_cmd_line) || return 1
  ${compose_cmd} exec -T core sh -c '
    if [ ! -S /opt/jumpserver/tmp/service-supervisor.sock ]; then
      echo "Process control requires a running Core with supervisor support." >&2
      exit 1
    fi
    exec python /opt/jumpserver/utils/service_supervisor.py "--$1" "$2"
  ' sh "$1" "$2"
}

function start_or_restart_jumpserver() {
  local gateway_prepared=0 running desired
  case "$target" in
    ''|ignore_db|koko) check_video_worker_destination || return 1 ;;
    video-worker) log_error "Video Worker runs on a separate node. Use ./jmsctl.sh video-worker export DIRECTORY."; return 1 ;;
  esac
  if [[ ( -z "$target" || "$target" == ignore_db || "$target" == web ) ]] && gateway_enabled; then
    desired=$(get_web_gateway) || return 1
    if [[ "$target" == web ]]; then
      running=$(live_gateway) || return 1
      if [[ "$running" != absent && "$running" != "$desired" ]]; then
        # Treat a config.txt change on restart web like gateway apply,
        # including preflight, issuer reconciliation and recovery.
        switch_web_gateway "$desired"
        return
      fi
    fi
    gateway_lock || return 1
    check_web_gateway || return 1
    # Prepare files before stop/rm, even on a full stack restart.
    if [[ "$action" == restart ]]; then
      prepare_web_gateway || return 1
      gateway_prepared=1
    fi
  fi
  if [[ "$skip_jdmc" == true || ( -n "$target" && "$target" != ignore_db ) ]]; then
    start_applications "$action" "$target"
    return
  fi
  if [[ "$action" == restart ]]; then
    run_compose_command stop || return 1
  fi

  if is_jdmc_enabled; then manage_jdmc_service start || return 1; fi
  start_applications start || return 1
  ensure_current_installer_link
}

function down_application_stack() {
  local compose_cmd=$1 storage enabled
  local -a applications=()
  if gateway_enabled; then
    storage=$(get_db_compose_yml) || return 1
    enabled=$(get_enabled_services) || return 1
    if [[ -n "$storage" && " $enabled " == *" core "* ]]; then
      # Compose down signals unrelated containers together. The Core workers
      # still use Redis and the database while finishing their work.
      read -r -a applications <<<"$enabled" || return 1
      ${compose_cmd} stop "${applications[@]}" || {
        log_error "Failed to stop application services. Leaving local storage running."
        return 1
      }
    fi
  fi
  ${compose_cmd} down -v
}

function run_compose_command() {
  local command=$1 compose_cmd services service container
  shift
  compose_cmd=$(get_docker_compose_cmd_line) || return 1
  if [[ "$skip_jdmc" == false && ( -z "$target" || "$target" == ignore_db ) ]] && is_jdmc_enabled; then
    case "$command" in stop|down|close) manage_jdmc_service stop || return 1 ;; esac
  fi
  case "$command" in
    stop|down)
      if [[ "$command" == stop && "$target" == ignore_db ]]; then
        compose_cmd=$(get_docker_compose_cmd_line ignore_db) || return 1
        ${compose_cmd} down -v
      elif [[ -n "$target" ]]; then
        ${compose_cmd} stop "$target" && ${compose_cmd} rm -f "$target"
      else
        down_application_stack "$compose_cmd"
      fi
      ;;
    close)
      if [[ -n "$target" ]]; then
        ${compose_cmd} stop "$target"
      else
        services=$(get_docker_compose_services ignore_db)
        for service in ${services}; do
          ${compose_cmd} stop "$service"
        done
      fi
      ;;
    status)
      ${compose_cmd} ps
      if [[ "$skip_jdmc" == false ]] && is_jdmc_enabled; then
        manage_jdmc_service status
      fi
      ;;
    tail)
      if [[ -n "$target" ]]; then
        container=$target
        [[ "$container" == jms* ]] || container=jms_$target
        docker logs -f "$container" --tail 100
      else
        ${compose_cmd} logs --tail 100 -f
      fi
      ;;
    reconfig)
      down_application_stack "$compose_cmd" || return 1
      bash "${SCRIPT_DIR}/1_config_jumpserver.sh"
      ;;
    pull)
      if [[ -n "$target" ]]; then
        ${compose_cmd} pull "$target"
      else
        ${compose_cmd} pull
      fi
      ;;
    raw)  ${compose_cmd} "$@" ;;
    cmd)  echo "$compose_cmd" ;;
  esac
}

function check_update() {
  local current_version latest_version
  current_version=$(get_current_version)
  latest_version=$(get_latest_version)
  if [[ "${current_version}" == "${latest_version}" ]]; then
    echo_green "$(gettext 'The current version is up to date'): ${latest_version}"
    echo
    return
  fi
  if [[ -n "${latest_version}" ]] && [[ ${latest_version} =~ v.* ]]; then
    echo -e "\033[32m$(gettext 'The latest version is'): ${latest_version}\033[0m"
  else
    exit 1
  fi
}

function check_os() {
  if [[ -n "$UNCHECK_DEPENDENCIES" ]]; then
    return 0
  fi
  if [[ "${OS}" == 'Darwin' ]]; then
    echo
    echo "$(gettext 'Unsupported Operating System Error')"
    echo "$(gettext 'macOS installer please see'): https://github.com/jumpserver/Dockerfile"
    return 1
  fi
  if [[ "${OS}" =~ MINGW.* ]]; then
    echo
    echo "$(gettext 'Unsupported Operating System Error')"
    echo "$(gettext 'Windows installer please see'): https://github.com/jumpserver/Dockerfile"
    return 1
  fi
  return 0
}

function manage_jdmc() {
  if ! is_jdmc_enabled; then
    log_error "JDMC is only available in the enterprise edition"
    return 1
  fi
  manage_jdmc_service "$1"
}

function check_ha_handoff() {
  # JDMC_HANDOFF_V1. The Go controller owns application writes during independent-data HA.
  local state
  state=$(get_current_jdmc_data_dir) || return 1
  case "$action" in
    status|tail|help|h|-h|--help|version|show_services|check_update) return 0 ;;
    gateway) if [[ "${target:-status}" == status || "$target" == streams ]]; then return 0; fi ;;
  esac
  can_manage_existing_jdmc || [[ -d "$state/ha-state" ]] || return 0
  reserve_jdmc_writers || return 1
  case "$action" in
    install|upgrade|uninstall) check_jdmc_ha_transition || return 1 ;;
  esac
  jdmc_path_exists "$state/ha-state/handoff.json" || return 0
  if [[ "$action" == restart ]]; then
    # Do not carry the shared installer lock into the exclusive HA worker.
    # The worker re-reads the enrollment after acquiring the writer lock.
    exec {jdmc_writer_fd}>&- || return 1
    restart_ha_apps=true
    return 0
  fi
  if [[ "$action" == start && -z "$target" && "$skip_jdmc" == false ]]; then
    manage_jdmc start || return 1
  fi
  log_error "JDMC HA controls application writes on this node. Use the HA page to check its role and handoff."
  return 1
}

function main() {
  local action=${1-} target=${2-} skip_jdmc=false restart_ha_apps=false
  check_os || return 3
  case "$action" in
    start|stop|restart|close|status|down)
      if [[ "$target" == --skip-jdmc ]]; then
        skip_jdmc=true
        target=""
      fi
      ;;
  esac
  case "$action" in
    help|h|-h|--help|version|status|tail|cmd|cmd_db|show_services|check_update) ;;
    *) check_jdmc_deployment || return 1 ;;
  esac
  # The recovery UI can operate before the business Compose configuration is ready.
  if [[ "$target" == jdmc ]]; then
    if [[ "$action" == restart ]]; then
      local state
      state=$(get_current_jdmc_data_dir) || return 1
      if jdmc_path_exists "$state/ha-state/handoff.json"; then
        [[ $# == 2 && "$JDMC_SERVICE_NAME" == jdmc.service ]] || return 2
        is_jdmc_enabled || return 1
        "$JDMC_INSTALL_DIR/jdmc" -config "$JDMC_INSTALL_DIR/jdmc.yaml" -ha-restart-manager
        return
      fi
    fi
    case "$action" in
      start|restart)   manage_jdmc "$action"; return ;;
      stop|close|down) manage_jdmc stop; return ;;
      status)          manage_jdmc status; return ;;
      tail)            manage_jdmc logs; return ;;
    esac
  fi

  check_ha_handoff || return 1
  if [[ "$restart_ha_apps" == true ]]; then
    if (( $# > 2 )); then
      log_error "Usage: jmsctl restart [service|--skip-jdmc]"
      return 2
    fi
    [[ "$target" != ignore_db ]] || target=""
    "$JDMC_INSTALL_DIR/jdmc" -config "$JDMC_INSTALL_DIR/jdmc.yaml" -ha-restart-apps "-ha-service=$target"
    return
  fi

  case "$action" in
    backup|backup_db|prepare_db|restore_db|migrate_db|init_db|start_db|stop_db|restart_db|\
    upgrade|install|uninstall|start|restart|stop|close|down|config|reconfig|raw|load_image|pull_images|pull_mysql|pull)
      dbctl_reserve "$action" "$target" || return 1 ;;
    gateway)
      case "$target" in ''|status|streams|check) ;; *) dbctl_reserve "$action" "$target" || return 1 ;; esac ;;
  esac

  # Stale standalone containers can outlive their config and Compose files.
  if [[ "$action" == stop ]]; then
    case "$target" in
      celery)
        retire_merged_services stop celery || return 1
        [[ -f "$CONFIG_FILE" ]] || return 0
        ;;
      chen|kael|lion|magnus|nec|video-worker) retire_merged_services stop "$target"; return ;;
      core|koko|razor)
        retire_merged_services stop "$target" || return 1
        if [[ "$target" == core && -n "${DBCTL_RESTORE_ID:-}" && -f "$DBCTL_PENDING" ]]; then
          dbctl_state core || return 1
          # JDMC snapshots the policy and restores it after a safe outcome.
          if [[ "$DBCTL_RUNNING" == false ]]; then
            [[ -z "$DBCTL_ID" ]] || docker update --restart=no "$DBCTL_ID" >/dev/null || return 1
            return 0
          fi
        fi
        ;;
      ''|ignore_db) retire_merged_services stop || return 1 ;;
    esac
  fi

  case "$action" in
    help|h|-h|--help) usage; return ;;
    install)   bash "${SCRIPT_DIR}/4_install_jumpserver.sh"; return ;;
    uninstall) bash "${SCRIPT_DIR}/8_uninstall.sh"; return ;;
    config)    bash "${SCRIPT_DIR}/config.sh" "$target"; return ;;
    prepare)
      # Standby preparation needs only the existing configuration file.
      if [[ ! -f "$CONFIG_FILE" ]]; then
        log_error "Configuration file not found: ${CONFIG_FILE}"
        return 3
      fi
      prepare_services_for_start "${@:2}"
      return
      ;;
  esac
  check_config_file || return 3
  case "$action" in
    raw|upgrade) normalize_postgresql_expose || return 1 ;;
  esac

  if [[ "$target" == celery || "$target" == gunicorn ]]; then
    case "$action" in
      start|stop|restart|status)
        if [[ "$target" == celery && ( "$action" == start || "$action" == restart ) ]]; then
          retire_merged_services stop celery || return 1
        fi
        manage_core_processes "$action" "$target"
        return
        ;;
    esac
  fi

  case "$action" in
    private-access) bash "$SCRIPT_DIR/private-access.sh" "${@:2}" ;;
    gateway) manage_web_gateway "${@:2}" ;;
    start|restart) start_or_restart_jumpserver ;;
    stop|down|close|pull|status|tail|raw|cmd|reconfig) run_compose_command "$@" ;;
    video-worker) export_video_worker "${@:2}" ;;

    prepare_db)
      [[ $# -eq 1 || ( $# -eq 2 && "$target" == restore ) ]] || return 2
      dbctl_prepare "$target"
      ;;
    backup|backup_db|restore_db)
      postgresql_upgrade_start_guard || return 1
      case "$action" in
        backup|backup_db)
          if [[ "$action" == backup ]] && ! backup_config; then
            log_error "Failed to back up the configuration file"
            return 1
          fi
          bash "${SCRIPT_DIR}/5_db_backup.sh"
          ;;
        restore_db)      bash "${SCRIPT_DIR}/6_db_restore.sh" "${@:2}" ;;
      esac
      ;;
    migrate_db)
      if [[ "$target" == --cleanup && $# == 2 ]]; then
        dbctl_migrate
        return $?
      fi
      [[ $# == 1 ]] || return 2
      if ! perform_db_migrations; then
        log_error "$(gettext 'Failed to change the table structure')!"
        return 1
      fi
      ;;
    init_db)    perform_db_migrations ;;
    restart_db) db_redis_restart "$target" ;;
    stop_db)    db_redis_stop "$target" ;;
    start_db)   db_redis_start "$target" ;;
    cmd_db)     get_db_compose_cmd "$target" ;;

    upgrade)      bash "${SCRIPT_DIR}/7_upgrade.sh" "$target" ;;
    check_update) check_update ;;
    version)      get_current_version ;;
    show_services) get_docker_compose_services ;;
    load_image)   bash "${SCRIPT_DIR}/3_load_images.sh" ;;
    pull_images)  pull_images ;;
    pull_mysql)
      docker pull registry.cn-beijing.aliyuncs.com/jumpservice/mysql:8.0
      docker tag registry.cn-beijing.aliyuncs.com/jumpservice/mysql:8.0 mysql:8.0
      ;;
    *)
      echo "No such command: ${action}"
      usage
      return 2
      ;;
  esac
}

main "$@"
