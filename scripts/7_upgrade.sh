#!/usr/bin/env bash
#
export SHELLOPTS

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"

. "${BASE_DIR}/utils.sh"
. "${BASE_DIR}/gists/release-cutover.sh"
. "${BASE_DIR}/2_install_docker.sh"

target=$1
UPGRADE_CONFIG_CHANGED=0
UPGRADE_DATABASE_MIGRATION_STARTED=0
UPGRADE_COMMITTED=0

function verify_upgrade_version() {
  local current_version=$1 required_version="v3.10.11"

  if [[ -z "${current_version}" ]]; then
    log_error "$(gettext 'The current version is not detected, please check')"
    return 1
  fi

  if ! [[ $current_version =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]]; then
    return 0
  fi

  if [[ "${current_version}" != "${required_version}" ]] && \
    [[ "$(printf '%s\n' "$required_version" "$current_version" | sort -V | head -n1)" == "$current_version" ]]; then
    log_error "$(gettext 'Your current version does not meet the minimum requirements. Please upgrade') ${current_version} -> ${required_version}"
    return 1
  fi
}

function check_and_set_config() {
  local config_key=$1
  local default_value=$2
  local current_value=$(get_config ${config_key})
  if [ -z "${current_value}" ]; then
    set_config ${config_key} "${default_value}"
  fi
}

function migrate_compat_config() {
  local new_key=$1
  local old_key=$2
  local default_value=$3
  local new_value old_value

  new_value=$(get_config "${new_key}")
  if [[ -n "${new_value}" ]]; then
    remove_config "${old_key}"
    return
  fi

  old_value=$(get_config "${old_key}")
  if [[ -n "${old_value}" ]]; then
    set_config "${new_key}" "${old_value}"
    remove_config "${old_key}"
    return
  fi

  if [[ -n "${default_value}" ]]; then
    set_config "${new_key}" "${default_value}"
  fi

}

function migrate_database_expose_config() {
  normalize_postgresql_expose persist || return 1
  check_and_set_config "POSTGRESQL_EXPOSE_HOST" "127.0.0.1"
  check_and_set_config "POSTGRESQL_EXPOSE_PORT" "5432"
  check_and_set_config "MYSQL_EXPOSE_HOST" "127.0.0.1"
  check_and_set_config "MYSQL_EXPOSE_PORT" "3306"
}

function verify_internal_mysql_root_password() {
  local password=$1 port=$2 output
  if output=$(printf '%s\n' "${password}" | docker exec -i jms_mysql sh -ceu '
    IFS= read -r password
    export MYSQL_PWD="${password}"
    exec mysql --protocol=tcp --connect-timeout=5 -h 127.0.0.1 -P "$1" -u root \
      --batch --skip-column-names -e "SELECT 1;"
  ' sh "${port}" 2>&1); then
    return 0
  fi
  # Authentication rejection proves that the server is already accepting
  # connections. Other failures may still be a database starting up.
  case "${output}" in
    *'ERROR 1045 '*|*'ERROR 1698 '*|*'ERROR 1130 '*) return 2 ;;
  esac
  return 1
}

# An old stop can remove jms_mysql. Never open a 5.7 data directory with
# the target 8.0 image before taking the upgrade backup.
function prepare_mysql57_source() {
  local data image cmd
  [[ "$(get_config DB_HOST)" == mysql ]] || return 0
  data="$(get_config VOLUME_DIR)/mysql/data"
  [[ -f "$data/mysql/user.frm" && ! -e "$data/mysql.ibd" ]] || return 0
  mysql57_upgrade=1
  dbctl_state mysql || return 1
  [[ -z "$DBCTL_ID" ]] || return 0
  cmd=$(get_db_compose_cmd db) || return 1
  for image in mysql:5.7-debian jumpserver/mysql:5.7 mysql:5.7; do
    docker image inspect "$image" >/dev/null 2>&1 || continue
    printf 'services:\n  mysql:\n    image: %s\n' "$image" |
      ${cmd} -f - up -d --pull never --no-recreate mysql
    return $?
  done
  log_error "Load the original MySQL 5.7 image before upgrading this data directory"
  return 1
}

function migrate_mysql57_config() {
  local file="$CONFIG_DIR/mysql/my.cnf"
  [[ -f "$file" && ! -L "$file" ]] || return 1
  # Keep the 5.7 settings effective for rollback. MySQL 8 ignores loose options it removed.
  CONFIG_FILE="$file" save_private_config "$backup_config_file.my.cnf" || return 1
  sed_in_place -E 's/^([[:space:]]*)(query_cache_size|query_cache_limit|innodb_large_prefix)([[:space:]]*=)/\1loose-\2\3/' "$file"
}

function migrate_internal_mysql_root_password() {
  local engine host user root_password container_env candidate previous duplicate
  local container_state port timeout deadline server_ready credential_status seeded_root=0
  local -a root_candidates=()
  engine=$(get_config DB_ENGINE "mysql")
  host=$(get_config DB_HOST)
  [[ "${engine}" == [Mm][Yy][Ss][Qq][Ll] && "${host}" == "mysql" ]] || return 0

  user=$(get_config DB_USER)
  root_password=$(get_config MYSQL_ROOT_PASSWORD)
  # Snapshot this node's old environment before backup can recreate it.
  # Prefer MariaDB's alias, but authenticate every candidate before saving it.
  container_env=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' jms_mysql 2>/dev/null || true)
  for candidate in "${root_password}" \
    "$(printf '%s\n' "${container_env}" | sed -n 's/^MARIADB_ROOT_PASSWORD=//p')" \
    "$(printf '%s\n' "${container_env}" | sed -n 's/^MYSQL_ROOT_PASSWORD=//p')" \
    "$(get_config MARIADB_ROOT_PASSWORD)"; do
    [[ -n "${candidate}" && "${candidate}" != *$'\n'* && "${candidate}" != *$'\r'* ]] || continue
    duplicate=0
    for previous in "${root_candidates[@]}"; do
      [[ "${candidate}" != "${previous}" ]] || duplicate=1
    done
    [[ "${duplicate}" == "1" ]] || root_candidates+=("${candidate}")
  done
  # A legacy built-in root login may have used DB_PASSWORD.
  if [[ "${user}" == [Rr][Oo][Oo][Tt] ]]; then
    candidate=$(get_config DB_PASSWORD)
    if [[ -n "${candidate}" && "${candidate}" != *$'\n'* && "${candidate}" != *$'\r'* ]]; then
      root_candidates+=("${candidate}")
    fi
  fi

  if (( ${#root_candidates[@]} > 0 )); then
    port=$(get_config DB_PORT 3306)
    container_state=$(docker inspect -f '{{.State.Status}}' jms_mysql 2>/dev/null || true)
    case "${container_state}" in
      created|exited) docker start jms_mysql >/dev/null || return 1 ;;
      '')
        # An absent old container has no environment left to preserve. Seed
        # startup from a local root candidate; existing data keeps its users.
        set_config MYSQL_ROOT_PASSWORD "${root_candidates[0]}" || return 1
        seeded_root=1
        db_redis_start db || return 1
        ;;
    esac
    timeout=$(get_config CONTAINER_HEALTH_TIMEOUT 300)
    [[ "${timeout}" =~ ^[0-9]+$ ]] || timeout=300
    deadline=$((SECONDS + timeout))
    while :; do
      server_ready=0
      for candidate in "${root_candidates[@]}"; do
        if verify_internal_mysql_root_password "${candidate}" "${port}"; then
          set_config MYSQL_ROOT_PASSWORD "${candidate}"
          return $?
        else
          credential_status=$?
        fi
        [[ "${credential_status}" != "2" ]] || server_ready=1
      done
      [[ "${server_ready}" == "0" ]] && (( SECONDS < deadline )) || break
      sleep 2
    done
  fi

  if [[ "${seeded_root}" == "1" ]]; then
    set_config MYSQL_ROOT_PASSWORD "${root_password}" || return 1
  fi
  if [[ "${user}" != [Rr][Oo][Oo][Tt] ]]; then
    # Existing application accounts need no administrator for schema upgrades.
    # Keep their credentials and let the business health check validate them.
    if (( ${#root_candidates[@]} > 0 )); then
      log_warn "Built-in MySQL root credential could not be verified; continuing with the existing application account"
    fi
    return 0
  fi
  log_error "Built-in MySQL root authentication failed; recover a valid local root credential before upgrading a legacy root login"
  return 1
}

function migrate_internal_mysql_business_account() {
  local engine host user database root_password business_password business_user
  engine=$(get_config DB_ENGINE "mysql")
  host=$(get_config DB_HOST)
  [[ "${engine}" == [Mm][Yy][Ss][Qq][Ll] && "${host}" == "mysql" ]] || return 0

  user=$(get_config DB_USER)
  [[ "${user}" == [Rr][Oo][Oo][Tt] ]] || return 0

  migrate_internal_mysql_root_password || return 1
  root_password=$(get_config MYSQL_ROOT_PASSWORD)

  database=$(get_config DB_NAME jumpserver)
  [[ "${database}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || {
    log_error "Built-in MySQL database name is not safe for automatic account migration"
    return 1
  }
  docker inspect jms_mysql >/dev/null 2>&1 || {
    log_error "Built-in MySQL container is unavailable for application-account migration"
    return 1
  }
  business_password=$(random_str 32)
  business_user=$(printf '%s\n%s\n' "${root_password}" "${business_password}" | docker exec -i \
    -e JMS_MIGRATE_DB_NAME="${database}" -e JMS_MIGRATE_DB_PORT="$(get_config DB_PORT 3306)" \
    -e JMS_MIGRATE_DB_ALT_USER="jumpserver_$(random_str 12)" jms_mysql bash -ceu '
      IFS= read -r root_password
      IFS= read -r business_password
      [ -n "${root_password}" ] && [ -n "${business_password}" ]
      export MYSQL_PWD="${root_password}"
      mysql_args=(--protocol=tcp --connect-timeout=5 -h 127.0.0.1 -P "${JMS_MIGRATE_DB_PORT}" --batch --skip-column-names)
      quote="$(printf "\\047")"
      # Any same-name account could have broader privileges or a more-specific
      # host match. Leave it intact and create a fresh application identity.
      existing=$(mysql "${mysql_args[@]}" -u root -e "SELECT COUNT(*) FROM mysql.user WHERE User = ${quote}jumpserver${quote};" 2>/dev/null)
      business_user=jumpserver
      if [[ "${existing}" != "0" ]]; then
        business_user="${JMS_MIGRATE_DB_ALT_USER}"
      fi
      escaped_password="${business_password//${quote}/${quote}${quote}}"
      sql="CREATE USER ${quote}${business_user}${quote}@${quote}%${quote} IDENTIFIED BY ${quote}${escaped_password}${quote}; GRANT ALL PRIVILEGES ON \`${JMS_MIGRATE_DB_NAME}\`.* TO ${quote}${business_user}${quote}@${quote}%${quote};"
      printf "%s\n" "${sql}" | mysql "${mysql_args[@]}" -u root >/dev/null 2>&1
      MYSQL_PWD="${business_password}" mysql "${mysql_args[@]}" -u "${business_user}" \
        --database="${JMS_MIGRATE_DB_NAME}" -e "SELECT 1;" >/dev/null 2>&1
      printf "%s\n" "${business_user}"
    ') || {
      log_error "Failed to create the non-privileged built-in MySQL application account"
      return 1
    }
  set_config DB_USER "${business_user}"
  set_config DB_PASSWORD "${business_password}"
  echo_check "Migrated built-in MySQL from the root login to a dedicated JumpServer account"
}

function remove_obsolete_containers() {
  local container existing_containers
  local containers=("jms_guacamole" "jms_lina" "jms_luna" "jms_nginx" "jms_xpack" "jms_lb" "jms_omnidb" "jms_video" "jms_facelive" "jms_panda")

  # XRDP is still supported when explicitly enabled in the enterprise edition.
  if [[ "$(get_config_or_env USE_XPACK)" != "1" || "$(get_config_or_env XRDP_ENABLED)" != "1" ]]; then
    containers+=("jms_xrdp")
  fi
  existing_containers=$(docker ps -a --format '{{.Names}}') || return 1
  for container in "${containers[@]}"; do
    if grep -Fxq "${container}" <<<"${existing_containers}"; then
      if ! docker stop "${container}" >/dev/null || ! docker rm "${container}" >/dev/null; then
        log_error "Failed to remove obsolete container: ${container}"
        return 1
      fi
    fi
  done
}

function upgrade_config() {
  if check_root; then
    check_docker_start
  fi
  if ! docker ps &>/dev/null; then
    log_error "$(gettext 'Docker is not running, please install and start')"
    exit 1
  fi
  remove_obsolete_containers || return 1
  if docker ps -a | grep jms_xpack &>/dev/null; then
    docker volume rm jms_share-volume &>/dev/null
  fi
  if docker image inspect -f '{{.Id}}' jumpserver/mariadb:10.6 &>/dev/null; then
    docker tag jumpserver/mariadb:10.6 mariadb:10.6
  fi
  if docker image inspect -f '{{.Id}}' jumpserver/mysql:8.0 &>/dev/null; then
    docker tag jumpserver/mysql:8.0 mysql:8.0
  fi
  check_and_set_config "CLIENT_MAX_BODY_SIZE" "4096m"
  check_and_set_config "SERVER_HOSTNAME" "${HOSTNAME}"
  check_and_set_config "JUMPSERVER_ENABLE_FONT_SMOOTHING" "true"
  check_and_set_config "KOKO_WEB_PROXY_PORT" "5001"
  check_and_set_config "WEB_PROXY_ALLOWED_HOSTS" "localhost,127.0.0.1"
  migrate_database_expose_config || return 1
  migrate_internal_mysql_business_account || return 1
  check_and_set_config "USE_LB" "1"
  # Core verifies external TLS certificates by default. A gateway migration
  # must not introduce an opt-out. Preserve legacy packages' upgrade behavior.
  if ! gateway_bundled; then
    check_and_set_config "VERIFY_EXTERNAL_SSL" "false"
  fi
  # XPACK
  use_xpack=$(get_config_or_env USE_XPACK)
  if [[ "${use_xpack}" == "1" ]]; then
    check_and_set_config "XRDP_ENABLED" "0"
    if [[ "$(get_config_or_env XRDP_ENABLED)" == "1" ]]; then
      check_and_set_config "XRDP_PORT" "3390"
    fi
    check_and_set_config "MAGNUS_PORT" "5525"
  fi
}

function clean_file() {
  volume_dir=$(get_config VOLUME_DIR)
  if [[ -f "${volume_dir}/core/data/flower" ]]; then
    rm -f "${volume_dir}/core/data/flower"
  fi
  if [[ -f "${volume_dir}/core/data/flower.db" ]]; then
    rm -f "${volume_dir}/core/data/flower.db"
  fi
}

function migrate_coco_to_koko() {
  volume_dir=$(get_config VOLUME_DIR)
  coco_dir="${volume_dir}/coco"
  koko_dir="${volume_dir}/koko"
  if [[ ! -d "${koko_dir}" && -d "${coco_dir}" ]]; then
    mv "${coco_dir}" "${koko_dir}"
    ln -s "${koko_dir}" "${coco_dir}"
  fi
}

function migrate_config_v1_5_to_v2_0() {
  if [[ ! -f ${CONFIG_FILE} ]]; then
    mkdir -p "${CONFIG_DIR}"

    # v1.5 => v2.0
    # 原先配置文件都在自己的目录，以后配置文件统一放在 /opt/jumpserver/config 中
    if [[ -f config.txt ]]; then
      mv config.txt "${CONFIG_FILE}"
      rm -f .env
    fi
  fi
}

function migrate_config_v2_0_to_v3_0() {
  is_running=0
  for app in jms_lb jms_nginx jms_web; do
    if docker ps | grep -q "${app}"; then
      is_running=1
      break
    fi
  done

  if [ "$is_running" -eq 0 ]; then
    # Nothing to do
    return
  fi

  https_port=$(get_config HTTPS_PORT)
  use_https=0

  for app in jms_lb jms_nginx jms_web; do
    if docker ps -a | grep "${app}" &>/dev/null; then
      if [[ -n "${https_port}" ]]; then
        if docker inspect --format='{{.NetworkSettings.Ports}}' "${app}" | grep -w "${https_port}" &>/dev/null; then
          use_https=1
        fi
      fi
    fi
  done

  if [[ "${use_https}" == "0" ]]; then
    if [[ -n "${https_port}" ]]; then
      sed -i "s/^HTTPS_PORT=/# HTTPS_PORT=/g" "${CONFIG_FILE}"
    fi
  fi
}

function migrate_data_folder() {
  local volume_dir legacy_video_dir video_worker_dir
  volume_dir=$(get_config VOLUME_DIR)
  if [[ -d "${volume_dir}/core/logs" ]] && [[ ! -d "${volume_dir}/core/data/logs" ]]; then
    mv "${volume_dir}/core/logs" "${volume_dir}/core/data/logs"
  fi
  legacy_video_dir="${volume_dir}/video"
  video_worker_dir="${volume_dir}/video-worker"
  if [[ -d "${legacy_video_dir}" && ! -e "${video_worker_dir}" ]]; then
    mv "${legacy_video_dir}" "${video_worker_dir}" || return 1
    ln -s "${video_worker_dir}" "${legacy_video_dir}" || return 1
  elif [[ -L "${legacy_video_dir}" && -e "${video_worker_dir}" ]] && \
    [[ "$(readlink -f "${legacy_video_dir}")" == "$(readlink -f "${video_worker_dir}")" ]]; then
    :
  elif [[ -d "${legacy_video_dir}" && -e "${video_worker_dir}" ]]; then
    log_warn "Both ${legacy_video_dir} and ${video_worker_dir} exist; keeping both"
  fi
}

function migrate_config() {
  local component

  prepare_jmsctl || log_warn "Could not update /usr/bin/jmsctl. Use ${PROJECT_DIR}/jmsctl.sh instead."
  migrate_compat_config "KOKO_SSH_PORT" "SSH_PORT" "2222"
  migrate_compat_config "RAZOR_RDP_PORT" "RDP_PORT" "3389"
  # These switches only controlled the old local worker. Preserve KoKo's
  # independent ENABLE_VIDEO_WORKER and VIDEO_WORKER_HOST settings.
  if [[ "$(has_config VIDEO_WORKER_ENABLED)$(has_config VIDEO_ENABLED)$(has_config VIDEO_ENABLE)" != 000 ]]; then
    set_config VIDEO_WORKER_ENABLED 0 || return 1
    remove_config VIDEO_ENABLED || return 1
    remove_config VIDEO_ENABLE || return 1
  fi
  for component in CORE AI KOKO WEB MAGNUS RAZOR XRDP NEC; do
    migrate_compat_config "${component}_ENABLED" "${component}_ENABLE" ""
  done
}

function update_config_if_need() {
  migrate_config_v1_5_to_v2_0
  migrate_config_v2_0_to_v3_0
  migrate_coco_to_koko
  migrate_config || exit 1
  upgrade_config || exit 1
  set_openbao || exit 1
  migrate_data_folder || exit 1
  clean_file
}

function persist_installer_version() {
  local tmp_file line
  local replaced=0

  tmp_file=$(mktemp "${STATIC_ENV}.tmp.XXXXXX") || return 1
  while IFS= read -r line || [[ -n "${line}" ]]; do
    if [[ "${line}" =~ ^[[:space:]]*(export[[:space:]]+)?VERSION= ]]; then
      if [[ "${replaced}" == "0" ]]; then
        printf 'export VERSION=%s\n' "${VERSION}"
        replaced=1
      fi
    else
      printf '%s\n' "${line}"
    fi
  done <"${STATIC_ENV}" >"${tmp_file}"
  if [[ "${replaced}" == "0" ]]; then
    printf 'export VERSION=%s\n' "${VERSION}" >>"${tmp_file}"
  fi
  mv -f "${tmp_file}" "${STATIC_ENV}"
}

function write_upgrade_recovery_state() {
  local state=$1 tmp_file
  [[ -n "${JDMC_UPGRADE_LOG_DIR:-}" ]] || return 0

  tmp_file=$(mktemp "${JDMC_UPGRADE_LOG_DIR}/installer-recovery.XXXXXX") || return 1
  if ! printf '%s\n' "${state}" >"${tmp_file}" || ! sync "${tmp_file}" || \
    ! mv -f "${tmp_file}" "${JDMC_UPGRADE_LOG_DIR}/installer-recovery" || \
    ! sync "${JDMC_UPGRADE_LOG_DIR}"; then
    rm -f "${tmp_file}"
    return 1
  fi
}

function cleanup_failed_upgrade() {
  local status=$? safe_to_restore=1

  if [[ "${status}" != "0" && "${UPGRADE_COMMITTED}" != "1" ]]; then
    fence_internal_postgresql_upgrade || log_error "Could not stop all application containers after the interrupted PostgreSQL migration"
    if [[ "${UPGRADE_CONFIG_CHANGED}" == "1" && \
      "${UPGRADE_DATABASE_MIGRATION_STARTED}" == "0" && \
      -f "${backup_config_file:-}" ]]; then
      if cp "${backup_config_file}" "${CONFIG_FILE}" && gen_safe_config >/dev/null; then
        log_warn "Upgrade failed before database migration; restored ${CONFIG_FILE}"
      else
        safe_to_restore=0
        log_error "Upgrade failed and ${CONFIG_FILE} could not be restored from ${backup_config_file}"
      fi
    elif [[ "${UPGRADE_DATABASE_MIGRATION_STARTED}" == "1" ]]; then
      safe_to_restore=0
      log_warn "Upgrade stopped after database migration began; keep the upgraded configuration and retry the upgrade"
      log_warn "Pre-upgrade configuration backup: ${backup_config_file:-unknown}"
    elif [[ "${UPGRADE_CONFIG_CHANGED}" == "1" ]]; then
      safe_to_restore=0
      log_error "Pre-upgrade configuration backup is missing; manual recovery is required"
    fi
    if [[ "$safe_to_restore" == 1 && "$RELEASE_RESTORE_ARMED" == 1 ]] && ! restore_previous_release; then
      safe_to_restore=0
      log_error "Could not restore the previous release automatically. Inspect $RELEASE_PREVIOUS_DIR before retrying."
    fi
    if [[ "${safe_to_restore}" == "1" ]]; then
      write_upgrade_recovery_state safe_to_restore || log_error "Failed to persist upgrade recovery state"
    else
      write_upgrade_recovery_state recovery_required || log_error "Failed to persist upgrade recovery state"
    fi
  fi

  trap - EXIT
  exit "${status}"
}

function backup_db() {
  local migration_backup confirm="y"

  if [[ "${SKIP_BACKUP_DB:-0}" == "1" ]]; then
    echo "SKIP_BACKUP_DB=${SKIP_BACKUP_DB}, $(gettext 'Skip database backup')"
    return 0
  fi

  migration_backup="$(get_config VOLUME_DIR)/postgresql/data.upgrade18/cluster.sql"
  if postgresql_upgrade_pending && [[ -s "${migration_backup}" ]]; then
    # A retry must not start the temporary Core container while migration is
    # fenced. The atomic full-cluster export still contains the original data.
    log_success "Resuming PostgreSQL migration; retained full-cluster backup: ${migration_backup}"
    return 0
  fi

  if ! bash "${SCRIPT_DIR}/5_db_backup.sh" "${VERSION}"; then
    log_warn 'No successful installer database backup was created.'
    # Require explicit consent before gateway or MySQL major upgrades without a backup.
    if [[ -n "${planned_gateway:-}" || "${mysql57_upgrade:-0}" == 1 ]]; then confirm="n"; fi
    if ! read_from_input confirm "$(gettext 'Failed to backup the database. Continue to upgrade')?" "y/n" "${confirm}" 30 ||
      [[ "${confirm}" != "y" ]]; then
      exit 1
    fi
  fi
  return 0
}

function db_migrations() {
  local role="${ROLE:-master}"
  if [[ "${role,,}" == "standby" ]]; then
     echo "Role is standby, skip database migrations"
     return 
  fi
  if [[ "$RELEASE_RESTORE_ARMED" != 1 ]] && docker ps | grep -E "core|koko"&>/dev/null; then
    confirm="y"
    read_from_input confirm "$(gettext 'Detected that the JumpServer container is running. Do you want to close the container and continue to upgrade')?" "y/n" "${confirm}"
    if [[ "${confirm}" == "y" ]]; then
      echo
      cd "${PROJECT_DIR}" || exit 1
      bash ./jmsctl.sh stop --skip-jdmc || {
        log_error "Failed to stop JumpServer containers before database migration"
        exit 1
      }
      sleep 2s
      echo
    else
      exit 1
    fi
  fi
  if ! perform_db_migrations; then
    log_error "$(gettext 'Failed to change the table structure')!"
    if [[ "${PG18_UPGRADE_ACTIVE:-0}" == 1 ]]; then
      log_error 'PostgreSQL migrated, but application schema migration failed; keep business stopped and retry the same upgrade'
      exit 1
    fi
    confirm="n"
    read_from_input confirm "$(gettext 'Failed to change the table structure. Continue to upgrade')?" "y/n" "${confirm}"
    if [[ "${confirm}" != "y" ]]; then
      exit 1
    fi
  fi
}

# Normalize rc.2 and rc2, and sort stable releases after their prereleases.
function executor_release_key() {
  [[ "$1" =~ [^0-9]0[0-9] ]] && return 1
  [[ "$1" =~ ^(v[0-9]+\.[0-9]+\.[0-9]+)(-(alpha|beta|rc)\.?([0-9]+))?$ ]] || return 1
  printf '%s-%s%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[3]:-stable}" "${BASH_REMATCH[4]:-}"
}

function executor_cleanup_refs() {
  local repo=$1 previous=$2 target=$3 gateway=$4 rows used id tag ref target_id= current candidate
  [[ -n "$previous" && -n "$target" && "$previous" != "$target" ]] || return 0

  # Inspecting one tag can omit other names for the same image.
  rows=$(docker images --no-trunc --format '{{.ID}} {{.Tag}}' "$repo") || return 1
  used=$(docker ps -a --no-trunc --format '{{.Image}}') || return 1
  while read -r id tag; do
    if [[ "$tag" == "$target" ]]; then target_id=$id; break; fi
  done <<<"$rows"
  current=$(executor_release_key "$target") || current=
  while read -r id tag; do
    ref="$repo:$tag"
    if [[ "$tag" == "$previous" ]]; then
      # Keep the complete previous release for gateway recovery.
      [[ -z "$gateway" ]] || continue
    else
      # Only untag older releases sharing the target image. Keep custom tags.
      [[ -n "$current" && -n "$target_id" && "$id" == "$target_id" ]] || continue
      candidate=$(executor_release_key "$tag") || continue
      [[ "$candidate" != "$current" ]] || continue
      printf '%s\n' "$candidate" "$current" | LC_ALL=C sort -V -C || continue
    fi
    if grep -Fxq -e "$ref" -e "docker.io/$ref" -e "index.docker.io/$ref" <<<"$used"; then continue; fi
    printf '%s\n' "$ref"
  done <<<"$rows"
}

function clean_images() {
  local previous_version=$1 to_version=$2 namespace images image old_tag new_tag confirm=y
  local override pinned_tags= jdmc_warning=${3:-} gateway=${4:-} failed=0
  local executor refs=
  local -a old_images=()

  if [[ -z "${to_version}" || -z "${previous_version}" ]]; then
    echo "to_version or current_version is empty, skip clean images"
    return 0
  fi

  if [[ "${previous_version}" == "${to_version}" ]]; then
    echo "current_version is equal to to_version, skip clean images"
    return 0
  fi

  namespace=$(get_image_namespace)
  # Keep all tags of the configured JDMC image, including previous-release tags.
  override=$(get_jdmc_image_override)
  if [[ -n "$override" ]]; then
    pinned_tags=$(docker image inspect --format '{{range .RepoTags}}{{println .}}{{end}}' "$override" 2>/dev/null) || pinned_tags=${override#docker.io/}
  fi
  images=$(docker images --format '{{.Repository}}:{{.Tag}}') || return 1
  executor="$namespace/ansible-executor"
  if [[ "$images" == *"$executor:"* ]]; then
    old_tag=$(VERSION="$previous_version" get_ansible_executor_tag 2>/dev/null) || old_tag=
    new_tag=$(VERSION="$to_version" get_ansible_executor_tag 2>/dev/null) || new_tag=
    refs=$(executor_cleanup_refs "$executor" "$old_tag" "$new_tag" "$gateway") || return 1
  fi
  while IFS= read -r image; do
    [[ "${image%/*}" == "${namespace}" ]] || continue
    if [[ -n "$jdmc_warning" && "$image" == "$namespace/jdmc:$previous_version" ]]; then continue; fi
    [[ $'\n'"${pinned_tags}"$'\n' != *$'\n'"$image"$'\n'* ]] || continue
    if [[ "${image%:*}" == "$executor" ]]; then
      grep -Fxq -- "$image" <<<"$refs" || continue
    elif [[ -n "$gateway" || "${image##*:}" != "${previous_version}" ]]; then
      continue
    fi
    old_images+=("${image}")
  done <<<"${images}"

  if (( ${#old_images[@]} == 0 )); then
    [[ -z "$gateway" ]] || return 0
    log_warn "No images eligible for cleanup in ${namespace} for version ${previous_version}, skipping"
    return 0
  fi
  read_from_input confirm "$(gettext 'Do you need to clean up the old version image')?" "y/n" "${confirm}"
  [[ "${confirm}" == "y" ]] || return 0
  # A tag may have moved or been used by a new container during confirmation.
  if [[ -n "$refs" ]]; then
    refs=$(executor_cleanup_refs "$executor" "$old_tag" "$new_tag" "$gateway") || return 1
  fi
  for image in "${old_images[@]}"; do
    if [[ "${image%:*}" == "$executor" ]]; then
      grep -Fxq -- "$image" <<<"$refs" || continue
      remove_local_image "$image" || failed=1
    else
      remove_local_image "$image" -f || failed=1
    fi
  done
  return "${failed}"
}

function upgrade_docker() {
  if check_root && [[ -f "/usr/local/bin/docker" ]]; then
    if ! /usr/local/bin/docker -v | grep ${DOCKER_VERSION} &>/dev/null; then
      echo -e "$(docker -v) \033[33m-->\033[0m Docker version \033[32m${DOCKER_VERSION}\033[0m"
      confirm="n"
      read_from_input confirm "$(gettext 'Do you need upgrade Docker binaries')?" "y/n" "${confirm}"
      if [[ "${confirm}" == "y" ]]; then
        echo
        local archive="${BASE_DIR}/docker/docker.tar.gz"
        if [[ -f "${archive}" ]]; then
          verify_sha256 "${archive}" "${DOCKER_BIN_SHA256}" || return 1
        else
          prepare_docker_bin || return 1
        fi
        cd "${PROJECT_DIR}" || exit 1
        bash ./jmsctl.sh down --skip-jdmc || return 1
        sleep 2s
        echo
        systemctl stop docker || return 1
        cd "${BASE_DIR}" || exit 1
        copy_docker || return 1
        check_docker_install
        check_docker_start
      fi
    fi
  fi
}

function upgrade_compose() {
  local plugin current_version
  check_root || return 0
  plugin=$(docker info --format '{{range .ClientInfo.Plugins}}{{if eq .Name "compose"}}{{.Path}}{{end}}{{end}}') || plugin=""
  case "${plugin}" in
    "/usr/local/libexec/docker/cli-plugins/docker-compose"|"${DOCKER_CONFIG:-$HOME/.docker}/cli-plugins/docker-compose")
      if [[ -L "${plugin}" ]]; then
        log_warn "Skipping Docker Compose upgrade: managed externally via symlink ${plugin}"
        return 0
      fi ;;
    *)
      log_warn "Skipping Docker Compose upgrade: unmanaged or unknown plugin path (${plugin:-unknown})"
      return 0 ;;
  esac

  current_version=$(docker compose version --short) || return 1
  [[ "${current_version#v}" != "${DOCKER_COMPOSE_VERSION#v}" ]] || return 0
  echo -e "Docker Compose ${current_version} \033[33m-->\033[0m \033[32m${DOCKER_COMPOSE_VERSION}\033[0m"
  local confirm=n
  read_from_input confirm "$(gettext 'Do you need upgrade Docker Compose')?" "y/n" "${confirm}"
  [[ "${confirm}" == "y" ]] || return 0

  check_compose_install "${plugin}" || return 1
  check_docker_compose "${DOCKER_COMPOSE_VERSION}"
}

# A controller deployment may restart JDMC and retire its previous binary.
# Keep both that change and the virtual app files behind the gateway backup.
function prepare_upgrade_components() {
  if [[ "${JUMPGATE_BUNDLED:-0}" == 1 ]] && ! prepare_virtualapp_resources; then
    log_warn 'Virtual app offline resources could not be prepared; existing resources have been kept.'
  fi
  if is_jdmc_enabled; then
    if ! bash "${BASE_DIR}/3_load_images.sh" "${to_version}" jdmc; then
      jdmc_warning="JDMC image unavailable. Load the target JDMC image and retry the upgrade"
    elif ! deploy_jdmc; then
      jdmc_warning="JDMC deployment failed. Inspect the error and retry the upgrade"
    fi
    if [[ -n "$jdmc_warning" ]]; then warn_jdmc_unavailable "$jdmc_warning"; fi
  fi
}

function main() {
  local installer_version_before_upgrade previous_version target_version jdmc_warning=
  local planned_gateway= gateway_before_upgrade= mysql57_upgrade=0
  if can_manage_existing_jdmc; then check_jdmc_ha_transition || exit 1; fi
  check_jdmc_deployment "${target:-}" || exit 1
  trap cleanup_failed_upgrade EXIT
  write_upgrade_recovery_state running || exit 1
  cd "${PROJECT_DIR}" || exit 1

  confirm="y"
  installer_version_before_upgrade=${VERSION}
  to_version="${VERSION}"
  if [[ -n "${target}" ]]; then
    to_version="${target}"
  fi
  # A prerelease identifier belongs to the version, never to the edition.
  if [[ "$VERSION" =~ -(ee|ce)$ && ! "$to_version" =~ -(ee|ce)$ ]]; then
    to_version+="-${VERSION##*-}"
  fi

  if [[ ! "${to_version}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    log_error "Invalid target version: ${to_version}"
    exit 1
  fi

  read_from_input confirm "$(gettext 'Are you sure you want to update the current version to') ${to_version} ?" "y/n" "${confirm}"
  if [[ "${confirm}" != "y" || -z "${to_version}" ]]; then
    exit 3
  fi

  export VERSION="${to_version}"
  echo
  previous_version=$(get_config CURRENT_VERSION)
  verify_upgrade_version "${previous_version}" || exit 1
  echo
  check_compose_install || exit 1

  check_video_worker_destination || exit 1
  if [[ "${JUMPGATE_BUNDLED:-0}" == 1 ]]; then gateway_lock || exit 1; fi
  echo_yellow "\n2. $(gettext 'Backup Configuration File')"
  if ! backup_config; then
    log_error "Failed to back up the configuration file"
    exit 1
  fi
  # The dbctl clients must already be local before the upgrade backup.
  echo_yellow "\n3. $(gettext 'Loading Docker Image')"
  if ! DEFER_VIRTUALAPP_RESOURCES="${JUMPGATE_BUNDLED:-0}" POSTGRESQL_MAJOR_UPGRADE=1 ALLOW_MISSING_DB_IMAGE=1 bash "${BASE_DIR}/3_load_images.sh" "${to_version}" business; then
    log_error "$(gettext 'Failed to load Docker images')"
    exit 1
  fi

  if [[ "${JUMPGATE_BUNDLED:-0}" == 1 ]]; then
    plan_web_gateway upgrade || exit 1
    # Copy and verify the large remote image while the previous release
    # is still running. Do not replace its published manifest yet.
    prepare_video_worker_resource cache || exit 1
  fi
  echo_yellow "\n4. $(gettext 'Backup database')"
  UPGRADE_CONFIG_CHANGED=1
  # Preserve the deployment order for CE and legacy EE.
  if [[ -z "$planned_gateway" ]]; then prepare_upgrade_components; fi
  prepare_mysql57_source || exit 1
  migrate_internal_mysql_root_password || exit 1
  backup_db || exit 1
  if [[ "$mysql57_upgrade" == 1 ]]; then migrate_mysql57_config || exit 1; fi
  if [[ -n "$planned_gateway" ]]; then
    activate_release_gateway "$previous_version" || exit 1
    prepare_upgrade_components
  fi

  echo_yellow "\n5. $(gettext 'Update Configuration File')"
  update_config_if_need
  if [[ -n "$planned_gateway" ]]; then persist_web_gateway || exit 1; fi
  if [[ "$(get_config CELERY_ENABLED)" == 0 || "$(get_config CORE_ENABLED)" == 0 ]]; then
    log_warn "Core and Celery now share CORE_ENABLED. Review this node's role before starting the upgraded deployment."
  fi
  log_warn "Core now runs Celery. CELERY_PRIVILEGED is not inherited. If Ansible Docker isolation is disabled, check local bwrap permissions. Prefer enabling isolation. CORE_PRIVILEGED=true grants host privileges to the entire Core container and requires recreation."
  if is_jdmc_enabled && ! configure_jdmc; then
    export JDMC_CALLBACK_UNAVAILABLE=1
    jdmc_warning="JDMC callback setup failed. After repair, run ./jmsctl.sh restart jdmc, ./jmsctl.sh start core from this installer"
    warn_jdmc_unavailable "$jdmc_warning"
  fi

  echo_yellow "\n6. $(gettext 'Apply database changes')"
  echo "$(gettext 'Changing database schema may take a while, please wait patiently')"
  write_upgrade_recovery_state recovery_required || exit 1
  UPGRADE_DATABASE_MIGRATION_STARTED=1
  retire_merged_services stop || {
    log_error "Failed to stop services merged into Core, KoKo or Razor; retry the upgrade"
    exit 1
  }
  upgrade_internal_postgresql || {
    log_error "PostgreSQL migration did not complete; business remains stopped. Retry the same upgrade."
    exit 1
  }
  # Remove the former image setting only after cutover; an old HA Compose
  # binding may still require it while its database is being migrated.
  remove_config POSTGRESQL_IMAGE || exit 1
  gen_safe_config >/dev/null || exit 1
  db_migrations

  echo_yellow "\n7. $(gettext 'Upgrade Docker')"
  # These helpers may cd into scripts/ to install binaries. Recovery runs
  # Compose with paths relative to the installer root.
  (upgrade_docker) || exit 1
  (upgrade_compose) || exit 1

  # A failed switch must leave the old version and pending PostgreSQL recovery available for retry.
  ensure_current_installer_link || {
    log_error "Failed to update /opt/current/installer"
    exit 1
  }
  persist_installer_version || {
    log_error "Failed to update ${STATIC_ENV}"
    exit 1
  }
  if ! set_current_version; then
    target_version=${VERSION}
    VERSION=${installer_version_before_upgrade}
    persist_installer_version || log_warn "Failed to roll back ${STATIC_ENV}"
    VERSION=${target_version}
    log_error "Failed to update CURRENT_VERSION"
    exit 1
  fi
  complete_internal_postgresql_upgrade || {
    log_error "PostgreSQL migrated, but application recovery is incomplete; retry the same upgrade"
    exit 1
  }
  UPGRADE_COMMITTED=1
  if [[ "${JUMPGATE_BUNDLED:-0}" == 1 ]] && ! prepare_video_worker_resource publish; then
    log_error "Upgrade applied, but Video Worker resource publication failed. Retry the upgrade before distribution."
    exit 1
  fi
  trap - EXIT
  retire_merged_services remove || {
    log_error "Upgrade applied, but standalone container cleanup failed; retry the upgrade"
    exit 1
  }

  echo_yellow "\n8. $(gettext 'Cleanup Image')"
  if [[ -n "$planned_gateway" && "$previous_version" != "$to_version" ]]; then
    log_warn "The previous release ($previous_version) remains installed until you verify the new application stack. Switching Web engines does not roll back a release or database migration."
  fi
  clean_images "${previous_version}" "${to_version}" "$jdmc_warning" "$planned_gateway" || log_warn "Upgrade applied, but cleanup of images for ${previous_version} failed"

  echo_yellow "\n9. $(gettext 'Upgrade successfully. You can now restart the program')"
  echo "cd ${PROJECT_DIR}"
  if [[ -n "$jdmc_warning" ]]; then
    log_warn "$jdmc_warning"
    echo "./jmsctl.sh start --skip-jdmc"
  else
    echo "./jmsctl.sh start"
  fi
  echo -e "\n"
}

if [[ "$0" == "${BASH_SOURCE[0]}" ]]; then
  dbctl_reserve upgrade || exit 1
  main
fi
