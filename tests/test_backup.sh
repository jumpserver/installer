#!/usr/bin/env bash

set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test_helper.sh"

test_dir="${TEST_TMP_ROOT}/backup"
mkdir -p "${test_dir}"
export JS_CONFIG_DIR="${test_dir}"
cp "${TEST_ROOT}/config-example.txt" "${test_dir}/config.txt"

. "${TEST_ROOT}/scripts/5_db_backup.sh"

DB_HOST=db
DB_PORT=3306
DB_USER=user
DB_PASSWORD=password
DB_NAME=jumpserver
db_images=mysql:test
docker() { return 1; }

backup_file="${test_dir}/audit.sql.gz"
if backup_audits_mysql "${backup_file}"; then
  fail 'audit backup must fail when mysqldump fails'
fi

printf 'PASS: audit backup propagates mysqldump failures\n'

file_mode() { python3 -c 'import os, stat, sys; print(format(stat.S_IMODE(os.stat(sys.argv[1]).st_mode), "o"))' "$1"; }
umask 000
VOLUME_DIR="$test_dir/volume with spaces"
BACKUP_DIR="$VOLUME_DIR/db_backup"
CURRENT_VERSION=v5-test
ensure_backup_dir
assert_eq 700 "$(file_mode "$BACKUP_DIR")"
docker() { printf 'fixture-database\n'; }
for engine in postgresql mysql; do
  DB_ENGINE=$engine
  for mode in full no_audit audit; do
    MODE=$mode
    DB_NAME="fixture-${engine}-${mode}"
    write_backup >/dev/null
    outputs=("$BACKUP_DIR/$DB_NAME"*.gz)
    assert_eq 1 "${#outputs[@]}"
    assert_eq 600 "$(file_mode "${outputs[0]}")"
    assert_contains "$(gzip -dc "${outputs[0]}")" 'fixture-database'
    [[ -z "$(find "$BACKUP_DIR" -name '.database.*' -print)" ]] || fail 'staging directory retained'
  done
done
assert_eq 0000 "$(umask)"
printf 'PASS: full, filtered and audit exports are private for both database engines\n'

chmod 755 "$BACKUP_DIR"
ensure_backup_dir
assert_eq 755 "$(file_mode "$BACKUP_DIR")"
date() { printf 'fixed'; }
DB_NAME=fixture
DB_ENGINE=postgresql
MODE=full
destination="$BACKUP_DIR/$DB_NAME-$CURRENT_VERSION-fixed.dump.gz"
ln -s "$test_dir/never-created" "$destination"
if write_backup >/dev/null 2>&1; then fail 'followed a symbolic link in the backup directory'; fi
[[ -L "$destination" && ! -e "$test_dir/never-created" ]] || fail 'changed a symbolic link'
rm "$destination"
write_backup >/dev/null
assert_eq 600 "$(file_mode "$destination")"
docker() { printf 'replacement\n'; }
if write_backup >/dev/null 2>&1; then fail 'overwrote an existing backup'; fi
assert_eq fixture-database "$(gzip -dc "$destination")"
printf 'PASS: existing backup directories retain their permissions and same-second runs keep the first dump\n'

DB_NAME=empty
docker() { :; }
if write_backup >/dev/null 2>&1; then fail 'empty dump accepted after gzip'; fi
docker() { printf 'partial\n'; return 1; }
if write_backup >/dev/null 2>&1; then fail 'partial dump accepted'; fi
[[ -z "$(find "$BACKUP_DIR" \( -name 'empty*' -o -name '.database.*' \) -print)" ]] || fail 'incomplete dump left on disk'
printf 'PASS: empty and failed dumps never become upgrade backups\n'
