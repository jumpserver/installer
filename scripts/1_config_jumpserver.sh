#!/usr/bin/env bash
#
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"

. "${BASE_DIR}/utils.sh"

function set_secret_key() {
  echo_yellow "1. $(gettext 'Configure Private Key')"
  secret_key=$(get_config SECRET_KEY)
  if [[ -z "${secret_key}" ]]; then
    secret_key=$(random_str 48)
    set_config SECRET_KEY "${secret_key}"
    echo_check "SECRET_KEY generated"
  fi
  bootstrap_key=$(get_config BOOTSTRAP_TOKEN)
  if [[ -z "${bootstrap_key}" ]]; then
    bootstrap_key=$(random_str 24)
    set_config BOOTSTRAP_TOKEN "${bootstrap_key}"
    echo_check "BOOTSTRAP_TOKEN generated"
  fi
  if command -v hostname&>/dev/null; then
    SERVER_HOSTNAME=$(hostname)
    set_config SERVER_HOSTNAME "${SERVER_HOSTNAME}"
  fi
}

function set_volume_dir() {
  echo_yellow "\n2. $(gettext 'Configure Persistent Directory')"
  volume_dir=$(get_config VOLUME_DIR "/data/jumpserver")
  confirm="n"
  read_from_input confirm "$(gettext 'Do you need custom persistent store, will use the default directory') ${volume_dir}?" "y/n" "${confirm}"
  if [[ "${confirm}" == "y" ]]; then
    echo
    echo "$(gettext 'To modify the persistent directory such as logs video, you can select your largest disk and create a directory in it, such as') /data/jumpserver"
    echo "$(gettext 'Note: you can not change it after installation, otherwise the database may be lost')"
    echo
    df -h | grep -Ev "devfs|tmpfs|overlay|shm|snap|boot"
    echo
    read_from_input volume_dir "$(gettext 'Persistent storage directory')" "" "${volume_dir}"
    if [[ "${volume_dir}" == "y" ]]; then
      echo_failed
      echo
      set_volume_dir
      return $?
    fi
  fi
  if [[ "${volume_dir}" != /* || "${volume_dir}" == "/" ]]; then
    log_error "Persistent storage directory must be an absolute, non-root path"
    return 1
  fi
  if [[ ! -d "${volume_dir}" ]]; then
    mkdir -p "${volume_dir}" || return 1
    chmod 700 "${volume_dir}" || return 1
  fi
  set_config VOLUME_DIR "${volume_dir}"
}

function set_db_config() {
  local db_engine=$1
  local db_host=$2
  local db_port=$3
  local db_user=$4
  local db_password=$5
  local db_name=$6

  set_config DB_ENGINE "${db_engine}"
  set_config DB_HOST "${db_host}"
  set_config DB_PORT "${db_port}"
  set_config DB_USER "${db_user}"
  set_config DB_PASSWORD "${db_password}"
  set_config DB_NAME "${db_name}"
}

function set_external_db() {
  local db_engine=$1
  db_host=$(get_config DB_HOST)
  read_from_input db_host "$(gettext 'Please enter DB server IP')" "" "${db_host}"
  if [[ "${db_host}" == "127.0.0.1" || "${db_host}" == "localhost" ]]; then
    log_error "$(gettext 'Can not use localhost as DB server IP')"
    return 1
  fi
  db_port=$(get_config DB_PORT)
  [[ -n "$db_port" ]] || db_port=$(dbctl values port "$db_engine" 2>/dev/null) || db_port=''
  read_from_input db_port "$(gettext 'Please enter DB server port')" "" "${db_port}"
  db_name=$(get_config DB_NAME)
  read_from_input db_name "$(gettext 'Please enter DB database name')" "" "${db_name}"
  db_user=$(get_config DB_USER)
  read_from_input db_user "$(gettext 'Please enter DB username')" "" "${db_user}"
  db_password=$(get_config DB_PASSWORD)
  read_from_input db_password "$(gettext 'Please enter DB password')" "" "${db_password}"

  set_db_config "${db_engine}" "${db_host}" "${db_port}" "${db_user}" "${db_password}" "${db_name}"
}

function set_internal_db() {
  local db_engine=$1
  local db_host=$2
  local db_port=$3
  local db_user=$4
  local mysql_root_password volume_dir
  if [[ "${db_engine}" == "mysql" ]]; then
    volume_dir=$(get_config VOLUME_DIR)
    if [[ -n "${volume_dir}" && ( -d "${volume_dir}/mysql/data" || -d "${volume_dir}/mariadb/data" ) ]]; then
      # Image initialization does not update users in an existing database.
      # Keep its complete connection configuration, including a custom port.
      if [[ "$(get_config DB_ENGINE mysql)" != "mysql" || "$(get_config DB_HOST)" != "mysql" || \
        -z "$(get_config DB_USER)" || -z "$(get_config DB_PASSWORD)" ]]; then
        log_error "Built-in MySQL data already exists; restore its original database connection configuration before continuing"
        return 1
      fi
      return 0
    fi

    db_user="jumpserver"
    mysql_root_password=$(get_config MYSQL_ROOT_PASSWORD)
    if [[ -z "${mysql_root_password}" ]]; then
      mysql_root_password=$(random_str 32)
      set_config MYSQL_ROOT_PASSWORD "${mysql_root_password}"
    fi
  fi
  db_password=$(get_config DB_PASSWORD)
  if [[ -z "${db_password}" ]]; then
    db_password=$(random_str 26)
  fi
  db_name=$(get_config DB_NAME)
  if [[ -z "${db_name}" ]]; then
    db_name=jumpserver
  fi

  set_db_config "${db_engine}" "${db_host}" "${db_port}" "${db_user}" "${db_password}" "${db_name}"
}

function set_internal_mysql_image() {
  local volume_dir db_image
  volume_dir=$(get_config VOLUME_DIR)
  if [[ -d "${volume_dir}/mysql/data" || -d "${volume_dir}/mariadb/data" ]]; then
    return 0
  fi

  db_image=$(get_config DB_IMAGE "mariadb:10.6")
  read_from_input db_image "$(gettext 'Built-in database image')" "mariadb:10.6/mysql:8.0" "${db_image}"
  case "${db_image}" in
    mariadb:10.6|mysql:8.0) set_config DB_IMAGE "${db_image}" ;;
    *)
      log_error "Unsupported built-in database image: ${db_image}"
      return 1
      ;;
  esac
}

function set_db() {
  echo_yellow "\n3. $(gettext 'Configure DB')"
  db_engine=$(get_config DB_ENGINE "mysql")
  db_host=$(get_config DB_HOST)

  case "${db_engine}" in
    mysql)
      confirm="n"
      if [[ "${db_host}" != "mysql" ]]; then
        confirm="y"
      fi
      read_from_input confirm "$(gettext 'Do you want to use external MySQL')?" "y/n" "${confirm}"
      if [[ "${confirm}" == "y" ]]; then
        set_external_db "mysql"
      else
        set_internal_mysql_image || return 1
        set_internal_db "mysql" "mysql" "3306" "jumpserver"
      fi
      ;;
    postgresql)
      confirm="n"
      if [[ "${db_host}" != "postgresql" ]]; then
        confirm="y"
      fi
      read_from_input confirm "$(gettext 'Do you want to use external PostgreSQL')?" "y/n" "${confirm}"
      if [[ "${confirm}" == "y" ]]; then
        set_external_db "postgresql"
      else
        set_internal_db "postgresql" "postgresql" "5432" "postgres"
      fi
      ;;
    *) set_external_db "$db_engine" ;;
  esac
}

function set_external_redis() {
  redis_host=$(get_config REDIS_HOST)
  read_from_input redis_host "$(gettext 'Please enter Redis server IP')" "" "${redis_host}"
  if [[ "${redis_host}" == "127.0.0.1" || "${redis_host}" == "localhost" ]]; then
    log_error "$(gettext 'Can not use localhost as Redis server IP')"
    return 1
  fi
  redis_port=$(get_config REDIS_PORT)
  read_from_input redis_port "$(gettext 'Please enter Redis server port')" "" "${redis_port}"
  redis_password=$(get_config REDIS_PASSWORD)
  read_from_input redis_password "$(gettext 'Please enter Redis password')" "" "${redis_password}"

  set_config REDIS_HOST "${redis_host}"
  set_config REDIS_PORT "${redis_port}"
  set_config REDIS_PASSWORD "${redis_password}"
}

function set_external_redis_sentinel() {
  redis_sentinel_hosts=$(get_config REDIS_SENTINEL_HOSTS)
  read_from_input redis_sentinel_hosts "$(gettext 'Please enter Redis Sentinel hosts')" "" "${redis_sentinel_hosts}"
  redis_sentinel_password=$(get_config REDIS_SENTINEL_PASSWORD)
  read_from_input redis_sentinel_password "$(gettext 'Please enter Redis Sentinel password')" "" "${redis_sentinel_password}"
  redis_password=$(get_config REDIS_PASSWORD)
  read_from_input redis_password "$(gettext 'Please enter Redis password')" "" "${redis_password}"

  disable_config REDIS_HOST
  disable_config REDIS_PORT
  set_config REDIS_SENTINEL_HOSTS "${redis_sentinel_hosts}"
  set_config REDIS_SENTINEL_PASSWORD "${redis_sentinel_password}"
  set_config REDIS_PASSWORD "${redis_password}"
}

function set_internal_redis() {
  redis_password=$(get_config REDIS_PASSWORD)
  if [[ -z "${redis_password}" ]]; then
    REDIS_PASSWORD=$(random_str 26)
    set_config REDIS_PASSWORD "${REDIS_PASSWORD}"
  fi
  disable_config REDIS_SENTINEL_HOSTS
  disable_config REDIS_SENTINEL_PASSWORD
  set_config REDIS_HOST redis
  set_config REDIS_PORT 6379
}

function set_redis() {
  echo_yellow "\n4. $(gettext 'Configure Redis')"
  redis_engine="redis"
  read_from_input redis_engine "$(gettext 'Please enter Redis Engine')" "redis/sentinel" "${redis_engine}"

  case "${redis_engine}" in
    redis)
        redis_host=$(get_config REDIS_HOST)
        confirm="n"
        if [[ "${redis_host}" != "redis" ]]; then
            confirm="y"
        fi
        read_from_input confirm "$(gettext 'Do you want to use external Redis')?" "y/n" "${confirm}"
        if [[ "${confirm}" == "y" ]]; then
            set_external_redis
        else
            set_internal_redis
        fi
        ;;
    sentinel)
        set_external_redis_sentinel
        ;;
    *)
        log_error "$(gettext 'Invalid Redis Engine selection')"
        return 1
        ;;
  esac
}

function set_service() {
  echo_yellow "\n5. $(gettext 'Configure External Access')"
  http_port=$(get_config HTTP_PORT)
  web_proxy_port=$(get_config KOKO_WEB_PROXY_PORT "5001")
  ssh_port=$(get_config KOKO_SSH_PORT)
  koko_enabled=$(get_config_or_env KOKO_ENABLED)
  use_xpack=$(get_config_or_env USE_XPACK)
  confirm="n"
  read_from_input confirm "$(gettext 'Do you need to customize the JumpServer external port')?" "y/n" "${confirm}"
  if [[ "${confirm}" == "y" ]]; then
    read_from_input http_port "$(gettext 'JumpServer web port')" "" "${http_port}"
    set_config HTTP_PORT "${http_port}"

    if [[ "${koko_enabled}" != "0" ]]; then
      read_from_input web_proxy_port "$(gettext 'JumpServer web proxy port')" "" "${web_proxy_port}"
      set_config KOKO_WEB_PROXY_PORT "${web_proxy_port}"
    fi

    if [[ "${use_xpack}" == "1" ]]; then
      read_from_input ssh_port "$(gettext 'JumpServer ssh port')" "" "${ssh_port}"
      set_config KOKO_SSH_PORT "${ssh_port}"
      if [[ "$(get_config_or_env RAZOR_ENABLED)" != "0" ]]; then
        rdp_port=$(get_config RAZOR_RDP_PORT 3389)
        read_from_input rdp_port "$(gettext 'JumpServer rdp port')" "" "${rdp_port}"
        set_config RAZOR_RDP_PORT "${rdp_port}"
      fi
    fi
  fi
}

function set_others() {
  echo_yellow "\n6. $(gettext 'Configure Others')"
  lang=$(get_config LANGUAGE_CODE "zh")
  read_from_input lang "$(gettext 'Please enter language')" "zh/en/ja/es/ko/ru/vi" "${lang}"
  set_config LANGUAGE_CODE "${lang}"

  timezone=$(get_config TZ "Asia/Shanghai")
  read_from_input timezone "$(gettext 'Please enter timezone')" "" "${timezone}"
  set_config TZ "${timezone}"

  host_ip=$(get_host_ip)
  set_config HOST_IP "${host_ip}"
}

function main() {
  set_secret_key || return 1
  echo_done
  set_volume_dir || return 1
  echo_done
  set_db || return 1
  echo_done
  set_redis || return 1
  echo_done
  set_openbao || return 1
  set_service || return 1
  echo_done
  set_others || return 1
  echo_done
}

if [[ "$0" == "${BASH_SOURCE[0]}" ]]; then
  main
fi
