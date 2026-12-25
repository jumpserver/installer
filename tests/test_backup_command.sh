#!/usr/bin/env bash
set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test_helper.sh"

root="${TEST_TMP_ROOT}/backup-command"
mkdir -p "$root/scripts/gists" "$root/compose"
cp "$TEST_ROOT/jmsctl.sh" "$root/"
cp "$TEST_ROOT/scripts/gists/conf.sh" "$root/scripts/gists/"
cat >"$root/scripts/utils.sh" <<'SCRIPT'
SCRIPT_DIR="$PROJECT_DIR/scripts"
CONFIG_FILE="$PROJECT_DIR/config.txt"
. "$SCRIPT_DIR/gists/conf.sh"
check_os() { :; }
get_current_jdmc_data_dir() { echo "$PROJECT_DIR/jdmc"; }
can_manage_existing_jdmc() { return 1; }
gateway_bundled() { return 1; }
is_enterprise_edition() { return 1; }
check_jdmc_deployment() { :; }
postgresql_upgrade_start_guard() { return "${GUARD_STATUS:-0}"; }
gen_safe_config() { :; }
gettext() { echo "$1"; }
log_error() { echo "$*" >&2; }
SCRIPT
cat >"$root/scripts/5_db_backup.sh" <<'SCRIPT'
echo "${1:-full}" >>db-events
exit "${DB_STATUS:-0}"
SCRIPT
cd "$root"
printf 'VOLUME_DIR=%s\nCURRENT_VERSION=v4\nSECRET_KEY=test\n' "$root" >config.txt
assert_contains "$(bash jmsctl.sh --help)" '  backup '
if bash jmsctl.sh backup_db 2>/dev/null; then fail 'backup ran without a lock helper'; fi
echo 'dbctl_reserve() { :; }' >>scripts/utils.sh
bash jmsctl.sh backup_db
[[ ! -d db_backup ]] || fail 'backup_db must only back up the database'
if GUARD_STATUS=1 bash jmsctl.sh backup; then fail 'migration guard ignored'; fi
[[ ! -d db_backup ]] || fail 'guard must run before configuration backup'
touch db_backup
if bash jmsctl.sh backup; then fail 'configuration backup failure ignored'; fi
rm db_backup
assert_eq full "$(cat db-events)"
bash jmsctl.sh backup
cmp config.txt db_backup/config-v4-*.conf
file_mode() { python3 -c 'import os, stat, sys; print(format(stat.S_IMODE(os.stat(sys.argv[1]).st_mode), "o"))' "$1"; }
assert_eq 700 "$(file_mode db_backup)"
assert_eq 600 "$(file_mode db_backup/config-v4-*.conf)"
assert_eq $'full\nfull' "$(cat db-events)"
mv db_backup/config-v4-*.conf first.conf
if DB_STATUS=1 bash jmsctl.sh backup; then fail 'database backup failure ignored'; fi
assert_eq $'full\nfull\nfull' "$(cat db-events)"
(
  . "$root/scripts/gists/conf.sh"
  CONFIG_FILE="$root/config.txt"
  cp first.conf duplicate.conf
  echo changed >>"$CONFIG_FILE"
  if save_private_config "$root/duplicate.conf"; then fail 'same-name config snapshot overwritten'; fi
  cmp first.conf duplicate.conf
  ln -s "$root/missing" link.conf
  if save_private_config "$root/link.conf"; then fail 'followed a snapshot symlink'; fi
  [[ ! -e missing && -L link.conf ]] || fail 'changed an existing symlink'
  [[ -z "$(find . -name '.config.*' -print)" ]] || fail 'partial config left on disk'
)
printf 'PASS: config snapshots are owner-only and cannot replace a previous snapshot\n'
printf 'PASS: configuration and database backup command\n'
