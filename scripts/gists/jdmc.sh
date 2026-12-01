#!/usr/bin/env bash
# JDMC_CONTAINER_DEPLOY_V1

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

function get_container_jdmc_image_override() {
  local image
  image=$(get_config_or_env JDMC_IMAGE)
  if [[ -n "$image" ]] && is_jdmc_enabled; then
    printf '%s\n' "$image"
  fi
}

function get_jdmc_image() {
  local image
  image=$(get_container_jdmc_image_override)
  printf '%s\n' "${image:-$(get_image_namespace)/jdmc:${VERSION}}"
}

function cleanup_jdmc_legacy_switches() {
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

# Container HA stores its handoff in management/ha. These markers belong to
# the host services and must be retired with the installer that created them.
function check_jdmc_deployment() {
  [[ "${VERSION:-}" == *-ee || "${1:-}" == *-ee ]] || is_jdmc_enabled || return 0
  local root marker
  if [[ "${HA_MODE:-0}" == 1 || "$(get_config HA_MODE)" == 1 ]]; then
    log_error "Legacy host HA (HA_MODE=1) requires retirement with the original installer and a fresh installation."
    return 1
  fi
  root=$(get_jdmc_storage_root) || return 1
  for marker in "$root"/{jdmc,kotl}/ha/{installed,rollback-terminal.json,standalone-prepare,standalone,retired-safe}; do
    if jdmc_path_exists "$marker"; then
      log_error "Legacy host HA detected at $marker. Retire it with the original installer, then reinstall."
      return 1
    fi
  done
  return 0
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

function prepare_jdmc_uninstall() {
  local node existing=''
  node=$(jdmc_installer_dir) || return 1
  # A first failed start can leave only releases. A VOLUME_DIR change can leave
  # only the container, whose ownership the down action checks before removal.
  if [[ ! -d "$node/releases" ]] && command -v docker >/dev/null; then
    existing=$(docker ps -aq --filter label=com.docker.compose.project=jdmc --filter label=com.docker.compose.service=jdmc) || return 1
  fi
  if [[ -d "$node/releases" || -n "$existing" ]]; then
    jdmc_uninstall_ready || return 1
    container_jdmc_action down || return 1
  fi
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

function jdmc_installer_dir() { printf '%s/.installer\n' "$(get_current_jdmc_data_dir)"; }

# Labels select candidates. Bind mounts identify the installation, including
# its previous data root when VOLUME_DIR and the installer release both change.
function jdmc_container_id() {
  local state=$1 cid management origin release installer
  cid=$(docker ps -aq --filter label=com.docker.compose.project=jdmc --filter label=com.docker.compose.service=jdmc) || return 1
  [[ "$cid" != *$'\n'* ]] || { log_error "Ambiguous JDMC containers"; return 1; }
  [[ -n "$cid" ]] || return 0
  management=$(docker inspect -f '{{range .Mounts}}{{if and (eq .Type "bind") (eq .Destination "/data/jdmc/management")}}{{.Source}}{{end}}{{end}}' "$cid") || return 1
  if [[ ! "$management" -ef "$state/management" ]]; then
    origin=$(docker inspect -f '{{println (index .Config.Labels "com.docker.compose.project.working_dir")}}{{range .Mounts}}{{if and (eq .Type "bind") (eq .Destination "/opt/current/installer")}}{{.Source}}{{end}}{{end}}' "$cid") || return 1
    release=${origin%%$'\n'*}
    installer=${origin#*$'\n'}
    if [[ "$management" != /*/management || "${release%/*}" != "${management%/management}/.installer/releases" ||
          ! ( "$installer" -ef "$PROJECT_DIR" || "$installer" -ef /opt/current/installer ) ]]; then
      log_error "Cannot confirm the JDMC container belongs to this installation: $cid"
      return 1
    fi
  fi
  printf '%s\n' "$cid"
}

function jdmc_mounted_config_root() {
  local cid source
  cid=${1-$(jdmc_container_id "$(get_current_jdmc_data_dir)")} || return 1
  [[ -n "$cid" ]] || return 0
  source=$(docker inspect -f '{{range .Mounts}}{{if and (eq .Type "bind") (eq .Destination "/data/jdmc/config/core")}}{{.Source}}{{end}}{{end}}' "$cid") || return 1
  case "$source" in
    /*/config/core) printf '%s\n' "${source%/config/core}" ;;
    /*/.installer/offline/core) printf '%s\n' "${source%/.installer/offline/core}" ;;
  esac
}

# Publish each prepared file by rename. Both directory bind mounts and existing
# credentials survive an interrupted first installation or a repeated prepare.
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
  local core=$1 source=$2 node=$3 pending="$3/.pending-identity" tmp file suffix
  if [[ ! -d "$pending" ]]; then
    if [[ -s "$core/node-name" && -s "$core/enrollment-secret" ]]; then return 0; fi
    [[ ! -e "$core/node-name" && ! -e "$core/enrollment-secret" ]] || return 1
    umask 077
    tmp=$(mktemp -d "$node/.identity.XXXXXX") || return 1
    trap 'rm -rf -- "$tmp"' EXIT
    if [[ ! "$source" -ef "$core" ]]; then
      for file in node-name enrollment-secret; do
        jdmc_publish_file "$source/$file" "$tmp/$file" || return 1
      done
    else
      openssl rand -hex 32 > "$tmp/enrollment-secret" || return 1
      suffix=$(openssl rand -hex 12) || return 1
      printf 'jdmc-%s\n' "$suffix" > "$tmp/node-name" || return 1
    fi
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
  local node=$1 core=$2 source=$3 stage file bundle="$1/transport" pending="$1/.pending-transport"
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
    if [[ ! "$source" -ef "$bundle" ]]; then
      for file in ca.crt callback/server.crt callback/server.key; do
        [[ -f "$source/$file" && ! -L "$source/$file" ]] || return 1
        install -m 0400 -- "$source/$file" "$file" || return 1
      done
    else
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
    fi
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
  local directory=$1 addr host port tmp bridge_ip=''
  addr=$(get_config_or_env JDMC_WEB_ADDR 0.0.0.0:9898)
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
        log_warn "Docker bridge gateway unavailable; host login is available on $addr. Run jmsctl start jdmc after Docker is ready to enable Core callbacks."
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
  set_config JDMC_CALLBACK_HOST "$host" && set_config JDMC_CALLBACK_BRIDGE_IP "$bridge_ip"
)

function configure_container_jdmc() (
  set -e
  local state node core source_root dir
  state=$(get_current_jdmc_data_dir) || return 1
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
  source_root=$state
  if [[ ! -s "$core/enrollment-secret" || ! -s "$node/transport/ca.crt" ]]; then
    source_root=$(jdmc_mounted_config_root "$@") || return 1
    source_root=${source_root:-$state}
    if [[ "$source_root" != "$state" ]]; then
      for dir in "$source_root/config/core" "$source_root/.installer"; do
        [[ "$(readlink -e -- "$dir")" == "$dir" && "$(stat -c '%u:%a' "$dir")" == 0:700 ]] || return 1
      done
    fi
  fi
  jdmc_create_identity "$core" "$source_root/config/core" "$node" || return 1
  [[ -f "$core/node-name" && ! -L "$core/node-name" && "$(< "$core/node-name")" =~ ^[a-zA-Z0-9_-]{1,64}$ ]] || return 1
  [[ -s "$core/enrollment-secret" && "$(find "$core/enrollment-secret" -maxdepth 0 -type f -uid 0 -print)" == "$core/enrollment-secret" ]] || return 1
  chmod 0400 "$core/enrollment-secret" || return 1
  jdmc_prepare_transport "$node" "$core" "$source_root/.installer/transport" || return 1
  jdmc_configure_callback "$core" || return 1
  gen_safe_config >/dev/null
)

function jdmc_extract_release() (
  set -eu
  local image=$1 dir=$2 source=$2 file cid=''
  [[ ! -L "$dir" ]] || { log_error "Invalid JDMC release directory: $dir"; return 1; }
  if [[ ! -d "$dir" ]]; then
    source=$(mktemp -d "${dir}.XXXXXX") || return 1
    trap 'if [[ -n "$cid" ]]; then docker rm "$cid" >/dev/null || :; fi; rm -rf -- "$source"' EXIT
    cid=$(docker create --network none --entrypoint /bin/true "$image") || return 1
    docker cp "$cid:/opt/jdmc/deploy/docker/." "$source/" || return 1
  fi
  for file in host-compose.sh compose.yml; do
    [[ -f "$source/$file" && -s "$source/$file" && ! -L "$source/$file" ]] || {
      log_error "Missing or invalid JDMC deployment file $file in release $image"
      return 1
    }
  done
  [[ "$source" == "$dir" ]] || mv -T "$source" "$dir"
)

function jdmc_compose() (
  local node=$1 release=$2
  export JDMC_HOST_BACKUP_DIR="$3"
  shift 3
  export JDMC_STATE_DIR
  JDMC_STATE_DIR=$(get_current_jdmc_data_dir) || return 1
  export JDMC_IMAGE="sha256:${release##*/}" JDMC_REGISTRATION_DIR="$JDMC_STATE_DIR/config/core"
  export JDMC_TLS_DIR="$node/transport/callback" JDMC_WEB_ADDR JUMPSERVER_VOLUME_DIR
  if [[ -n ${JDMC_OFFLINE_IDENTITY:-} ]]; then
    JDMC_REGISTRATION_DIR="$JDMC_OFFLINE_IDENTITY/core"
    JDMC_TLS_DIR="$JDMC_OFFLINE_IDENTITY/tls"
  fi
  JDMC_WEB_ADDR=$(get_config_or_env JDMC_WEB_ADDR 0.0.0.0:9898)
  export JDMC_CALLBACK_BRIDGE_IP
  JDMC_CALLBACK_BRIDGE_IP=$(get_config JDMC_CALLBACK_BRIDGE_IP)
  JUMPSERVER_VOLUME_DIR=$(get_config_or_env VOLUME_DIR /data/jumpserver)
  local name
  for name in JDMC_HOST_DISK_DEVICES JDMC_HOST_DISK_MOUNTPOINTS JDMC_HOST_DISK_SHARED_PARENT JDMC_HOST_LV_MINORS JDMC_DOCKER_SOCK; do
    export "$name=$(get_config_or_env "$name")"
  done
  local record value
  for name in JDMC_HOST_BACKUP_LOG_DIRS JDMC_HOST_BACKUP_REPLAY_DIRS; do
    value=$(get_config_or_env "$name") || return 1
    case "$name" in
      JDMC_HOST_BACKUP_LOG_DIRS) record="$node/backup-mounts/logs" ;;
      JDMC_HOST_BACKUP_REPLAY_DIRS) record="$node/backup-mounts/replays" ;;
    esac
    if [[ -z "$value" && ${jdmc_backing_up:-0} == 0 ]] && jdmc_path_exists "$record"; then
      [[ -f "$record" && ! -L "$record" && ! -L "$node/backup-mounts" ]] || {
        log_error "Invalid JDMC backup mount record: $record"; return 1
      }
      value=$(cat -- "$record") || return 1
    fi
    export "$name=$value"
  done
  if [[ "$1" != config && ! -e "$JDMC_HOST_BACKUP_DIR" ]]; then
    install -d -m 0700 "$JDMC_HOST_BACKUP_DIR" || return 1
  fi
  # Bind the release whose command is running, including during the first upgrade.
  export JDMC_INSTALLER_SOURCE
  JDMC_INSTALLER_SOURCE=$(cd -- "$PROJECT_DIR" && pwd -P) || return 1
  bash "$release/host-compose.sh" --project-name jdmc -f - "$@" <<'YAML'
services:
  jdmc:
    container_name: jms_jdmc
    pull_policy: never
    environment:
      # Keep the deployed edition when JDMC replays installer commands.
      USE_XPACK: "1"
    volumes:
      - type: bind
        source: ${JDMC_INSTALLER_SOURCE}
        target: /opt/current/installer
        read_only: true
        bind:
          create_host_path: false
YAML
)

function jdmc_bind_mounts() {
  docker inspect --format '{{range .Mounts}}{{if eq .Type "bind"}}{{println .Destination .Source}}{{end}}{{end}}' "$1"
}

function jdmc_mount_source() {
  sed -n "s|^/data/jdmc/$1 ||p" <<< "$2"
}

function jdmc_recorded_backup() {
  local store="$1/backup-mounts"
  if [[ -d "$store" && ! -L "$store" && -f "$store/root" && ! -L "$store/root" ]]; then
    cat -- "$store/root" && return 0
  fi
  log_error "Cannot read JDMC backup mount record: $store/root"
  return 1
}

# An empty result permits initial deployment or a confirmed move to a new data root.
# Errors inspecting an existing installation must stop deployment before cutover.
function jdmc_current_backup() {
  local node=$1 state=$2 cid=$3 backup mounts previous part source published recorded
  if [[ -n "$cid" ]]; then
    mounts=${4-$(jdmc_bind_mounts "$cid")} || return 1
    previous=$(jdmc_mount_source management "$mounts") || return 1
    [[ "$previous" == /*/management ]] || return 1
    previous=${previous%/management}
    backup=$(jdmc_mount_source backup "$mounts") || return 1
  elif jdmc_path_exists "$node/release"; then
    [[ -L "$node/release" ]] || return 1
    published=$(readlink -e -- "$node/release") || return 1
    [[ -d "$published" && "${published%/*}" == "$node/releases" && "${published##*/}" =~ ^[a-f0-9]{64}$ ]] || return 1
    previous=$state
  else
    return 0
  fi

  if [[ -z "$cid" || "$previous" -ef "$state" ]]; then
    recorded=$(jdmc_recorded_backup "$node") || return 1
    # Live mounts take precedence after an interrupted backup rebind.
    if [[ -z "$cid" ]]; then backup=$recorded; fi
  fi
  [[ "$backup" == /* && "$backup" != / && "$backup" != *$'\n'* ]] || return 1
  [[ "$(find "$previous" -maxdepth 0 -type d -uid 0 ! -perm /022 -print)" == "$previous" ]] || return 1
  for part in config state management backup; do
    if [[ -n "$cid" ]]; then
      source=$(jdmc_mount_source "$part" "$mounts") || return 1
      if [[ "$previous" -ef "$state" && "$part" != backup && "$source" != "$previous/$part" ]]; then
        log_error "Unexpected JDMC $part mount: $source"; return 1
      fi
    elif [[ "$part" == backup ]]; then source=$backup
    else source="$state/$part"
    fi
    [[ "$source" == /* && "$source" != / && -d "$source" && "$(readlink -e -- "$source")" == "$source" ]] || return 1
  done
  if [[ "$previous" -ef "$state" ]]; then printf '%s\n' "$backup"; fi
}

# No published release uses this data root yet. Look for native JDMC/KOTL or
# populated data directories before deciding to back them up.
function jdmc_initial_layout() (
  local state=$1 live=$2 entry
  [[ "$(readlink -e -- "$state")" == "$state" &&
     "$(find "$state" -maxdepth 0 -type d -uid 0 ! -perm /022 -print)" == "$state" ]] || return 1
  cd -- "$state" || return 1
  if [[ -L .installer/.next-release ]]; then
    echo resume
  elif [[ -z "$live" && -d .installer/backup-mounts ]]; then
    # A first deployment can stop after preparing storage and before Compose up.
    echo fresh
  elif [[ -n "$live" || -d ../kotl || -f jdmc.yaml || -f kotl.yaml || -d auth || -d data || -d acheck || -d tls ]] ||
       jdmc_unit_exists "$JDMC_SERVICE_NAME" || jdmc_unit_exists "$JDMC_LEGACY_SERVICE_NAME"; then
    echo legacy
  else
    entry=$(find . -maxdepth 2 \( -path ./.installer -o -path ./config/core \) -prune -o \
      \( -path './config/*' -o -path './state/*' -o -path './management/*' -o -path './backup/*' \) -print -quit) || return 1
    if [[ -n "$entry" ]]; then echo legacy; else echo fresh; fi
  fi
)

function jdmc_prepare_storage() {
  local state=$1 work=$2 store="$1/.installer/backup-mounts" dir
  for dir in "$state"/{config,state,management,backup}; do
    if jdmc_path_exists "$dir"; then
      [[ -d "$dir" && "$(readlink -e -- "$dir")" == "$dir" ]] || {
        log_error "Invalid JDMC data directory: $dir"; return 1
      }
    else
      mkdir -m 0700 -- "$dir" || return 1
    fi
  done
  if jdmc_path_exists "$store"; then
    jdmc_recorded_backup "$state/.installer" >/dev/null
    return
  fi
  mkdir -m 0700 "$work/backup-mounts" &&
    printf '%s\n' "${3:-$state/backup}" > "$work/backup-mounts/root" &&
    mv -T -- "$work/backup-mounts" "$store"
}

# Move only entries included in the snapshot, preserving the two live bind
# directories. Use the same operation in reverse if the cutover is interrupted.
function jdmc_move_saved_path() {
  local from=$1 to=$2 snapshot=$3 rel=$4 entry
  jdmc_path_exists "$from/$rel" || return 0
  jdmc_path_exists "$snapshot/jdmc/$rel" || return 1
  if [[ -d "$from/$rel" && ! -L "$from/$rel" ]]; then
    case "$rel" in
      config/core|management/data/packages) return 0 ;;
      config|management|management/data)
        [[ ! -L "$to/$rel" ]] && mkdir -p -- "$to/$rel" || return 1
        for entry in "$from/$rel"/*; do
          jdmc_move_saved_path "$from" "$to" "$snapshot" "$rel/${entry##*/}" || return 1
        done
        return 0 ;;
    esac
  fi
  ! jdmc_path_exists "$to/$rel" && mv -T -- "$from/$rel" "$to/$rel"
}

function jdmc_backup_layout() (
  local state=$1 work=$2 mounts=$3 node="$1/.installer" legacy="${1%/*}/kotl"
  local archive path mounted part snapshot previous source
  local -a parts=(config state management backup .installer/backup-mounts)
  while read -r _ _ _ _ mounted _; do
    printf -v mounted '%b' "$mounted"
    if [[ "$mounted" == "$state/"* && "$mounted" != "$state/backup" ]]; then
      log_error "Cannot reset a mounted JDMC path: $mounted"
      return 1
    fi
  done < /proc/self/mountinfo

  shopt -s nullglob dotglob
  archive=$(mktemp -d "$node/migration-backup-$(date -u +%Y%m%d-%H%M%S).XXXXXX") || return 1
  snapshot="$archive/data"
  # Free space from an incomplete copy before Compose starts.
  trap 'if [[ ! -d "$snapshot" ]]; then rm -rf -- "$work/snapshot"; rmdir -- "$archive"; fi' EXIT
  log_warn "Backing up JDMC data to $snapshot before starting the new release in $state"
  mkdir -p -m 0700 -- "$work/snapshot/jdmc/.installer" || return 1
  for path in "$state"/*; do
    [[ "$path" != "$node" ]] || continue
    cp -a --reflink=auto -- "$path" "$work/snapshot/jdmc/" || return 1
  done
  for part in backup-mounts transport release; do
    jdmc_path_exists "$node/$part" || continue
    cp -a -- "$node/$part" "$work/snapshot/jdmc/.installer/" || return 1
  done
  if jdmc_path_exists "$legacy"; then
    cp -a --reflink=auto -- "$legacy" "$work/snapshot/kotl" || return 1
  fi
  if [[ -n "$mounts" ]]; then
    # A VOLUME_DIR change can leave the previous container mounted elsewhere.
    # Copy its standard data directories and record external stores in place.
    previous=$(jdmc_mount_source management "$mounts") || return 1
    [[ "$previous" == /*/management ]] || return 1
    previous=${previous%/management}
    for part in config state management backup; do
      source=$(jdmc_mount_source "$part" "$mounts") || return 1
      [[ "$source" == /* ]] || return 1
      printf '%s\t%s\n' "$part" "$source" >> "$work/snapshot/container-mounts" || return 1
      if [[ "$previous" != "$state" && "$source" == "$previous/$part" && -d "$source" && ! "$source" -ef "$state/$part" ]]; then
        mkdir -p -m 0700 -- "$work/snapshot/previous-jdmc" || return 1
        cp -a --reflink=auto -- "$source" "$work/snapshot/previous-jdmc/$part" || return 1
      fi
    done
  fi
  # Include all bytes before publishing the backup, also on older coreutils.
  sync && mv -T -- "$work/snapshot" "$snapshot" && sync || return 1
  log_warn "Legacy JDMC data has been backed up to $snapshot. Restarting JDMC with the standard data paths."
  mkdir -p -- "$work/retired/.installer" || return 1
  for part in "${parts[@]}"; do
    if [[ "$part" == backup ]] && mountpoint -q -- "$state/backup"; then continue; fi
    if ! jdmc_move_saved_path "$state" "$work/retired" "$snapshot" "$part"; then
      log_warn "Could not clear $state/$part. Restoring the directories already moved before starting JDMC."
      for part in "${parts[@]}"; do
        jdmc_move_saved_path "$work/retired" "$state" "$snapshot" "$part" ||
          log_warn "Could not fully restore $state/$part. Its backup is in $snapshot/jdmc/$part. Continuing JDMC deployment."
      done
      break
    fi
  done
)

# Allow JumpServer installation to continue if the legacy JDMC cutover cannot start.
JDMC_LEGACY_DEPLOY_FAILED=75

function jdmc_deploy_release() (
  local node=$1 dir=$2 state=$3 live=$4 backup_override=$5 storage_backup=$6
  shift 6
  local id="sha256:${dir##*/}"
  local work unit volume layout=current mounts='' previous backup jdmc_backing_up=0 deploy_failure=1
  if [[ "$1" == --bind-mounts ]]; then mounts=$2; shift 2; fi
  grep -Fq '/data/jdmc/state' "$dir/compose.yml" || { log_error "The selected JDMC image does not declare the required /data/jdmc/state volume"; return 1; }
  work=$(mktemp -d "$node/.layout-run.XXXXXX") || return 1
  trap 'rm -rf -- "$work"' EXIT
  if [[ -z "$storage_backup" ]]; then
    layout=$(jdmc_initial_layout "$state" "$live") || return 1
    if [[ -n "$live" ]]; then
      mounts=${mounts:-$(jdmc_bind_mounts "$live")} || return 1
      previous=$(jdmc_mount_source management "$mounts") || return 1
      backup=$(jdmc_mount_source backup "$mounts") || return 1
      [[ "$previous" == /*/management && "$backup" == /* ]] || return 1
      [[ "$backup" == "${previous%/management}/backup" ]] || storage_backup=$backup
    elif [[ "$layout" != legacy ]] && jdmc_path_exists "$node/backup-mounts"; then
      storage_backup=$(jdmc_recorded_backup "$node") || return 1
      [[ "$storage_backup" == /* && "$storage_backup" != / && "$storage_backup" != *$'\n'* ]] || return 1
    fi
  fi
  storage_backup=${backup_override:-${storage_backup:-"$state/backup"}}
  case "$layout" in
    fresh) jdmc_prepare_storage "$state" "$work" "$storage_backup" || return 1 ;;
    legacy|resume)
      jdmc_backing_up=1
      deploy_failure=$JDMC_LEGACY_DEPLOY_FAILED
      [[ "$(readlink -e -- "$node")" == "$node" && "$(stat -c '%u:%a' -- "$node")" == 0:700 ]] || return "$deploy_failure"
      volume=$(get_config_or_env VOLUME_DIR /data/jumpserver) && volume=$(realpath -m -- "$volume") || return "$deploy_failure"
      case "$volume/" in "$state/"*|"${state%/*}/kotl/"*)
        log_error "JumpServer data overlaps the JDMC storage: $volume"; return "$deploy_failure" ;;
      esac
      if jdmc_path_exists "$state/management/ha/handoff.json"; then
        log_error "JDMC HA controls this node. Its handoff state must stay active."
        return "$deploy_failure"
      fi ;;
  esac
  # Validate the target on this host while the native service can still serve.
  jdmc_compose "$node" "$dir" "$storage_backup" config --quiet || return "$deploy_failure"
  docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
    --entrypoint /opt/jdmc/jdmc "$id" -v >/dev/null || return "$deploy_failure"

  for unit in "$JDMC_SERVICE_NAME" "$JDMC_LEGACY_SERVICE_NAME"; do
    jdmc_unit_exists "$unit" || continue
    # The full-package runner must also keep the native unit retired on retry.
    if [[ -n ${JDMC_UPGRADE_LOG_DIR:-} ]]; then
      local marker="$JDMC_UPGRADE_LOG_DIR/jdmc-container-cutover"
      touch -- "$marker" && sync "$marker" "$JDMC_UPGRADE_LOG_DIR" || return 1
    fi
    if systemctl is-enabled --quiet "$unit"; then systemctl disable "$unit" || return 1; fi
    systemctl stop "$unit" || return 1
  done
  # Once a release can write to the standard directories, retries must reuse
  # them, even if the previous backup or the first health check failed.
  if [[ "$layout" == legacy && -n "$live" ]]; then
    docker stop "$live" >/dev/null || return "$deploy_failure"
  fi
  ln -sfnT "$dir" "$node/.next-release" || return "$deploy_failure"
  if (( jdmc_backing_up )); then
    if [[ "$layout" == legacy ]]; then
      jdmc_backup_layout "$state" "$work" "$mounts" ||
        log_warn "Could not complete the JDMC directory backup in $state. Keeping existing data and continuing JDMC deployment."
    fi
    jdmc_prepare_storage "$state" "$work" "$storage_backup" || return "$deploy_failure"
  fi
  jdmc_compose "$node" "$dir" "$storage_backup" "$@" || return "$deploy_failure"
  local unshare socket
  unshare="$(get_config_or_env VOLUME_DIR /data/jumpserver)/core/data/unshare"
  for socket in "$unshare"/jdmc.sock{,.*} "$unshare"/kotl.sock{,.*}; do
    [[ ! -S "$socket" || -L "$socket" ]] || rm -- "$socket" || return 1
  done
  remove_config JDMC_SOCK_PATH || return 1
  cleanup_jdmc_legacy_switches || return 1
  # Only publish backup settings once the replacement is healthy.
  if [[ "$(< "$node/backup-mounts/root")" != "$storage_backup" ]]; then
    printf '%s\n' "$storage_backup" > "$work/backup-root" &&
      mv -fT -- "$work/backup-root" "$node/backup-mounts/root" || return 1
  fi
  mv -fT -- "$node/.next-release" "$node/release"
)

function container_jdmc_action() (
  set -eo pipefail
  local operation=$1 node image id dir state live mounts='' storage_backup backup_override
  local -a up=(up -d --wait)
  state=$(get_current_jdmc_data_dir) || return 1
  node="$state/.installer"
  case "$operation" in
    ps|logs) ;;
    deploy|start|restart|stop|down)
      # Install configuration may have selected a different VOLUME_DIR.
      if [[ "$operation" == deploy ]]; then check_jdmc_deployment || return 1; fi
      # The project is host-wide. Keep the lock stable across VOLUME_DIR changes.
      umask 077
      exec 8>>/run/jumpserver-jdmc.lock || return 1
      flock -x 8 || return 1 ;;
    *) log_error "Unknown JDMC action: $operation"; return 2 ;;
  esac
  live=$(jdmc_container_id "$state") || return 1
  case "$operation" in
    ps|logs|stop)
      [[ -n "$live" ]] || return 0
      case "$operation" in
        ps) docker ps -a --filter "id=$live" ;;
        logs) docker logs --tail 100 -f "$live" ;;
        stop) docker stop "$live" ;;
      esac
      return ;;
    down)
      if [[ -n "$live" ]]; then docker stop "$live" && docker rm "$live" || return 1; fi
      remove_container_jdmc_integration
      return ;;
  esac
  if ! configure_container_jdmc "$live"; then
    # An unhealthy Core identity cannot prevent access to the host recovery UI.
    # Keep this mount separate so the next successful preparation can atomically
    # install the real keys without treating an empty directory as an identity.
    [[ -d "$node" && ! -L "$node" && "$(stat -c '%u:%a' "$node")" == 0:700 ]] || return 1
    export JDMC_OFFLINE_IDENTITY="$node/offline"
    install -d -o 0 -g 0 -m 0700 "$JDMC_OFFLINE_IDENTITY" "$JDMC_OFFLINE_IDENTITY"/{tls,core} || return 1
    log_warn "Core identity unavailable; starting JDMC with host PAM. Restore the node credentials and run jmsctl start jdmc."
  fi
  image=$(get_jdmc_image)
  id=$(docker image inspect --format '{{.Id}}' "$image") || return 1
  [[ "$id" =~ ^sha256:[a-f0-9]{64}$ ]] || return 1
  dir="$node/releases/${id#sha256:}"
  install -d -m 0700 "$node/releases" || return 1
  jdmc_extract_release "$id" "$dir" || return 1
  backup_override=$(get_config_or_env JDMC_HOST_BACKUP_DIR)
  [[ "$operation" != restart ]] || up+=(--force-recreate)
  if [[ -n "$live" ]]; then mounts=$(jdmc_bind_mounts "$live") || return 1; fi
  storage_backup=$(jdmc_current_backup "$node" "$state" "$live" "$mounts") || {
    log_error "Cannot verify existing JDMC mounts and backup storage for $state"
    return 1
  }
  if [[ -n "$live" && -n "$storage_backup" && ! -L "$node/.next-release" &&
        -L "$node/release" && "$node/release" -ef "$dir" &&
        ${backup_override:-"$storage_backup"} == "$storage_backup" &&
        "$(< "$node/backup-mounts/root")" == "$storage_backup" && ( "$operation" == start || "$operation" == restart ) ]]; then
    jdmc_compose "$node" "$dir" "$storage_backup" "${up[@]}" || return 1
  else
    jdmc_deploy_release "$node" "$dir" "$state" "$live" "$backup_override" "$storage_backup" --bind-mounts "$mounts" "${up[@]}" || {
      local status=$?
      [[ "$operation" == deploy ]] || return 1
      return "$status"
    }
  fi
)
