
function check_root() {
  [[ "$(id -u)" == 0 ]]
}


function get_python() {
  local cmd
  for cmd in python python2 python3; do
    if command -v "$cmd" >/dev/null && "$cmd" -c 'import sys; sys.exit(sys.version_info < (2, 7))' 2>/dev/null; then
      command -v "$cmd"
      return 0
    fi
  done
  return 1
}

function random_str() {
  len=$1
  if [[ -z ${len} ]]; then
    len=24
  fi
  uuid=""
  if check_root && command -v dmidecode &>/dev/null; then
    if [[ ${len} -gt 24 ]]; then
      uuid=$(dmidecode -s system-uuid | sha256sum | awk '{print $1}' | head -c ${len})
    fi
  fi
  if [[ "${#uuid}" == "${len}" ]]; then
    echo "${uuid}"
  else
    head -c200 < /dev/urandom | base64 | tr -dc A-Za-z0-9 | head -c ${len}; echo
  fi
}

function random_secret() {
  local byte_length=${1:-32}

  if ! [[ "${byte_length}" =~ ^[1-9][0-9]*$ ]]; then
    printf 'Secret byte length must be a positive integer\n' >&2
    return 1
  fi

  # Hex keeps generated values safe for env files while /dev/urandom provides
  # installation-specific entropy even when the installer runs as root.
  od -An -N "${byte_length}" -tx1 /dev/urandom | tr -d '[:space:]'
  printf '\n'
}


function read_from_input() {
  local timeout_seconds=${5:-} read_status=0 read_started
  var=$1
  msg=$2
  choices=$3
  default=$4

  if [[ -z "${choices}" && -n "${default}" ]]; then
    msg="${msg} [default: ${default}] "
  elif [[ "${choices}" == "y/n" ]]; then
    if [[ "${default}" == "y" ]]; then
      msg="${msg} [Y/n]"
    else
      msg="${msg} [y/N]"
    fi
  elif [[ -n "${choices}" && -n "${default}" ]]; then
    msg="${msg} [${choices}] (default: ${default})"
  else
    msg="${msg} [${choices}]"
  fi

  if [[ -n "${timeout_seconds}" ]]; then
    msg="${msg} ($(gettext 'Timeout'): ${timeout_seconds}s, $(gettext 'default'): ${default})"
  fi
  echo -n "${msg}: "
  if [[ "${AUTO_INSTALL:-0}" == "1" ]]; then
    echo "${default}"
    export "${var}"="${default}"
    return
  fi

  if [[ -n "${timeout_seconds}" ]]; then
    input=''
    read_started=${SECONDS}
    read -r -t "${timeout_seconds}" input || read_status=$?
    if [[ "${read_status}" != "0" ]]; then
      # Bash 4+ reports SIGALRM; Bash 3 reports 1 for both timeout and EOF.
      if [[ "${read_status}" == "142" ]] ||
        { [[ "${BASH_VERSINFO[0]}" == "3" && "${read_status}" == "1" ]] &&
          (( SECONDS - read_started >= timeout_seconds )); }; then
        echo
        if [[ -z "${input}" ]]; then
          log_warn "$(gettext 'Input timed out; using default'): ${default}"
        fi
      else
        # Closed input and interrupted reads are not an elapsed timeout.
        return "${read_status}"
      fi
    fi
  else
    read -r input
  fi
  if [[ -n "${input}" && "${choices}" == "y/n" ]]; then
    input=$(echo "${input}" | tr '[:upper:]' '[:lower:]')
  fi
  if [[ -z "${input}" && -n "${default}" ]]; then
    export "${var}"="${default}"
  else
    export "${var}"="${input}"
  fi
}

function get_file_md5() {
  file_path=$1
  if [[ -f "${file_path}" ]]; then
    if [[ "${OS}" == "Darwin" ]]; then
      md5 "${file_path}" | awk -F= '{ print $2 }'
    else
      md5sum "${file_path}" | awk '{ print $1 }'
    fi
  fi
}

function check_md5() {
  file=$1
  md5_should=$2

  md5=$(get_file_md5 "${file}")
  if [[ "${md5}" == "${md5_should}" ]]; then
    echo "1"
  else
    echo "0"
  fi
}

function echo_red() {
  echo -e "\033[1;31m$1\033[0m"
}

function echo_green() {
  echo -e "\033[1;32m$1\033[0m"
}

function echo_yellow() {
  echo -e "\033[1;33m$1\033[0m"
}

function echo_done() {
  sleep 0.5
  echo "$(gettext 'complete')"
}

function echo_check() {
  echo -e "$1 \t [\033[32m √ \033[0m]"
}

function echo_warn() {
  echo -e "[\033[33m WARNING \033[0m] $1"
}

function echo_failed() {
  msg="$(gettext 'fail')"
  reason=$1
  if [[ -n "${reason}" ]]; then
    msg="${msg}: ${reason}"
  fi
  echo_red "${msg}"
}

function log_success() {
  echo_green "[SUCCESS] $1"
}

function log_warn() {
  echo_yellow "[WARN] $1"
}

function log_error() {
  echo_red "[ERROR] $1" >&2
}


function get_package_manager() {
  if command -v yum &>/dev/null; then
    echo "yum"
    return 0
  fi
  if command -v apt-get &>/dev/null; then
    echo "apt"
    return 0
  fi
  return 1
}

function update_package_index() {
  local package_manager=$1
  case "${package_manager}" in
    yum)
      yum -q -y makecache
      ;;
    apt)
      apt-get -qq update
      ;;
    *)
      return 1
      ;;
  esac
}

function install_package() {
  local package_manager=$1 package=$2
  case "${package_manager}" in
    yum)
      yum -q -y install "${package}"
      ;;
    apt)
      apt-get -qq -y install "${package}"
      ;;
    *)
      return 1
      ;;
  esac
}

function ensure_iptables() {
  local package_manager

  if command -v iptables &>/dev/null; then
    return 0
  fi
  if ! check_root; then
    log_error "iptables is required and must be installed as root"
    return 1
  fi
  if ! package_manager=$(get_package_manager); then
    log_error "iptables command not found. No yum or apt package manager detected; please download and install iptables manually"
    return 1
  fi

  echo_yellow "iptables command not found; installing with ${package_manager}"
  if ! update_package_index "${package_manager}"; then
    log_error "Failed to update package index with ${package_manager}"
    return 1
  fi
  if ! install_package "${package_manager}" iptables; then
    log_error "Failed to install iptables"
    return 1
  fi
  if ! command -v iptables &>/dev/null; then
    log_error "iptables command not found after installation"
    return 1
  fi
}


function echo_logo() {
  cat "${BASE_DIR}/logo.txt"

  echo -e "\t\t\t\t\t\t\t\t   Version: \033[33m $VERSION \033[0m \n"
}


function prepare_check_required_pkg() {
  if [[ -n "$UNCHECK_DEPENDENCIES" ]]; then
    return 0
  fi
  for i in curl wget tar iptables gettext; do
    command -v $i &>/dev/null || {
        echo_red "$i: $(gettext 'command not found, Please install it first') $i"
        flag=1
    }
  done
  if [[ -n "$flag" ]]; then
    unset flag
    echo
    exit 1
  fi
}

function prepare_set_redhat_firewalld() {
  if command -v firewall-cmd&>/dev/null; then
    if firewall-cmd --state &>/dev/null; then
      docker_subnet=$(get_config DOCKER_SUBNET)
      if ! firewall-cmd --list-rich-rule | grep "${docker_subnet}"&>/dev/null; then
        firewall-cmd --zone=public --add-rich-rule="rule family=ipv4 source address=${docker_subnet} accept" >/dev/null
        firewall-cmd --permanent --zone=public --add-rich-rule="rule family=ipv4 source address=${docker_subnet} accept" >/dev/null
      fi
    fi
  fi
}

function get_host_ip() {
  local default_ip="127.0.0.1"
  host=$(command -v hostname &>/dev/null && hostname -I | cut -d ' ' -f1)
  if [ ! "${host}" ]; then
      host=$(command -v ip &>/dev/null && ip addr | grep 'inet ' | grep -Ev '(127.0.0.1|inet6|docker)' | awk '{print $2}' | head -n 1 | cut -d / -f1)
  fi
  if [[ ${host} =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      echo "${host}"
  else
      echo "${default_ip}"
  fi
}

function ensure_current_installer_link() (
  local current_dir=/opt/current target=/opt/current/installer staging
  # Archive extraction can preserve group-write bits on the HA entrypoint.
  local entry="$PROJECT_DIR/jmsctl.sh"
  if [[ -f "$entry" && ! -L "$entry" && "$(stat -c '%u:%g:%h' -- "$entry")" == 0:0:1 ]]; then
    chmod go-w -- "$entry" || return 1
  fi
  [[ "$PROJECT_DIR" != "$target" ]] || return 0
  mkdir -p -- "$current_dir" || return 1
  if [[ -e "$target" && ! -L "$target" ]]; then
    log_error "$target exists and is not a symbolic link"
    return 1
  fi
  if [[ ! "$target" -ef "$PROJECT_DIR" ]]; then
    staging=$(mktemp -d -- "$current_dir/.installer.XXXXXX") || return 1
    trap 'rm -rf -- "$staging"' EXIT
    ln -s -- "$PROJECT_DIR" "$staging/installer" && mv -Tf -- "$staging/installer" "$target" || return 1
  fi
  printf '%s\n' "$PROJECT_DIR" > /var/run/installer.lock
)
