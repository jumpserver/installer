#!/usr/bin/env bash
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test_helper.sh"
work="$TEST_TMP_ROOT/adapters"
mkdir -p "$work"
export JS_CONFIG_DIR="$work"
. "$TEST_ROOT/scripts/utils.sh"

printf 'DB_HOST=old\nDB_HOST=mysql\r\nREDIS_HOST=redis\r\nDB_PASSWORD= a=b# \r\n' >"$CONFIG_FILE"
assert_eq mysql "$(get_config DB_HOST)"
assert_eq redis "$(get_config REDIS_HOST)"
assert_eq ' a=b# ' "$(get_config DB_PASSWORD)"

python=$(command -v python3 || get_python)
"$python" -ESB "$TEST_ROOT/tests/test_dbctl.py"

assert_eq 3306 "$(dbctl values port mysql)"
assert_eq 5432 "$(dbctl values port postgresql)"
if dbctl values port ../mysql; then fail 'ignored invalid engine'; fi
export PATH="$work:$PATH" DB_USE_SSL=0 DB_NAME=db DB_PORT=3306 DB_HOST=db.example DB_USER=app
printf '%s' 'secret' >"$work/password"
# Execute each real adapter with stub client tools and a private password path.
for product in mysql mariadb postgresql; do
  sed "s|/run/dbctl|$work|g" "$TEST_ROOT/adapters/$product/adapter.sh" >"$work/$product.sh"
  sh -n "$work/$product.sh"
done
for cmd in mysql mariadb psql mysqldump mariadb-dump pg_dump pg_restore; do
  cat >"$work/$cmd" <<'EOF'
#!/bin/sh
cmd=${0##*/}
case "$cmd" in
  mysql|mariadb) printf '{"product":"%s"}\nSsl_cipher\t\n' "$cmd" ;;
  psql) echo '16|{"product":"postgresql"}' ;;
  *)
    echo "$cmd" >>"$calls"
    if [ "$1" = --version ]; then echo "$tool"; else echo "$*"; fi ;;
esac
EOF
  chmod +x "$work/$cmd"
done

export calls="$work/calls"
for product in mysql mariadb postgresql; do
  assert_contains "$(sh "$work/$product.sh" check)" "\"product\":\"$product\""
done
for action in verify restore; do
  DBCTL_ACTION=$action DBCTL_FORMAT=postgres_sql sh "$work/postgresql.sh" check >/dev/null
done
[[ ! -s "$calls" ]] || fail 'connection or SQL restore checked a dump tool'

mysql57_backup() {
  DBCTL_TARGET_VERSION=5.7.44 DBCTL_FORMAT=mysql_sql tool="$1" sh "$work/mysql.sh" backup
}
assert_contains "$(mysql57_backup 'mysqldump  Ver 8.0.46 for Linux')" --column-statistics=0
[[ "$(mysql57_backup 'mysqldump  Ver 10.13 Distrib 5.7.44')" != *--column-statistics* ]] || fail 'unexpected 8.x option'

for action in backup verify restore; do
  expected=pg_restore
  [[ "$action" != backup ]] || expected=pg_dump
  : >"$calls"
  if DBCTL_ACTION=$action DBCTL_FORMAT=postgres_custom tool="$expected (PostgreSQL) 18.7" \
    sh "$work/postgresql.sh" check 2>"$work/error"; then fail "accepted PG18 tool for $action on PG16"; fi
  assert_eq client_version "$(cat "$work/error")"
  assert_eq "$expected" "$(cat "$calls")"
  DBCTL_ACTION=$action DBCTL_FORMAT=postgres_custom tool="$expected (PostgreSQL) 16.15" \
    sh "$work/postgresql.sh" check >/dev/null
done
if printf '%s\n' '-- PostgreSQL database dump' '-- Dumped from database version 16.15' '-- Dumped by pg_dump version 18.7' |
  DBCTL_TARGET_VERSION=16.15 DBCTL_FORMAT=postgres_sql sh "$work/postgresql.sh" verify 2>"$work/error"; then
  fail 'newer PostgreSQL dump producer accepted'
fi
assert_eq version "$(cat "$work/error")"
printf 'PGDMP' | DBCTL_TARGET_VERSION=16.15 DBCTL_FORMAT=postgres_custom sh "$work/postgresql.sh" verify
if DBCTL_FORMAT=postgres_custom sh "$work/postgresql.sh" restore 2>"$work/error"; then
  fail 'PostgreSQL schema reset was not authorized'
fi
assert_eq reset_required "$(cat "$work/error")"
printf 'PASS: adapter metadata, client compatibility and explicit PostgreSQL reset\n'
