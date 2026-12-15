#!/usr/bin/env bash
# Only a v5 EE package with the companion image can change the default Web stack.
# Tag suffix, edition and manifest are independent inputs (including during upgrades).
function gateway_bundled() {
  [[ "${JUMPWAF_BUNDLED:-0}" == 1 && "${VERSION:-}" == *-ee ]] && is_enterprise_edition
}

function get_web_gateway() {
  if ! gateway_bundled; then
    echo nginx
    return
  fi
  case "$(get_config_or_env WEB_GATEWAY auto)" in
    auto|jumpwaf) echo jumpwaf ;;
    nginx) echo nginx ;;
    *) log_error 'WEB_GATEWAY must be auto, nginx or jumpwaf'; return 1 ;;
  esac
}

function gateway_image() {
  local service=web
  if [[ "$1" == jumpwaf ]]; then service=jumpwaf; fi
  printf '%s/%s:%s\n' "$(get_image_namespace)" "$service" "$VERSION"
}

function gateway_enabled() {
  gateway_bundled && [[ "$(get_config_or_env WEB_ENABLED 1)" != 0 ]]
}

function gateway_lock() {
  # Serialize choices across old/new installer directories. Do not lock the
  # config file itself, since a successful change replaces its inode.
  gateway_enabled || return 0
  command -v flock >/dev/null || { log_error "flock is required for an EE gateway change"; return 1; }
  exec {gateway_fd}<"$CONFIG_DIR" || return 1
  flock -n "$gateway_fd" || { log_error "A gateway change is already in progress"; return 1; }
}

function live_gateway() {
  local metadata project service vendor
  metadata=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.service"}}|{{index .Config.Labels "org.jumpserver.gateway"}}' jms_web 2>/dev/null) || {
    # A manual switch must not replace an unrelated installation.
    if [[ -n "$(docker ps -aq --filter name='^/jms_web$')" ]]; then return 1; fi
    echo absent
    return
  }
  IFS='|' read -r project service vendor <<<"$metadata"
  if [[ "$project" != "$COMPOSE_PROJECT_NAME" || "$service" != web ]]; then
    log_error "jms_web does not belong to this Compose project"
    return 1
  fi
  if [[ "$vendor" == jumpwaf ]]; then echo jumpwaf; else echo nginx; fi
}

function gateway_incompatibility() {
  if [[ "$(get_config_or_env USE_LB 1)" == 0 && -z "$(get_config_or_env JUMPWAF_TRUSTED_PROXIES)" ]]; then
    echo 'USE_LB=0 requires explicit JUMPWAF_TRUSTED_PROXIES CIDRs'
  elif [[ -n "$(get_config_or_env BASIC_AUTH_PASSWORD)" ]]; then
    echo 'legacy BASIC_AUTH_PASSWORD requires review'
  elif [[ -d "$CONFIG_DIR/nginx/gm_certs" && -n "$(find "$CONFIG_DIR/nginx/gm_certs" -mindepth 1 -not -name .gitkeep -print -quit)" ]]; then
    echo 'GM/T certificates require a compatible TLS terminator'
  elif ! command -v python3 >/dev/null || ! python3 -c 'import sys; sys.exit(sys.version_info < (3, 8))'; then
    echo 'Python 3.8 or later is required'
  fi
  return 0
}

function gateway_needs_public_tree() {
  local data
  gateway_enabled || return 1
  data="$(get_config_or_env VOLUME_DIR)/core/data"
  [[ -d "$data" && -n "$(find "$data" -maxdepth 0 ! -perm -0001 -print -quit)" ]] &&
    command -v python3 >/dev/null && python3 -c 'import sys; sys.exit(sys.version_info < (3, 8))'
}

function gateway_prepare_files() {
  local mode=$1 image=$2 jdmc callback
  jdmc=$(get_config_or_env JUMPWAF_JDMC_CERT)
  # JDMC presents its persistent callback identity for jdmc.host.internal,
  # independent of the public site certificate and its rotations.
  callback="$(get_current_jdmc_data_dir)/.installer/transport/callback/server.crt"
  if [[ -z "$jdmc" && -f "$callback" && "$(get_config_or_env JUMPWAF_JDMC_SERVER_NAME jdmc.host.internal)" == jdmc.host.internal ]]; then
    jdmc=$callback
  fi
  HTTP_PORT="$(get_config_or_env HTTP_PORT)" python3 "$SCRIPT_DIR/jumpwaf-prepare.py" "$mode" \
    "$(get_config_or_env VOLUME_DIR)" "$CONFIG_DIR" "$image" "$(get_config_or_env HTTPS_PORT)" \
    "$(get_config_or_env SSL_CERTIFICATE)" "$(get_config_or_env SSL_CERTIFICATE_KEY)" \
    "$jdmc" "$(get_config_or_env SERVER_NAME)"
}

function check_web_gateway() {
  local image version issue
  gateway_enabled || return 0
  # A healthy, established gateway must be restartable after the operator
  # prunes unused images. Require a rollback image for transitions only.
  if [[ "${2:-transition}" != restart || "$(get_config WEB_GATEWAY_MIGRATION_PENDING)" == "$VERSION" ]]; then
    image=$(gateway_image nginx)
    docker image inspect "$image" >/dev/null || {
      log_error "The same-version NGINX image is required for recovery: $image"
      return 1
    }
  fi
  [[ "$1" == jumpwaf ]] || return 0
  issue=$(gateway_incompatibility) || return 1
  if [[ -n "$issue" ]]; then log_error "$issue"; return 1; fi
  image=$(gateway_image jumpwaf)
  version=$(docker image inspect -f '{{index .Config.Labels "org.jumpserver.gateway"}}:{{index .Config.Labels "org.jumpserver.gateway.version"}}' "$image") || return 1
  if [[ "$version" != "jumpwaf:$VERSION" ]]; then
    log_error "Invalid gateway image build or edition: $image"
    return 1
  fi
  if [[ -n "${JUMPWAF_REVISION:-}" ]] &&
      [[ "$(docker image inspect -f '{{index .Config.Labels "org.jumpserver.gateway.revision"}}' "$image")" != "$JUMPWAF_REVISION" ]]; then
    log_error "Gateway image revision differs from the installed release"
    return 1
  fi
  gateway_prepare_files --check "$image" || {
    log_error "JumpWAF preflight failed. Existing configuration and active services were not changed."
    return 1
  }
}

# Called before JDMC deployment, database changes or service shutdown. Only a
# first automatic migration from stock NGINX can schedule a one-time rollback.
function plan_web_gateway() {
  local current configured issue mounts path volume
  planned_gateway=''
  pending_gateway=''
  gateway_enabled || return 0
  current=$(live_gateway) || return 1
  configured=$(get_config_or_env WEB_GATEWAY auto)
  volume=$(get_config_or_env VOLUME_DIR)
  planned_gateway=$(get_web_gateway) || return 1
  if [[ "$planned_gateway" == jumpwaf && "$current" == nginx ]]; then
    mounts=$(docker inspect -f '{{range .Mounts}}{{println .Destination}}{{end}}' jms_web) || return 1
    while IFS= read -r path; do
      case "$path" in
        /etc/nginx/cert|/etc/nginx/gm_certs|/var/log/nginx|/opt/jumpserver/data|'') ;;
        /opt/jumpserver/data/static|/opt/jumpserver/data/.well-known|/opt/jumpserver/data/media|/opt/jumpserver/data/version.txt)
          [[ -d "$volume/nginx/data/public" ]] || { log_error "Review custom Web mount: $path"; return 1; }
          ;;
        *) log_error "Review custom Web mount before changing gateways: $path"; return 1 ;;
      esac
    done <<<"$mounts"
  fi
  if [[ "$configured" == auto && "$current" != jumpwaf && ! -e "$volume/jumpwaf/config/gateway.toml" &&
        -z "$(get_config_or_env JUMPWAF_SSO_ORIGIN)" ]]; then
    issue=$(gateway_incompatibility) || return 1
    if [[ -n "$issue" ]]; then
      log_warn "Keeping WEB_GATEWAY=nginx. $issue. Review before running ./jmsctl.sh gateway jumpwaf."
      planned_gateway=nginx
    elif [[ "$1" == upgrade && "$current" == nginx ]]; then
      pending_gateway="$VERSION"
    fi
  fi
  check_web_gateway "$planned_gateway"
}

function persist_web_gateway() {
  [[ -n "${planned_gateway:-}" ]] || return 0
  if [[ -n "${pending_gateway:-}" ]]; then
    set_config WEB_GATEWAY_MIGRATION_PENDING "$pending_gateway" || return 1
  elif [[ "$(has_config WEB_GATEWAY_MIGRATION_PENDING)" == 1 ]]; then
    remove_config WEB_GATEWAY_MIGRATION_PENDING || return 1
  fi
  set_config WEB_GATEWAY "$planned_gateway" || return 1
  log_success "Web gateway: $planned_gateway"
}

function prepare_web_gateway() {
  local image=${1:-} kind
  gateway_enabled || return 0
  if [[ -n "$image" ]]; then
    # HA may be preparing a stopped container from the previous release.
    kind=$(docker image inspect -f '{{if .Config.Labels}}{{index .Config.Labels "org.jumpserver.gateway"}}{{end}}' "$image" 2>/dev/null || true)
    [[ "$kind" == jumpwaf ]] || return 0
  else
    kind=$(get_web_gateway) || return 1
    if [[ "$kind" == nginx ]]; then
      if gateway_needs_public_tree; then
        python3 "$SCRIPT_DIR/jumpwaf-prepare.py" --nginx-public "$(get_config_or_env VOLUME_DIR)" || return 1
      fi
      return 0
    fi
    image=$(gateway_image jumpwaf)
  fi
  gateway_prepare_files --prepare "$image"
}

function check_gateway_health() {
  local desired=$1
  wait_container_healthy jms_web "$(get_config CONTAINER_HEALTH_TIMEOUT 120)" 2 || return 1
  [[ "$(live_gateway)" == "$desired" ]] || {
    log_error "The running jms_web does not match the selected gateway"
    return 1
  }
}

function apply_gateway() {
  local WEB_GATEWAY=$1 cmd has_socket=0 need_socket=0 desired_origin= current_origin=
  cmd=$(get_docker_compose_cmd_line) || return 1
  prepare_web_gateway "" || return 1
  # Keep the other components and the host port mappings in place.
  ${cmd} up -d --pull never --no-deps web || return 1
  check_gateway_health "$WEB_GATEWAY" || return 1
  # Reconcile the isolated ticket issuer mount only if Core has or needs it.
  [[ "$(get_config_or_env CORE_ENABLED 1)" != 0 ]] || return 0
  if [[ "$WEB_GATEWAY" == jumpwaf ]]; then
    desired_origin=$(get_config_or_env JUMPWAF_SSO_ORIGIN)
    if [[ -n "$desired_origin" ]]; then need_socket=1; fi
  fi
  if [[ "$(docker inspect -f '{{range .Mounts}}{{println .Destination}}{{end}}' jms_core 2>/dev/null)" == *"/run/jumpwaf-sso"* ]]; then
    has_socket=1
    current_origin=$(docker exec jms_core printenv JMS_JUMPWAF_SSO_ORIGIN 2>/dev/null || true)
  fi
  if [[ "$has_socket" != "$need_socket" || "$current_origin" != "$desired_origin" ]]; then
    ${cmd} up -d --pull never --no-deps --wait --wait-timeout 180 core || return 1
  fi
}

function commit_gateway_choice() {
  set_config WEB_GATEWAY "$1" || return 1
  if [[ "$(has_config WEB_GATEWAY_MIGRATION_PENDING)" == 1 ]]; then
    remove_config WEB_GATEWAY_MIGRATION_PENDING || return 1
  fi
  gen_safe_config >/dev/null
}

# Web readiness only covers the gateway itself. A cold Core, KoKo or Razor
# can still return 502. Use one budget for all enabled local HTTP backends.
function wait_gateway_upstreams() {
  local services timeout deadline name status missing previous='' kael
  kael=$(get_config_or_env KAEL_ENABLED 1)
  services=" $(get_enabled_services) " || return 1
  timeout=$(get_config CONTAINER_HEALTH_TIMEOUT 300)
  [[ "$timeout" =~ ^[0-9]+$ ]] || timeout=300
  deadline=$((SECONDS + 10#$timeout))
  while :; do
    missing=''
    for name in core koko razor; do
      [[ "$services" == *" $name "* ]] || continue
      status=$(docker inspect -f '{{.State.Health.Status}}' "jms_$name" 2>/dev/null) || status=''
      if [[ "$status" != healthy ]]; then
        missing+=" $name"
      elif [[ "$name" == koko && "$kael" != 0 && "$kael" != false ]]; then
        # KoKo's own healthcheck does not cover its supervised Kael process.
        if ! timeout 5 docker exec jms_koko check http://localhost:8083/kael/health/ready >/dev/null 2>&1; then
          missing+=' kael'
        fi
      fi
    done
    [[ -n "$missing" ]] || return 0
    if (( SECONDS >= deadline )); then
      log_error "JumpWAF is running, but these upstreams are not ready:$missing. Kept JumpWAF. Check ./jmsctl.sh status and service logs."
      return 1
    fi
    if [[ "$previous" != "$missing" ]]; then
      echo "Waiting for JumpWAF upstreams:$missing"
      previous=$missing
    fi
    sleep 2
  done
}

function finish_web_gateway() {
  local chosen pending=0
  gateway_enabled || return 0
  chosen=$(get_web_gateway) || return 1
  [[ "$chosen" == jumpwaf ]] || return 0
  if check_gateway_health "$chosen"; then
    if [[ "$(get_config WEB_GATEWAY_MIGRATION_PENDING)" == "$VERSION" ]]; then
      # Only a gateway failure can trigger automatic recovery. Never leave
      # a rollback armed while operators diagnose an unrelated application.
      commit_gateway_choice "$chosen" || return 1
      pending=1
    fi
    if [[ "${1:-}" == stack ]]; then
      wait_gateway_upstreams || return 1
      check_gateway_health "$chosen" || return 1
    fi
    if [[ "$pending" == 1 ]]; then log_success "JumpWAF Web migration verified"; fi
    return 0
  fi
  recover_first_gateway
  return 1
}

function recover_first_gateway() {
  local failed_service=${1:-} old
  gateway_enabled && [[ "$(get_config WEB_GATEWAY_MIGRATION_PENDING)" == "$VERSION" &&
    "$(get_web_gateway)" == jumpwaf ]] || return 0
  old=$(live_gateway) || return 1
  if [[ "$failed_service" == stack ]]; then
    # A non-zero result from a multi-service up can be unrelated to Web.
    # Never downgrade a running WAF or infer a Web failure from an absent
    # container. Recover only when Docker reported a Web start failure.
    [[ "$old" == jumpwaf ]] || return 0
    case "$(docker inspect -f '{{.State.Status}}|{{.State.Error}}' jms_web)" in
      exited\|*|dead\|*|created\|?*) ;;
      *) return 0 ;;
    esac
  fi
  log_warn "First JumpWAF start failed. Restoring this release's NGINX service."
  if apply_gateway nginx && commit_gateway_choice nginx; then
    log_error "Recovered Web on NGINX. Review the failed migration before switching again."
  else
    log_error "Gateway recovery did not complete. Inspect jms_web and retry ./jmsctl.sh gateway nginx."
  fi
}

function manage_web_gateway() {
  local command=${1:-status} old chosen base image
  gateway_enabled || { log_error "This command requires an EE package with JumpWAF and Web enabled"; return 1; }
  chosen=$(get_web_gateway) || return 1
  old=$(live_gateway) || return 1
  base="$(get_config_or_env VOLUME_DIR)/jumpwaf"
  image=$(gateway_image jumpwaf)
  case "$command" in
    status)
      printf 'Configured: %s\nContainer: %s\n' "$chosen" "$old"
      if [[ "$old" != absent ]]; then
        docker inspect -f 'Image: {{.Config.Image}} ({{.State.Status}}{{if .State.Health}}, {{.State.Health.Status}}{{end}})' jms_web
      fi
      ;;
    check) check_web_gateway jumpwaf && log_success 'JumpWAF preflight passed' ;;
    render) gateway_prepare_files --render "$image" ;;
    nginx|jumpwaf)
      gateway_lock || return 1
      old=$(live_gateway) || return 1
      check_web_gateway "$command" || return 1
      if apply_gateway "$command" && commit_gateway_choice "$command"; then
        log_success "Web gateway: $command"
        return 0
      fi
      log_error "Web gateway switch failed"
      if [[ "$old" != absent && "$old" != "$command" ]]; then
        apply_gateway "$old" && commit_gateway_choice "$old" || log_error "Failed to restore $old. Check jms_web before retrying."
      fi
      return 1
      ;;
    console|ctl)
      [[ "$old" == jumpwaf ]] || { log_error 'JumpWAF is not running'; return 1; }
      if [[ "$command" == ctl ]]; then
        shift
        docker exec -i --user 65534:65534 jms_web jumpwaf ctl --socket /run/jumpwaf/control.sock "$@"
        return
      fi
      echo "Local console only. Initial password handoff: $base/bootstrap/initial-password"
      # A PID 1 without an init process can ignore SIGINT and leak a host listener.
      exec docker run --rm --init --name jms_jumpwaf_console --pull never --network host \
        --cap-drop ALL --user 65534:65534 --read-only \
        --security-opt no-new-privileges --tmpfs /tmp:rw,nosuid,nodev,mode=1777 \
        -v "$base/config:/etc/jumpwaf/config:ro" -v "$base/run:/run/jumpwaf:ro" \
        -e "JUMPWAF_CONSOLE_PORT=$(get_config_or_env JUMPWAF_CONSOLE_PORT 39090)" "$image" console
      ;;
    *) log_error 'Usage: ./jmsctl.sh gateway status|check|render|jumpwaf|nginx|console|ctl'; return 2 ;;
  esac
}
