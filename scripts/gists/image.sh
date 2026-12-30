#!/usr/bin/env bash

function get_db_images() {
  get_db_info "image"
}

function is_external_db_image() {
  external_db_host "$(get_config DB_HOST)" &&
    get_db_images | grep -Fxq -- "$1"
}

function report_image_failure() {
  local image=$1 message=$2

  # Upgrades defer unavailable external database clients to the backup prompt.
  # Built-in databases and application images remain required.
  if [[ "${ALLOW_MISSING_DB_IMAGE:-0}" == "1" ]] && is_external_db_image "${image}"; then
    log_warn "${message}. External database backup image ${image} could not be prepared; continuing to the backup step."
    return 0
  fi
  echo_red "${message}"
  return 1
}

function reuse_local_db_image() {
  local image=$1

  # New offline packages bundle the default PostgreSQL image. Existing
  # databases may reuse their local image when no matching archive is bundled.
  case "${image}" in
    mysql:8.0|mariadb:10.6) ;;
    postgres:*)
      if ! is_external_db_image "${image}"; then
        [[ -n "$(get_internal_postgresql_data_version)" && ( "${image}" == "$(get_db_images)" || ( "${POSTGRESQL_MAJOR_UPGRADE:-0}" == 1 && "${image}" == postgres:18.7-trixie ) ) ]] || return 1
      fi
      ;;
    *) is_external_db_image "$image" && docker image inspect "$image" &>/dev/null; return $? ;;
  esac
  if docker image inspect "${image}" &>/dev/null; then
    return 0
  fi
  [[ "${image}" != postgres:* ]] || return 1
  if docker image inspect "jumpserver/${image}" &>/dev/null; then
    docker tag "jumpserver/${image}" "${image}"
    return $?
  fi
  return 1
}

function get_image_namespace() {
  local namespace

  namespace=$(get_config_or_env NAMESPACE jumpserver)
  namespace=${namespace%/}
  echo "${namespace:-jumpserver}"
}

function get_image_pull_prefix() {
  local image_pull_prefix registry

  image_pull_prefix=$(get_config_or_env IMAGE_PULL_PREFIX)
  if [[ -n "${image_pull_prefix}" ]]; then
    echo "${image_pull_prefix%/}"
    return 0
  fi

  # Compatibility for existing CI jobs. REGISTRY historically meant the
  # registry root containing the jumpserver namespace.
  registry=$(get_config_or_env REGISTRY)
  if [[ -n "${registry}" ]]; then
    echo "${registry%/}/jumpserver"
  fi
}

function emit_image_mapping() {
  local source_image=$1 target_image=$2 exact_source=${3:-0}

  printf '%s\t%s\t%s\n' "${source_image}" "${target_image}" "${exact_source}"
}

function emit_app_image_mapping() {
  local service=$1 namespace=$2 override
  if [[ "$service" == jdmc ]]; then
    override=$(get_jdmc_image_override)
    if [[ -n "$override" ]]; then
      emit_image_mapping "$override" "$override" 1
      return
    fi
  fi
  emit_image_mapping "jumpserver/${service}:${VERSION}" "${namespace}/${service}:${VERSION}"
}

function get_image_mappings() {
  local use_xpack enabled_services service image db_images namespace executor_tag
  local core_image_added=false koko_included=0 razor_included=0 web_included=0

  use_xpack=$(get_config_or_env USE_XPACK)
  namespace=$(get_image_namespace)
  if [[ ${image_scope:-all} == private-access ]]; then
    # JDMC needs both images before it may stop a node with private ingress.
    emit_app_image_mapping core "$namespace"
    emit_app_image_mapping web "$namespace"
    return
  fi
  if [[ ${image_scope:-all} == jdmc ]]; then
    emit_app_image_mapping jdmc "$namespace"
    return
  fi
  emit_image_mapping "redis:8.10.3-trixie" "redis:8.10.3-trixie"
  db_images=$(get_db_images) || return 1
  while IFS= read -r image; do
    [[ -z "$image" ]] || emit_image_mapping "$image" "$image"
  done <<<"$db_images"
  if [[ "${POSTGRESQL_MAJOR_UPGRADE:-0}" == 1 && "$(get_config DB_ENGINE)" == postgresql &&
    "$(get_config DB_HOST)" == postgresql && "$db_images" != postgres:18.7-trixie ]]; then
    emit_image_mapping postgres:18.7-trixie postgres:18.7-trixie
  fi

  enabled_services=${OFFLINE_IMAGE_SERVICES:-$(get_enabled_services)}
  enabled_services=${enabled_services//,/ }

  for service in ${enabled_services}; do
    # Older offline build lists may request a bundled component by name.
    case "${service}" in
      chen|kael|lion|koko)
        [[ "${koko_included}" == 0 ]] || continue
        service=koko
        koko_included=1
        ;;
      magnus|nec|razor)
        [[ "${use_xpack}" == "1" && "${razor_included}" == 0 ]] || continue
        service=razor
        razor_included=1
        ;;
    esac
    case "${service}" in
      web|jumpgate|jumpwaf)
        [[ "$web_included" == 0 ]] || continue
        web_included=1
        emit_app_image_mapping web "$namespace"
        ;;
      "" | jdmc | panda | video | video-worker)
        ;;
      core|celery)
        [[ "$core_image_added" == false ]] || continue
        emit_app_image_mapping core "$namespace"
        core_image_added=true
        ;;
      ansible-executor)
        executor_tag=$(get_ansible_executor_tag) || return 1
        emit_image_mapping \
          "jumpserver/ansible-executor:${executor_tag}" \
          "${namespace}/ansible-executor:${executor_tag}"
        ;;
      *)
        emit_app_image_mapping "$service" "$namespace"
        ;;
    esac
  done

  if [[ "${use_xpack}" == "1" && "${VERSION:-}" != *-ce ]]; then
    # Distribution archives for remote hosts. Never add them to the runtime
    # list through OFFLINE_IMAGE_SERVICES or a stale local service toggle.
    if [[ "${INCLUDE_PANDA_IMAGE:-0}" == "1" ]]; then
      emit_image_mapping "jumpserver/panda:${VERSION}" "${namespace}/panda:${VERSION}"
    fi
    if [[ "${INCLUDE_VIDEO_WORKER_IMAGE:-0}" == 1 && "${VERSION:-}" == *-ee ]]; then
      emit_image_mapping "jumpserver/video-worker:${VERSION}" "${namespace}/video-worker:${VERSION}"
    fi
  fi
  if should_include_openbao_image; then
    image=$(get_openbao_image)
    emit_image_mapping "${image}" "${image}"
  fi
  if [[ ${image_scope:-all} != business ]] && is_jdmc_enabled; then
    emit_app_image_mapping jdmc "$namespace"
  fi
}

function get_pull_images() {
  local source_image target_image exact_source
  local -a images=()

  local mappings
  mappings=$(get_image_mappings) || return 1
  while IFS=$'\t' read -r source_image target_image exact_source; do
    [[ -n "${source_image}" ]] && images+=("${source_image}")
  done <<<"$mappings"

  echo "${images[@]}"
}

function remove_local_image() {
  local image=$1 output status=0
  shift

  # The tag can disappear between listing images and confirming cleanup.
  output=$(docker rmi "$@" "${image}" 2>&1) || status=$?
  if [[ "${output}" != *$'\n'* ]]; then
    case "${output}" in
      "Error response from daemon: No such image: "*|"No such image: "*|"WARNING: No such image: "*)
        log_warn "Image not found, skipping: ${image}"
        return 0
        ;;
    esac
  fi
  if (( status != 0 )); then
    log_error "Failed to remove image ${image}: ${output:-docker rmi exited with status ${status}}"
    return 1
  fi
  printf '%s\n' "${output}"
}

function get_images() {
  local source_image target_image exact_source
  local -a images=()

  local mappings
  mappings=$(get_image_mappings) || return 1
  while IFS=$'\t' read -r source_image target_image exact_source; do
    [[ -n "${target_image}" ]] && images+=("${target_image}")
  done <<<"$mappings"

  echo "${images[@]}"
}

function get_offline_image_manifest() {
  local SKIP_BACKUP_DB=1
  local INCLUDE_PANDA_IMAGE=${INCLUDE_PANDA_IMAGE:-1}
  local INCLUDE_VIDEO_WORKER_IMAGE=${INCLUDE_VIDEO_WORKER_IMAGE:-1}
  get_resolved_image_mappings
}

function get_resolved_image_mappings() {
  local source_image target_image exact_source resolved_source
  local mappings
  mappings=$(get_image_mappings) || return 1
  while IFS=$'\t' read -r source_image target_image exact_source; do
    [[ -n "${source_image}" && -n "${target_image}" ]] || continue
    if [[ "${exact_source}" == "1" ]]; then
      resolved_source=${source_image}
    else
      resolved_source=$(get_image_full_path "${source_image}")
    fi
    printf '%s\t%s\n' "${resolved_source}" "${target_image}"
  done <<<"$mappings"
}

function image_has_prefix() {
  case "$1" in
    jumpserver/*) echo "1" ;;
    *) echo "0" ;;
  esac
}

function image_uses_mirror_prefix() {
  image=$1

  # Infrastructure images are pulled directly from Docker Hub. Only
  # JumpServer application images and the remaining third-party images use
  # the configured internal mirror.
  case "${image}" in
    redis|redis:*|redis@*|postgres|postgres:*|postgres@*|openbao|openbao:*|openbao@*|openbao/openbao|openbao/openbao:*|openbao/openbao@*)
      echo "0"
      return
      ;;
  esac

  if [[ "${image}" != */* || $(image_has_prefix "${image}") == "1" ]]; then
    echo "1"
  else
    echo "0"
  fi
}

function image_is_registry_qualified() {
  local image=$1 first_component

  [[ "${image}" == */* ]] || return 1
  first_component=${image%%/*}
  [[ "${first_component}" == "localhost" ||
    "${first_component}" == *.* ||
    "${first_component}" == *:* ]]
}

function check_image_exists() {
  image=$1
  if docker image inspect -f '{{ .Id }}' "$image" &>/dev/null; then
    echo "1"
  else
    echo "0"
  fi
}

function get_image_full_path() {
  local image=$1 image_pull_prefix image_pull_scope
  local docker_image_mirror docker_image_prefix
  local full_image_path app

  if image_is_registry_qualified "${image}"; then
    echo "${image}"
    return 0
  fi

  image_pull_prefix=$(get_image_pull_prefix)
  image_pull_scope=$(get_config_or_env IMAGE_PULL_SCOPE jumpserver)
  if [[ -n "${image_pull_prefix}" ]]; then
    if [[ "${image_pull_scope}" == "all" || $(image_has_prefix "${image}") == "1" ]]; then
      app=${image##*/}
      echo "${image_pull_prefix}/${app}"
    else
      # Infrastructure images retain their own registry and namespace.
      echo "${image}"
    fi
    return 0
  fi

  # Compatibility with the previous mirror configuration.
  docker_image_mirror=$(get_config_or_env DOCKER_IMAGE_MIRROR)
  docker_image_prefix=$(get_config_or_env DOCKER_IMAGE_PREFIX)
  if [[ "${docker_image_mirror}" == "1" ]]; then
    if [[ -z "${docker_image_prefix}" ]]; then
      docker_image_prefix="registry.cn-beijing.aliyuncs.com/jumpservice"
    fi
  fi

  full_image_path="${image}"
  if [[ -n "${docker_image_prefix}" ]]; then
    if [[ $(image_uses_mirror_prefix "${image}") != "1" ]]; then
      full_image_path="${image}"
    elif echo "${docker_image_prefix}" | grep -q "/";then
      app=${image##*/}
      full_image_path="${docker_image_prefix%/}/${app}"
    elif [[ $(image_has_prefix "${image}") != "1" ]]; then
      full_image_path="${docker_image_prefix}/jumpserver/${image}"
    else
      full_image_path="${docker_image_prefix}/${image}"
    fi
  fi

  echo "${full_image_path}"
}

function pull_image() {
  local image=$1 requested_target=${2:-} exact_source=${3:-0}
  local full_image_path pull_args to_image image_pull_policy namespace

  if [[ "${exact_source}" == "1" ]]; then
    full_image_path="${image}"
  else
    full_image_path=$(get_image_full_path "${image}")
  fi
  image_pull_policy=$(get_config_or_env 'IMAGE_PULL_POLICY')

  pull_args=""
  case "${BUILD_ARCH}" in
    "x86_64") pull_args="--platform linux/amd64" ;;
    "aarch64") pull_args="--platform linux/arm64" ;;
    "loongarch64") pull_args="--platform linux/loong64" ;;
    "s390x") pull_args="--platform linux/s390x" ;;
  esac

  echo "[${image}] pulling"

  if [[ "${full_image_path}" != "${image}" ]]; then
    echo "  -> [${full_image_path}]"
  fi

  echo "$(check_image_exists "${image}")"
  if [[ -n "${requested_target}" ]]; then
    to_image="${requested_target}"
  else
    to_image="${image}"
  fi
  if [[ -z "${requested_target}" && "${to_image}" == jumpserver/* ]]; then
    namespace=$(get_image_namespace)
    to_image="${namespace}/${to_image#jumpserver/}"
  fi
  if [[ "$(check_image_exists "${full_image_path}")" != "1" || "${image_pull_policy}" == "Always" ||
        "${image}" == */ansible-executor:* ]]; then
    if ! docker pull -q ${pull_args} "${full_image_path}"; then
      echo "[${image}] pull failed" >&2
      return 1
    fi
  fi
  
  if [[ "${full_image_path}" != "${to_image}" ]]; then
    if ! docker tag "${full_image_path}" "${to_image}"; then
      echo "[${image}] tag failed: ${full_image_path} -> ${to_image}" >&2
      return 1
    fi
  fi
  echo ""
  return 0
}


function pull_images() {
  local source_image target_image pid
  local INCLUDE_PANDA_IMAGE=${INCLUDE_PANDA_IMAGE:-0}
  local INCLUDE_VIDEO_WORKER_IMAGE=${INCLUDE_VIDEO_WORKER_IMAGE:-0}
  local pull_failed=0
  local -a pids=()

  local mappings
  mappings=$(get_resolved_image_mappings) || return 1
  trap 'kill ${pids[*]}' SIGINT SIGTERM
  while IFS=$'\t' read -r source_image target_image; do
    [[ -n "${source_image}" && -n "${target_image}" ]] || continue
    (
      pull_image "${source_image}" "${target_image}" 1 ||
        report_image_failure "${target_image}" "Failed to pull Docker image: ${target_image}"
    ) &
    pids+=("$!")
  done <<<"$mappings"
  for pid in "${pids[@]}"; do
    if ! wait "${pid}"; then
      pull_failed=1
    fi
  done

  trap - SIGINT SIGTERM
  return "${pull_failed}"
}

function prepare_virtualapp_resources() {
  local panda_image panda_filename volume_dir

  [[ "$(get_config_or_env USE_XPACK)" == "1" ]] || return 0
  panda_image="$(get_image_namespace)/panda:${VERSION}"

  panda_filename="${panda_image##*/}.zst"
  if [[ ! -f "${SCRIPT_DIR}/images/${panda_filename}" &&
    ! -f "${SCRIPT_DIR}/images/${panda_filename/:/_}" &&
    ! -f "${SCRIPT_DIR}/docker/docker.tar.gz" ]]; then
    return 0
  fi

  volume_dir=$(get_config VOLUME_DIR)
  if [[ -z "${volume_dir}" ]]; then
    log_error "VOLUME_DIR is required for virtual app resources"
    return 1
  fi
  bash "${SCRIPT_DIR}/virtualapp_resources.sh" \
    "${SCRIPT_DIR}/images" "${SCRIPT_DIR}/docker/docker.tar.gz" \
    "${volume_dir}/core/data/virtualapp" "${panda_image}" \
    "${DOCKER_VERSION}" "${DOCKER_BIN_SHA256:-}"
}
