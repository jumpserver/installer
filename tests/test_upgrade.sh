#!/usr/bin/env bash

set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test_helper.sh"

test_dir="${TEST_TMP_ROOT}/upgrade"
mkdir -p "${test_dir}"
export JS_CONFIG_DIR="${test_dir}"
cp "${TEST_ROOT}/config-example.txt" "${test_dir}/config.txt"

. "${TEST_ROOT}/scripts/7_upgrade.sh" ''

(
  CONFIG_FILE="${test_dir}/legacy.txt"
  for host in 127.0.0.1 '[::1]'; do
    printf 'POSTGRESQL_EXPOSE_PORT=%s:15432\n' "$host" >"$CONFIG_FILE"
    normalize_postgresql_expose
    assert_eq "$host:15432" "$(get_config POSTGRESQL_EXPOSE_PORT)" 'preflight must preserve the original config'
    assert_eq "$host/15432" "$(bash -c 'echo "$POSTGRESQL_EXPOSE_HOST/$POSTGRESQL_EXPOSE_PORT"')" 'Compose must receive separate host and port'
    migrate_database_expose_config
    assert_eq "$host/15432" "$(get_config POSTGRESQL_EXPOSE_HOST)/$(get_config POSTGRESQL_EXPOSE_PORT)" 'upgrade must persist the same binding'
  done
  set_config POSTGRESQL_EXPOSE_PORT 127.0.0.1:25432
  migrate_database_expose_config
  assert_eq '[::1]' "$(get_config POSTGRESQL_EXPOSE_HOST)" 'an explicit host takes precedence'
)

(
  # Redirect the installer's absolute Docker paths into the fixture.
  bin_dir="${test_dir}/bin"
  BASE_DIR="${test_dir}"
  PROJECT_DIR="${test_dir}"
  mkdir -p "${bin_dir}" "${BASE_DIR}/docker"
  touch "${BASE_DIR}/docker/docker.tar.gz" "${bin_dir}/dockerd"
  printf '#!/bin/sh\necho "Docker version 1.0.0, build old"\n' >"${bin_dir}/docker"
  chmod +x "${bin_dir}/docker"
  eval "$(declare -f upgrade_docker install_docker check_docker_install | sed "s|/usr/local/bin/|${bin_dir}/|g")"
  export PATH="${bin_dir}:${PATH}"
  printf 'echo down >>down-events\nexit "${down_status:-0}"\n' >"${PROJECT_DIR}/jmsctl.sh"
  check_root() { return 0; }
  read_from_input() { confirm="${answer}"; }
  sleep() { :; }
  systemctl() { echo "$*" >>"${test_dir}/stop-events"; return "${stop_status:-0}"; }
  check_docker_start() { :; }
  copy_docker() { echo copied >>"${test_dir}/copies"; }
  answer=n
  upgrade_docker
  [[ ! -e "${test_dir}/copies" ]]
  answer=y
  DOCKER_BIN_SHA256=wrong
  if (upgrade_docker); then fail 'bad Docker package must abort upgrade'; fi
  [[ ! -e "${PROJECT_DIR}/down-events" && ! -e "${test_dir}/stop-events" ]]
  DOCKER_BIN_SHA256=$(file_sha256 "${BASE_DIR}/docker/docker.tar.gz")
  export down_status=1
  if (upgrade_docker); then fail 'failed project shutdown must abort upgrade'; fi
  [[ ! -e "${test_dir}/stop-events" && ! -e "${test_dir}/copies" ]]
  down_status=0
  stop_status=1
  if (upgrade_docker); then fail 'failed Docker shutdown must abort upgrade'; fi
  [[ ! -e "${test_dir}/copies" ]]
  stop_status=0
  upgrade_docker
  assert_eq 'copied' "$(cat "${test_dir}/copies")" 'confirmed upgrade must replace existing Docker binaries once'
)

(
  BASE_DIR="${test_dir}/compose"
  system_dir="${BASE_DIR}/system"
  export DOCKER_CONFIG="${BASE_DIR}/user"
  user_dir="${DOCKER_CONFIG}/cli-plugins"
  mkdir -p "${system_dir}" "${user_dir}" "${BASE_DIR}/docker"
  eval "$(declare -f upgrade_compose check_compose_install | sed -e "s|/usr/local/libexec/docker/cli-plugins|${system_dir}|g")"
  check_root() { return 0; }
  read_from_input() { confirm="${answer}"; }
  docker() {
    local plugin="${user_dir}/docker-compose"
    [[ -f "${plugin}" ]] || plugin="${system_dir}/docker-compose"
    plugin=${extra_plugin:-${plugin}}
    if [[ "$1" == info ]]; then printf '%s\n' "${plugin}"; return; fi
    "${plugin}" "${@:2}"
  }
  write_plugin() {
    printf '#!/bin/sh\necho "%s"\n' "$2" >"$1"
    chmod +x "$1"
  }
  DOCKER_COMPOSE_VERSION=v2.40.3
  write_plugin "${BASE_DIR}/docker/docker-compose" 2.40.3
  check_compose_install
  assert_eq 2.40.3 "$(docker compose version --short)" 'fresh install must install the system plugin'
  write_plugin "${system_dir}/docker-compose" 2.40.30
  check_compose_install
  check_docker_compose
  assert_eq 2.40.30 "$(docker compose version --short)" 'normal install must preserve working Compose'
  chmod -x "${system_dir}/docker-compose"
  if check_compose_install; then fail 'preflight must reject a broken existing plugin'; fi
  chmod +x "${system_dir}/docker-compose"
  extra_plugin="${BASE_DIR}/external-compose"
  write_plugin "${extra_plugin}" 2.39.0
  answer=y
  upgrade_compose
  assert_eq 2.40.30 "$("${system_dir}/docker-compose")" 'external Compose must not trigger a system plugin replacement'
  assert_eq 2.39.0 "$(docker compose version --short)" 'external plugin must remain untouched'
  unset extra_plugin
  answer=n
  upgrade_compose
  assert_eq 2.40.30 "$(docker compose version --short)" 'declining must preserve Compose'
  answer=y
  upgrade_compose
  assert_eq 2.40.3 "$(docker compose version --short)" 'system Compose must be replaced'
  write_plugin "${user_dir}/docker-compose" 2.39.0
  write_plugin "${BASE_DIR}/docker/docker-compose" 2.38.0
  if upgrade_compose; then exit 1; fi
  assert_eq 2.39.0 "$(docker compose version --short)" 'invalid package must preserve active plugin'
  write_plugin "${BASE_DIR}/docker/docker-compose" v2.40.3
  upgrade_compose
  assert_eq v2.40.3 "$(docker compose version --short)" 'user plugin takes precedence over system plugin'
  read_from_input() { exit 1; }
  upgrade_compose
)

check_root() { return 1; }
docker() {
  [[ "${1:-}" == "ps" ]]
}
remove_config KOKO_WEB_PROXY_PORT
remove_config WEB_PROXY_ALLOWED_HOSTS
VERSION=v4.0.0-ce
upgrade_config
assert_eq '5001' "$(get_config KOKO_WEB_PROXY_PORT)" 'upgrade must add the default Koko Web Proxy port'
assert_eq 'localhost,127.0.0.1' "$(get_config WEB_PROXY_ALLOWED_HOSTS)" 'upgrade must add the safe Web Proxy allowlist'
set_config KOKO_WEB_PROXY_PORT 15001
set_config WEB_PROXY_ALLOWED_HOSTS 'example.com,*.example.org,localhost,127.0.0.1'
upgrade_config
assert_eq '15001' "$(get_config KOKO_WEB_PROXY_PORT)" 'upgrade must preserve a custom Koko Web Proxy port'
assert_eq 'example.com,*.example.org,localhost,127.0.0.1' "$(get_config WEB_PROXY_ALLOWED_HOSTS)" 'upgrade must preserve a custom Web Proxy allowlist'
printf 'PASS: upgrade adds and preserves Koko Web Proxy configuration\n'

(
  # Run the same config migration as a real upgrade, with Docker stubbed above.
  export JS_CONFIG_DIR="$test_dir/tls"
  mkdir -p "$JS_CONFIG_DIR"
  cp "$CONFIG_FILE" "$JS_CONFIG_DIR/config.txt"
  CONFIG_FILE="$JS_CONFIG_DIR/config.txt"
  export VERSION=v5.3.0-ee JUMPGATE_BUNDLED=1 USE_XPACK=1
  unset VERIFY_EXTERNAL_SSL
  remove_config VERIFY_EXTERNAL_SSL
  upgrade_config
  assert_eq '0' "$(has_config VERIFY_EXTERNAL_SSL)" 'EE must inherit Core external TLS verification'
  for value in true false; do
    set_config VERIFY_EXTERNAL_SSL "$value"
    upgrade_config
    assert_eq "$value" "$(get_config VERIFY_EXTERNAL_SSL)" 'preserve an explicit verification policy'
  done
  VERSION=v5.3.0-ce
  USE_XPACK=0
  JUMPGATE_BUNDLED=0
  remove_config VERIFY_EXTERNAL_SSL
  upgrade_config
  assert_eq 'false' "$(get_config VERIFY_EXTERNAL_SSL)" 'legacy upgrade behavior must remain unchanged'
)
printf 'PASS: EE gateway upgrades retain the external TLS verification policy\n'

(
  docker_calls="${test_dir}/obsolete-docker-calls"
  mock_container_names=$'jms_lion\njms_facelive\njms_panda\njms_xrdp\njms_lion_backup\njms_core\njms_postgresql'
  fail_action=''
  docker() {
    printf '%s\n' "$*" >>"${docker_calls}"
    case "$1" in
      ps) printf '%s\n' "${mock_container_names}" ;;
      stop|rm) [[ "$*" != "${fail_action}" ]] ;;
      *) return 1 ;;
    esac
  }
  export USE_XPACK=1 XRDP_ENABLED=0
  remove_obsolete_containers
  expected_calls=$'ps -a --format {{.Names}}\nstop jms_facelive\nrm jms_facelive\nstop jms_panda\nrm jms_panda\nstop jms_xrdp\nrm jms_xrdp'
  assert_eq "${expected_calls}" "$(cat "${docker_calls}")" 'cleanup must remove only exact obsolete container names'

  mock_container_names=jms_xrdp
  XRDP_ENABLED=1
  : >"${docker_calls}"
  remove_obsolete_containers
  assert_eq 'ps -a --format {{.Names}}' "$(cat "${docker_calls}")" 'explicitly enabled enterprise XRDP must be preserved'
  USE_XPACK=0
  : >"${docker_calls}"
  remove_obsolete_containers
  assert_contains "$(cat "${docker_calls}")" 'rm jms_xrdp' 'XRDP must be removed outside the enterprise edition'

  mock_container_names=''
  : >"${docker_calls}"
  remove_obsolete_containers
  assert_eq 'ps -a --format {{.Names}}' "$(cat "${docker_calls}")" 'cleanup must succeed when obsolete containers are already absent'

  mock_container_names=jms_facelive
  for fail_action in 'stop jms_facelive' 'rm jms_facelive'; do
    if remove_obsolete_containers; then
      fail "cleanup must propagate failure: ${fail_action}"
    fi
  done
  docker() { return 1; }
  if remove_obsolete_containers; then
    fail 'cleanup must propagate Docker listing failure'
  fi
)
printf 'PASS: upgrade cleans obsolete containers and preserves enabled XRDP\n'

(
  calls="${test_dir}/bundled-container-calls"
  declare -A legacy_ids=([celery]=old-celery [chen]=old-chen [kael]=old-kael [lion]=old-lion [magnus]=old-magnus [nec]=old-nec [video-worker]=old-video-worker)
  fail_action=''
  docker() {
    case "$1" in
      ps)
        for service in celery chen kael lion magnus nec video-worker; do
          if [[ "$*" == "ps -aq --filter name=^/jms_${service}$ --filter label=com.docker.compose.project=jms --filter label=com.docker.compose.service=${service}" ]]; then
            echo "${legacy_ids[${service}]:-}"
            return 0
          fi
        done
        fail "unexpected container selection: $*" ;;
      update|stop)
        echo "$*" >>"${calls}"
        [[ "$*" != "${fail_action}" ]] ;;
      rm)
        echo "$*" >>"${calls}"
        [[ $# == 2 && "$*" != "${fail_action}" ]] || return 1
        local removed_service=${2#old-}
        unset 'legacy_ids[$removed_service]' ;;
      *) fail "unexpected container operation: $*" ;;
    esac
  }
  core_stop=$'update --restart=no old-celery\nstop old-celery'
  koko_stop=$'update --restart=no old-chen\nstop old-chen\nupdate --restart=no old-kael\nstop old-kael\nupdate --restart=no old-lion\nstop old-lion'
  razor_stop=$'update --restart=no old-magnus\nstop old-magnus\nupdate --restart=no old-nec\nstop old-nec'
  expected="${core_stop}"$'\n'"${koko_stop}"$'\n'"${razor_stop}"$'\nupdate --restart=no old-video-worker\nstop old-video-worker'
  : >"${calls}"
  retire_merged_services stop core
  assert_eq "${core_stop}" "$(cat "${calls}")" 'a Core cutover must stop only the old Celery container'
  : >"${calls}"
  retire_merged_services stop razor
  assert_eq "${razor_stop}" "$(cat "${calls}")" 'a Razor cutover must stop only old Magnus and NEC containers'
  : >"${calls}"
  retire_merged_services stop kael
  assert_eq $'update --restart=no old-kael\nstop old-kael' "$(cat "${calls}")" 'a named stop must affect only that legacy container'
  for attempt in 1 2; do
    : >"${calls}"
    retire_merged_services stop
    assert_eq "${expected}" "$(cat "${calls}")" 'legacy containers must stay stopped across upgrades and daemon restarts'
  done
  for fail_action in 'stop old-celery' 'update --restart=no old-lion' 'stop old-lion' 'stop old-nec'; do
    if retire_merged_services stop; then fail "upgrade ignored failure: ${fail_action}"; fi
  done
  fail_action='rm old-kael'
  : >"${calls}"
  if retire_merged_services remove; then fail 'upgrade ignored a container removal failure'; fi
  assert_eq $'rm old-celery\nrm old-chen\nrm old-kael' "$(cat "${calls}")"
  fail_action=''
  : >"${calls}"
  retire_merged_services remove
  assert_eq $'rm old-kael\nrm old-lion\nrm old-magnus\nrm old-nec\nrm old-video-worker' "$(cat "${calls}")" 'retry must remove only the remaining containers without removing volumes'
  : >"${calls}"
  retire_merged_services stop
  retire_merged_services remove
  [[ ! -s "${calls}" ]] || fail 'missing legacy containers must be skipped'
)
printf 'PASS: upgrade stops and removes the old Core, KoKo and Razor component containers and preserves their volumes\n'

(
  export NAMESPACE=registry.example:5000/team/jumpserver/
  ns=${NAMESPACE%/}
  calls="${test_dir}/image-cleanup-calls"
  docker() {
    case "$1 $2" in
      'images --no-trunc')
        local ref
        for ref in "${images_on_host[@]}"; do
          [[ "${ref%:*}" != "${*: -1}" ]] || printf '%s %s\n' "$ref" "${ref##*:}"
        done
        return 0 ;;
      'ps -a') return 0 ;;
    esac
    printf '%s\n' "$*" >>"${calls}"
    case "$1" in
      images) printf '%s\n' "${images_on_host[@]}" ;;
      rmi)
        if [[ "${*: -1}" == "${vanished_image:-}" ]]; then
          echo "Error response from daemon: No such image: ${*: -1}" >&2
          return 1
        fi ;;
      *) fail "unexpected Docker command: $*" ;;
    esac
    [[ "$1" != "${fail_action:-}" ]]
  }
  images_on_host=(
    "${ns}/core:v5.1.1" "${ns}/core:v5.1.10" "${ns}/core:v5.1.1-ee"
    "${ns}/ansible-executor:v5.1.1" "${ns}/ansible-executor:v5.1.10"
    "${ns}/nested/core:v5.1.1" "other${ns}/core:v5.1.1" "postgres:16"
  )
  list_call='images --format {{.Repository}}:{{.Tag}}'
  clean_images v5.1.1 v5.1.10 <<<y
  assert_eq "${list_call}"$'\n'"rmi -f ${ns}/core:v5.1.1"$'\n'"rmi ${ns}/ansible-executor:v5.1.1" "$(cat "${calls}")"

  : >"${calls}"
  clean_images v5.1.1 v5.1.10 <<<n
  assert_eq "${list_call}" "$(cat "${calls}")" 'declining cleanup must preserve all tags'
  : >"${calls}"
  clean_images v5.1.1 v5.1.1 </dev/null
  [[ ! -s "${calls}" ]] || fail 'same-version upgrades must skip cleanup'

  images_on_host=("${ns}/core:v5.1.1-ce" "${ns}/ansible-executor:v5.1.1" "${ns}/ansible-executor:v5.1.10")
  clean_images v5.1.1-ce v5.1.1-ee <<<y
  assert_eq "${list_call}"$'\n'"rmi -f ${ns}/core:v5.1.1-ce" "$(cat "${calls}")" 'edition changes must preserve the shared executor tag'
  : >"${calls}"
  clean_images v5.1.1-ce v5.1.10-ce <<<y
  assert_eq "${list_call}"$'\n'"rmi -f ${ns}/core:v5.1.1-ce"$'\n'"rmi ${ns}/ansible-executor:v5.1.1" "$(cat "${calls}")"
  : >"${calls}"
  vanished_image="${ns}/core:v5.1.1-ce"
  output=$(clean_images v5.1.1-ce v5.1.10-ce <<<y 2>&1)
  assert_contains "${output}" "Image not found, skipping: ${vanished_image}"
  assert_contains "$(cat "${calls}")" "rmi ${ns}/ansible-executor:v5.1.1"
  unset vanished_image

  for fail_action in images rmi; do
    if clean_images v5.1.1-ce v5.1.10-ce <<<y; then fail "ignored docker ${fail_action} failure"; fi
  done
  unset fail_action
  : >"${calls}"
  images_on_host=('mariadb:10.6' "${ns}/core:v5.1.10-ce")
  output=$(clean_images v5.1.1-ce v5.1.10-ce </dev/null 2>&1)
  assert_contains "${output}" "No images eligible for cleanup in ${ns} for version v5.1.1-ce"
  assert_eq "${list_call}" "$(cat "${calls}")"
)
printf 'PASS: old image cleanup respects exact tags, namespaces and confirmation\n'

(
  export NAMESPACE=jumpserver
  repo="$NAMESPACE/ansible-executor"
  calls="$test_dir/executor-cleanup"
  aliases=(
    "$repo:v5.3.0" "$repo:v5.3.0-rc22" "$repo:v5.3.0-rc23" "$repo:v5.4.0-beta9"
    "$repo:v5.4.0-rc7" "$repo:v5.4.0-rc10" "$repo:v5.4.0-rc11" "$repo:v5.4.0"
    "$repo:latest" "$repo:custom" "$repo:v5.4.0-rc.10" "$repo:v5.4.0-rc02"
    "$repo:v5.3.0-rc20" "$repo:v5.3.0-rc21"
  )
  docker() {
    case "$1 ${2:-}" in
      'images --format') printf '%s\n' "${aliases[@]}" "$repo:v5.2.0" "$NAMESPACE/core:v5.3.0-ee" "other/ansible-executor:v5.3.0-rc23" ;;
      'images --no-trunc')
        [[ "${*: -1}" == "$repo" ]] || return 1
        local ref
        for ref in "${aliases[@]}"; do
          if [[ -n "${target_missing:-}" && "$ref" == "$repo:v5.4.0-rc10" ]]; then continue; fi
          printf 'sha256:shared %s\n' "${ref##*:}"
        done
        printf 'sha256:other v5.2.0\n' ;;
      'ps -a')
        [[ -z "${ps_failed:-}" ]] || return 1
        printf '%s\n' "$repo:v5.3.0-rc22" "docker.io/$repo:v5.3.0-rc21" "index.docker.io/$repo:v5.3.0-rc20" ;;
      'rmi '*) printf '%s\n' "${*: -1}" >>"$calls" ;;
      *) fail "unexpected Docker command: $*" ;;
    esac
  }
  target=v5.4.0-rc10
  expected=$(printf '%s\n' "$repo:v5.3.0-rc23" "$repo:v5.4.0-beta9" "$repo:v5.4.0-rc7")
  clean_images v5.3.0-ee "$target-ee" <<<y
  assert_eq "$repo:v5.3.0"$'\n'"$expected"$'\n'"$NAMESPACE/core:v5.3.0-ee" "$(cat "$calls")" 'remove only obsolete release aliases of the target image'
  : >"$calls"
  clean_images v5.3.0-ee "$target-ee" '' jumpgate <<<y
  assert_eq "$expected" "$(cat "$calls")" 'a gateway upgrade must keep the entire previous release'
  : >"$calls"
  clean_images v5.3.0-ee "$target-ee" <<<n
  [[ ! -s "$calls" ]] || fail 'declining cleanup removed executor tags'
  target_missing=1 clean_images v5.3.0-ee "$target-ee" '' jumpgate </dev/null
  [[ ! -s "$calls" ]] || fail 'missing target must not trigger alias cleanup'
  if ps_failed=1 clean_images v5.3.0-ee "$target-ee" <<<y; then fail 'ignored container listing error'; fi
  [[ ! -s "$calls" ]] || fail 'unknown container references must prevent cleanup'
  (
    read_from_input() { confirm=y; target_missing=1; }
    clean_images v5.3.0-ee "$target-ee" '' nginx
  )
  [[ ! -s "$calls" ]] || fail 'tags must be rechecked after confirmation'

  target=v5.4.0
  clean_images v5.4.0-rc10-ce "$target-ce" <<<y
  expected=$(printf '%s\n' "$repo:v5.3.0" "$expected" "$repo:v5.4.0-rc10" "$repo:v5.4.0-rc11" "$repo:v5.4.0-rc.10")
  assert_eq "$expected" "$(cat "$calls")" 'a stable release follows its release candidates'
)
printf 'PASS: executor cleanup preserves active, unrelated and rollback tags sharing an image ID\n'

log_error() { :; }
gettext() { printf '%s\n' "$1"; }

verify_upgrade_version v3.10.11
if verify_upgrade_version v3.10.10; then
  fail 'versions below the minimum upgrade version must be rejected'
fi
if verify_upgrade_version ''; then
  fail 'an empty current version must be rejected'
fi
printf 'PASS: upgrade version preflight handles boundary values\n'

STATIC_ENV="${test_dir}/static.env"
printf 'export VERSION=old-version\n' >"${STATIC_ENV}"
VERSION=v4.0.0-ce
persist_installer_version
assert_eq 'export VERSION=v4.0.0-ce' "$(<"${STATIC_ENV}")" 'version persistence must be atomic and exact'
printf 'PASS: installer version persistence writes the final version\n'

test_volume_dir="${test_dir}/volume"
mkdir -p "${test_volume_dir}/video/data"
printf 'recording\n' >"${test_volume_dir}/video/data/sample"
get_config() {
  if [[ "$1" == "VOLUME_DIR" ]]; then
    printf '%s\n' "${test_volume_dir}"
  else
    printf '%s\n' "${2:-}"
  fi
}
migrate_data_folder
[[ -f "${test_volume_dir}/video-worker/data/sample" ]] || fail 'video-worker data was not migrated'
[[ -L "${test_volume_dir}/video" ]] || fail 'legacy video data path must remain as a rollback-compatible symlink'
printf 'PASS: video-worker data migration remains rollback compatible\n'
