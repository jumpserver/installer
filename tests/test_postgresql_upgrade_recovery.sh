#!/usr/bin/env bash
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test_helper.sh"
. "${TEST_ROOT}/scripts/gists/service.sh"

# A skipped backup leaves the source DB stopped or absent after an old installer stop.
(
  export JS_CONFIG_DIR="$TEST_TMP_ROOT/pg18-source" SKIP_BACKUP_DB=1
  . "$TEST_ROOT/scripts/7_upgrade.sh" ''
  SCRIPT_DIR="$JS_CONFIG_DIR/scripts"
  data="$JS_CONFIG_DIR/volume/postgresql/data"
  events="$JS_CONFIG_DIR/events"
  mkdir -p "$SCRIPT_DIR/gists" "$data" "$data.upgrade18"
  printf 'CURRENT_VERSION=v4.10.16\nDB_ENGINE=postgresql\nDB_HOST=postgresql\nCONTAINER_HEALTH_TIMEOUT=0\nVOLUME_DIR=%s\n' "$JS_CONFIG_DIR/volume" >"$CONFIG_FILE"
  echo 16 >"$data/PG_VERSION"
  : >"$data.upgrade18/writers"
  cat >"$SCRIPT_DIR/gists/postgresql-upgrade.sh" <<'EOF'
pg18_paths() { PG18_WORK="$PG18_DATA.upgrade18"; }
pg18_preflight() { echo preflight >>"$events"; }
pg18_save() { echo "$2" >"$PG18_WORK/$1"; }
pg18_prepare() { echo prepare >>"$events"; return 1; }
EOF
  gettext() { echo "$1"; }
  docker() {
    case "$*" in
      'ps -aq '*) if [[ "$source_state" != absent ]]; then echo source-id; fi ;;
      'inspect -f '*'.State.Running'*) echo "jms|postgresql|$source_state" ;;
      'inspect -f '*'.State.Health.Status'*) echo wait >>"$events"; echo healthy ;;
      'inspect -f '*'.Config.Image'*) return 1 ;;
      'image ls '*) echo postgres:16.6-bookworm ;;
      'compose '*image-16.6-bookworm.yml*' up -d --pull never --no-recreate postgresql')
        echo start >>"$events"; source_state=true ;;
      *) echo "unexpected: $*" >>"$events"; return 1 ;;
    esac
  }
  verify_upgrade_version "$(get_config CURRENT_VERSION)"
  backup_db >/dev/null
  for phase in initial reserved preparing ready switching switched; do
    : >"$events"
    source_state=absent
    if [[ "$phase" == reserved ]]; then source_state=false; fi
    if [[ "$phase" == preparing ]]; then source_state=true; fi
    [[ "$phase" == initial ]] || echo "$phase" >"$data.upgrade18/phase"
    if (upgrade_internal_postgresql); then fail 'mock migration should stop at the preparation boundary'; fi
    case "$phase" in
      initial) expected=$'start\nwait\npreflight\nprepare' ;;
      reserved) expected=$'start\nwait\nprepare' ;;
      preparing) expected=$'wait\nprepare' ;;
      *) expected=prepare ;;
    esac
    assert_eq "$expected" "$(cat "$events")" "source startup in phase $phase"
  done
  echo preparing >"$data.upgrade18/phase"
  mv "$data/PG_VERSION" "$data/version.bak"
  : >"$events"
  if (upgrade_internal_postgresql) 2>/dev/null; then fail 'missing source version must stop migration'; fi
  assert_eq '' "$(cat "$events")" 'missing source version must never initialize an empty database'
)
printf 'PASS: skipped backups still start the old PostgreSQL image only while source access is required\n'

PG18_WORK="${TEST_TMP_ROOT}/pg18-recovery"
mkdir -p "${PG18_WORK}"
PG18_UPGRADE_ACTIVE=1
PG18_IMAGE=postgres:test
calls="${PG18_WORK}/calls"
enabled='core web koko ansible-executor future-service'
failed_container=''
dependency_failure=''
test_redis_host=redis
get_enabled_services() { printf '%s\n' "${enabled}"; }
get_config() {
  case "$1" in
    DB_HOST) printf 'postgresql\n' ;;
    REDIS_HOST) printf '%s\n' "${test_redis_host}" ;;
    *) printf '%s\n' "${2:-}" ;;
  esac
}
get_db_compose_cmd() { [[ "$1" == all ]] && printf 'mock_db_compose\n'; }
mock_db_compose() { printf 'db %s\n' "$*" >>"${calls}"; [[ "${dependency_failure}" != start ]]; }
wait_container_healthy() { printf 'wait %s\n' "$1" >>"${calls}"; [[ "$1" != "${dependency_failure}" ]]; }
get_docker_compose_cmd_line() { printf '%s\n' mock_compose; }
prepare_services_for_start() { printf 'prepare %s\n' "$*" >>"${calls}"; }
mock_compose() { printf 'compose %s\n' "$*" >>"${calls}"; }
log_error() { printf '%s\n' "$*" >&2; }
log_success() { :; }
pg18_save() { printf '%s\n' "$2" >"${PG18_WORK}/$1"; }
docker() {
  printf 'docker %s\n' "$*" >>"${calls}"
  if [[ "$1" == inspect && "${2:-}" == -f ]]; then
    if [[ "${4:-}" == "${failed_container}" ]]; then printf 'exited\n'; else printf 'healthy\n'; fi
  fi
}

cat >"${PG18_WORK}/writers" <<'WRITERS'
/jms_core true always 0 core
/jms_web true unless-stopped 0 web
/jms_celery true always 0 celery
/jms_razor false on-failure 3 razor
/jms_chen true always 0 chen
/jms_kael false always 0 kael
/jms_lion true always 0 lion
/jms_magnus true always 0 magnus
/jms_nec false always 0 nec
WRITERS
: >"${calls}"
complete_internal_postgresql_upgrade
calls_text=$(cat "${calls}")
assert_contains "${calls_text}" $'db up -d\nwait jms_postgresql\nwait jms_redis\nprepare ' 'datastores must be restored and healthy before applications start'
assert_contains "${calls_text}" 'prepare core web koko ansible-executor future-service' 'recovery must prepare enabled new services'
assert_contains "${calls_text}" 'compose up -d --no-deps --force-recreate koko ansible-executor future-service' 'new services must start from Compose with their restart policies'
for service in celery chen kael lion magnus nec; do
  [[ "${calls_text}" != *"${service}"* ]] || fail "recovery must skip retired ${service} and its restart policy"
done
assert_contains "${calls_text}" 'compose up -d core web' 'previously running services must be restored'
assert_contains "${calls_text}" 'docker update --restart=on-failure:3 /jms_razor' 'stopped service restart policy must be preserved'
assert_contains "${calls_text}" 'jms_ansible_executor' 'executor container name must be mapped correctly'
[[ "${calls_text}" != *'compose up -d core web razor'* ]] || fail 'previously stopped services must remain stopped'
[[ "${calls_text}" != *'disabled-service'* ]] || fail 'disabled services must not start'
assert_eq complete "$(cat "${PG18_WORK}/phase")" 'all recovered services must be healthy before completion'
printf 'PASS: recovery starts and checks new enabled services while preserving recorded intent\n'

printf 'switched\n' >"${PG18_WORK}/phase"
for dependency_failure in start jms_postgresql jms_redis; do
  : >"${calls}"
  if complete_internal_postgresql_upgrade; then fail "recovery succeeded despite dependency failure: ${dependency_failure}"; fi
  [[ "$(cat "${calls}")" != *'compose up'* ]] || fail 'applications must stay stopped on dependency failure'
  assert_eq switched "$(cat "${PG18_WORK}/phase")" 'failed dependency recovery must keep migration pending'
done
dependency_failure=''
test_redis_host=external-redis
: >"${calls}"
complete_internal_postgresql_upgrade
assert_contains "$(cat "${calls}")" $'db up -d\nwait jms_postgresql\nprepare ' 'recovery must not wait for a local Redis when Redis is external'
test_redis_host=redis
printf 'PASS: datastore failures block applications and recovery can retry with external Redis\n'

# Retry after an interrupted attempt: recreate new containers, including koko,
# and do not mark migration complete if a newly introduced service is unhealthy.
printf 'switched\n' >"${PG18_WORK}/phase"
failed_container=jms_koko
: >"${calls}"
if complete_internal_postgresql_upgrade; then fail 'failed new service must prevent completion'; fi
assert_eq switched "$(cat "${PG18_WORK}/phase")" 'unhealthy new service must leave migration pending'
assert_contains "$(cat "${calls}")" 'compose up -d --no-deps --force-recreate koko' 'retry must recreate newly introduced services'
printf 'PASS: failure in a new service keeps recovery pending\n'

# With no previously running services, upgrade must not start an idle deployment.
failed_container=''
printf '/jms_core false always 0 core\n' >"${PG18_WORK}/writers"
: >"${calls}"
complete_internal_postgresql_upgrade
[[ "$(cat "${calls}")" != *'up -d'* ]] || fail 'idle deployment must stay stopped'
assert_eq complete "$(cat "${PG18_WORK}/phase")" 'idle deployment recovery should complete'
printf 'PASS: idle deployment remains stopped\n'

# A release with no new enabled service must not issue an empty Compose command.
printf '/jms_core true always 0 core\n' >"${PG18_WORK}/writers"
enabled=core
: >"${calls}"
complete_internal_postgresql_upgrade
[[ "$(cat "${calls}")" != *'--force-recreate'* ]] || fail 'no new services should require recreation'
printf 'PASS: recovery handles a release without new services\n'

# An explicitly stopped koko in the saved snapshot must not be treated as new.
cat >"${PG18_WORK}/writers" <<'WRITERS'
/jms_core true always 0 core
/jms_koko false always 0 koko
WRITERS
enabled='core koko'
: >"${calls}"
complete_internal_postgresql_upgrade
calls_text=$(cat "${calls}")
[[ "${calls_text}" != *'--force-recreate'* && "${calls_text}" != *'compose up -d core koko'* ]] || fail 'recorded stopped koko must remain stopped'
printf 'PASS: a recorded stopped koko remains stopped\n'
