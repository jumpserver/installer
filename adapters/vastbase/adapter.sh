#!/bin/sh
set -eu
umask 077
fail() { printf '%s\n' "$1" >&2; exit 1; }

case "${1:-}" in
  verify)
    [ "$DBCTL_FORMAT" = vastbase_sql ] || fail format
    src=$DBCTL_SOURCE_VERSION
    dst=$DBCTL_TARGET_VERSION
    [ "${src%%.*}" -le "${dst%%.*}" ] || fail version
    awk '
      NR == 2 && $0 == "-- database dump" { header = 1 }
      /^\\(c|connect)[[:space:]]/ { switchdb = 1 }
      $0 == "-- database dump complete" { complete = 1 }
      END { exit !(header && complete && !switchdb) }
    ' || fail format
    exit 0 ;;
  check|backup|restore) ;;
  *) fail unsupported ;;
esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# The G100 image ships the tools inside the installer archive.
if ! command -v vsql >/dev/null; then
  cd "$work"
  tar -xzOf /opt/pkg/*.tar.gz --wildcards '*.tar.bz2' 2>/dev/null |
    tar -xjf - --no-same-owner ./bin/vsql ./bin/vb_dump ./lib 2>/dev/null || fail client_version
  export GAUSSHOME="$work" PATH="$work/bin:$PATH" LD_LIBRARY_PATH="$work/lib"
fi

export LC_ALL=C PGHOST="$DB_HOST" PGPORT="$DB_PORT" PGUSER="$DB_USER" PGDATABASE="$DB_NAME"
export PGCONNECT_TIMEOUT=10 PGSERVICE=dbctl PGSERVICEFILE="$work/service"
{
  printf '[dbctl]\npassword='
  cat /run/dbctl/password
  printf '\n'
} >"$PGSERVICEFILE"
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
    # In PG compatibility mode version() reports PostgreSQL. Inspect the same session for TLS.
    row=$(vsql -X -qAt -v ON_ERROR_STOP=1 2>"$work/error" <<'SQL'
\conninfo
SELECT json_build_object('product','vastbase','database',current_database(),
  'version',concat_ws('.',split_part(get_major_version(),' ',3),substring(vb_version() from 'patch:([0-9]+)')),
  'instance_id',concat_ws('/',system_identifier,oid))
FROM pg_control_system(), pg_database
WHERE datname=current_database() AND get_major_version() LIKE 'Vastbase G100 %';
SQL
    ) || {
      grep -qiE 'ssl|certificate' "$work/error" && fail tls
      fail connect
    }
    printf '%s\n' "$row" | awk '
      /^SSL connection / { tls = "true" }
      /^Non-SSL connection / { tls = "false" }
      /^\{/ && tls { print "{\"tls\":" tls "," substr($0, 2); ok = 1 }
      END { exit !ok }
    ' || fail product ;;
  backup)
    # Non-admin vb_dump silently skips other owners' tables. Check public
    # and user-created schemas (G100 namespace OIDs start at 16384).
    allowed=$(vsql -X -qAt -c "
      SELECT rolsuper OR rolsystemadmin OR NOT EXISTS (
        SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
        WHERE (n.nspname='public' OR n.oid>=16384) AND c.relkind='r'
          AND c.relpersistence<>'t' AND c.relowner<>r.oid)
      FROM pg_roles r WHERE rolname=current_user" 2>/dev/null) || fail backup
    printf '%s\n' "$allowed" | grep -qx t || fail auth
    # vb_dump writes progress to stdout even for plain SQL.
    vb_dump -w -Fp -c -O -f /dev/fd/3 3>&1 >/dev/null 2>&1 || fail backup ;;
  restore)
    # vsql -f does not reliably consume pipes. Read stdin in one transaction.
    (printf 'BEGIN;\n'; cat && printf '\nCOMMIT;\n') |
      vsql -X -q -v ON_ERROR_STOP=1 >/dev/null 2>&1 || fail restore ;;
esac
