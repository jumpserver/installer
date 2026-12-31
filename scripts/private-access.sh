#!/usr/bin/env bash
# Run from jmsctl after checking the installed release.
set -eo pipefail
source "$(dirname "$0")/utils.sh"
umask 077
die(){ echo "$*" >&2; exit 1; }
gateway_enabled && [[ "$(get_web_gateway)" == jumpgate ]] || die "Private access requires EE JumpGate"
mode=$(get_config PRIVATE_ACCESS_MODE off)
base=$(get_config_or_env VOLUME_DIR)
host=$(get_config SERVER_NAME)
conf=/etc/jumpserver/private-access
status=/run/jumpwaf-vpn/status.json
state="$CONFIG_DIR/private-access"
marker="$state/private-only"
pending="$state/pending"
vip=$(get_config PRIVATE_ACCESS_VIP)
health="$SCRIPT_DIR/private-access-health.py"
action=${1:-status}
snapshot() {
  systemctl is-active --quiet jms-private-access && python3 "$health" --snapshot "$status" "$vip" "$@"
}
verify_site() {
  private_access_auth_config --check
}
auth_health() {
  local dir="$base/$(gateway_data_name)/private-access"
  local -a options=()
  if grep -qx 'id = "private-access-guide"' "$dir/auth.toml"; then options+=(--guide); fi
  python3 "$health" --auth "$host" "$1" "$dir/tls/server.crt" "${options[@]}" "${@:2}"
}
validate_runtime() {
  python3 "$SCRIPT_DIR/check-private-access-ports.py" --runtime "$(docker network inspect bridge -f '{{(index .IPAM.Config 0).Gateway}}')"
  local i
  for i in {1..12}; do
    if auth_health 127.0.0.1:443 --required 2>/dev/null; then break; fi
    if [[ "$i" == 12 ]]; then auth_health 127.0.0.1:443 --required || return 1; fi
    sleep 1
  done
  gateway_stream_plan --live
}
wait_for_gateway() {
  local i
  for i in {1..45}; do
    if snapshot >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  die "Gateway could not synchronize private leases"
}
# Exercise the actual auth-only configuration before releasing any host port.
# Compose run publishes no ports. Only the temporary container is removed.
check_candidate() (
  set -eo pipefail
  local cmd probe addr i
  cmd=$(get_docker_compose_cmd_line)
  cmd+=" -f compose/private-only.yml"
  $cmd config --format json | python3 "$SCRIPT_DIR/check-private-access-ports.py"
  probe=$($cmd run -d --pull never --no-deps private-auth)
  [[ "$probe" =~ ^[a-f0-9]{64}$ ]] || die "Invalid authentication probe"
  trap 'docker rm -f "$probe" >/dev/null' EXIT
  addr=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$probe")
  [[ "$addr" =~ ^[0-9.]+$ ]] || die "Authentication probe has no address"
  for i in {1..12}; do
    if auth_health "$addr:8443" 2>/dev/null; then
      echo "Checked the isolated authentication listener and private Compose mappings."
      exit 0
    fi
    sleep 1
  done
  auth_health "$addr:8443"
)
restore_pilot() {
  local cmd
  if docker inspect jms_private_auth >/dev/null 2>&1; then
    [[ $(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}:{{index .Config.Labels "com.docker.compose.service"}}' jms_private_auth) == "$COMPOSE_PROJECT_NAME:private-auth" ]] || die "Unexpected authentication container owner"
    docker rm -f jms_private_auth >/dev/null
  fi
  set_config PRIVATE_ACCESS_MODE pilot
  rm -f "$marker"
  cmd=$(get_docker_compose_cmd_line)
  $cmd up -d --no-deps --pull never --wait --wait-timeout 240 core web
  systemctl restart jms-private-access
  wait_for_gateway
  rm -f "$pending" "$state/pending.sha256"
  echo "Pilot restored. Public business ports are enabled."
}
case "$action" in
  status|doctor)
    printf 'mode=%s auth=https://%s\n' "$mode" "$host"
    [[ "$mode" != off ]] || exit 0
    snapshot --print-state
    if [[ "$action" == doctor ]]; then
      cmd=$(get_docker_compose_cmd_line)
      $cmd config -q
      verify_site
      if [[ "$mode" == private ]]; then validate_runtime; fi
    fi
    exit ;;
  plan|setup|rollback|enforce|confirm|expire) ;;
  *) die "Usage: ./jmsctl.sh private-access setup GROUP_UUID [IP:PORT] | setup --user USERNAME [IP:PORT] | status | doctor | plan | enforce --rollback-after SECONDS | confirm | rollback [--restore-public]" ;;
esac
gateway_lock
[[ "$(get_config CURRENT_VERSION)" == "$VERSION" ]] || die "Use the currently installed release"
case "$action" in
  plan|enforce)
    check_private_access_upgrade
    [[ "$mode" == pilot && ! -e "$pending" && ! -e "$marker" ]] || die "Expected a pilot with no pending cutover"
    snapshot
    gateway_stream_plan --live
    check_candidate
    echo "Public after cutover: authentication TCP 443 and host WireGuard UDP. Web and asset mappings removed. Loopback databases retained."
    [[ "$action" == enforce ]] || exit 0
    [[ ${2:-} == --rollback-after && ${3:-} =~ ^[0-9]{3,4}$ && "$3" -ge 300 && "$3" -le 1800 ]] ||
      die "Specify --rollback-after 300..1800 to allow timed recovery of the public pilot"
    snapshot --connected
    # Recovery runs independently of this SSH session. A stale timer cannot
    # roll back a confirmed cutover or a later attempt.
    id=$(cat /proc/sys/kernel/random/uuid)
    unit="jms-private-rollback-$id"
    install -m 600 "$CONFIG_FILE" "$state/pilot-$id.conf"
    systemd-run --quiet --unit="$unit" --on-active="${3}s" --property=Restart=on-failure \
      --property=RestartSec=15s --working-directory="$PROJECT_DIR" --setenv="JS_CONFIG_DIR=$CONFIG_DIR" \
      /bin/bash "$SCRIPT_DIR/private-access.sh" expire "$id"
    echo "$id" >"$pending"
    date +%s >"$marker"
    set_config PRIVATE_ACCESS_MODE private
    sha256sum "$CONFIG_FILE" >"$state/pending.sha256"
    cmd=$(get_docker_compose_cmd_line)
    # The auth instance may bind TCP 443 only after Web releases it.
    $cmd up -d --pull never --no-deps --wait --wait-timeout 240 core web
    $cmd up -d --pull never --no-deps private-auth
    systemctl restart jms-private-access
    wait_for_gateway
    validate_runtime
    echo "Reconnect and test https://$vip before running ./jmsctl.sh private-access confirm. Until confirmed, the pilot will be restored after $3 seconds from cutover start."
    exit ;;
  confirm)
    [[ "$mode" == private && -s "$pending" ]] || die "No pending cutover"
    sha256sum --check --status "$state/pending.sha256" || die "Configuration changed during trial; re-run the pilot"
    verify_site
    validate_runtime
    snapshot --connected --since "$(cat "$marker")"
    unit="jms-private-rollback-$(cat "$pending")"
    rm "$pending" "$state/pending.sha256"
    systemctl stop "$unit.timer" || true
    echo "Private-only mode confirmed. There is no automatic fallback to public access."
    exit ;;
  expire)
    [[ -s "$pending" && "$(cat "$pending")" == "${2:?}" ]] || exit 0
    # Only restore the exact pilot that the operator authorized for this attempt.
    [[ "$2" =~ ^[a-f0-9-]{36}$ && -s "$state/pilot-$2.conf" ]] || die "Missing pilot backup"
    install -m 600 "$state/pilot-$2.conf" "$CONFIG_FILE.recover"
    mv -f "$CONFIG_FILE.recover" "$CONFIG_FILE"
    restore_pilot
    exit ;;
  rollback)
    if [[ "$mode" == private || -e "$marker" || -e "$pending" ]]; then
      [[ ${2:-} == --restore-public ]] || die "This reopens the previous public endpoints. Specify --restore-public explicitly."
      restore_pilot
      exit
    fi ;;
esac
[[ "$mode" == off || "$mode" == pilot ]] || die "Use the independent operator recovery channel for private-only deployments"
if [[ "$1" == rollback ]]; then
  [[ "$mode" == pilot ]] || exit 0
  systemctl disable --now jms-private-access
  set_config PRIVATE_ACCESS_MODE off
  cmd=$(get_docker_compose_cmd_line)
  $cmd up -d --no-deps --wait --wait-timeout 210 core web
  exit
fi
if [[ "$mode" == pilot && -z "${2:-}" ]]; then
  exec bash "$0" doctor
fi
# Reject unsupported hosts and releases before creating a pilot group or installing files.
private_access_guard
[[ "$(get_config HTTPS_PORT)" == 443 ]] || die "Expected HTTPS 443"
gateway_core_issuer_mount jumpgate || die "Private access requires local Core and JumpGate SSO"
network=()
if [[ ${2:-} == --network ]]; then
  [[ "$mode" == off && $# -ge 6 ]] || die "Use setup --network POOL VIP UDP_PORT only when private access is off"
  network=(--pool "$3" --udp-port "$5")
  requested_vip=$4
  shift 5
  set -- setup "$@"
fi
sh "$PROJECT_DIR/assets/private-access/install.sh" --check
image=$(get_config PRIVATE_ACCESS_CORE_IMAGE "$(get_image_namespace)/core:$VERSION")
docker run --rm --pull never --network none --entrypoint /bin/sh "$image" -ec \
  'test -f /opt/jumpserver/apps/authentication/api/private_access.py &&
   test -f /opt/jumpserver/apps/authentication/migrations/0017_private_access_lease.py'
if [[ "${2:-}" == --user ]]; then
  [[ -n "${3:-}" && "$mode" == off ]] || die "Choose an active account for the first pilot"
  group=$(docker exec -i -e "PILOT_USER=$3" jms_core python apps/manage.py shell -c 'import sys;exec(sys.stdin.read())' < "$PROJECT_DIR/assets/private-access/pilot_group.py" | tail -1)
  set -- setup "$group" "${4:-}"
else
  group=${2:-$(get_config PRIVATE_ACCESS_GROUP)}
fi
endpoint=${3:-$(get_config PRIVATE_ACCESS_ENDPOINT "$host:443")}
[[ "$group" =~ ^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$ ]] || die "A private access user group UUID is required"
[[ "$mode" == off || "$group" == "$(get_config PRIVATE_ACCESS_GROUP)" && "$endpoint" == "$(get_config PRIVATE_ACCESS_ENDPOINT)" ]] || die "Roll back the current pilot before changing site identity"
docker exec -e "GROUP_ID=$group" jms_core python apps/manage.py shell -c 'import os; from users.models import UserGroup; UserGroup.objects.get(pk=os.environ["GROUP_ID"])'
sh "$PROJECT_DIR/assets/private-access/install.sh"
vip=$(sed -n 's/^SERVICE_VIP=//p' "$conf/gateway.env")
network_backup=
if (( ${#network[@]} )); then
  [[ -n "$requested_vip" && -f "$conf/gateway.env" && ! -L "$conf/gateway.env" ]] || die "Invalid gateway configuration"
  vip=$requested_vip
  network_backup=$(mktemp "$conf/.gateway.env.XXXXXX")
  cp "$conf/gateway.env" "$network_backup"
  trap 'mv -f "$network_backup" "$conf/gateway.env"' EXIT
fi
python3 "$SCRIPT_DIR/prepare-private-access.py" --config "$CONFIG_DIR" --volume "$base" --image "$(gateway_image)" \
  --vip "$vip" "${network[@]}" --trusted-proxies "$(private_access_trusted_proxies)" \
  --host "$host" --endpoint "$endpoint" --group "$group" --subnet "$(get_config DOCKER_SUBNET)" --subnet "$(get_config DOCKER_EXECUTOR_SUBNET)"
backup=$(mktemp "$CONFIG_DIR/private-access/.config.XXXXXX")
cp "$CONFIG_FILE" "$backup"
restore(){
  rc=$?
  trap - EXIT
  mv -f "$backup" "$CONFIG_FILE"
  if [[ -n "$network_backup" ]]; then mv -f "$network_backup" "$conf/gateway.env"; fi
  if [[ "$mode" == off ]]; then systemctl disable --now jms-private-access || true; fi
  if [[ "$started" == 1 ]]; then
    cmd=$(get_docker_compose_cmd_line) && $cmd up -d --no-deps --wait --wait-timeout 210 core web
  fi
  exit "$rc"
}
started=0
trap restore EXIT
set_config PRIVATE_ACCESS_GROUP "$group"
set_config PRIVATE_ACCESS_ENDPOINT "$endpoint"
set_config PRIVATE_ACCESS_VIP "$vip"
set_config PRIVATE_ACCESS_MODE pilot
cmd=$(get_docker_compose_cmd_line)
$cmd config -q
$cmd run --rm --no-deps -T --entrypoint python core apps/manage.py shell -c 'from authentication.services.private_access import PrivateAccessConfig; from authentication.models import PrivateAccessLease; PrivateAccessConfig.load(); PrivateAccessLease.objects.exists()' >/dev/null
started=1
$cmd up -d --no-deps --wait --wait-timeout 210 core web
systemctl enable jms-private-access
systemctl restart jms-private-access
for i in {1..30}; do
  if systemctl is-active --quiet jms-private-access && python3 -c 'import json,sys,time; s=json.load(open(sys.argv[1]));sys.exit(not (s["policy_synced"] and abs(time.time()*1000-s["observed_at_ms"])<8000))' "$status" 2>/dev/null; then
    trap - EXIT
    rm -f "$backup"
    if [[ -n "$network_backup" ]]; then rm -f "$network_backup"; fi
    echo "Private access pilot ready. Existing public endpoints retained. Sign in at https://$host"
    exit 0
  fi
  sleep 1
done
die "Gateway failed to publish its first snapshot"
