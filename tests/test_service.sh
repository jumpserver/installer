#!/usr/bin/env bash

set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test_helper.sh"

. "${TEST_ROOT}/scripts/gists/service.sh"

get_config() {
  case "$1" in
    DB_HOST) printf '%s\n' external-db ;;
    REDIS_HOST) printf '%s\n' external-redis ;;
    *) printf '%s\n' "${2:-}" ;;
  esac
}

create_db_ops_env() { return 0; }
docker() { return 1; }
log_error() { :; }
gettext() { printf '%s\n' "$1"; }

if perform_db_migrations; then
  fail 'perform_db_migrations must return failure when the migration command fails'
fi
printf 'PASS: migration failures return to the caller\n'

if wait_container_healthy jms_missing 0 0; then
  fail 'health waits must time out when a container never becomes healthy'
fi
printf 'PASS: health waits have a bounded failure path\n'

TEST_USE_XPACK=1
TEST_VIDEO_WORKER_ENABLED=''
get_config_or_env() {
  case "$1" in
    USE_XPACK) printf '%s\n' "${TEST_USE_XPACK}" ;;
    VIDEO_WORKER_ENABLED) printf '%s\n' "${TEST_VIDEO_WORKER_ENABLED}" ;;
    *) printf '%s\n' "${2:-}" ;;
  esac
}
BUILD_ARCH=$(uname -m)
for TEST_VIDEO_WORKER_ENABLED in 1 0 ''; do
  [[ "$(get_enabled_services)" != *video-worker* ]] || fail 'Worker cannot be a local Compose service'
done
printf 'PASS: old service flags cannot restore a local Video Worker\n'

get_config() {
  case "$1" in
    DB_HOST) printf 'postgresql\n' ;;
    REDIS_HOST) printf 'redis\n' ;;
    REDIS_EXPOSE_PORT|USE_IPV6) printf '%s\n' "${2:-}" ;;
    *) printf '%s\n' "${2:-}" ;;
  esac
}
get_db_info() { printf 'compose/postgresql.yml -f compose/postgresql.port.yml\n'; }
db_only_cmd=$(get_db_compose_cmd db)
assert_contains "${db_only_cmd}" 'compose/postgresql.yml' 'db target must include the database compose file'
if [[ "${db_only_cmd}" == *'compose/redis.yml'* ]]; then
  fail 'db target must not include the Redis compose file'
fi
redis_only_cmd=$(get_db_compose_cmd redis)
assert_contains "${redis_only_cmd}" 'compose/redis.yml' 'redis target must include the Redis compose file'
if [[ "${redis_only_cmd}" == *'compose/postgresql.yml'* ]]; then
  fail 'redis target must not include the database compose file'
fi
printf 'PASS: database management targets remain scoped\n'

docker_calls=()
docker() {
  if [[ "$1" == 'ps' ]]; then
    printf 'old-video-worker-id\n'
    return 0
  fi
  docker_calls+=("$*")
  return 0
}
remove_stopped_openbao_init_container
assert_eq 'container rm jms_openbao_init' "${docker_calls[0]}" 'completed OpenBao init container must be removed'
printf 'PASS: completed OpenBao initializer is removed after startup\n'

(
  BASE_DIR="${TEST_TMP_ROOT}/install-stats"
  VERSION=v5.1.0-ce
  requests=()
  curl() { requests+=("${!#}"); return 7; }
  report_install_version
  assert_eq 'https://community.fit2cloud.com/installation-analytics?product=js&type=install&version=v5.1.0-ce' "${requests[*]}"
  mkdir -p "${BASE_DIR}/images"
  report_install_version
  rmdir "${BASE_DIR}/images"
  get_config() { assert_eq INSTALLATION_TELEMETRY_ENABLED "$1"; echo false; }
  report_install_version
  assert_eq 1 "${#requests[@]}" 'offline and opted-out installs must skip telemetry'
)
printf 'PASS: install statistics are optional and network errors are nonfatal\n'
