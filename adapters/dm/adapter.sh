#!/bin/sh
set -eu
umask 077
fail() { printf '%s\n' "$1" >&2; exit 1; }

export DM_HOME=/opt/dmdbms LANG=en_US.UTF-8 LC_ALL=C.UTF-8
export PATH="$DM_HOME/bin:$PATH" LD_LIBRARY_PATH="$DM_HOME/bin"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

# DM's dump tools need a seekable file and also print progress on stdout.
dump() {
  tool=$1; shift
  "$tool" DIRECTORY="$work" FILE=data.dmp DUMMY=Y "$@" </dev/null >tool.log 2>&1
}

action=$1
case "$action" in
  verify)
    [ "$DBCTL_FORMAT" = dm_dmp ] || fail format
    cat >data.dmp
    # Some DM8 builds return zero even for a failed checksum or a short file.
    dump dimp CTRL_INFO=4 && grep -Fq 'check md5 is ok.' tool.log || fail integrity
    dump dimp SHOW=Y LOG=info.log && grep -Fq 'SCHEMAS mode, include 1 schema ' tool.log || fail format
    exit 0 ;;
  check|backup|restore) ;;
  *) fail unsupported ;;
esac

# Use the login's own schema, never an instance-wide export or import.
case "$DB_USER" in ''|[0-9]*|*[!a-zA-Z0-9_]*) fail config ;; esac
schema=$(printf '%s' "$DB_USER" | tr 'a-z' 'A-Z')
host=$DB_HOST
case "$host" in *:*) host="[$host]" ;; esac
mode=0
ssl=
if [ "$DB_USE_SSL" = 1 ]; then
  mode=4
  if [ -f /run/dbctl/ca.pem ]; then
    mode=5
    cp /run/dbctl/ca.pem ca-cert.pem
    ssl="#{ssl_path=$work}"
  fi
fi

password=$(sed 's/"/""/g' /run/dbctl/password)
login="$schema/\"$password\"@$host:$DB_PORT$ssl"
sql() {
  { printf 'whenever sqlerror exit 1;\nconnect %s\n' "$login"; cat; printf '\nexit;\n'; } |
    disql -S -L /nolog >query.log 2>&1
}

if [ "$action" = check ]; then
  command -v disql >/dev/null || fail client_version
  [ "$DBCTL_ACTION" != backup ] || command -v dexp >/dev/null || fail client_version
  [ "$DBCTL_ACTION" = check ] || command -v dimp >/dev/null || fail client_version
  # V$DM_INI.PARA_VALUE is the active mode (0 plain, 4 encrypted, 5 verified CA).
  if ! sql <<'SQL'
set heading off
set linesize 4096
select 'DBCTL|'||p.para_value||'|'||d.name||'|'||i.build_version||'|'||permanent_magic||'|'||user
from v$database d, v$instance i, v$dm_ini p
where i.svr_version like 'DM Database Server%V8%' and p.para_name='ENABLE_ENCRYPT'
and user=sys_context('USERENV','CURRENT_SCHEMA');
SQL
  then
    grep -qi SSL query.log && fail tls
    grep -Eq '\[-(2501|5504)\]' query.log && fail auth
    fail connect
  fi
  row=$(sed -n 's/^[ 0-9]*DBCTL|//p' query.log)
  [ -n "$row" ] || fail product
  IFS='|' read -r actual database version magic owner <<EOF
$row
EOF
  [ "$actual" = "$mode" ] || fail tls
  [ "$owner" = "$schema" ] || fail target
  case "$database$version$magic" in *'"'*|*'\'*) fail product ;; esac
  tls=false
  [ "$mode" = 0 ] || tls=true
  printf '{"product":"dm","version":"8 (%s)","database":"%s","instance_id":"%s/%s","tls":%s}\n' \
    "$version" "$database" "$magic" "$owner" "$tls"
  exit 0
fi

printf 'DUMP_CONN_STR=(%s)\n' "$login" >client.conf
set -- "CONFIG_FILE=$work/client.conf" "SCHEMAS=$schema"
if [ "$action" = backup ]; then
  dump dexp "$@" || fail backup
  cat data.dmp
else
  cat >data.dmp
  # REPLACE only handles tables. Import standalone sequences separately.
  if dump dimp "$@" INCLUDE=SEQUENCE CTRL_INFO=0 LOG=seq.log; then
    set -- "$@" EXCLUDE=SEQUENCE
  else
    # On duplicate sequences, reset only the dump's sequences in this schema.
    # Reject every other warning before dropping anything.
    [ "$?" = 2 ] || fail restore
    awk -v prefix="$schema." '
      /^\[WARNING\]Error Code:-2223,Sequence \[/ { duplicate=1; next }
      /^\[WARNING\]/ { exit 1 }
      /^\[[0-9]+\/[0-9]+\]import [^ ]+ SEQUENCE objects : / {
        name = substr($NF, length(prefix)+1)
        if (index($NF, prefix) != 1 || name !~ /^[a-zA-Z0-9_]+$/) exit 1
        print "DROP SEQUENCE IF EXISTS \"" name "\";"
      }
      END { if (!duplicate) exit 1 }' tool.log >reset.sql || fail restore
    [ -s reset.sql ] && sql <reset.sql || fail restore
  fi
  dump dimp "$@" TABLE_EXISTS_ACTION=REPLACE || fail restore
fi
