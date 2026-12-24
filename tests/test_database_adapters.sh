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
for cmd in mysql mariadb psql mysqldump mariadb-dump pg_dump; do
  cat >"$work/$cmd" <<'EOF'
#!/bin/sh
case "${0##*/}" in
  mysql|mariadb) printf '%s\t%s\t{"product":"%s"}\n' "$product" "$major" "$product" ;;
  psql) printf '%s|{"product":"postgresql"}\n' "$major" ;;
  *) echo "$tool" ;;
esac
EOF
  chmod +x "$work/$cmd"
done

check_tool() {
  local product=$1 major=$2 tool=$3 expected=$4 actual
  export product major tool
  if actual=$(sh "$work/$product.sh" check 2>&1); then
    assert_eq ok "$expected" "$tool"
    assert_contains "$actual" "\"product\":\"$product\""
  else
    assert_eq "$expected" "$actual" "$tool"
  fi
}
check_tool mysql 5 'mysqldump  Ver 10.13 Distrib 5.7.44, for Linux' ok
check_tool mysql 5 'mysqldump  Ver 8.0.46 for Linux' ok
check_tool mysql 8 'mysqldump  Ver 10.13 Distrib 5.7.44, for Linux' client_version
check_tool mysql 8 'mysqldump  Ver 10.19 Distrib 10.6.23-MariaDB' client_version
check_tool mariadb 10 'mariadb-dump  Ver 10.19 Distrib 10.6.23-MariaDB' ok
check_tool mariadb 11 'mariadb-dump  Ver 10.19 Distrib 10.6.23-MariaDB' client_version
check_tool postgresql 18 'pg_dump (PostgreSQL) 16.15' client_version
check_tool postgresql 16 'pg_dump (PostgreSQL) 18.7' client_version
check_tool postgresql 16 'pg_dump (PostgreSQL) 16.15' ok
if printf '%s\n' '-- PostgreSQL database dump' '-- Dumped from database version 16.15' '-- Dumped by pg_dump version 18.7' |
  DBCTL_TARGET_VERSION=16.15 DBCTL_FORMAT=postgres_sql sh "$work/postgresql.sh" verify 2>"$work/error"; then
  fail 'newer PostgreSQL dump producer accepted'
fi
assert_eq version "$(cat "$work/error")"
cat >"$work/pg_restore" <<'EOF'
#!/bin/sh
[ "$1" = --version ] || exit 1
echo 'pg_restore (PostgreSQL) 16.15'
EOF
chmod +x "$work/pg_restore"
printf 'PGDMP' | DBCTL_TARGET_VERSION=16.15 DBCTL_FORMAT=postgres_custom sh "$work/postgresql.sh" verify
if DBCTL_FORMAT=postgres_custom sh "$work/postgresql.sh" restore 2>"$work/error"; then
  fail 'PostgreSQL schema reset was not authorized'
fi
assert_eq reset_required "$(cat "$work/error")"
printf 'PASS: adapter metadata, client compatibility and explicit PostgreSQL reset\n'
