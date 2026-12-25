#!/bin/sh
set -eu
umask 077
fail() { printf '%s\n' "$1" >&2; exit 1; }

check_tool() {
  v=$("$1" --version 2>/dev/null) || fail client_version
  case "$v" in
    "$1 (PostgreSQL) "*) v=${v#*PostgreSQL) } ;;
    *) fail client_version ;;
  esac
  [ "${v%%.*}" = "${2%%.*}" ] || fail client_version
}

case "${1:-}" in
  verify)
    dst=${DBCTL_TARGET_VERSION:-}
    case "$DBCTL_FORMAT" in
      postgres_custom) exec cat >/dev/null ;;
      postgres_sql) ;;
      *) fail format ;;
    esac
    # A newer pg_dump can emit settings unsupported by the source server.
    for major in $(sed -En 's/^-- Dumped (from database|by pg_dump) version ([0-9]+).*/\2/p'); do
      [ "$major" -le "${dst%%.*}" ] || fail version
    done
    exit 0 ;;
  check|backup|restore) ;;
  *) fail unsupported ;;
esac

work=$(mktemp -d)
trap 'rm -f "$work/pgpass" "$work/ok"; rmdir "$work"' EXIT
export PGPASSFILE="$work/pgpass" PGCONNECT_TIMEOUT=10
export PGHOST="$DB_HOST" PGPORT="$DB_PORT" PGUSER="$DB_USER" PGDATABASE="$DB_NAME"
{
  printf '*:*:*:*:'
  sed 's/[\\:]/\\&/g' /run/dbctl/password
  printf '\n'
} >"$PGPASSFILE"
case "$DB_USE_SSL" in
  0) export PGSSLMODE=disable ;;
  1) export PGSSLMODE=require
     if [ -f /run/dbctl/ca.pem ]; then
       export PGSSLMODE=verify-ca PGSSLROOTCERT=/run/dbctl/ca.pem
     fi ;;
  *) fail config ;;
esac

case "$1" in
  check)
    row=$(psql -X -w -At -v ON_ERROR_STOP=1 -c "SELECT split_part(ver,'.',1), json_build_object(
      'product','postgresql','version',ver,'database',current_database(),
      'instance_id',concat_ws('/',inet_server_addr(),inet_server_port(),
        (SELECT oid FROM pg_database WHERE datname=current_database()),
        extract(epoch FROM pg_postmaster_start_time())),
      'tls',coalesce((SELECT ssl FROM pg_stat_ssl WHERE pid=pg_backend_pid()),false))
      FROM (SELECT split_part(current_setting('server_version'),' ',1) ver) s
      WHERE version() LIKE 'PostgreSQL %'" 2>/dev/null) || fail connect
    [ -n "$row" ] || fail product
    case "${DBCTL_ACTION:-check}:${DBCTL_FORMAT:-}" in
      backup:*) check_tool pg_dump "${row%%|*}" ;;
      verify:postgres_custom|restore:postgres_custom) check_tool pg_restore "${row%%|*}" ;;
    esac
    printf '%s\n' "${row#*|}" ;;
  backup)
    [ "$DBCTL_FORMAT" = postgres_custom ] || fail format
    pg_dump -w -Fc --no-owner 2>/dev/null || fail backup ;;
  restore)
    case "$DBCTL_FORMAT" in
      postgres_custom)
        [ "${DBCTL_RESET_PUBLIC:-0}" = 1 ] || fail reset_required
        # One session owns the reset and import. On decoder failure EOF must
        # roll back, so only the successful producer emits COMMIT.
        (pg_restore --no-owner --exit-on-error --file=- 2>/dev/null &&
          printf '\nCOMMIT;\n' && : >"$work/ok") |
          psql -X -q -w -v ON_ERROR_STOP=1 \
            -c 'SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname=current_database() AND pid<>pg_backend_pid()' \
            -c 'BEGIN; DROP SCHEMA IF EXISTS public CASCADE; CREATE SCHEMA public' \
            -f - >/dev/null 2>/dev/null || fail restore
        [ -f "$work/ok" ] || fail restore ;;
      postgres_sql)
        psql -X -q -w -1 -v ON_ERROR_STOP=1 -f - >/dev/null 2>/dev/null || fail restore ;;
      *) fail format ;;
    esac ;;
esac
