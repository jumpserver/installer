#!/usr/bin/env bash
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test_helper.sh"
dir="$TEST_TMP_ROOT/dbctl-restore"
mkdir -p "$dir"
export JS_CONFIG_DIR="$dir"
: >"$dir/config.txt"
printf 'dump\n' >"$dir/data.dump"
. "$TEST_ROOT/scripts/6_db_restore.sh"
DBCTL_PENDING="$dir/state/restore.pending"
DBCTL_LOCK_PATH="$dir/run/dbctl.lock"
events="$dir/events"
# No host configuration, system services, containers or database credentials.
dbctl_private_dir() { mkdir -p -m 700 "$1"; }
stat() {
  if [[ "$*" == "-c %u:%a:%h "* ]]; then echo 0:600:1; return; fi
  command stat "$@"
}
dbctl() {
  case "$1" in
    check)
      if [[ "$*" == "check --offline --config $CONFIG_FILE --require restore" ]]; then
        return "${support_result:-0}"
      fi
      [[ "$*" == "check --config $CONFIG_FILE --quiet" ]] || return 1
      printf '%s\t%s\n' "$target_id" "${current_id:-instance}"
      return "${check_result:-0}" ;;
    verify)
      [[ "$*" == "verify --config $CONFIG_FILE --file $dir/data.dump --quiet" ]] || return 1
      printf '%s\t%s\t%s\t%s\t%s\n' "${digest-$expected_sha}" "${file_id-1:2:3:4:5}" "${dump_format:-postgres_custom}" "$target_id" "${initial_id-instance}"
      return "${online_result:-0}" ;;
    restore)
      grep -Fq '"file_id":"1:2:3:4:5"' "$DBCTL_PENDING" || return 2
      [[ "$*" == *"--confirm-target $target_id --instance instance --sha256 $expected_sha"* ]] || return 2
      if [[ "${dump_format:-postgres_custom}" == postgres_custom ]]; then
        [[ "$*" == *"--reset-public --quiet" ]] || return 2
      else
        [[ "$*" != *"--reset-public"* && "$*" == *"--quiet" ]] || return 2
      fi
      echo import >>"$events"
      case "$write_result" in
        0) echo "${success_state-imported}" ;;
        1) echo "$failure_state" ;;
      esac
      return "$write_result" ;;
    *) return 1 ;;
  esac
}
dbctl_prepare() { echo prepare >>"$events"; }
dbctl_state() {
  DBCTL_RUNNING=false
  DBCTL_ID=''
  if [[ "$1" == core ]]; then DBCTL_RUNNING=$initially_running; DBCTL_ID=oldcore; fi
}
docker() {
  case "$1" in
    inspect) echo always ;;
    *) fail "unexpected docker operation $1" ;;
  esac
}
stop_jms_core() { echo stop >>"$events"; return "$stop_result"; }
start_jms_core() {
  if [[ "$CORE_WAS_RUNNING" == 1 ]]; then echo start >>"$events"; fi
  return "$start_result"
}
dbctl_migrate() {
  echo migrate >>"$events"
  return "$migrate_result"
}
gettext() { echo "$1"; }
log_success() { echo "$*"; }
target_id='postgresql@db:5432/jumpserver'
expected_sha=$(printf '%064d' 1)
write_result=0 stop_result=0 migrate_result=0 start_result=0 initially_running=true
run_case() {
  local expected=$1 pending=$2 status=0
  shift 2
  : >"$events"
  rm -f "$DBCTL_PENDING"
  (trap cleanup_restore EXIT; main "$dir/data.dump" "$@") </dev/null >"$dir/out" 2>&1 || status=$?
  if [[ "$expected" == ok && "$status" != 0 || "$expected" == fail && "$status" == 0 ]]; then
    cat "$dir/out"; fail "unexpected restore status: $status"
  fi
  if [[ "$pending" == yes ]]; then [[ -s "$DBCTL_PENDING" ]] || fail 'missing pending mark'
  else [[ ! -f "$DBCTL_PENDING" ]] || fail 'pending mark left behind'; fi
}

args=(--confirm-target "$target_id" --reset-public)
support_result=1 run_case fail no "${args[@]}"
assert_eq '' "$(cat "$events")"
digest=invalid run_case fail no "${args[@]}"
assert_eq prepare "$(cat "$events")"
file_id='' run_case fail no "${args[@]}"
assert_eq prepare "$(cat "$events")"
online_result=1 run_case fail no "${args[@]}"
assert_eq prepare "$(cat "$events")"
initial_id='' run_case fail no "${args[@]}"
assert_eq prepare "$(cat "$events")"
run_case fail no --confirm-target other --reset-public
assert_eq prepare "$(cat "$events")"
run_case fail no --confirm-target "$target_id"
assert_eq prepare "$(cat "$events")"
stop_result=1 run_case fail no "${args[@]}"
assert_eq $'prepare\nstop\nstart' "$(cat "$events")"
failure_state=not_started write_result=1 run_case fail no "${args[@]}"
assert_eq $'prepare\nstop\nimport\nstart' "$(cat "$events")"
failure_state=""
for write_result in 1 2 137; do
  run_case fail yes "${args[@]}"
  assert_eq $'prepare\nstop\nimport' "$(cat "$events")"
done
write_result=0
success_state='' run_case fail yes "${args[@]}"
assert_eq $'prepare\nstop\nimport' "$(cat "$events")"
check_result=1 run_case fail yes "${args[@]}"
assert_eq $'prepare\nstop\nimport' "$(cat "$events")"
current_id=changed run_case fail yes "${args[@]}"
assert_eq $'prepare\nstop\nimport' "$(cat "$events")"
migrate_result=1 run_case fail yes "${args[@]}"
assert_eq $'prepare\nstop\nimport\nmigrate' "$(cat "$events")"
migrate_result=23 run_case fail yes "${args[@]}"
assert_eq $'prepare\nstop\nimport\nmigrate' "$(cat "$events")"
start_result=1 run_case fail no "${args[@]}"
assert_eq $'prepare\nstop\nimport\nmigrate\nstart' "$(cat "$events")"
initially_running=false run_case ok no "${args[@]}"
assert_eq $'prepare\nstop\nimport\nmigrate' "$(cat "$events")"
run_case ok no "${args[@]}"
assert_eq $'prepare\nstop\nimport\nmigrate\nstart' "$(cat "$events")"
dump_format=postgres_sql run_case ok no --confirm-target "$target_id"
assert_eq $'prepare\nstop\nimport\nmigrate\nstart' "$(cat "$events")"
printf 'PASS: explicit target/reset, stop, write uncertainty, migration, cleanup and recovery\n'
