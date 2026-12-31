. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/postgresql-upgrade-standalone.sh"

common_services=(core ansible-executor koko web)
xpack_services=(razor xrdp)


function get_enabled_services() {
  enabled_services=()

  use_xpack=$(get_config_or_env USE_XPACK)
  services=("${common_services[@]}")
  if [[ "${use_xpack}" == "1" ]]; then
    services+=("${xpack_services[@]}")
  fi

  for service in "${services[@]}"; do
    key=$(echo "$service" | tr '[:lower:]' '[:upper:]')
    key="${key}_ENABLED"
    key=$(echo "$key" | sed 's/-/_/g')
    if [[ "$(get_config_or_env "${key}")" != "0" ]]; then
      enabled_services+=("${service}")
    fi
  done
 
  echo "${enabled_services[@]}"
}


function db_data_present() {
  # Only ignore a directory when it is known to be empty.
  [[ -d "$1" && -z "$(find "$1" -maxdepth 0 -type d -empty -print)" ]]
}

function get_db_images_file() {
  get_db_info "file"
}

function get_internal_postgresql_data_version() {
  local volume_dir version_file data_version
  [[ "$(get_config DB_ENGINE)" == "postgresql" ]] || return 0
  [[ "$(get_config DB_HOST)" == "postgresql" ]] || return 0
  volume_dir=$(get_config VOLUME_DIR)
  [[ -n "${volume_dir}" ]] || return 0
  version_file="${volume_dir}/postgresql/data/PG_VERSION"
  [[ -e "${version_file}" ]] || return 0
  data_version=$(cat "${version_file}") || return 1
  [[ "${data_version}" =~ ^[1-9][0-9]$ ]] || {
    log_error "Cannot determine the existing PostgreSQL major version from ${version_file}"
    return 1
  }
  printf '%s\n' "${data_version}"
}

function get_postgresql_image() {
  local image data_version container_image candidate
  image=postgres:18.7-trixie
  data_version=$(get_internal_postgresql_data_version) || return 1
  if [[ -n "${data_version}" && ! "${image}" =~ ^postgres:${data_version}([.-]|$) ]]; then
    # Keep the installed patch/OS variant when the old container still exists.
    container_image=$(docker inspect -f '{{.Config.Image}}' jms_postgresql 2>/dev/null || true)
    if [[ ! "${container_image}" =~ ^postgres:${data_version}([.-]|$) ]]; then
      # A stopped/removed container must not force an offline upgrade to fetch
      # a different patch when a compatible local PostgreSQL image remains.
      while IFS= read -r candidate; do
        if [[ "${candidate}" =~ ^postgres:${data_version}([.-]|$) ]]; then
          container_image=${candidate}
          break
        fi
      done < <(docker image ls --filter "reference=postgres:${data_version}*" --format '{{.Repository}}:{{.Tag}}' 2>/dev/null || true)
    fi
    if [[ "${container_image}" =~ ^postgres:${data_version}([.-]|$) ]]; then
      image=${container_image}
    else
      case "${data_version}" in
        16) image=postgres:16.15-bookworm ;;
        18) image=postgres:18.7-trixie ;;
        *) image="postgres:${data_version}-bookworm" ;;
      esac
    fi
  fi
  printf '%s\n' "${image}"
}

function get_postgresql_compose_files() {
  local image directory file content tmp
  image=$(get_postgresql_image) || return 1
  if [[ "${image}" == postgres:18.7-trixie ]]; then
    printf 'compose/postgresql.yml -f compose/postgresql.port.yml\n'
    return 0
  fi
  # Old data still needs its matching image until migration finishes. Keep the
  # release Compose fixed at 18 and record this runtime override in its labels,
  # so JDMC can render the same files without any image configuration variable.
  [[ "${image}" =~ ^postgres:[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || return 1
  directory="${CONFIG_DIR}/postgresql"
  file="${directory}/image-${image#postgres:}.yml"
  content=$(printf 'services:\n  postgresql:\n    image: %s\n' "${image}")
  [[ ! -L "${directory}" && ! -L "${file}" ]] || return 1
  mkdir -p -m 700 "${directory}" || return 1
  # A captured JDMC Compose binding may still reference this file. Never
  # rewrite or delete it when the selected database version changes.
  if [[ -e "${file}" ]]; then
    [[ -f "${file}" && "$(cat "${file}")" == "${content}" ]] || return 1
  else
    tmp=$(mktemp "${directory}/.image.XXXXXX") || return 1
    if ! { printf '%s\n' "${content}" >"${tmp}" && chmod 600 "${tmp}" && mv "${tmp}" "${file}"; }; then
      rm -f "${tmp}"
      return 1
    fi
  fi
  printf 'compose/postgresql.yml -f compose/postgresql.port.yml -f %s\n' "${file}"
}

function prepare_postgresql_parent_directory() {
  # The shared Compose now binds PGDATA's parent even while using an old image.
  # Allow the container's postgres UID to traverse it without opening PGDATA.
  [[ "$(get_config DB_HOST)" == postgresql ]] || return 0
  local volume_dir parent mode
  volume_dir=$(get_config VOLUME_DIR)
  [[ -n "${volume_dir}" ]] || return 0
  parent="${volume_dir}/postgresql"
  [[ -d "${parent}" ]] || return 0
  [[ ! -L "${parent}" ]] || return 1
  mode=$(stat -Lc '%a' -- "${parent}") || return 1
  (( (8#${mode} & 0111) == 0111 )) || chmod a+x -- "${parent}"
}

external_db_host() {
  [[ -n "$1" && "$1" != mysql && "$1" != postgresql ]]
}

function get_db_info() {
  local info_type=$1 db_engine db_host db_image volume
  db_engine=$(get_config DB_ENGINE "mysql")
  db_host=$(get_config DB_HOST)
  # An external database only needs optional backup clients.
  if external_db_host "$db_host"; then
    if [[ "$info_type" == image && "${SKIP_BACKUP_DB:-0}" != 1 ]]; then
      dbctl values image "$db_engine" 2>/dev/null || :
    fi
    return 0
  fi

  db_image=$(get_config DB_IMAGE "mariadb:10.6")
  volume=$(get_config VOLUME_DIR)
  if [[ ! -d "$volume" ]]; then
    db_engine=$(get_config DB_ENGINE "postgresql")
  fi

  mysql_data_exists="0"
  mariadb_data_exists="0"
  postgres_data_exists="0"

  case "${db_engine}" in
    "mysql")
      if [[ "${db_host}" == "mysql" ]]; then
        local mysql="$volume/mysql/data" mariadb="$volume/mariadb/data"
        # Keep the legacy MySQL preference unless only MariaDB has data.
        if [[ -d "$mysql" ]] && { ! db_data_present "$mariadb" || db_data_present "$mysql"; }; then
          mysql_data_exists=1
        elif [[ -d "$mariadb" ]]; then
          mariadb_data_exists=1
        fi
      fi
      if [[ "${mysql_data_exists}" != "1" && "${mariadb_data_exists}" != "1" ]]; then
        case "${db_image}" in
          mysql:8.0) mysql_data_exists="1" ;;
          mariadb:10.6) mariadb_data_exists="1" ;;
          *)
            log_error "Unsupported built-in database image: ${db_image}"
            return 1
            ;;
        esac
      fi
      ;;
    "postgresql")
      postgres_data_exists="1"
      db_image=$(get_postgresql_image) || return 1
      ;;
  esac

  case "${info_type}" in
    "image")
      if [[ "${mysql_data_exists}" == "1" ]]; then
        echo "mysql:8.0"
      elif [[ "${mariadb_data_exists}" == "1" ]]; then
        echo "mariadb:10.6"
      elif [[ "${postgres_data_exists}" == "1" ]]; then
        echo "${db_image}"
      fi
      ;;
    "file")
      if [[ "${mysql_data_exists}" == "1" ]]; then
        echo "compose/mysql.yml -f compose/mysql.port.yml"
      elif [[ "${mariadb_data_exists}" == "1" ]]; then
        echo "compose/mariadb.yml -f compose/mysql.port.yml"
      elif [[ "${postgres_data_exists}" == "1" ]]; then
        prepare_postgresql_parent_directory || return 1
        get_postgresql_compose_files || return 1
      fi
      ;;
    *)
      exit 1 ;;
  esac
}


function get_docker_compose_services() {
  ignore_db=${1-}
  db_engine=$(get_config DB_ENGINE "mysql")
  db_host=$(get_config DB_HOST)
  redis_host=$(get_config REDIS_HOST)
  redis_expose_port=$(get_config REDIS_EXPOSE_PORT)
  use_es=$(get_config USE_ES)
  use_minio=$(get_config USE_MINIO)
  use_loki=$(get_config USE_LOKI)
  use_xpack=$(get_config_or_env USE_XPACK)
  services=$(get_enabled_services)

  if [[ "${ignore_db}" != "ignore_db" ]]; then
    case "${db_engine}" in
      mysql)
        [[ "${db_host}" == "mysql" ]] && services+=" mysql"
        ;;
      postgresql)
        [[ "${db_host}" == "postgresql" ]] && services+=" postgresql"
        ;;
    esac
    [[ "${redis_host}" == "redis" || -n "${redis_expose_port}" ]] && services+=" redis"
  fi

  [[ "${use_es}" == "1" ]] && services+=" es"
  [[ "${use_minio}" == "1" ]] && services+=" minio"
  [[ "${use_loki}" == "1" ]] && services+=" loki"
  if is_internal_openbao_enabled; then
    services+=" openbao"
  fi

  echo "${services}"
}

function get_docker_compose_cmd_line() {
  local gateway=nginx stream_overlay managed_web=0 core_issuer=0
  postgresql_upgrade_start_guard || return 1
  ignore_db=${1-}
  use_ipv6=$(get_config USE_IPV6)
  https_port=$(get_config HTTPS_PORT)
  http_port=$(get_config HTTP_PORT)
  cap_addon=$(get_config CAP_ADDON)

  cmd="env"
  # Older Web images select the JDMC proxy using USE_XPACK from Compose.
  if [[ "$(get_config_or_env USE_XPACK)" == 1 ]] && ! is_enterprise_edition; then
    cmd+=" USE_XPACK=0"
  fi
  services=$(get_docker_compose_services "ignore_db")
  if [[ " ${services} " == *" ansible-executor "* ]]; then
    local executor_tag
    executor_tag=$(get_ansible_executor_tag) || return 1
    cmd+=" ANSIBLE_EXECUTOR_TAG=${executor_tag}"
  fi
  if [[ " ${services} " == *" web "* ]]; then
    gateway=$(get_web_gateway) || return 1
    if gateway_enabled; then managed_web=1; fi
    if [[ "$managed_web" == 1 && " ${services} " == *" core "* ]] && gateway_core_issuer_mount "$gateway"; then
      core_issuer=1
    fi
    if [[ "$gateway" == jumpgate || "$core_issuer" == 1 ]]; then
      local gateway_dir
      gateway_dir=$(gateway_data_name) || return 1
      [[ "$gateway_dir" == jumpgate || "$gateway_dir" == jumpwaf ]] || return 1
      cmd+=" JMS_GATEWAY_DIR=$gateway_dir"
    fi
    if [[ "$gateway" == nginx && "$managed_web" == 1 ]] && gateway_legacy_jdmc_localhost; then
      cmd+=" JUMPGATE_JDMC_SERVER_NAME=localhost"
    fi
  fi
  cmd+=" docker compose"
  if [[ "${use_ipv6}" != "1" ]]; then
    cmd+=" -f compose/network.yml"
  else
    cmd+=" -f compose/network-v6.yml"
  fi
  for service in ${services}; do
    if [[ "$service" == web && "$gateway" == jumpgate ]]; then
      cmd+=" -f compose/web.jumpgate.yml"
    else
      cmd+=" -f compose/${service}.yml"
    fi
  done
  if [[ "$core_issuer" == 1 ]]; then
    cmd+=" -f compose/core.jumpgate.yml"
  fi
  if is_jdmc_enabled && [[ ${JDMC_CALLBACK_UNAVAILABLE:-0} != 1 && -d "$(get_current_jdmc_data_dir)/config/core" ]]; then
    if [[ " ${services} " == *" core "* ]]; then cmd+=" -f compose/jdmc.yml"; fi
  fi

  if [[ "${ignore_db}" != "ignore_db" ]]; then
    db_yml=$(get_db_compose_yml) || return 1
    if [[ -n "${db_yml}" ]]; then
      cmd+=" ${db_yml}"
    fi
  fi

  if [[ " ${services} " == *" web "* ]]; then
    if [[ -n "${https_port}" && "${https_port}" != "0" ]]; then
      if [[ "$gateway" == jumpgate ]]; then
        cmd+=" -f compose/web.jumpgate.https.yml"
      else
        cmd+=" -f compose/web.https.yml"
      fi
    fi
    if [[ -n "${http_port}" && "${http_port}" != "0" ]]; then
      cmd+=" -f compose/web.http.yml"
    fi
  fi

  if [[ "${cap_addon}" == "1" ]]; then
    if [[ "$managed_web" == 1 ]]; then
      if [[ " ${services} " == *" core "* ]]; then cmd+=" -f compose/cap_addon.core.yml"; fi
    else
      cmd+=" -f compose/cap_addon.yml"
    fi
  fi

  if [[ "$managed_web" == 1 ]]; then
    if [[ "$gateway" == nginx ]]; then cmd+=" -f compose/web.nginx.yml"; fi
    stream_overlay=$(gateway_stream_plan) || return 1
    [[ -n "$stream_overlay" && "$stream_overlay" != *[[:space:]]* ]] || return 1
    cmd+=" -f $stream_overlay"
  fi
  local mode
  mode=$(get_config PRIVATE_ACCESS_MODE off) || return 1
  mode=${mode:-off}
  if [[ "$mode" != private && -e "${CONFIG_DIR:-/opt/jumpserver/config}/private-access/private-only" ]]; then
    log_error "Private-only protection is active. Restore through the management channel." >&2
    return 1
  fi
  if [[ "$mode" != off ]]; then
    if [[ "$gateway" != jumpgate || "$managed_web" != 1 || "$core_issuer" != 1 ||
          ! "$mode" =~ ^(pilot|private)$ || ! -f "$CONFIG_DIR/private-access/active" ]]; then
      log_error "Invalid private access setup. Use jmsctl.sh private-access setup." >&2
      return 1
    fi
    # A development overlay belongs to the installed release only. Never
    # migrate a new database with a Core image pinned to an older version.
    if [[ "$(get_config CURRENT_VERSION)" != "$VERSION" ]]; then
      cmd="env PRIVATE_ACCESS_CORE_IMAGE= $cmd"
    fi
    local private_vip
    private_vip=$(get_config PRIVATE_ACCESS_VIP) || return 1
    [[ "$private_vip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || {
      log_error "Invalid private access VIP" >&2
      return 1
    }
    # Pin the same authority for Core, Web and the cutover plan.
    cmd="env PRIVATE_ACCESS_VIP=$private_vip $cmd -f compose/private-access.yml"
    if [[ "$mode" == private ]]; then
      [[ -f "$CONFIG_DIR/private-access/private-only" ]] || {
        log_error "Direct change to private-only mode blocked. Verify the pilot before cutover." >&2
        return 1
      }
      cmd+=" -f compose/private-only.yml"
      (set -o pipefail; ${cmd} config --format json | python3 "$SCRIPT_DIR/check-private-access-ports.py") || return 1
    fi
  fi
  echo "${cmd}"
}

function retire_merged_services() {
  local action=$1 target=${2:-} service container_id
  local -a services
  case "${target}" in
    core) services=(celery) ;;
    koko) services=(chen kael lion) ;;
    razor) services=(magnus nec) ;;
    '') services=(celery chen kael lion magnus nec video-worker) ;;
    celery|chen|kael|lion|magnus|nec|video-worker) services=("${target}") ;;
    *) return 1 ;;
  esac
  for service in "${services[@]}"; do
    container_id=$(docker ps -aq --filter "name=^/jms_${service}$" \
      --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME:-jms}" \
      --filter "label=com.docker.compose.service=${service}") || return 1
    [[ -n "${container_id}" ]] || continue
    case "${action}" in
      stop)
        # Keep the old services stopped across daemon restarts.
        docker update --restart=no "${container_id}" >/dev/null || return 1
        docker stop "${container_id}" >/dev/null || return 1
        echo_check "Stopped standalone jms_${service}"
        ;;
      remove)
        docker rm "${container_id}" >/dev/null || return 1
        echo_check "Removed standalone jms_${service} and retained its volumes"
        ;;
      *) return 1 ;;
    esac
  done
}

function prepare_services_for_start() {
  local service enabled container image owner running metadata extra from_containers=0
  if [[ "${1:-}" == --containers ]]; then
    from_containers=1
    shift
    (( $# > 0 )) || {
      log_error 'prepare --containers requires at least one container'
      return 1
    }
  fi
  local -a selected=("$@")
  if (( $# == 0 )); then
    enabled=$(get_enabled_services) || return 1
    read -r -a selected <<<"${enabled}"
  fi
  for service in "${selected[@]}"; do
    image='' owner=''
    if [[ "${from_containers}" == 1 ]]; then
      container=${service}
      [[ "${container}" =~ ^/?jms_[A-Za-z0-9_.-]+$ ]] || return 1
      metadata=$(docker inspect -f '{{.State.Running}}|{{.Image}}|{{index .Config.Labels "com.docker.compose.service"}}|{{.Config.User}}' "${container}") || return 1
      IFS='|' read -r running image service owner extra <<<"${metadata}"
      [[ "${running}" == false && "${image}" =~ ^sha256:[a-f0-9]{64}$ && \
        "${service}" =~ ^[A-Za-z0-9_.-]+$ && -z "${extra}" ]] || {
        log_error "Cannot prepare a running or invalid service container: ${container}"
        return 1
      }
    fi
    case "${service#jms_}" in
      web)
        # JDMC can prepare stopped pre-upgrade containers by immutable image ID.
        if [[ "$from_containers" == 1 || "${gateway_prepared:-0}" != 1 ]]; then
          prepare_web_gateway "${image}" || return 1
        fi
        ;;
      chen)
        # JDMC can still prepare an installed container during an HA upgrade.
        if [[ "${from_containers}" == 1 ]]; then
          prepare_chen_volume "${image}" "${owner}" || return 1
        fi
        ;;
      ansible-executor|ansible_executor) prepare_ansible_executor "${image}" || return 1 ;;
    esac
  done
}

function prepare_chen_volume() {
  [[ "$(get_config_or_env CHEN_ENABLED)" != "0" ]] || return 0
  local image owner data_dir folder
  image=$1
  owner=${2:-}
  if [[ -z "${owner}" ]]; then
    owner=$(docker image inspect -f '{{.Config.User}}' "${image}") || {
      log_error "Unable to inspect Chen image user: ${image}"
      return 1
    }
  fi
  # Legacy Java images run as root and need no ownership migration.
  case "${owner}" in ''|root|root:root|0|0:0) return 0 ;; esac
  if [[ ! "${owner}" =~ ^[0-9]+:[0-9]+$ ]]; then
    owner=$(docker run --rm --network none --user "${owner}" --entrypoint /bin/sh "${image}" -c \
      'printf "%s:%s\n" "$(id -u)" "$(id -g)"') || return 1
  fi
  if [[ ! "${owner}" =~ ^[0-9]+:[0-9]+$ ]]; then
    log_error "Invalid Chen image user: ${owner}"
    return 1
  fi
  data_dir="$(get_config VOLUME_DIR)/chen/data"
  # Only Chen's runtime state is writable. Leave the shared certificate mount
  # and legacy application files alone; never follow a state-directory symlink.
  for folder in "${data_dir}" "${data_dir}/keys" "${data_dir}/logs" "${data_dir}/go"; do
    if [[ -L "${folder}" ]]; then
      log_error "Chen state directory must not be a symbolic link: ${folder}"
      return 1
    fi
  done
  mkdir -p -m 700 "${data_dir}/keys" "${data_dir}/logs" "${data_dir}/go" || return 1
  chown -h "${owner}" "${data_dir}" || return 1
  chown -hR "${owner}" "${data_dir}/keys" "${data_dir}/logs" "${data_dir}/go" || return 1
}

function remove_stopped_openbao_init_container() {
  # openbao-init is a one-shot dependency. Remove its completed container so it
  # does not remain in `docker ps -a`; a still-running initializer is preserved.
  docker container rm jms_openbao_init &>/dev/null || true
}


function get_latest_version() {
  curl -s 'https://api.github.com/repos/jumpserver/jumpserver/releases/latest' |
    grep "tag_name" | head -n 1 | awk -F ":" '{print $2}' |
    sed 's/\"//g;s/,//g;s/ //g'
}

function get_db_compose_yml() {
  target=${1:-"all"}
  db_host=$(get_config DB_HOST)
  redis_host=$(get_config REDIS_HOST)
  local db_images_file
  redis_expose_port=$(get_config REDIS_EXPOSE_PORT)

  if [[ -z "${target}" ]]; then
    target="all"
  fi

  cmd=""
  if [[ "${target}" == "all" || "${target}" == "db" ]]; then
      if [[ "${db_host}" == "mysql" || "${db_host}" == "postgresql" ]]; then
        db_images_file=$(get_db_images_file) || return 1
        cmd+=" -f ${db_images_file}"
      fi
  fi
  if [[ "${target}" == "all" || "${target}" == "redis" ]]; then
    if [[ "${redis_host}" == "redis" || -n "${redis_expose_port}" ]]; then
      cmd+=" -f compose/redis.yml"
      if [[ -n "${redis_expose_port}" ]]; then
        cmd+=" -f compose/redis.port.yml"
      fi
    fi
  fi
  echo "${cmd}"
}


function get_db_compose_cmd() {
  postgresql_upgrade_start_guard || return 1
  target=${1:-"all"}
  use_ipv6=$(get_config USE_IPV6)
  use_xpack=$(get_config_or_env USE_XPACK)

  cmd="docker compose "
  yml=$(get_db_compose_yml "${target}") || return 1

  if [[ -n "${yml}" ]]; then
    cmd+=" ${yml}"
  fi
 
  if [[ "${use_ipv6}" != "1" ]]; then
    cmd+=" -f compose/network.yml"
  else
    cmd+=" -f compose/network-v6.yml"
  fi
  echo "$cmd"
}

function get_db_migrate_compose_cmd() {
  cmd=$(get_db_compose_cmd "all") || return 1
  cmd+=" -f compose/init-db.yml"
  if is_jdmc_enabled && [[ ${JDMC_CALLBACK_UNAVAILABLE:-0} != 1 && -d "$(get_current_jdmc_data_dir)/config/core" ]]; then
    cmd+=" -f compose/jdmc.yml"
  fi
  echo "${cmd}"
}

function create_db_ops_env() {
  cmd=$(get_db_migrate_compose_cmd) || return 1
  ${cmd} up -d || {
    return 1
  }
}

function db_redis_start() {
  target=$1
  cmd=$(get_db_compose_cmd "${target}") || return 1
  ${cmd} up -d || {
    return 1
  }
}

function db_redis_stop() {
  target=$1
  cmd=$(get_db_compose_cmd "${target}") || return 1
  ${cmd} down
}

function db_redis_restart() {
  local target=$1
  db_redis_stop "${target}" || return 1
  sleep 3
  db_redis_start "${target}"
}

function wait_container_healthy() {
  local container=$1
  local timeout=${2:-$(get_config CONTAINER_HEALTH_TIMEOUT 300)}
  local interval=${3:-5}
  local deadline status

  [[ "${timeout}" =~ ^[0-9]+$ ]] || timeout=300
  [[ "${interval}" =~ ^[0-9]+$ ]] || interval=5
  deadline=$((SECONDS + timeout))

  while ((SECONDS <= deadline)); do
    status=$(docker inspect -f '{{.State.Health.Status}}' "${container}" 2>/dev/null || true)
    if [[ "${status}" == "healthy" ]]; then
      return 0
    fi
    if ((SECONDS >= deadline)); then
      break
    fi
    echo "Waiting for ${container} to be healthy (${status:-not found})..."
    sleep "${interval}"
  done

  log_error "Timed out waiting for ${container} to become healthy after ${timeout}s"
  docker logs --tail 50 "${container}" >&2 2>/dev/null || true
  return 1
}

function wait_db_redis_healthy() {
  local db_host redis_host
  db_host=$(get_config DB_HOST)
  redis_host=$(get_config REDIS_HOST)

  case "${db_host}" in
    mysql|postgresql)
      wait_container_healthy "jms_${db_host}" || return 1
      ;;
  esac

  if [[ "${redis_host}" == "redis" ]]; then
    wait_container_healthy jms_redis || return 1
  fi
}

function perform_db_migrations() {
  create_db_ops_env || return 1
  wait_db_redis_healthy || return 1
  docker exec -i jms_core bash -c './jms upgrade_db' || {
    log_error "$(gettext 'Failed to change the table structure')!"
    return 1
  }
}

function set_current_version() {
  current_version=$(get_config CURRENT_VERSION)
  if [ "${current_version}" != "${VERSION}" ]; then
    set_config CURRENT_VERSION "${VERSION}"
  fi
}

function get_current_version() {
  current_version=$(get_config CURRENT_VERSION "${VERSION}")
  echo "${current_version}"
}

# Count successful online installs by version. Never call from upgrade or uninstall.
function report_install_version() {
  local telemetry_enabled url
  telemetry_enabled=$(get_config INSTALLATION_TELEMETRY_ENABLED true)
  case "${telemetry_enabled}" in
    0|false|False|FALSE|no|No|NO) return 0 ;;
  esac
  if [ -d "${BASE_DIR}/images" ]; then
    return
  fi
  url="https://community.fit2cloud.com/installation-analytics?product=js&type=install&version=${VERSION}"
  curl -fsS --connect-timeout 5 -m 10 "${url}" &>/dev/null || true
}
