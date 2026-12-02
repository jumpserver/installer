#!/usr/bin/env bash
# The Enterprise JDMC artifact contains a native systemd service under /dist.

JDMC_SERVICE_NAME=${JDMC_SERVICE_NAME:-jdmc.service}
JDMC_INSTALL_DIR=${JDMC_INSTALL_DIR:-/opt/jdmc}
JDMC_LEGACY_SERVICE_NAME=${KOTL_SERVICE_NAME:-kotl.service}
JDMC_LEGACY_INSTALL_DIR=${KOTL_INSTALL_DIR:-/opt/kotl}
JDMC_SYSTEMD_DIRS=${JDMC_SYSTEMD_DIRS:-/etc/systemd/system:/run/systemd/system:/usr/local/lib/systemd/system:/usr/lib/systemd/system:/lib/systemd/system}

function is_enterprise_edition() {
  [[ "${VERSION:-}" != *-ce && "$(get_config_or_env USE_XPACK 0)" == "1" ]]
}

function is_jdmc_enabled() {
  is_enterprise_edition
}

function warn_jdmc_unavailable() {
  local message="$1. Continuing with JumpServer."
  log_warn "$message"
  if [[ -n ${JDMC_UPGRADE_LOG_DIR:-} ]]; then
    printf '%s\n' "$message" >> "$JDMC_UPGRADE_LOG_DIR/jdmc-upgrade-warning" ||
      log_warn "Could not save the JDMC warning to the upgrade directory."
  fi
}

function can_manage_existing_jdmc() {
  # A lost config.txt must not bypass HA protection or strand an EE uninstall.
  is_jdmc_enabled || [[ "${VERSION:-}" == *-ee && ! -f "${CONFIG_FILE}" ]]
}

function get_jdmc_image_override() {
  local image
  image=$(get_config_or_env JDMC_IMAGE)
  if [[ -n "$image" ]] && is_jdmc_enabled; then
    printf '%s\n' "$image"
  fi
}

function get_jdmc_image() {
  local image
  image=$(get_jdmc_image_override)
  printf '%s\n' "${image:-$(get_image_namespace)/jdmc:${VERSION}}"
}

function cleanup_jdmc_legacy_switches() {
  remove_config JDMC_SOCK_PATH || return 1
  remove_config KOTL_ENABLED
  remove_config JDMC_HOST_ENABLED
  remove_config JDMC_ENABLED
  gen_safe_config >/dev/null
}

function jdmc_unit_exists() {
  local dir
  local -a dirs
  IFS=: read -r -a dirs <<< "$JDMC_SYSTEMD_DIRS"
  for dir in "${dirs[@]}"; do
    [[ -f "$dir/$1" ]] && return 0
  done
  return 1
}

function jdmc_path_exists() {
  [[ -e "$1" || -L "$1" ]]
}

function get_jdmc_storage_root() {
  local volume_dir

  volume_dir=$(get_config_or_env VOLUME_DIR /data/jumpserver)
  volume_dir="${volume_dir%/}"
  [[ -n "${volume_dir}" ]] || volume_dir=/data/jumpserver
  dirname "${volume_dir}"
}

function get_current_jdmc_data_dir() {
  echo "$(get_jdmc_storage_root)/jdmc"
}

function get_legacy_kotl_data_dir() {
  echo "$(get_jdmc_storage_root)/kotl"
}

# Distribution package hooks may start keepalived.service. JDMC owns a private
# instance, so protect a fresh unit during installation and leave it disabled.
function install_jdmc_keepalived() (
  local unit=keepalived.service state enabled
  state=$(systemctl show --property=LoadState --value "$unit") || {
    [[ "$state" == not-found ]] || return 1
  }
  enabled=$(systemctl is-enabled "$unit" 2>/dev/null) || :
  if [[ -e /etc/keepalived/keepalived.conf || -L /etc/keepalived/keepalived.conf ||
        "$state" != not-found || "$enabled" == enabled* ]]; then
    log_warn "Found an existing Keepalived configuration or unit. Leaving it under host administrator control."
    return 1
  fi

  local mask="/run/systemd/system/$unit"
  # Create our own runtime mask exclusively. Existing administrator masks stay in place.
  ln -sT /dev/null "$mask" || return 1
  local mask_id
  mask_id=$(stat -c '%d:%i' "$mask") || return 1
  finish_keepalived_install() {
    local result=$? current
    if [[ $(stat -c '%d:%i' "$mask" 2>/dev/null) != "$mask_id" || $(readlink "$mask") != /dev/null ]]; then
      log_warn "The Keepalived unit mask changed during package installation; inspect $unit on this host."
      exit 1
    fi
    rm -- "$mask" && systemctl daemon-reload || exit 1
    current=$(systemctl is-enabled "$unit" 2>/dev/null) || :
    case "$current" in
      enabled|enabled-runtime) systemctl disable "$unit" || exit 1 ;;
    esac
    exit "$result"
  }
  trap finish_keepalived_install EXIT
  systemctl daemon-reload || return 1
  [[ $(systemctl show --property=LoadState --value "$unit") == masked ]] || return 1
  "$@" keepalived
)

function install_jdmc_ha_dependencies() (
  local tool ip_package=iproute2 ping_package=iputils need_keepalived=false failed=0
  local -a missing=() packages=() install_cmd=()
  for tool in keepalived ip ping; do
    command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
  done
  (( ${#missing[@]} )) || return 0

  echo "Installing missing JDMC HA host commands: ${missing[*]}"
  # deploy_jdmc uses 077 for private staging; system package hooks need normal permissions.
  umask 022
  if command -v apt-get >/dev/null 2>&1; then
    ping_package=iputils-ping
    export DEBIAN_FRONTEND=noninteractive
    apt-get -q update || log_warn "APT index refresh failed. Trying the available package lists."
    install_cmd=(apt-get -q -o DPkg::Lock::Timeout=60 install -y --no-install-recommends)
  elif command -v dnf >/dev/null 2>&1; then
    install_cmd=(dnf -y install)
    ip_package=iproute
  elif command -v yum >/dev/null 2>&1; then
    install_cmd=(yum -y install)
    ip_package=iproute
  elif command -v zypper >/dev/null 2>&1; then
    install_cmd=(zypper --non-interactive install)
  else
    log_warn "No supported package manager found for JDMC HA host commands: ${missing[*]}"
    return 1
  fi

  for tool in "${missing[@]}"; do
    case "$tool" in
      ip) packages+=("$ip_package") ;;
      ping) packages+=("$ping_package") ;;
      keepalived) need_keepalived=true ;;
    esac
  done
  if (( ${#packages[@]} )); then "${install_cmd[@]}" "${packages[@]}" || failed=1; fi
  if [[ "$need_keepalived" == true ]] && ! command -v keepalived >/dev/null 2>&1; then
    install_jdmc_keepalived "${install_cmd[@]}" || failed=1
  fi
  for tool in "${missing[@]}"; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      log_warn "JDMC HA host command is missing: $tool"
      failed=1
    fi
  done
  return "$failed"
)

function check_jdmc_runtime() {
  if ! command -v systemctl &>/dev/null; then
    log_error "JDMC requires systemd, but systemctl was not found"
    return 1
  fi
}

# A completed legacy uninstall may leave a terminal receipt. Older cfgcli
# releases predate the read-only state check, so recognize their published receipt.
function jdmc_retirement_complete() {
  local dir=$1 file
  for file in "$dir"/{postgresql-original-config.json,sync-last-success.json,jumpserver-config.before-activate,writer-containers.generation,writer-containers.expected,writer-containers.originally-running,writer-containers.restart-policies,writer-containers.stopped} /run/jdmc-ha/startup-source-reservation.json; do
    jdmc_path_exists "$file" && return 1
  done
  [[ -d "$dir" && ! -L "$dir" && $(stat -c %u "$dir") == 0 ]] || return 1
  for file in "$dir/standalone" "$dir/state.json"; do
    [[ -f "$file" && ! -L "$file" && $(stat -c '%u:%a:%h' "$file") == 0:600:1 ]] || return 1
  done
  [[ $(stat -c %s "$dir/standalone") -le 4096 && $(stat -c %s "$dir/state.json") -le 65536 ]] || return 1
  jq -e 'def ipv4: (type == "string") and (split(".") | length == 4 and all(.[]; test("^(0|[1-9][0-9]{0,2})$") and (tonumber <= 255)));
    (keys == ["cleanup_phase","generation","local_ip","peer_ip","restored_at","state","version"]) and
    (.local_ip | ipv4) and (.peer_ip | ipv4) and .version == 1 and .state == "STANDALONE" and .cleanup_phase == "runtime-finalized" and
    (.generation | test("^[0-9a-fA-F-]{36}$")) and (.restored_at | length >= 10) and
    (.local_ip != .peer_ip)' "$dir/standalone" >/dev/null &&
    jq -e '.state == "STANDALONE" and (.updated_at | type == "string" and length > 0)' "$dir/state.json" >/dev/null
}

function check_jdmc_legacy_ha() {
  local state=$1 dir unit marker cfg config_path cli="$JDMC_INSTALL_DIR/current/bin/cfgcli" has_probe=false
  local -a state_dirs=("$state/ha" "$(get_legacy_kotl_data_dir)/ha")
  if [[ -x "$cli" ]] && "$cli" help 2>&1 | grep -Fq 'check previous-ha'; then
    has_probe=true
    for cfg in "$state/jdmc.yaml" "$JDMC_INSTALL_DIR/jdmc.yaml" "$JDMC_LEGACY_INSTALL_DIR/kotl.yaml"; do
      [[ -f "$cfg" ]] || continue
      config_path=$("$cli" get ha-config-path <"$cfg") || return 1
      [[ -n "$config_path" ]] || continue
      if [[ "$config_path" != /* ]]; then
        case "$cfg" in
          */kotl.yaml) config_path="$JDMC_LEGACY_INSTALL_DIR/$config_path" ;;
          *) config_path="$JDMC_INSTALL_DIR/$config_path" ;;
        esac
      fi
      state_dirs+=("$(dirname -- "$config_path")")
    done
  fi
  for dir in "${state_dirs[@]}"; do
    jdmc_path_exists "$dir" || continue
    if [[ "$has_probe" == true ]]; then
      "$cli" check previous-ha "$dir" || return 1
      continue
    fi
    for marker in installed activated generation activation.in-progress startup-fence lifecycle/install-backup maintenance.json redeploy.json retired-safe standalone-prepare standalone-recovery.json rollback-terminal.json filesync-initial-pull.json standby-database-staging.json promotion-continuation.json activation-sync-terminal.json rejoin-terminal.json filesync-rejoin-pull.json postgresql-rebuild.json mysql-rebuild.json mysql-reinitialize.json peer-retirement-maintenance.json postgresql-retirement-sync.json postgresql-sync-recovery-intent.json filesync-recovery-intent.json; do
      if jdmc_path_exists "$dir/$marker"; then
        log_error "The previous JDMC HA deployment still controls this node ($marker). Retire it using the installed release."
        return 1
      fi
    done
    if jdmc_path_exists "$dir/standalone" && ! jdmc_retirement_complete "$dir"; then
      log_error "The previous JDMC HA deployment has an unfinished standalone transition at $dir."
      return 1
    fi
  done
  local -a dirs
  IFS=: read -r -a dirs <<< "$JDMC_SYSTEMD_DIRS"
  for dir in "${dirs[@]}"; do
    for unit in "$dir"/{jdmc,kotl}-ha-*.{service,timer} "$dir"/*.service.d/{jdmc,kotl}-ha*.conf; do
      if jdmc_path_exists "$unit"; then
        log_error "Legacy HA integration is present ($unit). Retire it before replacing or removing JDMC."
        return 1
      fi
    done
  done
}

# Called before package replacement or removal; just saving a config owns no VIP.
function check_jdmc_ha_transition() {
  local state marker
  state=$(get_current_jdmc_data_dir) || return 1
  check_jdmc_legacy_ha "$state" || return 1
  if [[ "$(get_config_or_env HA_MODE 0)" == 1 ]]; then
    log_error "This deployment has HA_MODE=1. Complete its existing HA transition before replacing or removing JDMC."
    return 1
  fi
  for marker in handoff.json vrrp-enabled.json handoff-promoting.json handoff-follower.json redis-config-commit.json; do
    if jdmc_path_exists "$state/ha/$marker"; then
      log_error "JDMC HA still controls this node ($marker). Finish its handoff or leave the election before changing the deployment."
      return 1
    fi
  done
}

# The Go controller holds this lock exclusively when publishing a new independent
# writer intent. Keep the shared descriptor open through the business operation.
function reserve_jdmc_writers() {
  local dir=/run/jdmc-ha lock=/run/jdmc-ha/writers.lock
  [[ -d "$dir" ]] || install -d -m 0700 "$dir" || return 1
  [[ ! -L "$dir" && $(stat -c '%u:%a' "$dir") == 0:700 ]] || return 1
  if jdmc_path_exists "$lock"; then
    [[ -f "$lock" && ! -L "$lock" && $(stat -c '%u:%h' "$lock") == 0:1 ]] || return 1
  fi
  exec {jdmc_writer_fd}>>"$lock" || return 1
  flock -sn "$jdmc_writer_fd" || { log_error "JDMC is changing application write ownership. Retry when the handoff finishes."; return 1; }
}

function jdmc_managed_host_file() {
  [[ -f "$1" && ! -L "$1" && $(stat -c %u -- "$1") == 0 &&
     $(head -n1 -- "$1") == '# Managed by JumpServer JDMC' ]]
}

function jdmc_uninstall_ready() {
  local active
  if [[ -d /etc/docker/.jdmc-undo.pending || -d /etc/docker/.jdmc-undo.claimed ]]; then
    log_error "A previous JDMC release left a Docker recovery record in /etc/docker. Check the configuration and finish recovery on the host before uninstalling."
    return 1
  fi
  if [[ -d /run/systemd/system ]]; then
    active=$(systemctl list-units --plain --no-legend --state=active,activating,reloading,deactivating \
             'jumpserver-jdmc-maintenance[-@]*.service') || return 1
    [[ -z "$active" ]] || { log_error "A JDMC package maintenance task is running"; return 1; }
  fi
}

function remove_container_jdmc_integration() {
  local unit=/etc/systemd/system/jumpserver-jdmc-maintenance@.service
  local profile=/etc/apparmor.d/jumpserver-jdmc rule=/etc/tmpfiles.d/zz-jumpserver-jdmc.conf
  jdmc_uninstall_ready || return 1
  if jdmc_managed_host_file "$unit"; then
    rm -- "$unit" || return 1
    if [[ -d /run/systemd/system ]]; then systemctl daemon-reload || return 1; fi
  fi
  if jdmc_managed_host_file "$profile"; then
    local profiles=/sys/kernel/security/apparmor/profiles
    if [[ -r /sys/module/apparmor/parameters/enabled && $(< /sys/module/apparmor/parameters/enabled) == Y ]]; then
      [[ -r "$profiles" ]] || { log_error "Cannot inspect loaded AppArmor profiles"; return 1; }
      if grep -Eq '^jumpserver-jdmc \(' "$profiles"; then apparmor_parser -R "$profile" || return 1; fi
    fi
    rm -- "$profile" || return 1
  fi
  if jdmc_managed_host_file "$rule"; then rm -- "$rule" || return 1; fi
}

function remove_jdmc_main_service_unit() {
  local service_name=$1 install_dir=$2 dir candidate
  local failed=0 changed=0 stop_unit=0
  local -a dirs files=()
  IFS=: read -r -a dirs <<< "$JDMC_SYSTEMD_DIRS"
  for dir in "${dirs[@]}"; do
    for candidate in "$dir/$service_name" "$dir/multi-user.target.wants/$service_name"; do
      jdmc_path_exists "$candidate" || continue
      if [[ -f "$candidate" ]]; then
        grep -Fq -- "$install_dir" "$candidate" || continue
        [[ "$candidate" != "$dir/$service_name" ]] || stop_unit=1
      fi
      files+=("$candidate")
    done
  done

  (( ${#files[@]} )) || return 0
  if (( stop_unit )) && command -v systemctl &>/dev/null; then
    systemctl disable --now "$service_name" &>/dev/null || systemctl stop "$service_name" &>/dev/null || failed=1
  fi
  for candidate in "${files[@]}"; do
    echo -e "$(gettext 'Cleaning up') $candidate"
    if rm -f -- "$candidate"; then changed=1; else failed=1; fi
  done
  if (( changed )) && command -v systemctl &>/dev/null; then
    systemctl daemon-reload || failed=1
  fi
  return "$failed"
}

function cleanup_jdmc_host_integration() {
  local failed=0

  remove_jdmc_main_service_unit "${JDMC_SERVICE_NAME}" "${JDMC_INSTALL_DIR}" || failed=1
  remove_jdmc_main_service_unit "${JDMC_LEGACY_SERVICE_NAME}" "${JDMC_LEGACY_INSTALL_DIR}" || failed=1
  return "${failed}"
}

# Select only the retired runtime for this data root. This also recognizes
# installations created with the original standalone Compose script.
function jdmc_previous_container() {
  local state=$1 cid source
  cid=$(docker ps -aq --filter label=com.docker.compose.project=jdmc --filter label=com.docker.compose.service=jdmc) || return 1
  [[ -n "$cid" ]] || return 0
  [[ "$cid" != *$'\n'* ]] || { log_error "Multiple JDMC deployments found"; return 1; }
  local name
  for name in management state config; do
    source=$(jdmc_previous_bind "$cid" "/data/jdmc/$name") || return 1
    [[ "$source" -ef "$state/$name" ]] || {
      log_error "Existing JDMC $name data is at $source. Restore the matching VOLUME_DIR before switching."
      return 1
    }
  done
  printf '%s\n' "$cid"
}

function jdmc_previous_bind() {
  docker inspect -f "{{range .Mounts}}{{if and (eq .Type \"bind\") (eq .Destination \"$2\")}}{{.Source}}{{end}}{{end}}" "$1"
}

function check_jdmc_deployment() {
  can_manage_existing_jdmc || [[ "${1:-}" == *-ee ]] || return 0
  local state marker
  state=$(get_current_jdmc_data_dir) || return 1
  for marker in data/packages/program-active data/packages/patches/active; do
    if jdmc_path_exists "$state/management/$marker"; then
      log_error "Complete the current JDMC package operation before switching this node ($marker)."
      return 1
    fi
  done
  for marker in handoff.json vrrp-enabled.json handoff-promoting.json handoff-follower.json redis-config-commit.json; do
    if jdmc_path_exists "$state/management/ha/$marker"; then
      log_error "The container HA deployment still controls this node ($marker). Retire its election and finish its handoff before switching to the host service."
      return 1
    fi
  done
}

function jdmc_publish_file() (
  local source=$1 dest=$2 tmp
  [[ -f "$source" && ! -L "$source" && ! -L "$dest" ]] || return 1
  if [[ -e "$dest" ]]; then
    [[ -f "$dest" && "$(stat -c %u "$dest")" == 0 ]] && cmp -s "$source" "$dest"
    return
  fi
  tmp=$(mktemp -- "${dest}.XXXXXX") || return 1
  trap 'rm -f -- "$tmp"' EXIT
  install -m 0400 -- "$source" "$tmp" && mv -fT -- "$tmp" "$dest"
)

function jdmc_create_identity() (
  set -eu
  local core=$1 node=$2 pending="$2/.pending-identity" tmp file suffix
  if [[ ! -d "$pending" ]]; then
    if [[ -s "$core/node-name" && -s "$core/enrollment-secret" ]]; then return 0; fi
    [[ ! -e "$core/node-name" && ! -e "$core/enrollment-secret" ]] || return 1
    umask 077
    tmp=$(mktemp -d "$node/.identity.XXXXXX") || return 1
    trap 'rm -rf -- "$tmp"' EXIT
    openssl rand -hex 32 > "$tmp/enrollment-secret" || return 1
    suffix=$(openssl rand -hex 12) || return 1
    printf 'jdmc-%s\n' "$suffix" > "$tmp/node-name" || return 1
    mv -T -- "$tmp" "$pending" || return 1
  fi
  for file in node-name enrollment-secret; do
    jdmc_publish_file "$pending/$file" "$core/$file" || return 1
  done
  rm -rf -- "$pending"
)

# Core authenticates the JDMC listener using this persistent node CA.
function jdmc_prepare_transport() (
  set -eu
  local node=$1 core=$2 stage file bundle="$1/transport" pending="$1/.pending-transport"
  umask 077
  for file in "$bundle" "$bundle/callback"; do
    [[ ! -L "$file" ]] || return 1
    [[ -d "$file" ]] || install -d -m 0700 "$file" || return 1
    [[ "$(find "$file" -maxdepth 0 -uid 0 ! -perm /022 -print)" == "$file" ]] || return 1
  done
  if [[ ! -d "$pending" && ! -s "$bundle/ca.crt" ]]; then
    [[ ! -e "$bundle/ca.crt" && ! -e "$bundle/callback/server.crt" && ! -e "$bundle/callback/server.key" ]] || return 1
    stage=$(mktemp -d "$node/.transport.XXXXXX") || return 1
    trap 'rm -rf -- "$stage"' EXIT
    cd "$stage" || return 1
    mkdir callback || return 1
    openssl req -x509 -newkey rsa:3072 -nodes -sha256 -days 3650 \
      -subj '/CN=JumpServer JDMC node CA' -keyout issuer.key -out ca.crt \
      -config <(printf '%s\n' '[req]' 'distinguished_name=dn' 'x509_extensions=ca' '[dn]' '[ca]' \
        'basicConstraints=critical,CA:TRUE,pathlen:0' 'keyUsage=critical,keyCertSign,cRLSign') \
      >/dev/null 2>&1 || return 1
    printf '%s\n' 'basicConstraints=critical,CA:FALSE' 'keyUsage=critical,digitalSignature,keyEncipherment' \
      'extendedKeyUsage=serverAuth' 'subjectAltName=DNS:jdmc.host.internal' > extensions || return 1
    openssl req -new -newkey rsa:2048 -nodes -subj '/CN=JDMC callback' \
      -keyout callback/server.key -out request.csr >/dev/null 2>&1 || return 1
    openssl x509 -req -sha256 -days 1825 -in request.csr -CA ca.crt -CAkey issuer.key \
      -CAcreateserial -extfile extensions -out callback/server.crt >/dev/null 2>&1 || return 1
    rm -f issuer.key ca.srl extensions request.csr || return 1
    chmod 0400 ca.crt callback/server.crt callback/server.key || return 1
    cd -- "$node" || return 1
    mv -T "$stage" "$pending" || return 1
  fi
  if [[ -d "$pending" ]]; then
    for file in ca.crt callback/server.crt callback/server.key; do
      jdmc_publish_file "$pending/$file" "$bundle/$file" || return 1
    done
    rm -rf -- "$pending" || return 1
  fi
  for file in ca.crt callback/server.crt callback/server.key; do
    [[ "$(find "$bundle/$file" -maxdepth 0 -type f -uid 0 ! -perm /022 -print)" == "$bundle/$file" ]] || return 1
  done
  chmod 0400 "$bundle/callback/server.key" || return 1
  jdmc_publish_file "$bundle/ca.crt" "$core/callback-ca.crt"
)

function jdmc_configure_callback() (
  local directory=$1 cid=$2 addr host port tmp bridge_ip=''
  addr=$(get_config_or_env JDMC_WEB_ADDR)
  if [[ -z "$addr" && -n "$cid" ]]; then
    # Standalone Compose deployments may only have recorded this in the container.
    addr=$(docker inspect -f '{{range .Config.Env}}{{if eq (index (split . "=") 0) "JDMC_WEB_ADDR"}}{{println .}}{{end}}{{end}}' "$cid") || return 1
    addr=${addr#JDMC_WEB_ADDR=}
  fi
  addr=${addr:-0.0.0.0:9898}
  host=${addr%:*}
  port=${addr##*:}
  [[ "$addr" == *:* && "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port > 0 && 10#$port <= 65535 )) || {
    log_error "Invalid JDMC_WEB_ADDR: $addr"; return 1
  }
  host=${host#\[}; host=${host%\]}
  case "$host" in
    ''|'::'|0.0.0.0) host=host-gateway ;;
    127.*|'::1'|localhost)
      host=host-gateway
      # Bind only the callback routes on the Docker gateway for a loopback Web listener.
      bridge_ip=$(timeout 4 docker network inspect bridge --format '{{range .IPAM.Config}}{{println .Gateway}}{{end}}' 2>/dev/null |
        awk '/^[0-9a-fA-F:.]+$/ && !found {print; found=1}') || bridge_ip=''
      if [[ -n "$bridge_ip" ]]; then
        host=$bridge_ip
      else
        log_warn "Docker bridge gateway unavailable; host login is available on $addr. Run jmsctl restart jdmc after Docker is ready to enable Core callbacks."
      fi
      ;;
    *)
      if [[ ! "$host" =~ ^[0-9.]+$ && "$host" != *:* ]]; then
        host=$(getent ahosts "$host" | awk 'NR == 1 {print $1}')
        [[ -n "$host" ]] || { log_error "Cannot resolve JDMC_WEB_ADDR: $addr"; return 1; }
      fi ;;
  esac
  port=$((10#$port))
  [[ ! -L "$directory/port" && ( ! -e "$directory/port" || -f "$directory/port" ) ]] || return 1
  if [[ ! -f "$directory/port" || "$(< "$directory/port")" != "$port" ]]; then
    tmp=$(mktemp "$directory/.port.XXXXXX") || return 1
    trap 'rm -f -- "$tmp"' EXIT
    printf '%s\n' "$port" > "$tmp" && chmod 0400 "$tmp" && mv -fT -- "$tmp" "$directory/port" || return 1
  fi
  set_config JDMC_WEB_ADDR "$addr" && set_config JDMC_CALLBACK_HOST "$host" && set_config JDMC_CALLBACK_BRIDGE_IP "$bridge_ip"
)

# A standalone Compose deployment could bind its registration directory and
# callback keys independently. Verify those actual files before reusing them.
function jdmc_adopt_mounted_identity() {
  local cid=$1 node=$2 core=$3 registration tls dir file source public_key cert_key
  registration=$(jdmc_previous_bind "$cid" /data/jdmc/config/core) || return 1
  tls=$(jdmc_previous_bind "$cid" /run/jdmc/tls) || return 1
  if [[ "$registration" == "$core" && "$tls" == "$node/transport/callback" ]]; then return 0; fi
  # The old installer used these empty mounts for an unregistered PAM-only node.
  if [[ "$registration" == "$node/offline/core" && "$tls" == "$node/offline/tls" &&
        -d "$registration" && -d "$tls" && -z "$(ls -A -- "$registration")" && -z "$(ls -A -- "$tls")" ]]; then return 0; fi

  log_warn "Checking existing JDMC registration at $registration and TLS credentials at $tls"
  for dir in "$registration" "$tls"; do
    [[ "$dir" == /* && "$dir" != / && "$(realpath -e -- "$dir")" == "$dir" ]] || return 1
    while [[ "$dir" != / ]]; do
      [[ "$(find "$dir" -maxdepth 0 -type d -uid 0 ! -perm /022 -print)" == "$dir" ]] || return 1
      dir=$(dirname -- "$dir")
    done
  done
  for source in "$registration"/{node-name,enrollment-secret,callback-ca.crt} "$tls"/{server.crt,server.key}; do
    [[ -s "$source" && "$(find "$source" -maxdepth 0 -type f -uid 0 -links 1 ! -perm /022 -print)" == "$source" ]] || return 1
  done
  [[ "$(< "$registration/node-name")" =~ ^[a-zA-Z0-9_-]{1,64}$ ]] || return 1
  openssl verify -purpose sslserver -verify_hostname jdmc.host.internal -CAfile "$registration/callback-ca.crt" "$tls/server.crt" >/dev/null || return 1
  public_key=$(openssl pkey -in "$tls/server.key" -passin pass: -pubout) || return 1
  cert_key=$(openssl x509 -in "$tls/server.crt" -pubkey -noout) || return 1
  [[ "$public_key" == "$cert_key" ]] || return 1

  for dir in "$node/transport" "$node/transport/callback"; do
    [[ ! -L "$dir" ]] || return 1
    if [[ ! -e "$dir" ]]; then install -d -m 0700 "$dir" || return 1; fi
    [[ "$(find "$dir" -maxdepth 0 -type d -uid 0 ! -perm /022 -print)" == "$dir" ]] || return 1
  done
  for file in node-name enrollment-secret callback-ca.crt; do
    jdmc_publish_file "$registration/$file" "$core/$file" || return 1
  done
  jdmc_publish_file "$registration/callback-ca.crt" "$node/transport/ca.crt" || return 1
  for file in server.crt server.key; do
    jdmc_publish_file "$tls/$file" "$node/transport/callback/$file" || return 1
  done
}

function configure_jdmc() (
  set -e
  local state node core dir legacy parent lock cid
  state=$(get_current_jdmc_data_dir) || return 1
  cid=${1-$(jdmc_previous_container "$state")} || return 1
  legacy=$(get_legacy_kotl_data_dir) || return 1
  if ! jdmc_path_exists "$state" && jdmc_path_exists "$legacy"; then
    # The package moves the entire KOTL directory. Provision inside it so the
    # first JDMC start has its identity and the move destination stays absent.
    parent=$(dirname -- "$legacy")
    [[ "$(realpath -e -- "$parent")" == "$parent" &&
       "$(find "$parent" -maxdepth 0 -type d -uid 0 ! -perm /022 -print)" == "$parent" ]] || return 1
    lock="$parent/.kotl-to-jdmc-migration.lock"
    if jdmc_path_exists "$lock"; then
      [[ "$(find "$lock" -maxdepth 0 -type f -uid 0 -links 1 ! -perm /022 -print)" == "$lock" ]] || return 1
    fi
    exec 7>>"$lock" || return 1
    flock -w 30 7 || return 1
    if ! jdmc_path_exists "$state"; then
      [[ -d "$legacy" && ! -L "$legacy" ]] || return 1
      state="$legacy"
    fi
  fi
  node="$state/.installer"
  core="$state/config/core"
  for dir in "$state" "$node" "$state/config" "$core"; do
    [[ "$dir" == /* && "$dir" != / && "$(realpath -m -- "$dir")" == "$dir" ]] || return 1
    if [[ -e "$dir" ]]; then
      [[ "$(find "$dir" -maxdepth 0 -type d -uid 0 ! -perm /022 -print)" == "$dir" ]] || return 1
    else
      install -d -m 0700 "$dir" || return 1
    fi
  done
  chmod 0700 "$node" "$core" || return 1
  exec 9>"$node/.identity.lock"
  flock -x 9 || return 1
  if [[ -n "$cid" ]] && ! jdmc_adopt_mounted_identity "$cid" "$node" "$core"; then
    log_error "Cannot reuse the registration or TLS bind mounts of JDMC $cid. Check their ownership, certificate and contents against $core and $node/transport/callback."
    return 1
  fi
  jdmc_create_identity "$core" "$node" || return 1
  [[ -f "$core/node-name" && ! -L "$core/node-name" && "$(< "$core/node-name")" =~ ^[a-zA-Z0-9_-]{1,64}$ ]] || return 1
  [[ -s "$core/enrollment-secret" && "$(find "$core/enrollment-secret" -maxdepth 0 -type f -uid 0 -print)" == "$core/enrollment-secret" ]] || return 1
  chmod 0400 "$core/enrollment-secret" || return 1
  jdmc_prepare_transport "$node" "$core" || return 1
  jdmc_configure_callback "$core" "$cid" || return 1
  gen_safe_config >/dev/null
)

# Disable the old restart policy before stopping the service. Keep bind-mounted
# data in place and refuse to interrupt an upgrade or an active HA transition.
function retire_jdmc_container() {
  local state=$1 cid=$2 backup store active tmp
  check_jdmc_deployment || return 1
  jdmc_uninstall_ready || return 1
  active=$(docker ps -q --filter label=io.jumpserver.jdmc.package-worker) || return 1
  [[ -z "$active" ]] || { log_error "A JDMC package worker is running"; return 1; }
  backup=$(jdmc_previous_bind "$cid" /data/jdmc/backup) || return 1
  [[ "$backup" == /* && "$backup" != / && "$backup" != *$'\n'* && -d "$backup" ]] || {
    log_error "Cannot identify the JDMC backup directory"; return 1
  }
  store="$state/.installer/backup-mounts"
  if [[ ! -d "$store" ]]; then install -d -m 0700 "$store" || return 1; fi
  [[ "$(readlink -e -- "$store")" == "$store" && "$(stat -c '%u:%a' -- "$store")" == 0:700 ]] || return 1
  if jdmc_path_exists "$store/root"; then
    [[ -f "$store/root" && ! -L "$store/root" && "$(< "$store/root")" -ef "$backup" ]] || {
      log_error "The JDMC backup mount differs from its recorded location"; return 1
    }
  else
    tmp=$(mktemp "$store/.root.XXXXXX") || return 1
    if ! printf '%s\n' "$backup" > "$tmp" || ! mv -fT -- "$tmp" "$store/root"; then
      rm -f -- "$tmp"
      return 1
    fi
  fi
  docker update --restart=no "$cid" >/dev/null && docker stop "$cid" >/dev/null || return 1
  # No new work can start in the retired Web process after this point.
  check_jdmc_deployment || return 1
  active=$(docker ps -q --filter label=io.jumpserver.jdmc.package-worker) || return 1
  [[ -z "$active" ]] && jdmc_uninstall_ready || return 1
  remove_container_jdmc_integration
}

# Only retire image payloads produced by the old installer. Node identity,
# backup storage and previous application data live outside releases/.
function remove_jdmc_container_releases() {
  local node=$1 entry releases="$1/releases"
  for entry in "$node/release" "$node/.next-release"; do
    if [[ -L "$entry" ]]; then rm -- "$entry" || return 1; fi
  done
  jdmc_path_exists "$releases" || return 0
  [[ "$(realpath -e -- "$releases")" == "$releases" &&
     "$(find "$releases" -maxdepth 0 -type d -uid 0 ! -perm /022 -print)" == "$releases" ]] || return 1
  for entry in "$releases"/*; do
    [[ ${entry##*/} =~ ^[a-f0-9]{64}$ && -d "$entry" && ! -L "$entry" ]] || continue
    if mountpoint -q -- "$entry"; then log_error "Cannot remove mounted JDMC release $entry"; return 1; fi
    rm -rf --one-file-system -- "$entry" || return 1
  done
  # An administrator may also have placed unrelated files here.
  rmdir --ignore-fail-on-non-empty -- "$releases"
}

function deploy_jdmc() (
  set -eo pipefail
  is_jdmc_enabled || return 0
  check_jdmc_runtime || return 1
  check_jdmc_ha_transition || return 1
  umask 077
  exec 8>>/run/jumpserver-jdmc.lock || return 1
  flock -x 8 || return 1
  local state cid image staging artifact='' entry
  state=$(get_current_jdmc_data_dir) || return 1
  cid=$(jdmc_previous_container "$state") || return 1
  image=$(get_jdmc_image)
  staging=$(mktemp -d -t jdmc-installer.XXXXXX) || return 1
  trap 'if [[ -n "$artifact" ]]; then docker rm "$artifact" >/dev/null || :; fi; rm -rf -- "$staging"' EXIT
  artifact=$(docker create --network none "$image" /__jdmc_artifact_placeholder__) || return 1
  docker cp "$artifact:/dist/." "$staging/" || { log_error "$image must contain the JDMC host package in /dist"; return 1; }
  # Verify the artifact before disturbing the working service.
  for entry in bin/jdmc bin/cfgcli license/fit2license configs/jdmc.yaml systemd/jdmc.service scripts/install.sh scripts/upgrade.sh scripts/import_host_state.sh scripts/migrate_legacy.sh scripts/host_package.sh; do
    [[ -s "$staging/$entry" && ! -L "$staging/$entry" ]] || { log_error "Missing JDMC host package file: $entry"; return 1; }
  done
  if jdmc_path_exists "$staging/ha"; then log_error "This JDMC package uses the retired HA toolkit."; return 1; fi
  configure_jdmc "$cid" || return 1
  if [[ -n "$cid" ]]; then retire_jdmc_container "$state" "$cid" || return 1; fi
  export JUMPSERVER_VOLUME_DIR
  JUMPSERVER_VOLUME_DIR=$(get_config_or_env VOLUME_DIR /data/jumpserver) || return 1
  (cd -- "$staging" && bash scripts/install.sh) || return 1
  systemctl is-active --quiet "$JDMC_SERVICE_NAME" || return 1
  if [[ -n "$cid" ]]; then docker rm "$cid" >/dev/null || return 1; fi
  remove_jdmc_container_releases "$state/.installer" || return 1
  install_jdmc_ha_dependencies || log_warn "JDMC HA dependencies are incomplete. Check the host package repositories and install the missing commands before enabling HA. Standalone deployment will continue."
  cleanup_jdmc_legacy_switches
)

function manage_jdmc_service() {
  local action=$1
  case "$action" in
    start|restart)
      local state cid
      state=$(get_current_jdmc_data_dir) || return 1
      cid=$(jdmc_previous_container "$state") || return 1
      # Resume standalone Compose migrations even if a prior native unit still exists.
      if [[ -n "$cid" || -L "$state/.installer/release" || -L "$state/.installer/.next-release" ]] ||
         ! jdmc_unit_exists "$JDMC_SERVICE_NAME" || [[ ! -x "$JDMC_INSTALL_DIR/jdmc" ]]; then
        deploy_jdmc
        return
      fi
      configure_jdmc '' || return 1
      systemctl "$action" "$JDMC_SERVICE_NAME"
      ;;
    stop) jdmc_unit_exists "$JDMC_SERVICE_NAME" || return 0; systemctl stop "$JDMC_SERVICE_NAME" ;;
    status) systemctl status --no-pager "$JDMC_SERVICE_NAME" ;;
    logs) journalctl -u "$JDMC_SERVICE_NAME" -n 100 -f -o cat ;;
    *) return 2 ;;
  esac
}

function prepare_jdmc_uninstall() {
  local state cid
  state=$(get_current_jdmc_data_dir) || return 1
  reserve_jdmc_writers || return 1
  # Exclude a new VIP election between this check and stopping the service.
  exec {jdmc_uninstall_fd}>>/run/jdmc-ha/operation.lock || return 1
  flock -n "$jdmc_uninstall_fd" || { log_error "Another JDMC operation is running."; return 1; }
  check_jdmc_ha_transition || return 1
  if [[ -d "$state/management" ]]; then
    cid=$(jdmc_previous_container "$state") || return 1
    if [[ -n "$cid" ]]; then
      retire_jdmc_container "$state" "$cid" && docker rm "$cid" >/dev/null || return 1
    fi
  fi
}
