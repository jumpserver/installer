#!/usr/bin/env bash
#
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"

. "${BASE_DIR}/utils.sh"

IMAGE_DIR="${BASE_DIR}/images"
# JDMC validates the installer tree, including downloaded Docker and image files.
umask go-w

function file_sha256() {
  local file=$1
  if command -v sha256sum &>/dev/null; then
    sha256sum "${file}" | awk '{print $1}'
  elif command -v shasum &>/dev/null; then
    shasum -a 256 "${file}" | awk '{print $1}'
  else
    log_error "sha256sum or shasum is required to verify downloads"
    return 1
  fi
}

function verify_sha256() {
  local file=$1 expected=$2 actual
  if [[ -z "${expected}" ]]; then
    log_error "No SHA-256 checksum is configured for ${file}"
    return 1
  fi
  actual=$(file_sha256 "${file}") || return 1
  if [[ "${actual}" != "${expected}" ]]; then
    log_error "SHA-256 verification failed for ${file}"
    return 1
  fi
}

function download() {
  local url=$1
  local target_path=$2
  local expected_sha256=$3

  parent_dir=$(dirname "${target_path}")
  if [[ ! -d "${parent_dir}" ]]; then
    mkdir -p "${parent_dir}"
  fi

  prepare_check_required_pkg
  if [[ -f "${target_path}" ]] && ! verify_sha256 "${target_path}" "${expected_sha256}"; then
    log_warn "Removing invalid cached download: ${target_path}"
    rm -f "${target_path}"
  fi

  if [[ ! -f "${target_path}" ]]; then
    echo "$(gettext 'Starting to download'): ${url}"
    wget -q --timeout=60 --tries=2 "${url}" -O "${target_path}" || {
      log_error "$(gettext 'Download fails, check the network is normal')"
      rm -f "${target_path}"
      exit 1
    }
    if ! verify_sha256 "${target_path}" "${expected_sha256}"; then
      rm -f "${target_path}"
      exit 1
    fi
  else
    echo "$(gettext 'Using cache'): ${target_path}"
  fi
}

function prepare_docker_bin() {
  download "${DOCKER_BIN_URL}" "${BASE_DIR}/docker/docker.tar.gz" "${DOCKER_BIN_SHA256}"
}

function prepare_compose_bin() {
  download "${COMPOSE_BIN_URL}" "${BASE_DIR}/docker/docker-compose" "${COMPOSE_BIN_SHA256}"
  chown -R root:root "${BASE_DIR}/docker/docker-compose"
  chmod +x "${BASE_DIR}/docker/docker-compose"
}

function prepare_image_files() {
  local images image app_name filename image_path sha256_filename sha256_path
  local image_id saved_id pid index
  local save_failed=0
  local -a save_images=() save_paths=() save_sha256_paths=() save_ids=() save_pids=()

  if ! pgrep -f "docker"&>/dev/null; then
    echo "$(gettext 'Docker is not running, please install and start') ..."
    return 1
  fi

  if [[ ! -d "${IMAGE_DIR}" ]]; then
    mkdir -p "${IMAGE_DIR}"
  fi
  rm -f "${IMAGE_DIR}"/*

  # Include optional OpenBao and remote Panda and Video Worker images for later offline use.
  local INCLUDE_OPENBAO_IMAGE=1 INCLUDE_PANDA_IMAGE=1 INCLUDE_VIDEO_WORKER_IMAGE=1
  # Package only the configured built-in database, never extra backup clients.
  local SKIP_BACKUP_DB=1
  export INCLUDE_OPENBAO_IMAGE INCLUDE_PANDA_IMAGE INCLUDE_VIDEO_WORKER_IMAGE

  if ! pull_images; then
    log_error "$(gettext 'Failed to pull Docker images')"
    return 1
  fi

  images=$(get_images) || return 1
  for image in ${images}; do
    app_name=$(basename "${image}")
    filename="${app_name}.zst"
    echo "${image}"
    
    image_path="${IMAGE_DIR}/${filename}"
    sha256_filename=$(basename "${image}").sha256
    sha256_path="${IMAGE_DIR}/${sha256_filename}"

    if ! image_id=$(docker image inspect -f "{{.ID}}" "${image}" 2>/dev/null); then
      log_error "$(gettext 'Image inspect failed'): ${image}"
      return 1
    fi
    saved_id=""
    if [[ -f "${sha256_path}" ]]; then
      saved_id=$(cat "${sha256_path}")
    fi

    if [[ -f "${image_path}" ]]; then
      if [[ "${image_id}" != "${saved_id}" ]]; then
        rm -f "${image_path}" "${sha256_path}"
      else
        echo "$(gettext 'The image has been saved, skipping'): ${image}"
        continue
      fi
    fi
    echo "$(gettext 'Save image') ${image} -> ${image_path}"
    save_images+=("${image}")
    save_paths+=("${image_path}")
    save_sha256_paths+=("${sha256_path}")
    save_ids+=("${image_id}")
  done

  for index in "${!save_images[@]}"; do
    (
      set -o pipefail
      if ! docker save "${save_images[${index}]}" | zstd -f -q -o "${save_paths[${index}]}"; then
        rm -f "${save_paths[${index}]}" "${save_sha256_paths[${index}]}"
        exit 1
      fi
      if [[ "${save_images[${index}]}" == */video-worker:* || ( "${JUMPGATE_BUNDLED:-0}" == 1 && "${save_images[${index}]}" == */web:* ) ]]; then
        path=${save_paths[$index]}
        (cd "$IMAGE_DIR" && sha256sum -- "${path##*/}") >"$path.sha256" || exit 1
        # A containerd-based Docker host and a classic store can report
        # different IDs for the same single-platform archive.
        zstd -dc "$path" | tar -xOf - manifest.json | python3 -c '
import json, re, sys
configs = {entry["Config"] for entry in json.load(sys.stdin)}
if len(configs) != 1:
    sys.exit("expected a single-platform archive")
match = re.fullmatch(r"(?:blobs/sha256/)?([0-9a-f]{64})(?:\.json)?", configs.pop())
if not match:
    sys.exit("invalid config digest")
print("sha256:" + match.group(1))
' >"${path%.zst}.config.sha256" || exit 1
      fi
      if ! printf '%s\n' "${save_ids[${index}]}" >"${save_sha256_paths[${index}]}"; then
        rm -f "${save_paths[${index}]}" "${save_sha256_paths[${index}]}"
        exit 1
      fi
    ) &
    save_pids+=("$!")
  done

  for index in "${!save_pids[@]}"; do
    pid="${save_pids[${index}]}"
    if ! wait "${pid}"; then
      log_error "$(gettext 'Failed to save Docker image'): ${save_images[${index}]}"
      save_failed=1
    fi
  done

  return "${save_failed}"
}

function main() {
  prepare_check_required_pkg

  gettext 'Preparing Docker offline package'
  echo
  time prepare_docker_bin
  time prepare_compose_bin

  gettext 'Preparing image offline package'
  echo
  time prepare_image_files
}

if [[ "$0" == "${BASH_SOURCE[0]}" ]]; then
  main
fi
