#!/usr/bin/env bash
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test_helper.sh"
. "$TEST_ROOT/scripts/utils.sh"
dir="$TEST_TMP_ROOT/dbctl-env"
mkdir -p "$dir"
events="$dir/actions"
DBCTL_LOCK_PATH="$dir/run/dbctl.lock"
DBCTL_PENDING="$dir/restore.pending"
# These are disposable test fixtures, including when run by a non-root user.
stat() {
  if [[ "$*" == "-c %u:%a "* ]]; then echo "0:$(command stat -c %a "$3")"; return; fi
  if [[ "$*" == "-c %u:%a:%h "* ]]; then echo 0:600:1; return; fi
  command stat "$@"
}
chmod 775 "$dir"
if dbctl_private_dir "$dir"; then fail 'group-writable directory accepted'; fi
chmod 755 "$dir"
(
  dbctl_reserve backup_db
  (dbctl_reserve prepare_db)
  . "$TEST_ROOT/scripts/gists/release-cutover.sh"
  RELEASE_PREVIOUS_DIR="$dir/previous"
  mkdir "$RELEASE_PREVIOUS_DIR"
  cat >"$RELEASE_PREVIOUS_DIR/jmsctl.sh" <<'PREVIOUS'
#!/usr/bin/env bash
set -eu
[[ "$*" == "raw config --images web" && -z "${VERSION:-}" ]]
[[ "/proc/self/fd/$DBCTL_LOCK_FD" -ef ../run/dbctl.lock ]]
flock -xn "$DBCTL_LOCK_FD"
PREVIOUS
  VERSION=new previous_release config --images web
  if (unset DBCTL_LOCK_FD; dbctl_reserve start core) 2>/dev/null; then fail 'concurrent operation allowed'; fi
  if (exec 8>"$dir/other"; DBCTL_LOCK_FD=8 dbctl_reserve start core) 2>/dev/null; then fail 'other FD accepted'; fi
  echo '{"other":{"task_id":"task-1"}}' >"$DBCTL_PENDING"
  if DBCTL_RESTORE_ID=task-1 dbctl_reserve start core 2>/dev/null; then fail 'nested owner accepted'; fi
  echo '{"task_id":"task-1"}' >"$DBCTL_PENDING"
  if dbctl_reserve upgrade 2>/dev/null; then fail 'pending restore ignored'; fi
  if DBCTL_RESTORE_ID=task-2 dbctl_reserve start core 2>/dev/null; then fail 'wrong owner accepted'; fi
  DBCTL_RESTORE_ID=task-1 dbctl_reserve start core
  DBCTL_RESTORE_ID=task-1 dbctl_reserve migrate_db --cleanup
  if DBCTL_RESTORE_ID=task-1 dbctl_reserve restart core 2>/dev/null; then fail 'restart allowed'; fi
)
if (dbctl_reserve start core) 2>/dev/null; then fail 'new operation ignored pending restore'; fi
rm "$DBCTL_PENDING"
(dbctl_reserve backup_db)
printf 'PASS: cross-process exclusion, descriptor reuse and pending restore checks\n'

get_db_migrate_compose_cmd() { echo fake_compose; }
wait_db_redis_healthy() { echo ready >>"$events"; }
fake_compose() {
  [[ "$*" == 'run --rm --no-deps --pull never -T --entrypoint timeout core --kill-after=15s 30m ./jms upgrade_db' ]] ||
    fail "unsafe migration $*"
  echo migrate >>"$events"
  return "$migration_status"
}
for migration_status in 0 1 23 124 137; do
  : >"$events"
  status=0
  dbctl_migrate || status=$?
  if [[ "$migration_status" == 0 ]]; then assert_eq 0 "$status"; else assert_eq 1 "$status"; fi
  assert_eq $'ready\nmigrate' "$(cat "$events")"
done
printf 'PASS: foreground migration auto-removes, has a deadline and propagates failures\n'

DBCTL_STARTED=()
get_config() {
  case "$1" in
    DB_HOST) echo external ;;
    REDIS_HOST) echo remote ;;
    *) echo "${2:-}" ;;
  esac
}
postgresql_upgrade_start_guard() { return "$guard_status"; }
docker() {
  case "$1 $2" in
    'network ls') echo jms_net ;;
    'network inspect') echo jms ;;
    *) fail "unexpected dependency startup: $*" ;;
  esac
}
guard_status=0
dbctl_prepare
guard_status=1
if dbctl_prepare; then fail 'pending upgrade ignored'; fi
printf 'PASS: ready external database needs no Compose changes and still observes PG checks\n'

guard_status=0
(
  CONFIG_FILE="$dir/config.txt"
  . "$TEST_ROOT/scripts/gists/conf.sh"
  printf 'DB_ENGINE=mysql\nDB_HOST=mysql\nVOLUME_DIR=%s\n' "$dir" >"$CONFIG_FILE"
  dbctl_ensure_dependency() { :; }
  mkdir -p "$dir/mysql/data" "$dir/mariadb/data/mysql"
  dbctl_prepare
  assert_eq mariadb:10.6 "$(get_db_info image)"
  mkdir "$dir/mysql/data/mysql"
  if dbctl_prepare 2>/dev/null; then fail 'ambiguous volumes accepted'; fi
  rmdir "$dir/mariadb/data/mysql"
  dbctl_prepare
  assert_eq mysql:8.0 "$(get_db_info image)"
)
printf 'PASS: ignore empty MySQL or MariaDB directories without accepting conflicting data\n'

fake_compose() {
  [[ "$*" == 'run --rm --pull never --no-deps -T --entrypoint /bin/true core' ]] || fail "unsafe cold start: $*"
  echo network >>"$events"
}
docker() {
  case "$1 $2" in
    'image inspect') return 0 ;;
    'network ls') return 0 ;;
    'network inspect') echo jms ;;
    *) fail "unexpected cold start: $*" ;;
  esac
}
: >"$events"
dbctl_prepare restore
assert_eq network "$(cat "$events")"
printf 'PASS: cold external restore creates only the network, without bringing up services\n'

# Existing running dependencies must never be stopped by the caller's cleanup.
dbctl_state() {
  DBCTL_ID="id-$1"
  if [[ "$1" == redis && ! -e "$dir/started" ]]; then DBCTL_RUNNING=false; else DBCTL_RUNNING=true; fi
}
get_db_compose_cmd() { echo fake_compose; }
fake_compose() {
  [[ "$*" == 'up -d --pull never --no-recreate redis' ]] || fail "unexpected dependency start: $*"
  touch "$dir/started"
}
wait_container_healthy() { echo "wait $1" >>"$events"; }
docker() { echo "$*" >>"$events"; }
: >"$events"
dbctl_ensure_dependency mysql db
dbctl_ensure_dependency redis redis
dbctl_release_dependencies
assert_eq $'wait jms_mysql\nwait jms_redis\nstop id-redis' "$(cat "$events")"
printf 'PASS: only dependencies started by the operation are released\n'
