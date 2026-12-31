#!/usr/bin/env bash
# One EE Web image provides both engines. CE and legacy releases keep native nginx.
# Tag suffix, edition and manifest are independent inputs (including during upgrades).
function gateway_bundled() {
  [[ "${JUMPGATE_BUNDLED:-0}" == 1 && "${VERSION:-}" == *-ee ]] && is_enterprise_edition
}

function get_web_gateway() {
  if ! gateway_bundled; then
    echo nginx
    return
  fi
  case "$(get_config_or_env WEB_GATEWAY auto)" in
    auto|jumpgate|jumpwaf) echo jumpgate ;;
    nginx) echo nginx ;;
    *) log_error 'Invalid WEB_GATEWAY. Expected auto, jumpgate or nginx in config.txt'; return 1 ;;
  esac
}

function gateway_data_name() {
  python3 -B "$SCRIPT_DIR/gateway_storage.py" "$(get_config_or_env VOLUME_DIR)"
}

function gateway_image() {
  printf '%s/web:%s\n' "$(get_image_namespace)" "$VERSION"
}

# New Core images hide both the menu and the SSO APIs when the local issuer
# is unavailable. Older images still need the mount removed under NGINX.
function gateway_core_issuer_mount() {
  local engine=$1 image
  [[ "$(get_config_or_env CORE_ENABLED 1)" != 0 && -n "$(get_config_or_env JUMPGATE_SSO_ORIGIN)" ]] || return 1
  [[ "$engine" == jumpgate ]] && return 0
  image=${gateway_live_core_image:-"$(get_image_namespace)/core:$VERSION"}
  [[ "$(docker image inspect -f '{{if .Config.Labels}}{{index .Config.Labels "org.jumpserver.core.jumpgate-sso"}}{{end}}' "$image" 2>/dev/null)" == live-v1 ]]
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
    local existing
    existing=$(docker ps -aq --filter name='^/jms_web$') || return 1
    [[ -z "$existing" ]] || return 1
    echo absent
    return
  }
  IFS='|' read -r project service vendor <<<"$metadata"
  if [[ "$project" != "$COMPOSE_PROJECT_NAME" || "$service" != web ]]; then
    log_error "jms_web does not belong to this Compose project"
    return 1
  fi
  case "$vendor" in
    jumpgate|jumpwaf) echo "$vendor" ;;
    *) echo nginx ;;
  esac
}

function gateway_incompatibility() {
  if [[ "$(get_config_or_env USE_LB 1)" == 0 && -z "$(get_config_or_env JUMPGATE_TRUSTED_PROXIES)" ]]; then
    echo 'USE_LB=0 requires explicit JUMPGATE_TRUSTED_PROXIES CIDRs'
  elif [[ -n "$(get_config_or_env BASIC_AUTH_PASSWORD)" ]]; then
    echo 'legacy BASIC_AUTH_PASSWORD requires review'
  elif ! command -v python3 >/dev/null || ! python3 -c 'import sys; sys.exit(sys.version_info < (3, 8))'; then
    echo 'Python 3.8 or later is required'
  fi
  return 0
}

# Use the same immutable overlay for Compose, the isolated upgrade probe and
# the Web adapter. No CLI command may put publications back on a backend.
function gateway_stream_plan() {
  local enabled engine
  local -a app_services
  engine=$(get_web_gateway) || return 1
  if [[ "$engine" == nginx ]]; then set -- --nginx "$@"; fi
  enabled=$(get_enabled_services) || return 1
  read -r -a app_services <<<"$enabled"
  python3 -B "$SCRIPT_DIR/jumpgate-streams.py" "$CONFIG_FILE" "$@" --services "${app_services[@]}"
}

# Before callback identities, JDMC generated a self-signed Web certificate
# with a localhost SAN. Only adapt the TLS name, never the upstream address.
function gateway_legacy_jdmc_localhost() {
  local cert="$CONFIG_DIR/nginx/tls/jdmc-selfsigned.crt" transport
  [[ -s "$cert" ]] || return 1
  transport="$(get_current_jdmc_data_dir)/.installer/transport"
  [[ ! -f "$transport/callback/server.crt" && ! -f "$transport/ca.crt" ]] || return 1
  [[ -z "$(get_config_or_env JUMPGATE_JDMC_CERT)" && -z "$(get_config_or_env JUMPGATE_JDMC_SERVER_NAME)" ]] || return 1
  openssl verify -purpose sslserver -verify_hostname localhost -check_ss_sig -trusted "$cert" "$cert" >/dev/null 2>&1
}

function gateway_prepare_files() {
  local mode=$1 image=$2 jdmc transport callback
  local -x JUMPGATE_STREAM_OVERLAY= JMS_WEB_ENGINE JMS_CORE_ISSUER_MOUNT=0
  JMS_WEB_ENGINE=$(get_web_gateway) || return 1
  if [[ "$JMS_WEB_ENGINE" == nginx ]] && gateway_core_issuer_mount nginx; then
    JMS_CORE_ISSUER_MOUNT=1
  fi
  case "$mode" in
    --check|--probe) JUMPGATE_STREAM_OVERLAY=$(gateway_stream_plan --verify) || return 1 ;;
    --render) JUMPGATE_STREAM_OVERLAY=$(gateway_stream_plan) || return 1 ;;
  esac
  jdmc=$(get_config_or_env JUMPGATE_JDMC_CERT) || return 1
  transport="$(get_current_jdmc_data_dir)/.installer/transport"
  callback="$transport/callback/server.crt"
  if [[ -z "$jdmc" && "$(get_config_or_env JUMPGATE_JDMC_SERVER_NAME jdmc.host.internal)" == jdmc.host.internal ]]; then
    # JumpGate pins the leaf. NGINX verifies the chain against its issuing CA.
    if [[ "$JMS_WEB_ENGINE" == nginx && ( -f "$callback" || -f "$transport/ca.crt" ) ]]; then
      jdmc="$transport/ca.crt"
      if ! openssl verify -purpose sslserver -verify_hostname jdmc.host.internal -trusted "$jdmc" "$callback" >/dev/null; then
        log_error "Cannot verify the JDMC callback certificate against the node CA at $jdmc"
        return 1
      fi
    elif [[ -f "$callback" ]]; then
      jdmc=$callback
    elif [[ "$JMS_WEB_ENGINE" == nginx ]] && gateway_legacy_jdmc_localhost; then
      # The isolated Compose probe must use the same SNI as the actual Web service.
      local -x JUMPGATE_JDMC_SERVER_NAME=localhost
    fi
  fi
  HTTP_PORT="$(get_config_or_env HTTP_PORT)" python3 "$SCRIPT_DIR/jumpgate-prepare.py" "$mode" \
    "$(get_config_or_env VOLUME_DIR)" "$CONFIG_DIR" "$image" "$(get_config_or_env HTTPS_PORT)" \
    "$(get_config_or_env SSL_CERTIFICATE)" "$(get_config_or_env SSL_CERTIFICATE_KEY)" \
    "$jdmc" "$(get_config_or_env SERVER_NAME)"
}

# Match Web's effective trust list. A disabled LB may leave historical CIDRs
# in config.txt, including the old JUMPWAF_TRUSTED_PROXIES spelling.
function private_access_trusted_proxies() {
  if [[ "$(get_config_or_env USE_LB 1)" == 0 ]]; then
    get_config_or_env JUMPGATE_TRUSTED_PROXIES
  fi
}

# Private ingress is a persistent publication policy. Reject incompatible
# targets while the currently installed services are still running.
function private_access_guard() {
  local mode dir
  mode=$(get_config PRIVATE_ACCESS_MODE off) || return 1
  dir="${CONFIG_DIR:-/opt/jumpserver/config}/private-access"
  if [[ -e "$dir/pending" ]]; then
    log_error "Confirm or roll back the pending private-access cutover first."
    return 1
  fi
  if [[ -e "$dir/private-only" && "$mode" != private ]]; then
    log_error "Private-only mode cannot be disabled through config.txt."
    return 1
  fi
  [[ "${mode:-off}" != off ]] || return 0
  if [[ ! "$mode" =~ ^(pilot|private)$ || ! -f "$dir/active" ||
        ( "$mode" == private && ! -f "$dir/private-only" ) ]] ||
      ! gateway_enabled || [[ "$(get_web_gateway)" != jumpgate || "$(get_config HTTPS_PORT)" != 443 ]]; then
    log_error "Private access requires a configured EE JumpGate with HTTPS 443."
    return 1
  fi
  [[ -f "$PROJECT_DIR/assets/private-access/gateway.py" && -f "$PROJECT_DIR/compose/private-only.yml" ]] ||
    { log_error "This release lacks the private access service"; return 1; }
}

function private_access_auth_config() {
  local image
  image=$(gateway_image) || return 1
  python3 -B "$SCRIPT_DIR/prepare-private-access.py" "$1" --config "$CONFIG_DIR" \
    --volume "$(get_config_or_env VOLUME_DIR)" --image "$image" --host "$(get_config SERVER_NAME)" \
    --endpoint "$(get_config PRIVATE_ACCESS_ENDPOINT)" --group "$(get_config PRIVATE_ACCESS_GROUP)" \
    --vip "$(get_config PRIVATE_ACCESS_VIP)" --trusted-proxies "$(private_access_trusted_proxies)" \
    --subnet "$(get_config DOCKER_SUBNET)" --subnet "$(get_config DOCKER_EXECUTOR_SUBNET)"
}

function check_private_access_upgrade() {
  local cfg core
  private_access_guard || return 1
  [[ "$(get_config PRIVATE_ACCESS_MODE off)" != off ]] || return 0
  sh "$PROJECT_DIR/assets/private-access/install.sh" --check || return 1
  cfg=$(get_docker_compose_cmd_line) || return 1
  core=$(${cfg} config --format json | python3 -c 'import json,sys;print(json.load(sys.stdin)["services"]["core"]["image"])') || return 1
  docker run --rm --network none --pull never --entrypoint /bin/sh "$core" -ec \
    'test -f /opt/jumpserver/apps/authentication/api/private_access.py &&
     test -f /opt/jumpserver/apps/authentication/migrations/0017_private_access_lease.py' ||
    { log_error "Target Core lacks the private access API or migration"; return 1; }
  # Only the upgrade flow replaces generated auth routes after migration.
  if [[ "${1:-}" == upgrade ]]; then
    private_access_auth_config --check-upgrade || return 1
  else
    private_access_auth_config --check || return 1
  fi
}

function check_web_gateway() {
  local image version issue
  check_private_access_upgrade "${1:-}" || return 1
  gateway_enabled || return 0
  issue=$(gateway_incompatibility) || return 1
  if [[ -n "$issue" ]]; then log_error "$issue"; return 1; fi
  image=$(gateway_image)
  version=$(docker image inspect -f '{{index .Config.Labels "org.jumpserver.gateway"}}:{{index .Config.Labels "org.jumpserver.gateway.version"}}' "$image") || return 1
  if [[ "$version" != "jumpgate:$VERSION" ]]; then
    log_error "Invalid gateway image build or edition: $image"
    return 1
  fi
  if [[ -n "${JUMPGATE_REVISION:-}" ]] &&
      [[ "$(docker image inspect -f '{{index .Config.Labels "org.jumpserver.gateway.revision"}}' "$image")" != "$JUMPGATE_REVISION" ]]; then
    log_error "Gateway image revision differs from the installed release"
    return 1
  fi
  if [[ "$(docker image inspect -f '{{index .Config.Labels "org.jumpserver.web.engines"}}' "$image")" != nginx,jumpgate ]]; then
    log_error "The selected Web image does not contain both NGINX and JumpGate"
    return 1
  fi
  if [[ "$(docker image inspect -f '{{index .Config.Labels "org.jumpserver.gateway.streams"}}' "$image")" != 1 ]]; then
    log_error "This EE release needs a gateway image with managed TCP/UDP listeners"
    return 1
  fi
  if [[ "${JUMPGATE_TLCP_BUNDLED:-0}" == 1 ]] &&
      [[ "$(docker image inspect -f '{{index .Config.Labels "org.jumpserver.gateway.tlcp"}}' "$image")" != 1 ]]; then
    log_error "This EE release requires a TLCP-capable gateway image"
    return 1
  fi
  gateway_prepare_files --check "$image" || {
    log_error "Web gateway preflight failed. Existing configuration and active services were not changed."
    return 1
  }
}

# Resolve the release gateway before JDMC deployment, shutdown or DB writes.
function plan_web_gateway() {
  local current mounts path volume
  planned_gateway=''
  private_access_guard || return 1
  gateway_enabled || return 0
  current=$(live_gateway) || return 1
  if [[ "${1:-}" == upgrade ]]; then gateway_before_upgrade=$current; fi
  volume=$(get_config_or_env VOLUME_DIR)
  planned_gateway=$(get_web_gateway) || return 1
  if [[ "$current" == nginx ]]; then
    mounts=$(docker inspect -f '{{range .Mounts}}{{println .Destination}}{{end}}' jms_web) || return 1
    while IFS= read -r path; do
      case "$path" in
        /etc/nginx/cert|/etc/nginx/gm_certs|/run/jms-tls|/var/log/nginx|/opt/jumpserver/data|'') ;;
        /opt/jumpserver/data/static|/opt/jumpserver/data/.well-known|/opt/jumpserver/data/media|/opt/jumpserver/data/version.txt)
          [[ -d "$volume/nginx/data/public" ]] || { log_error "Review custom Web mount: $path"; return 1; }
          ;;
        *) log_error "Review custom Web mount before changing gateways: $path"; return 1 ;;
      esac
    done <<<"$mounts"
  fi
  # JDMC must inspect the previous container before its stop command
  # removes it. The full image and binding check runs inside upgrade.
  if [[ "${1:-}" == preflight ]]; then
    local issue
    issue=$(gateway_incompatibility) || return 1
    if [[ -n "$issue" ]]; then log_error "$issue"; return 1; fi
    # JDMC may stop the previous release before the target image is loaded.
    # Check the actual site files and callback trust without Docker first.
    local site
    site=$(gateway_prepare_files --check-site "") || return 1
    if [[ "$(get_config PRIVATE_ACCESS_MODE off)" != off ]]; then
      # JDMC may shut down the old stack right after this preflight. Validate
      # the merged publication policy and both target images before that.
      get_docker_compose_cmd_line >/dev/null || return 1
      bash "$SCRIPT_DIR/3_load_images.sh" "$VERSION" private-access || return 1
      check_web_gateway upgrade || return 1
    elif [[ "$site" == tlcp ]]; then
      # Validate real SM2 material in the target engine before JDMC stops anything.
      bash "$SCRIPT_DIR/3_load_images.sh" --gateway-only || return 1
      check_web_gateway || return 1
    fi
    return 0
  fi
  check_web_gateway "${1:-}"
}

function persist_web_gateway() {
  [[ -n "${planned_gateway:-}" ]] || return 0
  if [[ "$(has_config WEB_GATEWAY_MIGRATION_PENDING)" == 1 ]]; then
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
    [[ "$kind" == jumpgate ]] || return 0
    # A stopped dual-engine Web image has both binaries. Its container
    # label records the engine JDMC will actually resume.
    local WEB_GATEWAY
    WEB_GATEWAY=$(live_gateway) || return 1
    [[ "$WEB_GATEWAY" == nginx || "$WEB_GATEWAY" == jumpgate ]] || return 1
  else
    image=$(gateway_image)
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
  WEB_GATEWAY="$desired" gateway_stream_plan --live >/dev/null || return 1
}

# Only re-create live receivers whose publications or trust network actually
# change. Do not start disabled or previously stopped services on an HA node.
function handoff_gateway_streams() {
  local cmd=$1 names
  local -a targets
  gateway_enabled || return 0
  names=$(gateway_stream_plan --handoff) || return 1
  [[ -n "$names" ]] || return 0
  read -r -a targets <<<"$names"
  echo "Updating Web port ownership: $names"
  if [[ "${targets[0]}" == web ]]; then
    ${cmd} stop web || return 1
    targets=("${targets[@]:1}")
  fi
  ${cmd} up -d --wait --wait-timeout "$(get_config CONTAINER_HEALTH_TIMEOUT 300)" --pull never --no-deps "${targets[@]}"
}

function apply_gateway() {
  local switch_timeout=${1:-}
  local desired cmd gateway_live_core_image= desired_origin= current_origin= current_mount= desired_mount=
  local trust_file trust_before
  local -a up=(up -d --pull never --no-deps)
  desired=$(get_web_gateway) || return 1
  # A manual switch must negotiate with the running Core, not a newer image
  # that may already have been loaded under the same tag during an upgrade.
  if [[ "$(get_config_or_env CORE_ENABLED 1)" != 0 ]]; then
    gateway_live_core_image=$(docker inspect -f '{{if .State.Running}}{{.Image}}{{end}}' jms_core 2>/dev/null || true)
  fi
  cmd=$(get_docker_compose_cmd_line) || return 1
  if [[ -n "$gateway_live_core_image" ]]; then
    current_mount=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/run/jumpwaf-sso"}}{{.Source}}:{{.RW}}{{end}}{{end}}' jms_core) || return 1
    if [[ -n "$current_mount" ]]; then
      current_origin=$(docker exec jms_core printenv JMS_JUMPGATE_SSO_ORIGIN 2>/dev/null || true)
    fi
    if gateway_core_issuer_mount "$desired"; then
      desired_origin=$(get_config_or_env JUMPGATE_SSO_ORIGIN)
      if [[ "$(get_config PRIVATE_ACCESS_MODE off)" == private ]]; then
        desired_origin="https://$(get_config PRIVATE_ACCESS_VIP)"
      fi
      desired_mount="$(get_config_or_env VOLUME_DIR)/$(gateway_data_name)/sso:false" || return 1
    fi
  fi
  if [[ "$desired" == nginx ]]; then
    trust_file="$(get_config_or_env VOLUME_DIR)/nginx/data/tls/jdmc.crt"
    trust_before=$(stat -c '%d:%i' -- "$trust_file" 2>/dev/null || true)
  fi
  prepare_web_gateway "" || return 1
  # Compose cannot see an atomic replacement inside the bind mount. NGINX
  # loads the trust store at startup, even when applying the same engine.
  if [[ "$desired" == nginx && "$trust_before" != "$(stat -c '%d:%i' -- "$trust_file" 2>/dev/null || true)" ]]; then
    up+=(--force-recreate)
  fi
  # Release old host ports before Docker tries to publish them on Web.
  handoff_gateway_streams "$cmd" || return 1
  # The two engines share host sockets and the trusted sender IP. Compose
  # must release the previous container before it can start its replacement.
  # Restrict the shorter stop budget to this one Web recreation.
  if [[ -n "$switch_timeout" ]]; then
    if python3 -B "$SCRIPT_DIR/gateway_drain.py"; then
      up+=(--timeout "$switch_timeout")
      log_warn "Web connections still open after ${switch_timeout}s may be terminated. Reconnect after the engine change."
    else
      log_warn "Stream sessions active or indeterminate. Keeping the normal Web shutdown period."
    fi
  fi
  ${cmd} "${up[@]}" web || return 1
  check_gateway_health "$desired" || return 1
  # Reconcile real SSO configuration changes only. Never start a standby Core.
  if [[ "$current_mount" != "$desired_mount" || "$current_origin" != "$desired_origin" ]]; then
    [[ "$(docker inspect -f '{{if .State.Running}}{{.Image}}{{end}}' jms_core)" == "$gateway_live_core_image" ]] || return 1
    echo "Updating Core SSO configuration"
    ${cmd} up -d --pull never --no-deps --wait --wait-timeout 180 core || return 1
  fi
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
      log_error "Web is running, but these upstreams are not ready:$missing. Check ./jmsctl.sh status and service logs."
      return 1
    fi
    if [[ "$previous" != "$missing" ]]; then
      echo "Waiting for Web upstreams:$missing"
      previous=$missing
    fi
    sleep 2
  done
}

function finish_web_gateway() {
  local desired
  gateway_enabled || return 0
  desired=$(get_web_gateway) || return 1
  check_gateway_health "$desired" || return 1
  if [[ "${1:-}" == stack ]]; then
    wait_gateway_upstreams || return 1
    check_gateway_health "$desired" || return 1
  fi
}

# Explicit changes are local to the installed release. Never pull, run an
# upgrade or silently replace a failed JumpGate with a less restrictive engine.
function switch_web_gateway() (
  local target=$1 old previous configured image planned_gateway current active_id local_id
  local private_mode switch_timeout=''
  private_mode=$(get_config PRIVATE_ACCESS_MODE off) || return 1
  private_access_guard || return 1
  if [[ "$target" == nginx && "${private_mode:-off}" != off ]]; then
    log_error 'Disable private access explicitly before switching to NGINX'
    return 1
  fi
  gateway_lock || return 1
  current=$(get_config CURRENT_VERSION)
  if [[ "$current" != "$VERSION" ]]; then
    log_error "Run gateway changes from the installed release ($current)"
    return 1
  fi
  old=$(live_gateway) || return 1
  image=$(gateway_image) || return 1
  if [[ "$old" != absent ]]; then
    active_id=$(docker inspect -f '{{.Image}}' jms_web) || return 1
    local_id=$(docker image inspect -f '{{.Id}}' "$image") || return 1
    if [[ -z "$local_id" || "$active_id" != "$local_id" ]]; then
      log_error "jms_web uses another image. Complete the release upgrade first."
      return 1
    fi
  fi
  previous=$(get_config WEB_GATEWAY)
  configured=$(has_config WEB_GATEWAY)
  local WEB_GATEWAY=$target
  plan_web_gateway || return 1
  if [[ "$old" != absent && "$old" != "$target" && "${private_mode:-off}" == off ]]; then
    switch_timeout=$(get_config WEB_GATEWAY_SWITCH_TIMEOUT 3) || return 1
    if [[ ! "$switch_timeout" =~ ^([1-9]|[1-6][0-9]|7[0-5])$ ]]; then
      log_error "WEB_GATEWAY_SWITCH_TIMEOUT must be between 1 and 75 seconds"
      return 1
    fi
    # Exercise the actual entrypoint and health check with disposable mounts
    # and no host publications before changing any files or stopping Web.
    gateway_prepare_files --probe "$image" || {
      log_error "Target gateway startup preflight failed. The current Web service is unchanged."
      return 1
    }
  fi
  if [[ "$target" == nginx && "$old" != nginx ]]; then
    log_warn "NGINX does not enforce JumpGate policies or serve the gateway console. Active Web and stream connections may reconnect."
  fi
  if apply_gateway "$switch_timeout" && persist_web_gateway && gen_safe_config >/dev/null; then
    return 0
  fi
  log_error "Could not activate $target. Restoring the previous selection."
  if [[ "$configured" == 1 ]]; then
    set_config WEB_GATEWAY "$previous" || log_error "Cannot restore WEB_GATEWAY"
  else
    remove_config WEB_GATEWAY || log_error "Cannot clear WEB_GATEWAY"
  fi
  gen_safe_config >/dev/null || log_error "Cannot restore service configuration"
  if [[ "$old" != absent && "$old" != "$target" ]]; then
    WEB_GATEWAY=$old
    if apply_gateway; then
      log_warn "Restored $old using the installed Web image."
    else
      log_error "Could not restore $old. Check ./jmsctl.sh gateway status and ./jmsctl.sh tail web."
    fi
  fi
  return 1
)

function manage_web_gateway() {
  local command=${1:-status} old chosen base image
  case "$command" in
    ctl) ;;
    check) (( $# <= 2 )) || return 2 ;;
    *) (( $# <= 1 )) || return 2 ;;
  esac
  gateway_enabled || { log_error "This command requires an EE package with JumpGate and Web enabled"; return 1; }
  chosen=$(get_web_gateway) || return 1
  old=$(live_gateway) || return 1
  image=$(gateway_image)
  case "$command" in
    status)
      printf 'Configured: %s\nContainer: %s\n' "$chosen" "$old"
      if [[ "$old" != absent ]]; then
        docker inspect -f 'Image: {{.Config.Image}} ({{.State.Status}}{{if .State.Health}}, {{.State.Health.Status}}{{end}})' jms_web
      fi
      ;;
    check)
      case "${2:-$chosen}" in
        nginx|jumpgate) local WEB_GATEWAY=${2:-$chosen} ;;
        *) log_error 'Expected nginx or jumpgate'; return 2 ;;
      esac
      local planned_gateway
      plan_web_gateway && log_success "$WEB_GATEWAY preflight passed"
      ;;
    streams)
      [[ "$old" != absent ]] || { log_error "jms_web is not running"; return 1; }
      WEB_GATEWAY=$old gateway_stream_plan --live
      ;;
    render) gateway_prepare_files --render "$image" ;;
    jumpgate|jumpwaf) switch_web_gateway jumpgate ;;
    nginx) switch_web_gateway nginx ;;
    apply) switch_web_gateway "$chosen" ;;
    console|ctl)
      [[ "$old" == jumpgate ]] || { log_error 'JumpGate is not running'; return 1; }
      if [[ "$command" == ctl ]]; then
        shift
        docker exec -i --user 65534:65534 jms_web jumpgate ctl --socket /run/jumpgate/control.sock "$@"
        return
      fi
      base="$(get_config_or_env VOLUME_DIR)/$(gateway_data_name)" || return 1
      echo "Local console only. Initial password handoff: $base/bootstrap/initial-password"
      # A PID 1 without an init process can ignore SIGINT and leak a host listener.
      exec docker run --rm --init --name jms_jumpgate_console --pull never --network host \
        --cap-drop ALL --user 65534:65534 --read-only \
        --security-opt no-new-privileges --tmpfs /tmp:rw,nosuid,nodev,mode=1777 \
        -v "$base/config:/etc/jumpgate/config:ro" -v "$base/run:/run/jumpgate:ro" \
        -e "JUMPGATE_CONSOLE_PORT=$(get_config_or_env JUMPGATE_CONSOLE_PORT 39090)" "$image" console
      ;;
    *) log_error 'Usage: ./jmsctl.sh gateway status|streams|check [nginx|jumpgate]|render|apply|nginx|jumpgate|console|ctl'; return 2 ;;
  esac
}
