#!/usr/bin/env bash
#
set -o pipefail

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"

. "${BASE_DIR}/utils.sh"

VOLUME_DIR=$(get_config VOLUME_DIR)
BACKUP_DIR="${VOLUME_DIR}/db_backup"
CURRENT_VERSION=$(get_config CURRENT_VERSION)

DB_ENGINE=$(get_config DB_ENGINE "mysql")
DB_HOST=$(get_config DB_HOST)
DB_PORT=$(get_config DB_PORT)
DB_USER=$(get_config DB_USER)
DB_PASSWORD=$(get_config DB_PASSWORD)
DB_NAME=$(get_config DB_NAME)

AUDITS_TABLES=(
  audits_activitylog
  audits_ftplog
  audits_integrationapplicationlog
  audits_operatelog
  audits_passwordchangelog
  audits_userloginlog
  terminal_session
  terminal_command
)

SHARED_BACKUP_TABLES=(
  users_user
  terminal
)

MODE=${1:-full}
case "${MODE}" in
  full|audit|no_audit) ;;
  *) log_error "Usage: $0 [full|audit|no_audit] [core-version]"; exit 1 ;;
esac

function ensure_backup_dir() {
  [[ -n "$VOLUME_DIR" && "$DB_NAME" != */* && "$CURRENT_VERSION" != */* ]] || return 1
  mkdir -p -m 700 "$BACKUP_DIR"
}

function prepare_db_env() {
  db_images=$(get_db_images)

  if ! docker ps | grep -w "jms_core" &>/dev/null; then
    create_db_ops_env || return 1
    started_db_env=1
  fi

  case "${DB_HOST}" in
    mysql|postgresql)
      wait_container_healthy "jms_${DB_HOST}" || return 1
      ;;
  esac
}

function cleanup_db_env() {
  if [[ "${started_db_env:-0}" -eq 1 ]]; then
    down_db_ops_env
    started_db_env=0
  fi
}

function backup_main_db_mysql() {
  local table
  local backup_type=""
  local excluded_tables=()
  if [[ "${MODE}" == "no_audit" ]]; then
    backup_type="-no_audit"
    excluded_tables=("${AUDITS_TABLES[@]}")
  fi

  DB_FILE="${BACKUP_DIR}/${DB_NAME}${backup_type}-${CURRENT_VERSION}-$(date +%F_%T).sql"
  local dump_cmd=(
    mysqldump
    --no-tablespaces
    --skip-add-locks
    --single-transaction
    -h"${DB_HOST}"
    -P"${DB_PORT}"
    -u"${DB_USER}"
  )
  if [[ ${#excluded_tables[@]} -gt 0 ]]; then
    for table in "${excluded_tables[@]}"; do
      dump_cmd+=("--ignore-table=${DB_NAME}.${table}")
    done
  fi
  dump_cmd+=("${DB_NAME}")

  if ! docker run --rm \
    --env MYSQL_PWD="${DB_PASSWORD}" \
    -i --network=jms_net \
    "${db_images}" \
    "${dump_cmd[@]}" > "${DB_FILE}"; then
    log_error "$(gettext 'Backup failed')!"
    rm -f "${DB_FILE}"
    return 1
  fi

  if [[ ${#excluded_tables[@]} -gt 0 ]]; then
    local schema_cmd=(
      mysqldump
      --no-tablespaces
      --skip-lock-tables
      --no-data
      -h"${DB_HOST}"
      -P"${DB_PORT}"
      -u"${DB_USER}"
      "${DB_NAME}"
      "${excluded_tables[@]}"
    )
    if ! docker run --rm \
      --env MYSQL_PWD="${DB_PASSWORD}" \
      -i --network=jms_net \
      "${db_images}" \
      "${schema_cmd[@]}" >> "${DB_FILE}"; then
      log_error "$(gettext 'Backup failed')!"
      rm -f "${DB_FILE}"
      return 1
    fi
  fi
}

function backup_main_db_postgresql() {
  local table
  local backup_type=""
  local excluded_tables=()
  if [[ "${MODE}" == "no_audit" ]]; then
    backup_type="-no_audit"
    excluded_tables=("${AUDITS_TABLES[@]}")
  fi

  DB_FILE="${BACKUP_DIR}/${DB_NAME}${backup_type}-${CURRENT_VERSION}-$(date +%F_%T).dump"
  local dump_cmd=(
    pg_dump
    --format=custom
    --no-owner
    -U "${DB_USER}"
    -h "${DB_HOST}"
    -p "${DB_PORT}"
    -d "${DB_NAME}"
  )
  if [[ ${#excluded_tables[@]} -gt 0 ]]; then
    for table in "${excluded_tables[@]}"; do
      dump_cmd+=("--exclude-table-data=${table}")
    done
  fi

  if ! docker run --rm \
    --env PGPASSWORD="${DB_PASSWORD}" \
    -i --network=jms_net \
    "${db_images}" \
    "${dump_cmd[@]}" > "${DB_FILE}"; then
    log_error "$(gettext 'Backup failed')!"
    rm -f "${DB_FILE}"
    return 1
  fi
}

function backup_main_db() {
  case "${DB_ENGINE}" in
    mysql)
      backup_main_db_mysql || return 1
      ;;
    postgresql)
      backup_main_db_postgresql || return 1
      ;;
    *)
      log_error "$(gettext 'Invalid DB Engine selection')!"
      return 1
      ;;
  esac

  # A gzip header alone would make a failed, zero-byte dump look valid.
  if [[ ! -s "$DB_FILE" ]]; then
    log_error "$(gettext 'Backup file is empty')!"
    return 1
  fi
  if command -v gzip &>/dev/null; then
    if gzip -f "${DB_FILE}"; then
      DB_FILE="${DB_FILE}.gz"
    else
      log_warn "$(gettext 'Backup succeeded, but compression failed')!"
    fi
  fi

  return 0
}

function backup_audits_mysql() {
  local backup_file=$1
  local dump_cmd=(
    mysqldump
    --no-tablespaces
    -h"${DB_HOST}"
    -P"${DB_PORT}"
    -u"${DB_USER}"
    --single-transaction
    --no-create-info
    --skip-triggers
    --insert-ignore
  )

  if [[ "${db_images}" != *mariadb* ]]; then
    dump_cmd+=(--set-gtid-purged=OFF)
  fi
  dump_cmd+=(
    "${DB_NAME}"
    "${AUDITS_TABLES[@]}"
    "${SHARED_BACKUP_TABLES[@]}"
  )

  if ! docker run --rm \
      -e MYSQL_PWD="${DB_PASSWORD}" \
      -i --network=jms_net \
      "${db_images}" \
      "${dump_cmd[@]}" | gzip >"${backup_file}"; then
    return 1
  fi
}

function backup_audits_postgresql() {
  local backup_file=$1
  local sql_file=${backup_file%.gz}

  local table_args=()
  local table
  for table in "${AUDITS_TABLES[@]}"; do
    table_args+=("-t" "${table}")
  done
  for table in "${SHARED_BACKUP_TABLES[@]}"; do
    table_args+=("-t" "${table}")
  done

  docker run --rm \
    -e PGPASSWORD="${DB_PASSWORD}" \
    -i --network=jms_net \
    "${db_images}" \
    pg_dump \
      -h "${DB_HOST}" \
      -p "${DB_PORT}" \
      -U "${DB_USER}" \
      -d "${DB_NAME}" \
      --data-only \
      --inserts \
      --on-conflict-do-nothing \
      "${table_args[@]}" > "${sql_file}" || return 1

  gzip -f "${sql_file}" || return 1
}

function backup_audits() {
  AUDIT_FILE="${BACKUP_DIR}/${DB_NAME}-audit-${CURRENT_VERSION}-$(date +%F_%H%M%S).sql.gz"

  case "${DB_ENGINE}" in
    mysql)
      if ! backup_audits_mysql "${AUDIT_FILE}"; then
        rm -f "${AUDIT_FILE}"
        log_error "$(gettext 'Backup failed')!"
        return 1
      fi
      ;;
    postgresql)
      if ! backup_audits_postgresql "${AUDIT_FILE}"; then
        rm -f "${AUDIT_FILE}"
        rm -f "${AUDIT_FILE%.gz}"
        log_error "$(gettext 'Backup failed')!"
        return 1
      fi
      ;;
    *)
      log_error "$(gettext 'Invalid DB Engine selection')!"
      return 1
      ;;
  esac

  if [[ ! -s "${AUDIT_FILE}" ]]; then
    log_error "$(gettext 'Backup file is empty')!"
    rm -f "${AUDIT_FILE}"
    return 1
  fi

  return 0
}

# Scope the private umask to the dump. Docker setup and teardown must retain
# their normal permissions, including when called by an upgrade.
function write_backup() (
  local output="$BACKUP_DIR" stage file target
  umask 077
  stage=$(mktemp -d "$output/.database.XXXXXXXX") || return 1
  trap 'rm -rf -- "$stage"' EXIT
  BACKUP_DIR=$stage
  case "$MODE" in
    full|no_audit)
      backup_main_db || return 1
      file=$DB_FILE
      ;;
    audit)
      backup_audits || return 1
      file=$AUDIT_FILE
      ;;
    *) return 1 ;;
  esac
  target="$output/${file##*/}"
  if ! publish_private_backup "$file" "$target"; then
    log_error "$(gettext 'Backup failed')! $target"
    return 1
  fi
  log_success "$(gettext 'Backup succeeded! The backup file has been saved to'): ${target}"
)

function main() {
  started_db_env=0
  ensure_backup_dir || { log_error "$(gettext 'Backup failed')!"; exit 1; }

  echo "$(gettext 'Backing up')..."
  if ! prepare_db_env; then
    cleanup_db_env
    log_error "$(gettext 'Backup failed')!"
    exit 1
  fi

  if ! write_backup; then
    cleanup_db_env
    exit 1
  fi
  cleanup_db_env
}

if [[ "$0" == "${BASH_SOURCE[0]}" ]]; then
  trap cleanup_db_env EXIT
  VERSION=${2:-${VERSION}} main
fi
