#!/usr/bin/env bash

set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test_helper.sh"

test_dir="${TEST_TMP_ROOT}/upgrade-backup"
mkdir -p "${test_dir}/volume" "${test_dir}/scripts"
export JS_CONFIG_DIR="${test_dir}"
cp "${TEST_ROOT}/config-example.txt" "${test_dir}/config.txt"
. "${TEST_ROOT}/scripts/7_upgrade.sh" ''

set_config VOLUME_DIR "${test_dir}/volume"
set_config DB_HOST db.example.test
unset SKIP_BACKUP_DB
export AUTO_INSTALL=0
SCRIPT_DIR="${test_dir}/scripts"
export BACKUP_EVENTS="${test_dir}/events" BACKUP_RESULT=0
cat >"${SCRIPT_DIR}/5_db_backup.sh" <<'EOF'
#!/usr/bin/env bash
printf 'backup\n' >>"${BACKUP_EVENTS}"
if [[ "${BACKUP_RESULT}" != 0 ]]; then
  printf 'database backup failed (including client/server version mismatch)\n' >&2
fi
exit "${BACKUP_RESULT}"
EOF

installed_db_image=''
docker() {
  case "$1 ${2:-}" in
    'ps -aq') return 0 ;;
    'images --format') printf '%s\n' "${listed_image:-}" ;;
    'rmi -f') printf '%s\n' "$*" >>"${BACKUP_EVENTS}" ;;
    'image inspect')
      case "${*: -1}" in
        redis:8.10.3-trixie|"jumpserver/core:${VERSION}"|"jumpserver/jdmc:${VERSION}") printf 'sha256:installed\n' ;;
        *) [[ "${*: -1}" == "${installed_db_image}" ]] ;;
      esac
      ;;
    'tag '*) installed_db_image=$3 ;;
    *) fail "Unexpected Docker command: $*" ;;
  esac
}
gettext() { printf '%s\n' "$1"; }
log_warn() { printf 'WARNING: %s\n' "$*"; }

select_database() {
  case "$1" in
    postgres:*) set_config DB_ENGINE postgresql ;;
    *) set_config DB_ENGINE mysql; set_config DB_IMAGE "$1" ;;
  esac
}

assert_backup_choices() {
  local response status expected_status
  for response in y Y '' n N invalid; do
    : >"${BACKUP_EVENTS}"
    status=0
    (backup_db) <<<"${response}" >"${test_dir}/backup.log" 2>&1 || status=$?
    case "${response}" in y|Y|'') expected_status=0 ;; *) expected_status=1 ;; esac
    assert_eq "${expected_status}" "${status}" "backup confirmation must honor <${response}>"
    assert_eq backup "$(cat "${BACKUP_EVENTS}")"
    assert_contains "$(cat "${test_dir}/backup.log")" 'No successful installer database backup was created'
    assert_contains "$(cat "${test_dir}/backup.log")" 'Continue to upgrade? [Y/n] (Timeout: 30s, default: y)'
  done
  if (backup_db) </dev/null >"${test_dir}/backup.log" 2>&1; then
    fail 'closed input must not be treated as a timeout or approval'
  fi
}

for selected_db_image in mariadb:10.6 mysql:8.0 postgres:18.7-trixie; do
  select_database "${selected_db_image}"
  installed_db_image=''
  # The adapter may find a compatible alternate tag even without the default image.
  BACKUP_RESULT=0
  : >"${BACKUP_EVENTS}"
  backup_db </dev/null >"${test_dir}/backup.log"
  assert_eq backup "$(cat "${BACKUP_EVENTS}")" 'available clients must still attempt a backup'
  assert_eq '' "$(cat "${test_dir}/backup.log")" 'successful backups must not prompt'
  BACKUP_RESULT=1
  assert_backup_choices
done
printf 'PASS: external databases defer client selection to dbctl and ask before continuing after a failure\n'

select_database mariadb:10.6
installed_db_image=mariadb:10.6
remove_config DB_ENGINE
(backup_db) <<<y >"${test_dir}/backup.log" 2>&1
assert_contains "$(cat "${test_dir}/backup.log")" 'Continue to upgrade?'
export SKIP_BACKUP_DB=1
: >"${BACKUP_EVENTS}"
backup_db </dev/null >"${test_dir}/backup.log"
assert_eq '' "$(cat "${BACKUP_EVENTS}")" 'explicitly skipped backups must not be attempted'
assert_contains "$(cat "${test_dir}/backup.log")" 'Skip database backup'
unset SKIP_BACKUP_DB
printf 'PASS: legacy MySQL configurations and explicit backup skipping remain supported\n'

# Built-in databases require confirmation when their backup fails.
for selected_db_image in mariadb:10.6 postgres:18.7-trixie; do
  select_database "${selected_db_image}"
  set_config DB_HOST "$(get_config DB_ENGINE)"
  assert_backup_choices
done
printf 'PASS: built-in database backup failures require confirmation\n'

(
  CONFIG_DIR="$test_dir/mysql57"
  CONFIG_FILE="$CONFIG_DIR/config.txt"
  backup_config_file="$test_dir/backup.conf"
  mkdir -p "$CONFIG_DIR/mysql" "$test_dir/volume/mysql/data/mysql"
  printf 'DB_HOST=mysql\nVOLUME_DIR=%s/volume\n' "$test_dir" >"$CONFIG_FILE"
  printf '[mysqld]\nquery_cache_size=256M\nquery_cache_limit = 2M\ninnodb_large_prefix = ON\nport=3306\n' >"$CONFIG_DIR/mysql/my.cnf"
  docker() {
    case "$*" in
      'ps -aq '*) ;;
      'image inspect '*) [[ "$3" == "$installed_db_image" ]] ;;
      'compose '*'-f - up -d --pull never --no-recreate mysql') cat >"$test_dir/override" ;;
      *) fail "unexpected Docker call: $*" ;;
    esac
  }
  touch "$test_dir/volume/mysql/data/mysql/user.frm"
  if prepare_mysql57_source 2>/dev/null; then fail 'a missing 5.7 source image must stop upgrade'; fi
  installed_db_image=mysql:5.7-debian
  prepare_mysql57_source
  assert_contains "$(cat "$test_dir/override")" 'image: mysql:5.7-debian'
  if (AUTO_INSTALL=1 BACKUP_RESULT=1 backup_db) >/dev/null 2>&1; then fail 'failed 5.7 backup must block automatic upgrade'; fi
  migrate_mysql57_config
  assert_eq 3 "$(grep -c '^loose-' "$CONFIG_DIR/mysql/my.cnf")"
  assert_eq "$(cat "$backup_config_file.my.cnf")" "$(sed 's/^loose-//' "$CONFIG_DIR/mysql/my.cnf")"
)
printf 'PASS: legacy MySQL backup uses the source image and preserves 5.7 configuration\n'

# Exercise the real upgrade entry point, input handler, and image loader together.
# Host changes and database operations are mocked at their boundaries.
export UPGRADE_TEST_ROOT="${TEST_ROOT}" UPGRADE_TEST_IMAGES="${test_dir}/images"
export installed_db_image
export -f docker gettext fail
mkdir -p "${UPGRADE_TEST_IMAGES}"
for test_image in redis:8.10.3-trixie "jumpserver/core:${VERSION}"; do
  archive_name=${test_image##*/}
  printf 'mock archive\n' >"${UPGRADE_TEST_IMAGES}/${archive_name}.zst"
  printf 'sha256:installed\n' >"${UPGRADE_TEST_IMAGES}/${archive_name}.sha256"
done
cat >"${SCRIPT_DIR}/3_load_images.sh" <<'EOF'
#!/usr/bin/env bash
. "${UPGRADE_TEST_ROOT}/scripts/3_load_images.sh"
IMAGE_DIR=${UPGRADE_TEST_IMAGES}
main "$@"
EOF
export USE_XPACK=0 OFFLINE_IMAGE_SERVICES=core
export VAULT_ENABLED=false SSH_CA_ENABLED=false
set_config DB_HOST db.example.test
PROJECT_DIR=${test_dir}
BASE_DIR=${SCRIPT_DIR}
write_upgrade_recovery_state() { :; }
check_compose_install() { :; }
backup_config() { :; }
update_config_if_need() { :; }
db_migrations() { printf 'migrations\n' >>"${BACKUP_EVENTS}"; }
upgrade_docker() { cd "${BASE_DIR}"; }
upgrade_compose() { cd "${BASE_DIR}"; }
complete_internal_postgresql_upgrade() {
  assert_eq "${PROJECT_DIR}" "${PWD}" 'application recovery must run from the installer root after binary upgrades'
}
ensure_current_installer_link() { :; }
STATIC_ENV="${test_dir}/static.env"
cp "${TEST_ROOT}/static.env" "${STATIC_ENV}"
report_install_version() { printf 'telemetry\n' >>"${BACKUP_EVENTS}"; }

# Start after database cutover with the original writer snapshot. Exercise the
# upgrade commit, EXIT cleanup and application recovery on two separate runs.
(
  . "${TEST_ROOT}/scripts/gists/postgresql-upgrade-standalone.sh"
  export AUTO_INSTALL=1 SKIP_BACKUP_DB=1
  JS_CONFIG_DIR="${test_dir}/retry-config"
  CONFIG_DIR=${JS_CONFIG_DIR}
  mkdir -p "${CONFIG_DIR}"
  cp "${CONFIG_FILE}" "${CONFIG_DIR}/config.txt"
  CONFIG_FILE="${CONFIG_DIR}/config.txt"
  CONFIG_SAFE_FILE="${CONFIG_DIR}/config_safe.txt"
  STATIC_ENV="${CONFIG_DIR}/static.env"
  target=${VERSION}
  VERSION=v5.0.0-ce
  set_config CURRENT_VERSION "${VERSION}"
  printf 'export VERSION=%s\n' "${VERSION}" >"${STATIC_ENV}"
  set_config DB_ENGINE postgresql
  set_config DB_HOST postgresql
  set_config VOLUME_DIR "${test_dir}/retry-volume"
  PG18_DATA="${test_dir}/retry-volume/postgresql/data"
  PG18_WORK="${PG18_DATA}.upgrade18"
  mkdir -p "${PG18_WORK}" "${PG18_DATA}" "${SCRIPT_DIR}/gists"
  printf '18\n' >"${PG18_DATA}/PG_VERSION"
  printf 'switched\n' >"${PG18_WORK}/phase"
  printf '/jms_core true always 0 core\n' >"${PG18_WORK}/writers"
  cat >"${SCRIPT_DIR}/gists/postgresql-upgrade.sh" <<'EOF'
. "${TEST_ROOT}/scripts/gists/postgresql-upgrade.sh"
# The test owns the temporary cluster and simulates its PostgreSQL 18 server.
pg18_paths() { PG18_WORK="${PG18_DATA}.upgrade18"; }
pg18_sql() { echo 18; }
EOF
  flock() { :; }
  sync() { :; }
  get_enabled_services() { echo core; }
  get_db_compose_cmd() { echo recovery_compose; }
  wait_container_healthy() { :; }
  db_redis_start() { :; }
  wait_db_redis_healthy() { :; }
  prepare_services_for_start() { :; }
  get_docker_compose_cmd_line() { echo recovery_compose; }
  recovery_compose() { printf 'compose %s\n' "$*" >>"${BACKUP_EVENTS}"; }
  docker() {
    case "$1" in
      inspect)
        if [[ "${3:-}" == '{{.State.Running}}' ]]; then echo false; else echo healthy; fi
        ;;
      image) echo sha256:installed ;;
      stop|update) echo "$*" >>"${BACKUP_EVENTS}" ;;
    esac
  }
  ensure_current_installer_link() { return "${link_status}"; }

  link_status=1
  : >"${BACKUP_EVENTS}"
  if (main) >"${test_dir}/link.log" 2>&1; then fail 'failed installer switch must abort upgrade'; fi
  assert_contains "$(cat "${test_dir}/link.log")" 'Failed to update /opt/current/installer'
  assert_eq "${VERSION}" "$(get_config CURRENT_VERSION)"
  assert_eq "export VERSION=${VERSION}" "$(cat "${STATIC_ENV}")"
  assert_eq switched "$(cat "${PG18_WORK}/phase")"
  assert_contains "$(cat "${BACKUP_EVENTS}")" 'stop jms_core'
  [[ "$(cat "${BACKUP_EVENTS}")" != *'compose up -d core'* ]] || fail 'application recovery started before the switch'

  link_status=0
  : >"${BACKUP_EVENTS}"
  (main) >"${test_dir}/retry.log" 2>&1
  assert_eq "${target}" "$(get_config CURRENT_VERSION)"
  assert_eq "export VERSION=${target}" "$(cat "${STATIC_ENV}")"
  assert_eq complete "$(cat "${PG18_WORK}/phase")"
  assert_contains "$(cat "${BACKUP_EVENTS}")" 'compose up -d core'
  assert_contains "$(cat "${BACKUP_EVENTS}")" 'update --restart=always /jms_core'
)
printf 'PASS: a failed installer switch preserves both versions and PostgreSQL recovery can retry\n'

for selected_db_image in mariadb:10.6 postgres:18.7-trixie; do
  select_database "${selected_db_image}"
  for installed_db_image in '' "${selected_db_image}"; do
    for response in y n; do
      set_config CURRENT_VERSION v3.10.21
      : >"${BACKUP_EVENTS}"
      status=0
      (main) <<EOF >"${test_dir}/upgrade.log" 2>&1 || status=$?
y
${response}
EOF
      expected_events=$'backup\n'
      if [[ "${response}" == y ]]; then
        assert_eq 0 "${status}"
        expected_events+=$'migrations'
        assert_eq "${VERSION}" "$(get_config CURRENT_VERSION)"
      else
        assert_eq 1 "${status}"
        assert_eq v3.10.21 "$(get_config CURRENT_VERSION)" 'declining must not commit the upgrade'
      fi
      assert_eq "${expected_events%$'\n'}" "$(cat "${BACKUP_EVENTS}")"
      assert_contains "$(cat "${test_dir}/upgrade.log")" 'Continue to upgrade? [Y/n]'
    done
  done
done
printf 'PASS: actual upgrades migrate only after accepting failed backup confirmation\n'

# Keep stdin open with no answer to exercise the actual 30-second timeout.
mkfifo "${test_dir}/input"
exec 3<>"${test_dir}/input"
printf 'y\n' >&3
installed_db_image=''
: >"${BACKUP_EVENTS}"
timeout_started=${SECONDS}
(main) <&3 >"${test_dir}/upgrade.log" 2>&1
exec 3>&-
(( SECONDS - timeout_started >= 29 )) || fail 'upgrade must wait for the configured timeout'
assert_eq $'backup\nmigrations' "$(cat "${BACKUP_EVENTS}")"
assert_contains "$(cat "${test_dir}/upgrade.log")" 'Input timed out; using default: y'
printf 'PASS: unanswered backup confirmation waits 30 seconds and then completes the upgrade\n'

# Existing unattended installation behavior adopts the shown default immediately.
: >"${BACKUP_EVENTS}"
AUTO_INSTALL=1 backup_db </dev/null >"${test_dir}/backup.log"
assert_contains "$(cat "${test_dir}/backup.log")" 'default: y): y'

# An unattended gateway upgrade cannot treat a timeout as approval to
# migrate when the requested installer backup is missing.
(
  planned_gateway=jumpgate
  if (AUTO_INSTALL=1 backup_db) </dev/null >"${test_dir}/safe-upgrade.log" 2>&1; then
    fail 'unattended JumpGate upgrade accepted a missing backup'
  fi
  assert_contains "$(cat "${test_dir}/safe-upgrade.log")" 'Continue to upgrade? [y/N]'
  if (backup_db) <<<'' >/dev/null 2>&1; then fail 'empty answer accepted a missing backup'; fi
  (backup_db) <<<y >/dev/null
  AUTO_INSTALL=1 SKIP_BACKUP_DB=1 backup_db </dev/null >/dev/null
  planned_gateway=nginx
  if (AUTO_INSTALL=1 backup_db) </dev/null >/dev/null 2>&1; then fail 'EE NGINX backup guard skipped'; fi
  planned_gateway=
  AUTO_INSTALL=1 backup_db </dev/null >/dev/null
)
printf 'PASS: failed JumpGate backups require explicit confirmation or a prearranged external backup\n'

# JDMC's full-upgrade worker exports AUTO_INSTALL=1 and has no interactive
# stdin. Exercise image selection and mock the container deployment.
(
  export USE_XPACK=1 AUTO_INSTALL=1 VERSION=v5.4.0-ee
  listed_image='jumpserver/chen:v3.10.21'
  retire_merged_services() { printf '%s\n' "$1" >>"${BACKUP_EVENTS}"; }
  jdmc_action_result=0
  configure_jdmc() { :; }
  deploy_jdmc() {
    printf 'jdmc-deploy\n' >>"${BACKUP_EVENTS}"
    return "${jdmc_action_result}"
  }
  for service in core jdmc; do
    printf 'mock archive\n' >"${UPGRADE_TEST_IMAGES}/${service}:${VERSION}.zst"
    printf 'sha256:installed\n' >"${UPGRADE_TEST_IMAGES}/${service}:${VERSION}.sha256"
  done

  (
    # A real upgrade installs a replacement JDMC binary. Verify a failed,
    # unattended cutover leaves both it and the virtual app files alone.
    JUMPGATE_BUNDLED=1
    gateway_lock() { :; }
    plan_web_gateway() { planned_gateway=jumpgate; }
    persist_web_gateway() { printf 'gateway\n' >>"$BACKUP_EVENTS"; }
    prepare_virtualapp_resources() { printf 'resources\n' >>"$BACKUP_EVENTS"; }
    backup_config() {
      backup_config_file="$test_dir/previous-config"
      cp "$CONFIG_FILE" "$backup_config_file"
    }
    write_upgrade_recovery_state() { echo "$1" >"$test_dir/recovery-state"; }

    select_database postgres:18.7-trixie
    installed_db_image=postgres:18.7-trixie
    set_config CURRENT_VERSION v3.10.21
    gen_safe_config >/dev/null
    : >"$BACKUP_EVENTS"
    if (BACKUP_RESULT=1; main) </dev/null >"$test_dir/abort.log" 2>&1; then
      fail 'missing backup did not block the gateway upgrade'
    fi
    assert_eq backup "$(cat "$BACKUP_EVENTS")"
    assert_eq safe_to_restore "$(cat "$test_dir/recovery-state")"
    assert_eq v3.10.21 "$(get_config CURRENT_VERSION)"
    assert_contains "$(cat "$test_dir/abort.log")" 'restored '

    : >"$BACKUP_EVENTS"
    (BACKUP_RESULT=0; main) </dev/null >"$test_dir/continue.log" 2>&1
    upgrade_events=$'backup\nresources\njdmc-deploy\ngateway\nstop\nmigrations\nremove'
    assert_eq "$upgrade_events" "$(cat "$BACKUP_EVENTS")"

    # The executor tags can share one image ID. Only remove the previous release by name.
    listed_image=$'jumpserver/core:v5.3.0-ee\njumpserver/ansible-executor:v5.3.0\njumpserver/ansible-executor:v5.4.0\njumpserver/ansible-executor:v5.2.1'
    for response in Y N; do
      set_config CURRENT_VERSION v5.3.0-ee
      : >"$BACKUP_EVENTS"
      (AUTO_INSTALL=0 BACKUP_RESULT=0 main) <<<$'y\n'"$response" >"$test_dir/cleanup.log" 2>&1
      assert_contains "$(cat "$test_dir/cleanup.log")" 'Do you need to clean up the old version image? [y/N]'
      expected_events=$upgrade_events
      if [[ "$response" == Y ]]; then
        expected_events+=$'\nrmi -f jumpserver/core:v5.3.0-ee\nrmi -f jumpserver/ansible-executor:v5.3.0'
      fi
      assert_eq "$expected_events" "$(cat "$BACKUP_EVENTS")"
    done
  )
  printf 'PASS: JumpGate upgrades wait for a backup before updating JDMC and virtual app resources\n'

  for selected_db_image in mariadb:10.6 postgres:18.7-trixie; do
    select_database "${selected_db_image}"
    for installed_db_image in '' "${selected_db_image}"; do
      set_config CURRENT_VERSION v3.10.21
      : >"${BACKUP_EVENTS}"
      auto_started=${SECONDS}
      (main) </dev/null >"${test_dir}/jdmc-upgrade.log" 2>&1
      (( SECONDS - auto_started < 30 )) || fail 'JDMC unattended upgrades must not wait for backup confirmation'
      expected_events=$'jdmc-deploy\nbackup\nstop\nmigrations\nremove'
      expected_events+=$'\n'"rmi -f ${listed_image}"
      assert_eq "${expected_events}" "$(cat "${BACKUP_EVENTS}")"
      assert_eq "${VERSION}" "$(get_config CURRENT_VERSION)"
      assert_contains "$(cat "${test_dir}/jdmc-upgrade.log")" 'default: y): y'
    done
  done

  jdmc_action_result=1
  set_config CURRENT_VERSION v3.10.21
  : >"${BACKUP_EVENTS}"
  (main) </dev/null >"${test_dir}/jdmc-upgrade.log" 2>&1
  assert_eq $'jdmc-deploy\nbackup\nstop\nmigrations\nremove\n'"rmi -f ${listed_image}" "$(cat "${BACKUP_EVENTS}")"
  assert_eq "${VERSION}" "$(get_config CURRENT_VERSION)"
  assert_contains "$(cat "${test_dir}/jdmc-upgrade.log")" 'JDMC deployment failed'

  jdmc_action_result=0
  rm "${UPGRADE_TEST_IMAGES}/jdmc:${VERSION}.zst"
  set_config CURRENT_VERSION v3.10.21
  : >"${BACKUP_EVENTS}"
  (main) </dev/null >"${test_dir}/jdmc-upgrade.log" 2>&1
  assert_eq $'backup\nstop\nmigrations\nremove\n'"rmi -f ${listed_image}" "$(cat "${BACKUP_EVENTS}")"
  assert_contains "$(cat "${test_dir}/jdmc-upgrade.log")" 'JDMC image unavailable'
)
printf 'PASS: unattended EE upgrades deploy JDMC before backup and warn on JDMC failures\n'

rm "${UPGRADE_TEST_IMAGES}/core:${VERSION}.zst"
: >"${BACKUP_EVENTS}"
if (main) <<<y >"${test_dir}/upgrade.log" 2>&1; then
  fail 'missing Core archive must stop the upgrade before backup confirmation or migrations'
fi
assert_eq '' "$(cat "${BACKUP_EVENTS}")"
assert_contains "$(cat "${test_dir}/upgrade.log")" 'Failed to load Docker images'
printf 'PASS: required application images remain fatal before backup confirmation\n'
