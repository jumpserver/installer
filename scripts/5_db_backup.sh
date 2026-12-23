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
  DB_FILE="${BACKUP_DIR}/${DB_NAME}-${CURRENT_VERSION}-$(date +%F_%T).sql"
  if ! docker run --rm \
    --env MYSQL_PWD="${DB_PASSWORD}" \
    -i --network=jms_net \
    "${db_images}" \
    mysqldump --no-tablespaces --skip-add-locks --single-transaction \
    -h"${DB_HOST}" -P"${DB_PORT}" -u"${DB_USER}" "${DB_NAME}" > "${DB_FILE}"; then
    log_error "$(gettext 'Backup failed')!"
    rm -f "${DB_FILE}"
    return 1
  fi
}

function backup_main_db_postgresql() {
  DB_FILE="${BACKUP_DIR}/${DB_NAME}-${CURRENT_VERSION}-$(date +%F_%T).dump"
  if ! docker run --rm \
    --env PGPASSWORD="${DB_PASSWORD}" \
    -i --network=jms_net \
    "${db_images}" \
    pg_dump --format=custom --no-owner \
    -U "${DB_USER}" -h "${DB_HOST}" -p "${DB_PORT}" -d "${DB_NAME}" > "${DB_FILE}"; then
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

# Scope the private umask to the dump. Docker setup and teardown must retain
# their normal permissions, including when called by an upgrade.
function write_backup() (
  local output="$BACKUP_DIR" stage target
  umask 077
  stage=$(mktemp -d "$output/.database.XXXXXXXX") || return 1
  trap 'rm -rf -- "$stage"' EXIT
  BACKUP_DIR=$stage
  backup_main_db || return 1
  target="$output/${DB_FILE##*/}"
  if ! publish_private_backup "$DB_FILE" "$target"; then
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
  # Upgrades pass the target Core version as the second argument.
  if [[ "${1:-full}" != full || $# -gt 2 ]]; then
    log_error "Usage: $0 [full [core-version]]"
    exit 1
  fi
  trap cleanup_db_env EXIT
  VERSION=${2:-${VERSION}} main
fi
