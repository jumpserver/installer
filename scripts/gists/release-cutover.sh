#!/usr/bin/env bash
# The gateway must bind its real ports and become healthy BEFORE the old DB,
# controller, installer link or CURRENT_VERSION can change. Keep the old
# application containers intact and never pull an alternate Web implementation.
RELEASE_RESTORE_ARMED=0
RELEASE_WEB_CHANGED=0
RELEASE_RUNNING=()

function previous_release() (
  # Never inherit the new package's VERSION, namespace or feature flags.
  cd "$RELEASE_PREVIOUS_DIR" || return 1
  exec env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    HOME=/root JS_CONFIG_DIR="$CONFIG_DIR" AUTO_INSTALL=1 \
    DBCTL_LOCK_FD="${DBCTL_LOCK_FD:-}" bash ./jmsctl.sh raw "$@"
)

function verify_previous_release() {
  local expected=$1 image ref
  RELEASE_PREVIOUS_DIR=$(readlink -e /opt/current/installer) || return 1
  [[ "$RELEASE_PREVIOUS_DIR" != "$PROJECT_DIR" && -d "$RELEASE_PREVIOUS_DIR" ]] || return 1
  python3 "$SCRIPT_DIR/jumpgate-prepare.py" --check-installer "$RELEASE_PREVIOUS_DIR" || return 1
  ref=$(previous_release config --images web) || return 1
  [[ "$ref" == *":$expected" && "$ref" != *[[:space:]]* ]] || return 1
  image=$(docker image inspect -f '{{.Id}}' "$ref") || return 1
  RELEASE_PREVIOUS_IMAGE=$(docker inspect -f '{{.Image}}' jms_web) || return 1
  [[ "$image" == "$RELEASE_PREVIOUS_IMAGE" && "$image" =~ ^sha256:[a-f0-9]{64}$ ]]
}

function capture_release_services() {
  local ids status id name service restart retries extra
  ids=$(docker ps --quiet --no-trunc --filter "label=com.docker.compose.project=$COMPOSE_PROJECT_NAME") || return 1
  RELEASE_RUNNING=()
  for id in $ids; do
    [[ "$id" =~ ^[0-9a-f]{64}$ ]] || return 1
    status=$(docker inspect -f '{{.Name}} {{index .Config.Labels "com.docker.compose.service"}} {{.HostConfig.RestartPolicy.Name}} {{.HostConfig.RestartPolicy.MaximumRetryCount}}' "$id") || return 1
    read -r name service restart retries extra <<<"$status"
    [[ -z "$extra" && "$retries" =~ ^[0-9]+$ && "$restart" =~ ^(no|always|unless-stopped|on-failure)$ ]] || return 1
    case "$service" in
      core|celery|koko|chen|kael|lion|razor|magnus|nec|video-worker|xrdp|ansible-executor) ;;
      *) continue ;;
    esac
    [[ "$name" == "/jms_$service" || ( "$service" == ansible-executor && "$name" == /jms_ansible_executor ) ]] || return 1
    if [[ "$restart" == on-failure && "$retries" != 0 ]]; then restart+=":$retries"; fi
    RELEASE_RUNNING+=("$id $restart")
  done
}

function activate_release_gateway() {
  local previous=$1 status cmd entry id policy confirm=y
  [[ -n "${planned_gateway:-}" && -n "${gateway_before_upgrade:-}" ]] || return 0
  # JDMC may already have shut the installation down. Never publish a new
  # listener on a previously stopped host. PostgreSQL major upgrade owns
  # service fencing and restart intent itself.
  local node_role=${ROLE:-master}
  if [[ "$gateway_before_upgrade" == absent || "${node_role,,}" == standby ||
        "$previous" == "$VERSION" ]] || postgresql_upgrade_pending; then
    gateway_prepare_files --probe "$(gateway_image)"
    return
  fi
  status=$(docker inspect -f '{{.State.Running}}' jms_web) || return 1
  if [[ "$status" != true ]]; then gateway_prepare_files --probe "$(gateway_image)"; return; fi
  if postgresql_upgrade_is_internal; then
    local pg_major
    pg_major=$(get_internal_postgresql_data_version) || return 1
    if [[ -n "$pg_major" && "$pg_major" -lt 18 ]]; then gateway_prepare_files --probe "$(gateway_image)"; return; fi
  fi
  if ! verify_previous_release "$previous" || ! capture_release_services; then
    log_error "Cannot verify the installed release $previous, its Web image or /opt/current/installer. No services were stopped."
    return 1
  fi
  cmd=$(get_docker_compose_cmd_line) || return 1
  read_from_input confirm "$(gettext 'Detected that the JumpServer container is running. Do you want to close the container and continue to upgrade')?" "y/n" y
  [[ "$confirm" == y ]] || return 1
  [[ -n "${backup_config_file:-}" && -f "$backup_config_file" ]] || return 1
  RELEASE_POLICY_BACKUP="$backup_config_file.jumpgate"
  if [[ -d "$RELEASE_POLICY_BACKUP" ]]; then RELEASE_POLICY_SAVED=1; fi
  # Confirm the image starts in isolation, then finish certificate preparation
  # before changing even the restart policy of a running service.
  gateway_prepare_files --probe "$(gateway_image)" || return 1
  prepare_web_gateway || return 1
  RELEASE_RESTORE_ARMED=1
  # Fence the old writers first. Never remove them before gateway readiness.
  local -a ids=()
  for entry in "${RELEASE_RUNNING[@]}"; do
    read -r id policy <<<"$entry"
    ids+=("$id")
  done
  if (( ${#ids[@]} )); then
    docker update --restart=no "${ids[@]}" >/dev/null || return 1
    docker stop "${ids[@]}" >/dev/null || return 1
  fi
  # Preserve the gateway's configured drain interval (including WebSockets).
  docker stop jms_web >/dev/null || return 1
  RELEASE_WEB_CHANGED=1
  ${cmd} up -d --pull never --no-deps web || return 1
  check_gateway_health "$planned_gateway" || return 1
  log_success "The new EE gateway is healthy. Database migration can proceed."
}

function restore_previous_release() {
  local entry id policy status failed=0
  [[ "$RELEASE_RESTORE_ARMED" == 1 ]] || return 0
  log_warn "Activation failed before schema migration. Restoring the previous JumpServer release."
  if [[ "$RELEASE_WEB_CHANGED" == 1 ]]; then
    status=$(live_gateway) || return 1
    if [[ "$status" != absent ]]; then
      docker rm -f jms_web >/dev/null || return 1
    fi
    if [[ "${RELEASE_POLICY_SAVED:-0}" == 1 && ! -d "$RELEASE_POLICY_BACKUP" ]]; then
      log_error "Gateway policy backup is missing: $RELEASE_POLICY_BACKUP"
      return 1
    fi
    python3 "$SCRIPT_DIR/jumpgate-prepare.py" --restore-policy "$(get_config VOLUME_DIR)" \
      "$RELEASE_POLICY_BACKUP" || return 1
  fi
  # Recover the exact previous running set and restart policies. This also
  # restores a former standalone Celery or Video Worker. Never start a service
  # that was disabled or stopped before this upgrade.
  for entry in "${RELEASE_RUNNING[@]}"; do
    read -r id policy <<<"$entry"
    docker update --restart="$policy" "$id" >/dev/null || failed=1
    docker start "$id" >/dev/null || failed=1
  done
  [[ "$failed" == 0 ]] || return 1
  if [[ "$RELEASE_WEB_CHANGED" == 1 ]]; then
    previous_release up -d --pull never --no-deps web || return 1
  else
    docker start jms_web >/dev/null || return 1
  fi
  [[ "$(docker inspect -f '{{.Image}}' jms_web)" == "$RELEASE_PREVIOUS_IMAGE" ]] || return 1
  wait_container_healthy jms_web 180 2 || return 1
  for entry in "${RELEASE_RUNNING[@]}"; do
    read -r id policy <<<"$entry"
    status=$(docker inspect -f '{{if .State.Health}}check{{else}}{{.State.Running}}{{end}}' "$id") || return 1
    if [[ "$status" == check ]]; then
      wait_container_healthy "$id" 300 2 || return 1
    else
      [[ "$status" == true ]] || return 1
    fi
  done
  log_success "Restored JumpServer $(get_config CURRENT_VERSION) from $RELEASE_PREVIOUS_DIR. No schema migration ran."
}
