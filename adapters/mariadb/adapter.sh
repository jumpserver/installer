#!/bin/sh
set -eu
umask 077
fail() { printf '%s\n' "$1" >&2; exit 1; }

action=${1:-}
case "$action" in
  verify)
    [ "$DBCTL_FORMAT" = mariadb_sql ] || fail format
    src=${DBCTL_SOURCE_VERSION:-}
    dst=${DBCTL_TARGET_VERSION:-}
    if [ -n "$src" ] && [ -n "$dst" ]; then
      [ "${src%%.*}" -le "${dst%%.*}" ] || fail version
    fi
    cat >/dev/null
    exit 0 ;;
  check|backup|restore) ;;
  *) fail unsupported ;;
esac

work=$(mktemp -d)
trap 'rm -f "$work/auth"; rmdir "$work"' EXIT
{
  printf '[client]\npassword="'
  sed 's/[\\"]/\\&/g' /run/dbctl/password
  printf '"\n'
} >"$work/auth"
set -- "--defaults-file=$work/auth" --protocol=TCP \
  "--host=$DB_HOST" "--port=$DB_PORT" "--user=$DB_USER"
case "$DB_USE_SSL" in
  0) set -- "$@" --skip-ssl ;;
  1) set -- "$@" --ssl
     if [ -f /run/dbctl/ca.pem ]; then
       set -- "$@" --ssl-verify-server-cert --ssl-ca=/run/dbctl/ca.pem
     fi ;;
  *) fail config ;;
esac

case "$action" in
  check)
    row=$(mariadb "$@" --connect-timeout=10 --batch --raw --skip-column-names --execute="
      SELECT product, SUBSTRING_INDEX(ver,'.',1), JSON_OBJECT(
        'product',product,'version',ver,'database',DATABASE(),
        'instance_id',CONCAT_WS('/',@@hostname,@@port,@@server_id,DATABASE()))
      FROM (SELECT CASE WHEN VERSION() LIKE '%MariaDB%' THEN 'mariadb'
        WHEN (LOWER(@@version_comment) LIKE '%mysql%' OR
              @@version_comment IN ('Source distribution','(Ubuntu)','(Debian)'))
          AND LOWER(VERSION()) NOT LIKE '%tidb%' THEN 'mysql' ELSE 'unknown' END product,
        SUBSTRING_INDEX(REPLACE(VERSION(),'5.5.5-',''),'-',1) ver) s;
      SHOW SESSION STATUS LIKE 'Ssl_cipher'" "$DB_NAME" 2>/dev/null) || fail connect
    read -r product major info <<EOF
$row
EOF
    if [ "$product" = mariadb ]; then
      client=$(mariadb-dump --version 2>/dev/null) || fail client_version
      case "$client" in
        "mariadb-dump "*"Distrib $major."*MariaDB*|"mariadb-dump from $major."*MariaDB*) ;;
        *) fail client_version ;;
      esac
    fi
    tls=false
    if printf '%s\n' "$row" | grep -q '^Ssl_cipher[[:space:]][^[:space:]]'; then tls=true; fi
    [ "$DB_USE_SSL" = 0 ] || [ "$tls" = true ] || fail tls
    printf '%s,"tls":%s}\n' "${info%\}}" "$tls" ;;
  backup)
    [ "$DBCTL_FORMAT" = mariadb_sql ] || fail format
    mariadb-dump "$@" --no-tablespaces --skip-add-locks --single-transaction \
      "$DB_NAME" 2>/dev/null || fail backup ;;
  restore)
    [ "$DBCTL_FORMAT" = mariadb_sql ] || fail format
    mariadb "$@" --binary-mode=1 --local-infile=0 "$DB_NAME" >/dev/null 2>/dev/null || fail restore ;;
esac
