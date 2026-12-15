#!/usr/bin/env bash

set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test_helper.sh"

test_dir="${TEST_TMP_ROOT}/conf"
mkdir -p "${test_dir}"
export CONFIG_FILE="${test_dir}/config.txt"
export CONFIG_DIR="${test_dir}"
export CONFIG_SAFE_FILE="${test_dir}/config_safe.txt"
export OS
OS=$(uname -s)

printf '%s\n' \
  'PASSWORD=abc=def' \
  'LABEL=hello world' \
  'REDIS_SENTINEL_HOSTS=old' >"${CONFIG_FILE}"

. "${TEST_ROOT}/scripts/gists/common.sh"
. "${TEST_ROOT}/scripts/gists/conf.sh"

assert_eq 'abc=def' "$(get_config PASSWORD)" 'get_config must preserve equals signs'
assert_eq 'hello world' "$(get_config LABEL)" 'get_config must preserve spaces'

sentinel_hosts='mymaster/10.0.0.1:26379,10.0.0.2:26379'
set_config REDIS_SENTINEL_HOSTS "${sentinel_hosts}"
assert_eq "${sentinel_hosts}" "$(get_config REDIS_SENTINEL_HOSTS)" 'set_config must preserve commas'

special_value='a&b,c=d\path with spaces'
set_config SPECIAL_VALUE "${special_value}"
assert_eq "${special_value}" "$(get_config SPECIAL_VALUE)" 'set_config must preserve special characters'

set_config EMPTY_VALUE ''
assert_eq '1' "$(has_config EMPTY_VALUE)" 'set_config must create explicitly empty values'

printf 'PASS: config round trips complex values\n'

# Reusing the same installer with JS_CONFIG_DIR must also update Compose's
# implicit environment. A stale project link can pass preflight but publish
# the previous site's ports.
PROJECT_DIR="$test_dir/installer"
mkdir -p "$PROJECT_DIR/compose"
old="$test_dir/previous.config"
printf 'HTTP_PORT=19880\n' >"$old"
ln -s "$old" "$PROJECT_DIR/compose/.env"
ln -s "$test_dir/removed" "$PROJECT_DIR/.env"
ensure_config_env_links
for link in "$PROJECT_DIR/.env" "$PROJECT_DIR/compose/.env"; do
  [[ -L "$link" && "$link" -ef "$CONFIG_FILE" ]] || fail "stale Compose environment link $link"
done
assert_eq 'HTTP_PORT=19880' "$(cat "$old")" 'previous config must be preserved'
ensure_config_env_links
printf 'PASS: stale and dangling env links follow the active configuration on retries\n'

# Reject an operator file before repairing the other path. No files may be lost.
unlink "$PROJECT_DIR/compose/.env"
printf 'OPERATOR_SETTING=keep\n' >"$PROJECT_DIR/compose/.env"
CONFIG_FILE="$old"
if ensure_config_env_links 2>"$test_dir/env.err"; then fail 'must preserve operator-owned files'; fi
assert_contains "$(cat "$test_dir/env.err")" 'Refusing to replace'
assert_eq 'OPERATOR_SETTING=keep' "$(cat "$PROJECT_DIR/compose/.env")"
[[ "$PROJECT_DIR/.env" -ef "$test_dir/config.txt" ]] || fail 'partial env link update'
printf 'PASS: operator files are preserved and block an ambiguous Compose switch\n'
