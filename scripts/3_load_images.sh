#!/usr/bin/env bash
#
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"

. "${BASE_DIR}/utils.sh"

cd "${BASE_DIR}" || return
IMAGE_DIR="images"

has_offline_images() {
  [[ "${OFFLINE_INSTALL:-0}" == 1 ]] || compgen -G "$IMAGE_DIR/*.zst" >/dev/null
}

function load_image_files() {
  local load_failed=0 alternate_id installed_id is_gateway checksum

  if [[ "${1:-}" == --gateway-only ]]; then images=$(gateway_image); else images=$(get_images) || return 1; fi
  for image in ${images}; do
    filename=$(basename "${image}").zst
    filename_windows=${filename/:/_}
    if [[ -f ${IMAGE_DIR}/${filename_windows} ]]; then
      filename=${filename_windows}
    fi
    if [[ ! -f ${IMAGE_DIR}/${filename} ]]; then
      if reuse_local_db_image "${image}"; then
        echo "${image}: $(gettext 'Docker image loaded, skipping')"
        continue
      fi
      # External backup clients are optional. Still load a supplied archive.
      is_external_db_image "$image" && continue
      report_image_failure "${image}" "$(gettext 'Docker image not found'): ${IMAGE_DIR}/${filename}" || load_failed=1
      continue
    fi

    echo -n "${image} <= ${IMAGE_DIR}/${filename} "
    sha256_filename=$(basename "${image}").sha256
    sha256_path=${IMAGE_DIR}/${sha256_filename}
    if [[ ! -f "${sha256_path}" ]]; then
      echo
      report_image_failure "${image}" "$(gettext 'Docker image ID file not found'): ${sha256_path}" || load_failed=1
      continue
    fi

    image_id=$(docker image inspect -f "{{.ID}}" "${image}" 2>/dev/null || echo "")
    saved_id=$(cat "${sha256_path}")
    if [[ -z "${saved_id}" ]]; then
      echo
      report_image_failure "${image}" "$(gettext 'Docker image ID file is empty'): ${sha256_path}" || load_failed=1
      continue
    fi

    alternate_id='' is_gateway=0
    if gateway_bundled && [[ "$image" == */web:* ]]; then
      is_gateway=1
      if [[ -f "${sha256_path%.sha256}.config.sha256" ]]; then
        alternate_id=$(cat "${sha256_path%.sha256}.config.sha256")
        if [[ ! "$alternate_id" =~ ^sha256:[a-f0-9]{64}$ ]]; then
          log_error "Invalid image config digest for $image"
          load_failed=1
          continue
        fi
      fi
    fi
    if [[ -z "$image_id" || ( "$image_id" != "$saved_id" && "$image_id" != "$alternate_id" ) ]]; then
      echo
      if [[ "$is_gateway" == 1 && -f "$IMAGE_DIR/$filename.sha256" ]]; then
        checksum=$(awk 'NR==1{print $1}' "$IMAGE_DIR/$filename.sha256")
        if [[ ! "$checksum" =~ ^[a-f0-9]{64}$ ]] ||
           ! printf '%s  %s\n' "$checksum" "$IMAGE_DIR/$filename" | sha256sum -c --status; then
          log_error "Invalid gateway archive checksum: $filename"
          load_failed=1
          continue
        fi
      fi
      if ! docker load <"${IMAGE_DIR}/${filename}"; then
        report_image_failure "${image}" "$(gettext 'Error loading image'): ${filename}" || load_failed=1
      elif ! docker image inspect "${image}" &>/dev/null; then
        report_image_failure "${image}" "$(gettext 'Docker image not found after loading'): ${image}" || load_failed=1
      elif [[ "$is_gateway" == 1 ]]; then
        installed_id=$(docker image inspect -f '{{.Id}}' "$image" 2>/dev/null || true)
        if [[ -z "$installed_id" || ( "$installed_id" != "$saved_id" && "$installed_id" != "$alternate_id" ) ]]; then
          log_error "Gateway image ID differs from the offline manifest: $image"
          load_failed=1
        fi
      fi
    else
      echo "$(gettext 'Docker image loaded, skipping')"
    fi
  done
  return "${load_failed}"
}

function main() {
  # An upgrade can target a different tag from the one in static.env.
  local -x VERSION=${1:-${VERSION}}
  # Panda and Video Worker belong to remote nodes, even if packaging flags are inherited.
  local INCLUDE_PANDA_IMAGE=0 INCLUDE_VIDEO_WORKER_IMAGE=0 image_scope=${2:-all}
  case "$image_scope" in
    all|business) ;;
    jdmc) is_jdmc_enabled || return 1 ;;
    private-access)
      gateway_enabled || return 1
      local DEFER_VIRTUALAPP_RESOURCES=1
      ;;
    *) log_error "Unknown image group: $image_scope"; return 2 ;;
  esac
  check_jdmc_deployment || return 1
  if has_offline_images; then
    load_image_files || return 1
  else
    pull_images || return 1
  fi
  if [[ "$image_scope" != jdmc && "${DEFER_VIRTUALAPP_RESOURCES:-0}" != 1 ]]; then
    prepare_video_worker_resource || return 1
  fi
  if [[ "$image_scope" != jdmc && "${DEFER_VIRTUALAPP_RESOURCES:-0}" != 1 ]] && ! prepare_virtualapp_resources; then
    log_warn 'Virtual app offline resources could not be prepared; installation will continue. Existing resources have been kept.'
  fi
  echo_done
}

if [[ "$0" == "${BASH_SOURCE[0]}" ]]; then
  if [[ "${1:-}" == --gateway-only ]]; then
    gateway_enabled || exit 1
    if has_offline_images; then
      load_image_files --gateway-only
    elif ! docker image inspect "$(gateway_image)" >/dev/null 2>&1; then
      docker pull "$(gateway_image)"
    fi
  else
    main "$@"
  fi
fi
