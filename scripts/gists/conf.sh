
function has_config() {
  local key=$1
  if [[ "${key}" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] && \
    grep -Eq "^[[:space:]]*${key}=" "${CONFIG_FILE}" 2>/dev/null; then
    echo "1"
  else
    echo "0"
  fi
}

function get_config() {
  local key=$1
  local default=${2-''}
  local line value=''

  if [[ ! "${key}" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
    printf '%s\n' "${default}"
    return 1
  fi

  if [[ -f "${CONFIG_FILE}" ]]; then
    while IFS= read -r line || [[ -n "${line}" ]]; do
      if [[ "${line}" =~ ^[[:space:]]*${key}= ]]; then
        value=${line#*=}
        value=${value%$'\r'}
      fi
    done <"${CONFIG_FILE}"
  fi

  if [[ -z "$value" ]];then
    value="$default"
  fi
  echo "${value}"
}

# Compose runs before the upgrade has backed up and migrated config.txt.
function normalize_postgresql_expose() {
  local value host port
  value=$(get_config POSTGRESQL_EXPOSE_PORT)
  [[ "$value" =~ ^(\[[^]]+\]|[^:]+):([0-9]+)$ ]] || return 0
  port=${BASH_REMATCH[2]}
  host=$(get_config POSTGRESQL_EXPOSE_HOST "${BASH_REMATCH[1]}")
  if [[ "${1:-}" == persist ]]; then
    set_config POSTGRESQL_EXPOSE_HOST "$host" || return 1
    set_config POSTGRESQL_EXPOSE_PORT "$port"
  else
    export POSTGRESQL_EXPOSE_HOST="$host" POSTGRESQL_EXPOSE_PORT="$port"
  fi
}

function get_config_or_env() {
  local key=$1
  local value=''
  local default=${2-''}

  if [[ "$key" =~ ^JUMPGATE_[A-Z0-9_]+$ ]]; then
    # Canonical names win even when deliberately empty, including proxy trust.
    local present
    eval "present=\${${key}+set}"
    if [[ "$present" == set ]]; then
      eval "value=\${${key}}"
      printf '%s\n' "${value:-$default}"
      return
    fi
    if [[ ! -f "$CONFIG_FILE" ]] || ! grep -Eq "^[[:space:]]*${key}=" "$CONFIG_FILE"; then
      key=JUMPWAF_${key#JUMPGATE_}
    else
      get_config "$key" "$default"
      return
    fi
  fi

  # Bash supports ${!key}, but zsh reports "bad substitution" when this
  # helper is called from an interactive shell. The installer only passes
  # configuration variable names here, so use a validated, portable indirect
  # expansion instead.
  if [[ "${key}" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
    eval "value=\${${key}:-}"
  fi
  if [[ -z "$value" && -f "${CONFIG_FILE}" ]];then
    value=$(get_config "$key")
  fi

  if [[ -z "$value" ]];then
    value="$default"
  fi
  echo "${value}"
}

CONFIG_SAFE_EXCLUDES="DB_HOST DB_PORT DB_PASSWORD MYSQL_ROOT_PASSWORD MARIADB_ROOT_PASSWORD VAULT_OPENBAO_TOKEN SSH_CA_OPENBAO_TOKEN"

function is_config_excluded() {
  local key=$1
  local excluded

  for excluded in ${CONFIG_SAFE_EXCLUDES}; do
    if [[ "${key}" == "${excluded}" ]]; then
      return 0
    fi
  done
  return 1
}

function gen_safe_config() (
  local base_config_file=$CONFIG_FILE output_file=$CONFIG_SAFE_FILE
  local tmp_file excluded enterprise
  local -a filters=()
  umask 077
  mkdir -p "$CONFIG_DIR" || return 1
  if [[ -L "$output_file" || ( -e "$output_file" && ! -f "$output_file" ) ]]; then
    printf 'Refusing to replace non-regular service config: %s\n' "$output_file" >&2
    return 1
  fi
  tmp_file=$(mktemp "$output_file.tmp.XXXXXXXX") || return 1
  trap 'rm -f -- "$tmp_file"' EXIT

  if [[ -f "$base_config_file" ]]; then
    for excluded in $CONFIG_SAFE_EXCLUDES; do
      filters+=(-e "/^[[:space:]]*$excluded=/d")
    done
    enterprise=$(get_config_or_env USE_XPACK) || return 1
    if [[ "${VERSION:-}" == *-ce ]]; then enterprise=0; fi
    if [[ "$enterprise" != 1 ]]; then
      # Never route recordings to a local EE worker after switching to CE.
      filters+=(-e '/^[[:space:]]*ENABLE_VIDEO_WORKER=/d')
    fi
    sed "${filters[@]}" "$base_config_file" >"$tmp_file" || { rm -f -- "$tmp_file"; return 1; }
    if [[ "$enterprise" != 1 ]]; then
      printf '%s\n' 'ENABLE_VIDEO_WORKER=false' >>"$tmp_file" || { rm -f -- "$tmp_file"; return 1; }
    fi
  fi

  if [[ -f "$output_file" ]] && cmp -s "$tmp_file" "$output_file"; then
    # Bash's bare return inside the upgrade EXIT trap can inherit the failed
    # upgrade's status, even though the previous configuration is intact.
    rm -f -- "$tmp_file" || return 1
    echo "$output_file"
    return 0
  fi
  mv -f "$tmp_file" "$output_file" || { rm -f -- "$tmp_file"; return 1; }
  echo "$output_file"
)

function sed_in_place() {
  # macOS requires a backup extension for sed -i, even if empty
  if [[ "${OS}" == "Darwin" ]]; then
    sed -i '' "$@"
  else
    sed -i "$@"
  fi
}

function set_config() {
  local key=$1
  local value=$2
  local line origin_value tmp_file
  local replaced=0

  if [[ ! "${key}" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
    printf 'Invalid configuration key: %s\n' "${key}" >&2
    return 1
  fi
  if [[ "${value}" == *$'\n'* || "${value}" == *$'\r'* ]]; then
    printf 'Configuration values must be a single line: %s\n' "${key}" >&2
    return 1
  fi

  origin_value=$(get_config "${key}")
  if [[ "$(has_config "${key}")" == "1" && "${value}" == "${origin_value}" ]]; then
    return
  fi

  mkdir -p "$(dirname "${CONFIG_FILE}")" || return 1
  tmp_file=$(mktemp "${CONFIG_FILE}.tmp.XXXXXX") || return 1

  if [[ -f "${CONFIG_FILE}" ]]; then
    while IFS= read -r line || [[ -n "${line}" ]]; do
      if [[ "${line}" =~ ^[[:space:]]*${key}= ]]; then
        if [[ "${replaced}" == "0" ]]; then
          printf '%s=%s\n' "${key}" "${value}"
          replaced=1
        fi
      else
        printf '%s\n' "${line}"
      fi
    done <"${CONFIG_FILE}" >"${tmp_file}"
  fi

  if [[ "${replaced}" == "0" ]]; then
    printf '%s=%s\n' "${key}" "${value}" >>"${tmp_file}"
  fi
  chmod 600 "${tmp_file}" 2>/dev/null || true
  mv -f "${tmp_file}" "${CONFIG_FILE}"
}

function remove_config() {
  key=$1

  has=$(has_config "${key}")
  if [[ ${has} == "1" ]]; then
    sed_in_place "/^[ \t]*${key}=.*$/d" "${CONFIG_FILE}"
  fi
}

function disable_config() {
  key=$1

  has=$(has_config "${key}")
  if [[ ${has} == "1" ]]; then
    sed_in_place "s,^[ \t]*${key}=.*$,# ${key}=,g" "${CONFIG_FILE}"
  fi
}


function get_config_enabled() {
  key=$1
  value=$(get_config "${key}")
  if [[ "${value}" == "0" || "${value}" == "false" || "${value}" == "False" ]]; then
    return 0
  else
    return 1
  fi
}


function prepare_jmsctl() (
  check_root || return 0
  local wrapper
  wrapper=$(mktemp /usr/bin/.jmsctl.XXXXXX) || return 1
  trap 'rm -f -- "$wrapper"' EXIT
  {
    printf '#!/usr/bin/env bash\ninstaller=%q\n' "$PROJECT_DIR"
    cat <<'JMSCTL'
if [[ -f /opt/current/installer/jmsctl.sh ]]; then
  installer=/opt/current/installer
fi
cd -- "$installer" || exit 1
exec ./jmsctl.sh "$@"
JMSCTL
  } > "$wrapper" && chmod 0755 "$wrapper" && mv -fT -- "$wrapper" /usr/bin/jmsctl
)


function generate_initial_web_certificate() {
  local cert=$1 key=$2
  local -a args=(req -x509 -nodes -newkey rsa:2048 -sha256 -days 3650 -keyout "$key" -out "$cert" -subj /CN=localhost)
  if [[ "${JUMPGATE_BUNDLED:-0}" == 1 ]] && gateway_bundled; then
    # Use a static extension section, including on hosts without openssl req -addext.
    openssl "${args[@]}" -config /dev/stdin -extensions server <<'OPENSSL'
[req]
distinguished_name = dn
[dn]
[server]
subjectAltName = DNS:localhost,IP:127.0.0.1,IP:::1
basicConstraints = critical,CA:FALSE
extendedKeyUsage = serverAuth
OPENSSL
  else
    openssl "${args[@]}"
  fi
}

# Compose reads both the working directory and the project directory. Keep
# both links on the selected config even when an installer directory is reused
# for a restore or the old config no longer exists.
function ensure_config_env_links() {
  local config="$CONFIG_FILE" link
  local -a links=("$PROJECT_DIR/.env" "$PROJECT_DIR/compose/.env")
  if [[ "$config" != /* ]]; then config="$PROJECT_DIR/$config"; fi
  [[ -f "$config" ]] || { log_error "Configuration file not found: $config"; return 1; }
  for link in "${links[@]}"; do
    if [[ -e "$link" && ! -L "$link" ]]; then
      log_error "Refusing to replace $link. Back it up and move it aside before retrying."
      return 1
    fi
  done
  for link in "${links[@]}"; do
    if [[ -L "$link" && "$(readlink "$link")" != "$config" ]]; then
      unlink "$link" || return 1
    fi
    if [[ ! -L "$link" ]]; then
      ln -s -- "$config" "$link" || return 1
    fi
    [[ "$link" -ef "$config" ]] || { log_error "Unexpected Compose configuration: $link"; return 1; }
  done
}

function prepare_config() {
  local database_config database_config_name
  cd "${PROJECT_DIR}" || exit 1
  prepare_jmsctl || log_warn "Could not update /usr/bin/jmsctl. Use ${PROJECT_DIR}/jmsctl.sh instead."

  echo_yellow "1. $(gettext 'Check Configuration File')"
  echo "$(gettext 'Path to Configuration file'): ${CONFIG_DIR}"
  if [[ ! -d ${CONFIG_DIR} ]]; then
    mkdir -p "${CONFIG_DIR}"
    cp config-example.txt "${CONFIG_FILE}"
  fi
  if [[ ! -f ${CONFIG_FILE} ]]; then
    cp config-example.txt "${CONFIG_FILE}"
  else
    echo_check "${CONFIG_FILE}"
  fi
  ensure_config_env_links || return 1

  # Docker may have created a directory for a missing bind-mounted file.
  # Replace only an empty placeholder; keep anything else for inspection.
  for database_config_name in mariadb/mariadb.cnf mysql/my.cnf; do
    database_config="${CONFIG_DIR}/${database_config_name}"
    if [[ -L "${database_config}" ]]; then
      log_error "Database configuration must not be a symlink: ${database_config}"
      exit 1
    elif [[ -d "${database_config}" ]]; then
      if ! rmdir "${database_config}"; then
        log_error "Database configuration path is a non-empty directory: ${database_config}"
        exit 1
      fi
    elif [[ -e "${database_config}" && ! -f "${database_config}" ]]; then
      log_error "Database configuration path is not a regular file: ${database_config}"
      exit 1
    fi
  done

  # shellcheck disable=SC2045
  for d in $(ls "${PROJECT_DIR}/config_init"); do
    if [[ -d "${PROJECT_DIR}/config_init/${d}" ]]; then
      for f in $(ls "${PROJECT_DIR}/config_init/${d}"); do
        if [[ -f "${PROJECT_DIR}/config_init/${d}/${f}" ]]; then
          if [[ ! -f "${CONFIG_DIR}/${d}/${f}" ]]; then
            \cp -rf "${PROJECT_DIR}/config_init/${d}" "${CONFIG_DIR}"
          else
            echo_check "${CONFIG_DIR}/${d}/${f}"
          fi
        fi
      done
    fi
  done

  nginx_cert_dir="${CONFIG_DIR}/nginx/cert"
  nginx_cert_file="${nginx_cert_dir}/server.crt"
  nginx_key_file="${nginx_cert_dir}/server.key"
  mkdir -p "${nginx_cert_dir}"
  # A broken renewal link must never cause key generation in an ACME directory.
  if [[ ! -f "${nginx_cert_file}" && ! -f "${nginx_key_file}" &&
        ! -L "${nginx_cert_file}" && ! -L "${nginx_key_file}" && ! -L "${nginx_cert_dir}" ]]; then
    if ! command -v openssl >/dev/null 2>&1; then
      log_error "$(gettext 'OpenSSL is required to generate the initial Nginx certificate')"
      exit 1
    fi
    if ! openssl_output=$(generate_initial_web_certificate "${nginx_cert_file}" "${nginx_key_file}" 2>&1); then
      log_error "${openssl_output}"
      exit 1
    fi
  elif [[ ! -f "${nginx_cert_file}" || ! -f "${nginx_key_file}" ]]; then
    log_error "$(gettext 'Nginx certificate and private key must both exist')"
    exit 1
  else
    echo_check "${nginx_cert_file}"
    echo_check "${nginx_key_file}"
  fi
  chmod 700 "${CONFIG_DIR}/../"
  find "${CONFIG_DIR}" -type d -exec chmod 700 {} \;
  find "${CONFIG_DIR}" -type f -exec chmod 600 {} \;
  chmod 644 "${CONFIG_DIR}/redis/redis.conf"
  for database_config_name in mariadb/mariadb.cnf mysql/my.cnf; do
    database_config="${CONFIG_DIR}/${database_config_name}"
    if [[ ! -f "${database_config}" || -L "${database_config}" ]]; then
      log_error "Database configuration file is missing or invalid: ${database_config}"
      exit 1
    fi
    chmod 644 "${database_config}"
  done
  if [[ -f "${CONFIG_DIR}/openbao/server.hcl" ]]; then
    chmod 644 "${CONFIG_DIR}/openbao/server.hcl"
  fi

  if [[ "$(uname -m)" == "aarch64" ]]; then
    sed_in_place "s/# ignore-warnings ARM64-COW-BUG/ignore-warnings ARM64-COW-BUG/g" "${CONFIG_DIR}/redis/redis.conf"
  fi

  gen_safe_config >/dev/null
}

# Publish only a complete, owner-readable file. Keep any prior backup (or
# symlink) intact when two backup requests use the same timestamp.
function publish_private_backup() {
  local source=$1 target=$2
  [[ -s "$source" && ! -e "$target" && ! -L "$target" ]] || return 1
  chmod 600 "$source" && mv -n "$source" "$target" && [[ ! -e "$source" && -f "$target" ]]
}

function save_private_config() (
  local target=$1 tmp
  umask 077
  mkdir -p -m 700 "${target%/*}" || return 1
  tmp=$(mktemp "${target%/*}/.config.XXXXXXXX") || return 1
  trap 'rm -f -- "$tmp"' EXIT
  cat "$CONFIG_FILE" >"$tmp" && publish_private_backup "$tmp" "$target"
)

function backup_config() {
  local volume_dir backup_dir current_version
  volume_dir=$(get_config VOLUME_DIR)
  [[ -n "${volume_dir}" ]] || return 1
  backup_dir="${volume_dir}/db_backup"
  current_version=$(get_config CURRENT_VERSION)
  [[ "$current_version" != */* ]] || return 1
  # Upgrade rollback needs the path after this function returns.
  backup_config_file="${backup_dir}/config-${current_version}-$(date +%F_%T).conf"
  save_private_config "$backup_config_file" || return 1
  if [[ "${JUMPGATE_BUNDLED:-0}" == 1 ]] && gateway_bundled; then
    python3 "$SCRIPT_DIR/jumpgate-prepare.py" --backup "$volume_dir" "$backup_config_file.jumpgate" "$CONFIG_DIR" || {
      log_error "Unable to back up the existing gateway policy"
      return 1
    }
  fi
  echo "$(gettext 'Back up to') ${backup_config_file}"
}
