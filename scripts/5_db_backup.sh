#!/usr/bin/env bash
set -o pipefail

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd -P)"
. "${BASE_DIR}/utils.sh"

VOLUME_DIR=$(get_config VOLUME_DIR)
BACKUP_DIR="${VOLUME_DIR}/db_backup"
DBCTL_STARTED=()

ensure_backup_dir() {
  [[ "$VOLUME_DIR" == /* && ! -L "$BACKUP_DIR" ]] || return 1
  mkdir -p -m 700 "$BACKUP_DIR"
}

write_backup() {
  local path
  path=$(dbctl backup --config "$CONFIG_FILE" --output-dir "$BACKUP_DIR" --quiet) || return 1
  [[ "$path" == /* && "$path" != *$'\n'* && "$path" != *$'\r'* &&
     "${path%/*}" -ef "$BACKUP_DIR" && -f "$path" && -s "$path" && ! -L "$path" ]] || {
    log_error "dbctl did not return a valid backup file"
    return 1
  }
  log_success "$(gettext 'Backup succeeded! The backup file has been saved to'): $path"
}

main() {
  dbctl_reserve backup_db || return 1
  ensure_backup_dir || return 1
  echo "$(gettext 'Backing up')..."
  dbctl_prepare || return 1
  write_backup || return 1
}

if [[ "$0" == "${BASH_SOURCE[0]}" ]]; then
  [[ $# -le 1 ]] || { log_error "Usage: $0 [core-version]"; exit 1; }
  # Direct calls use the same deployment and handoff checks as jmsctl.
  if [[ -z "${DBCTL_LOCK_FD:-}" ]]; then
    exec bash "$PROJECT_DIR/jmsctl.sh" backup_db
  fi
  trap 'dbctl_release_dependencies || log_warn "Failed to stop the temporary database container" >&2' EXIT
  VERSION=${1:-${VERSION}} main
fi
