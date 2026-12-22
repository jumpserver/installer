#!/usr/bin/env bash
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/test_helper.sh"
cd "$TEST_ROOT"
case_dir="$TEST_TMP_ROOT/cutover"
export JS_CONFIG_DIR="$case_dir/config"
mkdir -p "$JS_CONFIG_DIR"
cp config-example.txt "$JS_CONFIG_DIR/config.txt"
. ./scripts/7_upgrade.sh ''
export VERSION=v5.3.1-ee USE_XPACK=1
# Model the target installer called from JDMC without calling the Docker daemon.
mkdir -p "$case_dir/target"
cp -R "$TEST_ROOT/scripts" "$case_dir/target/"
plan="$case_dir/target/scripts/upgrade-service-plan.sh"
write_edition() {
  printf 'export VERSION=%s USE_XPACK=%s JUMPGATE_BUNDLED=0 VIDEO_WORKER_RESOURCE=0\n' "$1" "$2" > "$case_dir/target/static.env"
}
write_edition v5.3.1-ee 1
set_config ENABLE_VIDEO_WORKER false
cat > "$case_dir/before" <<'OLD'
jms_web web
jms_core core
jms_celery celery
jms_chen chen
jms_kael kael
jms_lion lion
jms_magnus magnus
jms_nec nec
jms_video-worker video-worker
jms_ansible_executor ansible-executor
OLD
assert_eq $'jms_ansible_executor ansible-executor\njms_core core\njms_koko koko\njms_razor razor\njms_web web' \
  "$(LC_ALL=C KAEL_ENABLED=1 bash "$plan" < "$case_dir/before")"
if KAEL_ENABLED=0 bash "$plan" < "$case_dir/before" >/dev/null 2>&1; then fail 'retired active Kael with replacement disabled'; fi
if bash "$plan" <<< 'jms_core core unexpected' >/dev/null 2>&1; then fail 'malformed snapshot'; fi
set_config ENABLE_VIDEO_WORKER true
set_config VIDEO_WORKER_HOST http://video-worker:9000
if bash "$plan" < "$case_dir/before" >/dev/null 2>&1; then fail 'retired active local delivery'; fi
set_config ENABLE_VIDEO_WORKER false
write_edition v5.3.1-ce 0
if bash "$plan" <<< 'jms_video-worker video-worker' >/dev/null 2>&1; then fail 'changed edition with an EE worker'; fi
assert_eq 'jms_web web' "$(bash "$plan" <<< 'jms_web web')"
printf 'PASS: JDMC consolidates running services and rejects unsafe retirement before shutdown\n'

# Test real sequencing with inert Docker calls. No access to a Docker socket.
calls="$case_dir/calls"
export planned_gateway=jumpgate gateway_before_upgrade=nginx ROLE=master
old=v5.2.1-ee
postgresql_upgrade_pending() { [[ "${pending:-0}" == 1 ]]; }
postgresql_upgrade_is_internal() { return 1; }
gateway_image() { echo qa/web; }
gateway_prepare_files() { echo "$*" >> "$calls"; }
docker() { echo "$*" >> "$calls"; return 1; }
gateway_before_upgrade=absent activate_release_gateway "$old"
ROLE=standby activate_release_gateway "$old"
activate_release_gateway "$VERSION"
pending=1 activate_release_gateway "$old"
assert_eq 4 "$(wc -l < "$calls" | tr -d ' ')"
assert_eq '' "$(grep -vx -- '--probe qa/web' "$calls" || true)"
assert_eq 0 "$RELEASE_RESTORE_ARMED"
printf 'PASS: stopped, standby, same-version and PostgreSQL upgrades never start a live listener\n'

core=$(printf '%064d' 1)
worker=$(printf '%064d' 2)
db=$(printf '%064d' 3)
web=$(printf '%064d' 4)
docker() {
  echo "docker $*" >> "$calls"
  if [[ "$1" == inspect && "$3" == *State.Health* ]]; then echo true; return; fi
  case "$1 ${!#}" in
    "inspect jms_web") if [[ "$3" == '{{.Image}}' ]]; then echo "${actual_image:-old-id}"; else echo true; fi ;;
    "ps label=com.docker.compose.project=jms") echo "$core $worker $db $web" ;;
    "inspect $core") echo '/jms_core core on-failure 4' ;;
    "inspect $worker") echo "/jms_${worker_name:-video-worker} video-worker unless-stopped 0" ;;
    "inspect $db") echo '/jms_postgresql postgresql always 0' ;;
    "inspect $web") echo '/jms_web web always 0' ;;
    "start "*|"stop "*|"rm "*|"update "*) ;;
    *) return 1 ;;
  esac
}
verify_previous_release() { return 1; }
: > "$calls"
if activate_release_gateway "$old" >/dev/null 2>&1; then fail 'unverified previous installer'; fi
assert_eq 0 "$RELEASE_RESTORE_ARMED"
assert_eq "docker inspect -f {{.State.Running}} jms_web" "$(cat "$calls")"
if worker_name=unexpected capture_release_services; then fail 'mismatched container/service'; fi
printf 'PASS: inconsistent release metadata is rejected before any container changes\n'

verify_previous_release() { export RELEASE_PREVIOUS_DIR=/old RELEASE_PREVIOUS_IMAGE="old-id"; }
get_docker_compose_cmd_line() { echo new_compose; }
gettext() { echo "$*"; }
read_from_input() { :; }
prepare_web_gateway() { echo prepare >> "$calls"; [[ "${broken_pair:-0}" == 0 ]]; }
new_compose() { echo "new $*" >> "$calls"; }
check_gateway_health() { return 1; }
live_gateway() { echo jumpgate; }
python3() { [[ "$2" == --restore-policy ]]; }
previous_release() { echo "old $*" >> "$calls"; }
wait_container_healthy() { echo "healthy $1" >> "$calls"; }
backup_config_file="$case_dir/backup"
cp "$CONFIG_FILE" "$backup_config_file"
: > "$calls"
if broken_pair=1 activate_release_gateway "$old"; then fail 'certificate preparation failure ignored'; fi
assert_eq 0 "$RELEASE_RESTORE_ARMED"
assert_eq $'--probe qa/web\nprepare' "$(grep -Ev '^docker (inspect|ps) ' "$calls")"
printf 'PASS: certificate preparation failure leaves restart policies and all containers untouched\n'
: > "$calls"
if activate_release_gateway "$old"; then fail 'unhealthy gateway'; fi
assert_eq 1 "$RELEASE_RESTORE_ARMED"
assert_eq "$core on-failure:4 $worker unless-stopped" "${RELEASE_RUNNING[*]}"
restore_previous_release >/dev/null
assert_eq "--probe qa/web
prepare
docker update --restart=no $core $worker
docker stop $core $worker
docker stop jms_web
new up -d --pull never --no-deps web
docker rm -f jms_web
docker update --restart=on-failure:4 $core
docker start $core
docker update --restart=unless-stopped $worker
docker start $worker
old up -d --pull never --no-deps web
healthy jms_web" "$(grep -Ev '^docker (inspect|ps) ' "$calls")"
if actual_image=wrong restore_previous_release >/dev/null; then fail 'different old image'; fi
printf 'PASS: failed gateway restores only previous writers, retry counts and the exact previous Web image\n'
