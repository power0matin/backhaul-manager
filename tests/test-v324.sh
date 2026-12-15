#!/usr/bin/env bash
# shellcheck disable=SC2317,SC2329
set -Eeuo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
source "${ROOT_DIR}/backhaul-manager.sh"

checks=0
pass() { checks=$((checks + 1)); }
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
assert_success() { local label="$1"; shift; if "$@"; then pass; else fail "$label"; fi; }
assert_failure() { local label="$1"; shift; if "$@"; then fail "$label (unexpected success)"; else pass; fi; }
assert_eq() { local label="$1" expected="$2" actual="$3"; [[ "$expected" == "$actual" ]] || fail "$label: expected <$expected>, got <$actual>"; pass; }

tmp=$(mktemp -d /tmp/backhaul-manager-v324-tests.XXXXXX)
trap 'rm -rf -- "$tmp"' EXIT

assert_eq "Manager version is 3.2.4" 3.2.4 "$MANAGER_VERSION"

client_config="${tmp}/client.toml"
cat > "$client_config" <<'EOF_CONFIG'
[client]
remote_addr = "203.0.113.10:8005"
transport = "tcpmux"
token = "test-token"
EOF_CONFIG

client_probe_without_remote() (
  local config_file="$1"
  service_is_active_name() { [[ "$1" == "backhaul.service" ]]; }
  service_main_pid() { [[ "$1" == "backhaul.service" ]] && printf '4242'; }
  check_connected_peer_for_pid() { return 1; }
  journalctl() { printf '%s\n' "attempting to establish a new tcpmux control channel connection"; }
  service_health_probe backhaul.service "$config_file"
)
assert_success "client local health passes while the remote server is offline" client_probe_without_remote "$client_config"

verify_client_without_remote() (
  local config_file="$1"
  service_is_active_name() { [[ "$1" == "backhaul.service" ]]; }
  service_main_pid() { [[ "$1" == "backhaul.service" ]] && printf '4242'; }
  check_connected_peer_for_pid() { return 1; }
  journalctl() { printf '%s\n' "failed to receive control channel response: EOF"; }
  sleep() { :; }
  verify_service_health backhaul.service "$config_file" 5
)
assert_success "stable client process passes service verification without a control channel" verify_client_without_remote "$client_config"

client_probe_inactive() (
  local config_file="$1"
  service_is_active_name() { return 1; }
  service_main_pid() { printf '4242'; }
  service_health_probe backhaul.service "$config_file"
)
assert_failure "inactive client service is still unhealthy" client_probe_inactive "$client_config"

client_probe_without_pid() (
  local config_file="$1"
  service_is_active_name() { return 0; }
  service_main_pid() { printf '0'; return 1; }
  service_health_probe backhaul.service "$config_file"
)
assert_failure "client without a MainPID is still unhealthy" client_probe_without_pid "$client_config"

bad_endpoint_config="${tmp}/bad-endpoint.toml"
cat > "$bad_endpoint_config" <<'EOF_CONFIG'
[client]
remote_addr = "not-a-valid-endpoint"
transport = "tcpmux"
token = "test-token"
EOF_CONFIG
client_probe_bad_endpoint() (
  local config_file="$1"
  service_is_active_name() { return 0; }
  service_main_pid() { printf '4242'; }
  service_health_probe backhaul.service "$config_file"
)
assert_failure "invalid client endpoint is rejected by local health validation" client_probe_bad_endpoint "$bad_endpoint_config"

client_connection_state() (
  local config_file="$1" peer="$2" log_text="$3"
  service_main_pid() { printf '4242'; }
  check_connected_peer_for_pid() { [[ "$peer" == "yes" ]]; }
  journalctl() { printf '%s\n' "$log_text"; }
  client_control_channel_connected backhaul.service "$config_file"
)
assert_success "live process-owned peer marks the control channel connected" client_connection_state "$client_config" yes ""
assert_success "authenticated control-channel log marks the client connected" client_connection_state "$client_config" no "control channel established successfully"
assert_failure "later control-channel failure clears stale connected log state" client_connection_state "$client_config" no $'control channel established successfully\nfailed to receive control channel response: EOF'
assert_failure "no connection log and no live peer remains disconnected" client_connection_state "$client_config" no ""

start_client_without_remote() (
  CONFIG_FILE="$1"
  SERVICE_NAME="backhaul.service"
  systemctl() {
    case "$1" in
      daemon-reload|restart|enable) return 0 ;;
      *) return 1 ;;
    esac
  }
  verify_service_health() { return 0; }
  config_role_from_file() { printf 'client'; }
  service_main_pid() { printf '4242'; }
  client_control_channel_connected() { return 1; }
  start_and_verify_service
)
start_output=$(start_client_without_remote "$client_config" 2>&1) || fail "client startup failed without a remote server"
[[ "$start_output" == *"waiting for the Iran server"* ]] || fail "client startup did not explain its waiting state"
pass

printf 'PASS: %d client lifecycle regression checks\n' "$checks"
