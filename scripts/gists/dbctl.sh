#!/usr/bin/env bash
# Deployment concerns only. All product-specific client work belongs to dbctl.

DBCTL_LOCK_PATH=/run/jumpserver/dbctl.lock
DBCTL_PENDING=/var/lib/jumpserver/dbctl-restore.pending

dbctl() {
  local python
  python=$(command -v python3 || get_python) || { log_error "dbctl requires Python 3 or 2.7"; return 1; }
  "$python" -ESB "$PROJECT_DIR/scripts/dbctl.py" "$@"
}

dbctl_private_dir() {
  local dir=$1
  [[ -d "$dir" ]] || install -d -m 0700 "$dir" || return 1
  [[ ! -L "$dir" && "$(stat -c '%u:%a' "$dir")" == 0:700 ]]
}

# The outer process owns the same open file description through all commands.
# Never unlink the lock or explicitly unlock a descriptor inherited from JDMC.
dbctl_reserve() {
  local op=$1 target=${2:-} inherited=${DBCTL_LOCK_FD:-} file=$DBCTL_LOCK_PATH
  dbctl_private_dir "${file%/*}" || { log_error "Invalid dbctl lock directory"; return 1; }
  dbctl_private_dir "${DBCTL_PENDING%/*}" || { log_error "Invalid dbctl state directory"; return 1; }
  if [[ -e "$file" || -L "$file" ]]; then
    [[ -f "$file" && ! -L "$file" && "$(stat -c '%u:%a:%h' "$file")" == 0:600:1 ]] || return 1
  fi
  if [[ -z "$inherited" ]]; then
    local mask
    mask=$(umask)
    umask 077
    exec {DBCTL_LOCK_FD}>>"$file" || { umask "$mask"; return 1; }
    umask "$mask"
    export DBCTL_LOCK_FD
  fi
  [[ "$DBCTL_LOCK_FD" =~ ^[0-9]+$ && "$DBCTL_LOCK_FD" -ge 3 && -f "$file" && ! -L "$file" &&
     "/proc/self/fd/$DBCTL_LOCK_FD" -ef "$file" ]] || { log_error "Invalid dbctl lock descriptor"; return 1; }
  flock -xn "$DBCTL_LOCK_FD" || { log_error "A database or deployment operation is in progress"; return 1; }

  if [[ ! -e "$DBCTL_PENDING" && ! -L "$DBCTL_PENDING" ]]; then
    [[ "$op:$target" != migrate_db:--cleanup ]] || { log_error "No active database restore"; return 1; }
    return 0
  fi
  case "$op:$target" in
    'stop:core'|'migrate_db:--cleanup'|'start:core')
      if [[ -n "$inherited" && "${DBCTL_RESTORE_ID:-}" =~ ^[a-zA-Z0-9_-]+$ &&
            -f "$DBCTL_PENDING" && ! -L "$DBCTL_PENDING" &&
            "$(stat -c '%u:%a:%h' "$DBCTL_PENDING")" == 0:600:1 ]] &&
         grep -Eq '^[[:space:]]*[{][[:space:]]*"task_id"[[:space:]]*:[[:space:]]*"'"$DBCTL_RESTORE_ID"'"' "$DBCTL_PENDING"; then
        return 0
      fi
      ;;
  esac
  log_error "An unfinished database restore requires inspection: $DBCTL_PENDING"
  return 1
}

dbctl_reserve_command() {
  case "$1" in
    backup|backup_db|prepare_db|restore_db|migrate_db|init_db|start_db|stop_db|restart_db|\
    upgrade|install|uninstall|start|restart|stop|close|down|config|reconfig|raw|load_image|pull_images|pull_mysql|pull)
      dbctl_reserve "$@" ;;
    gateway)
      case "${2:-status}" in ''|status|streams|check) return 0 ;; *) dbctl_reserve "$@" ;; esac ;;
  esac
}

# Keep absence distinct from daemon/inspection errors. Never operate on a
# same-named container from a different project or service.
dbctl_state() {
  local service=$1 id info
  id=$(docker ps -aq --no-trunc --filter "name=^/jms_${service}$") || return 1
  DBCTL_ID=$id
  DBCTL_RUNNING=false
  [[ -n "$id" ]] || return 0
  info=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.service"}}|{{.State.Running}}' "$id") || return 1
  case "$info" in
    "$COMPOSE_PROJECT_NAME|$service|true") DBCTL_RUNNING=true ;;
    "$COMPOSE_PROJECT_NAME|$service|false") ;;
    *) log_error "Unexpected container owner: jms_$service"; return 1 ;;
  esac
}

dbctl_ensure_dependency() {
  local service=$1 group=$2 cmd previous status=0
  dbctl_state "$service" || return 1
  if [[ "$DBCTL_RUNNING" == false ]]; then
    previous=$DBCTL_ID
    cmd=$(get_db_compose_cmd "$group") || return 1
    ${cmd} up -d --pull never --no-recreate "$service" || status=1
    dbctl_state "$service" || return 1
    [[ -z "$previous" || "$previous" == "$DBCTL_ID" ]] || { log_error "Replaced dependency: $service"; return 1; }
    if [[ -n "$DBCTL_ID" && "$DBCTL_RUNNING" == true ]]; then DBCTL_STARTED+=("$DBCTL_ID"); fi
    [[ $status == 0 && "$DBCTL_RUNNING" == true ]] || return 1
  fi
  wait_container_healthy "jms_$service"
}

# Called by the 5/6 scripts. JDMC snapshots and restores its own dependencies.
dbctl_release_dependencies() {
  local id status=0
  (( ${#DBCTL_STARTED[@]} )) || return 0
  for id in "${DBCTL_STARTED[@]}"; do
    docker stop "$id" >/dev/null || status=1
  done
  DBCTL_STARTED=()
  return "$status"
}

dbctl_check_network() {
  local project
  project=$(docker network inspect -f '{{index .Labels "com.docker.compose.project"}}' jms_net) || return 1
  [[ "$project" == "$COMPOSE_PROJECT_NAME" ]] || { log_error "Unexpected owner of jms_net"; return 1; }
}

dbctl_prepare() {
  local action=${1:-} host engine volume cmd networks
  postgresql_upgrade_start_guard || return 1
  host=$(get_config DB_HOST)
  engine=$(get_config DB_ENGINE mysql)
  volume=$(get_config VOLUME_DIR)
  if [[ "$action" == restore ]]; then
    docker image inspect "$(get_image_namespace)/core:$VERSION" >/dev/null || {
      log_error "The local Core migration image is missing"; return 1;
    }
  fi
  case "$host" in
    mysql|postgresql)
      [[ "$engine" == "$host" && "$volume" == /* ]] || { log_error "Invalid internal database configuration"; return 1; }
      if [[ "$host" == mysql ]]; then
        if [[ -d "$volume/mysql/data" && -d "$volume/mariadb/data" ]]; then
          log_error "Ambiguous MySQL and MariaDB volumes"; return 1
        fi
        [[ -d "$volume/mysql/data/mysql" || -d "$volume/mariadb/data/mysql" ]] || {
          log_error "Existing MySQL or MariaDB volume not found"; return 1;
        }
      else
        [[ -s "$volume/postgresql/data/PG_VERSION" ]] || { log_error "PostgreSQL volume not found"; return 1; }
      fi
      dbctl_ensure_dependency "$host" db || return 1
      ;;
    '') log_error "Missing DB_HOST"; return 1 ;;
  esac
  if [[ "$action" == restore && "$(get_config REDIS_HOST)" == redis ]]; then
    dbctl_ensure_dependency redis redis || return 1
  fi
  networks=$(docker network ls --filter name='^jms_net$' --format '{{.Name}}') || return 1
  if [[ -z "$networks" ]]; then
    # A disposable, dependency-free service lets Compose create the configured
    # IPv4/IPv6 network even with both DB and Redis external. No stack up/down.
    cmd=$(get_db_migrate_compose_cmd) || return 1
    ${cmd} run --rm --pull never --no-deps -T --entrypoint /bin/true core || return 1
  fi
  dbctl_check_network
}

# Run the migration as the sole workload. Docker removes the container on
# exit even if the caller disappears. Bound an orphaned or stalled migration.
dbctl_migrate() {
  local cmd
  wait_db_redis_healthy || return 1
  cmd=$(get_db_migrate_compose_cmd) || return 1
  ${cmd} run --rm --no-deps --pull never -T --entrypoint timeout core \
    --kill-after=15s 30m ./jms upgrade_db || return 1
}
