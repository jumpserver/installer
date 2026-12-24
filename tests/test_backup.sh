#!/usr/bin/env bash
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test_helper.sh"

test_dir="$TEST_TMP_ROOT/backup"
mkdir -p "$test_dir"
export JS_CONFIG_DIR="$test_dir"
cp "$TEST_ROOT/config-example.txt" "$test_dir/config.txt"
. "$TEST_ROOT/scripts/5_db_backup.sh"

# dbctl publishes the dump and owns collision/partial-file handling. The wrapper
# must not change directory permissions or print a path for failed exports.
dbctl() {
  [[ "$*" == "backup --config $CONFIG_FILE --output-dir $BACKUP_DIR --quiet" ]] || return 1
  printf '%s\n' "$fake_path"
  return "$fake_status"
}
gettext() { printf '%s\n' "$1"; }
log_success() { printf '%s\n' "$*"; }
umask 000
VOLUME_DIR="$test_dir/volume with spaces"
BACKUP_DIR="$VOLUME_DIR/db_backup"
ensure_backup_dir
assert_eq 700 "$(stat -c %a "$BACKUP_DIR")"
for ext in sql dump sql.gz dump.gz dbctl; do
  fake_path="$BACKUP_DIR/db-v4-2026-01-01_00-00-00.$ext"
  fake_status=1
  printf 'available dump\n' >"$fake_path"
  if write_backup >"$test_dir/out"; then fail 'ignored failed CLI'; fi
  [[ ! -s "$test_dir/out" ]] || fail 'emitted success for failed export'
  fake_status=0
  assert_eq "Backup succeeded! The backup file has been saved to: $fake_path" "$(write_backup)"
done
BACKUP_DIR="$VOLUME_DIR//db_backup" write_backup >"$test_dir/out"
assert_contains "$(cat "$test_dir/out")" "$fake_path"
assert_eq 0000 "$(umask)"
chmod 755 "$BACKUP_DIR"
ensure_backup_dir
assert_eq 755 "$(stat -c %a "$BACKUP_DIR")"
for fake_path in "$CONFIG_FILE" "$BACKUP_DIR/link" "$BACKUP_DIR/empty" "$BACKUP_DIR/not-found" $'foo\nbar'; do
  case "$fake_path" in
    */link) ln -s "$CONFIG_FILE" "$fake_path" ;;
    */empty) : >"$fake_path" ;;
  esac
  if write_backup >/dev/null 2>&1; then fail "accepted invalid result $fake_path"; fi
done
printf 'PASS: dbctl exit, publication and legacy path contract\n'
