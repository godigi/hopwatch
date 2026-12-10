#!/usr/bin/env bats
#
# Regression guards for three false-signal bugs found by running netdiag
# against a live dual-stack home network. All three shared a shape: a
# measurement silently failed, and the failure was rendered as a confident
# statement about the user's network rather than as missing data.
#
#   1. progress_spin_start orphaned the spinner already running, so two
#      background processes overwrote the same stderr line at 10 Hz and the
#      label flickered between "Public reachability" and the live section.
#   2. The DHCP-vs-system DNS check compared only nameserver[0] using a
#      substring test, so the router's RA-learned IPv6 resolver read as a
#      manual override on every dual-stack network.
#   3. macOS ping6's -W is a boolean, not a timeout. "-W 2000" made 2000
#      the hostname, ping6 exited before sending a packet, and the empty
#      output was defaulted to 100% loss — a permanent false "IPv6 broken".

setup() {
  REPO="${BATS_TEST_DIRNAME}/.."
  JSON_MODE=0 QUIET=0 QUICK=0 LOG=/dev/null
  SPUN=()
  # thresholds.sh declares the cutoffs diagnosis.sh fires on; bin/hopwatch
  # sources it before common.sh and so must every test that exercises a rule.
  # shellcheck source=../lib/thresholds.sh
  . "$REPO/lib/thresholds.sh"
  # shellcheck source=../lib/common.sh
  . "$REPO/lib/common.sh"
  # shellcheck source=../lib/globals.sh
  . "$REPO/lib/globals.sh"
  # shellcheck source=../lib/gateway.sh
  . "$REPO/lib/gateway.sh"
}

# Reap anything a failing spinner assertion left behind. Without this a
# regression doesn't just fail the test, it hangs the whole suite: the
# orphan inherits bats' stdout pipe and holds it open forever.
teardown() {
  local p
  for p in "${SPUN[@]:-}"; do
    [ -n "$p" ] && kill -9 "$p" 2>/dev/null
  done
  return 0
}

# ── 1. Spinner lifecycle ─────────────────────────────────────────────────
# bats' stderr is a pipe, so _progress_active would short-circuit and every
# spinner assertion below would pass vacuously. Force the gate open.
force_progress() { _progress_active() { return 0; }; }

# Start a spinner with both fds detached, so a leaked child can never pin
# bats' capture pipe open, and record its pid for teardown.
spin() {
  progress_spin_start "$1" >/dev/null 2>&1
  SPUN+=("$_progress_spinner_pid")
}

@test "progress_spin_start stops a spinner that is already running" {
  force_progress
  spin first
  local first="$_progress_spinner_pid"
  [ -n "$first" ]
  kill -0 "$first"

  spin second
  local second="$_progress_spinner_pid"
  [ "$second" != "$first" ]

  # The bug: "first" was never killed, so it kept printing "first…" while
  # "second" printed "second…" — 10 Hz flicker between two labels.
  run kill -0 "$first"
  [ "$status" -ne 0 ]

  progress_spin_stop >/dev/null 2>&1
  run kill -0 "$second"
  [ "$status" -ne 0 ]
}

@test "no spinner outlives the run that started it" {
  force_progress
  spin alpha
  local alpha="$_progress_spinner_pid"
  spin beta
  local beta="$_progress_spinner_pid"
  progress_spin_stop >/dev/null 2>&1

  # An orphan here would keep writing to the user's terminal after netdiag
  # had already exited and returned the prompt.
  run kill -0 "$alpha"; [ "$status" -ne 0 ]
  run kill -0 "$beta";  [ "$status" -ne 0 ]
}

@test "bin/hopwatch clears the spinner from its EXIT trap" {
  run grep -n "progress_spin_stop" "$REPO/bin/hopwatch"
  [ "$status" -eq 0 ]
  [[ "$output" == *"_netdiag_on_exit"* || "$output" == *"spin_stop"* ]] || return 1
  # The trap body itself must reference it, so Ctrl-C can't strand a spinner.
  run awk '/^_netdiag_on_exit\(\)/,/^}/' "$REPO/bin/hopwatch"
  [[ "$output" == *"progress_spin_stop"* ]] || return 1
}

# ── 2. DHCP-vs-system DNS override detection ─────────────────────────────

@test "dual-stack: RA-learned IPv6 resolver plus the DHCP v4 server is not an override" {
  # The exact configuration that produced the false report: macOS lists the
  # router's link-local first and the DHCP-handed v4 server second.
  run dns_is_manual_override "192.168.15.1" "fe80::1298:5fff:fe91:2f00%en0 192.168.15.1"
  [ "$status" -ne 0 ]
}

@test "a link-local-only resolver list is never called an override" {
  # A scoped link-local address can't be typed into System Settings — it is
  # always the router's own RA/RDNSS advertisement.
  run dns_is_manual_override "192.168.15.1" "fe80::1298:5fff:fe91:2f00%en0"
  [ "$status" -ne 0 ]
}

@test "a genuinely overridden resolver is still reported" {
  run dns_is_manual_override "192.168.15.1" "1.1.1.1 8.8.8.8"
  [ "$status" -eq 0 ]
}

@test "override detection compares whole addresses, not substrings" {
  # 192.168.15.1 is a substring of 192.168.15.10, so the old grep -F test
  # silently swallowed a real override.
  run dns_is_manual_override "192.168.15.10" "192.168.15.1"
  [ "$status" -eq 0 ]
}

@test "missing DHCP DNS data makes no override claim" {
  run dns_is_manual_override "" "1.1.1.1"
  [ "$status" -ne 0 ]
}

@test "missing system resolver data makes no override claim" {
  run dns_is_manual_override "192.168.15.1" ""
  [ "$status" -ne 0 ]
}

@test "gateway probe keeps loss unmeasured when ping has no summary" {
  # A command failure is not a measured 100% loss. The fake function keeps
  # this test offline while still exercising gateway_run's parser and
  # timeout wrapper.
  ping() { return 1; }
  QUICK=1 GATEWAY=192.0.2.1 LOG=/dev/null
  run gateway_run
  [ "$status" -eq 0 ]
  [ -z "$GW_LOSS" ]
  [[ "$output" != *"100% loss"* ]] || return 1
}

@test "load-sensitive ping probes do not use macOS ping's whole-run deadline" {
  run grep -nE 'ping -c [0-9]+ -t ' \
    "$REPO/lib/bufferbloat.sh" "$REPO/lib/mtr.sh" "$REPO/lib/public.sh" "$REPO/lib/mtu.sh"
  [ "$status" -ne 0 ]
}

@test "optional macOS probes are wall-clock bounded" {
  run grep -n 'with_timeout .*system_profiler' "$REPO/lib/wifi_scan.sh"
  [ "$status" -eq 0 ]
  run grep -n 'with_timeout .*log show' "$REPO/lib/wifi_disconnect.sh"
  [ "$status" -eq 0 ]
  run grep -n 'with_timeout .*wdutil info' "$REPO/lib/wifi.sh"
  [ "$status" -eq 0 ]
  run grep -n 'with_timeout .*nc -6' "$REPO/lib/ipv6.sh"
  [ "$status" -eq 0 ]
}

@test "comma-separated DHCP lists are split into individual addresses" {
  run dns_is_manual_override "192.168.15.1, 192.168.15.2" "192.168.15.2"
  [ "$status" -ne 0 ]
}

@test "dns_routable_resolvers drops link-local entries from the reported list" {
  run dns_routable_resolvers "fe80::1298:5fff:fe91:2f00%en0 192.168.15.1"
  [ "$output" = "192.168.15.1" ]
}

@test "DH-2 does not fire on a dual-stack network using the router's DNS" {
  # shellcheck source=../lib/diagnosis.sh
  . "$REPO/lib/diagnosis.sh"
  GATEWAY=192.168.15.1
  DHCP_DNS_SERVERS="192.168.15.1"
  SYS_RES_ALL="fe80::1298:5fff:fe91:2f00%en0 192.168.15.1"
  SYS_RES="fe80::1298:5fff:fe91:2f00%en0"
  DIAG=(); DIAG_SEV=(); DIAG_RULE=(); MAX_SEVERITY=0
  diagnosis_run >/dev/null
  [[ " ${DIAG_RULE[*]:-} " != *" DH-2 "* ]] || return 1
}

@test "DH-2 still fires when the resolver really was replaced" {
  # shellcheck source=../lib/diagnosis.sh
  . "$REPO/lib/diagnosis.sh"
  GATEWAY=192.168.15.1
  DHCP_DNS_SERVERS="192.168.15.1"
  SYS_RES_ALL="1.1.1.1 8.8.8.8"
  SYS_RES="1.1.1.1"
  DIAG=(); DIAG_SEV=(); DIAG_RULE=(); MAX_SEVERITY=0
  diagnosis_run >/dev/null
  [[ " ${DIAG_RULE[*]:-} " == *" DH-2 "* ]] || return 1
}

# ── 3. ping6 flags and unknown-vs-broken IPv6 ────────────────────────────

@test "ping6 accepts the flags ipv6_run uses and reports statistics" {
  # Loopback, so this needs no network. macOS ping6's -W is a boolean in
  # the [-DdfHmnNoqrRtvwW] cluster; the old "-W 2000" made 2000 the
  # hostname and ping6 died with "nodename nor servname provided".
  run ping6 -c 2 -i 0.2 ::1
  [ "$status" -eq 0 ]
  [[ "$output" == *"packet loss"* ]] || return 1
}

@test "lib/ipv6.sh does not pass -W to ping6" {
  run grep -n "ping6 " "$REPO/lib/ipv6.sh"
  [ "$status" -eq 0 ]
  [[ "$output" != *"-W"* ]] || return 1
}

@test "ipv6_parse_ping_loss reads the loss percentage" {
  # shellcheck source=../lib/ipv6.sh
  . "$REPO/lib/ipv6.sh"
  run ipv6_parse_ping_loss "5 packets transmitted, 4 packets received, 20.0% packet loss"
  [ "$output" = "20.0" ]
}

@test "ipv6_parse_ping_loss returns empty for output it cannot parse" {
  # Defaulting to 100 turned "the measurement failed" into "your network is
  # broken" — the whole substance of the ping6 bug.
  . "$REPO/lib/ipv6.sh"
  run ipv6_parse_ping_loss ""
  [ -z "$output" ]
  run ipv6_parse_ping_loss "ping6: nodename nor servname provided, or not known"
  [ -z "$output" ]
}

@test "V6-1 does not fire when only the ping6 measurement is missing" {
  # shellcheck source=../lib/diagnosis.sh
  . "$REPO/lib/diagnosis.sh"
  GATEWAY=192.168.15.1
  PUBLIC_OK=1
  IPV6_AVAILABLE=1 IPV6_PING_LOSS="" IPV6_AAAA_OK=1 IPV6_TCP_OK=1
  DIAG=(); DIAG_SEV=(); DIAG_RULE=(); MAX_SEVERITY=0
  diagnosis_run >/dev/null
  [[ " ${DIAG_RULE[*]:-} " != *" V6-1 "* ]] || return 1
}

@test "V6-1 still fires on genuinely lossy IPv6" {
  # shellcheck source=../lib/diagnosis.sh
  . "$REPO/lib/diagnosis.sh"
  GATEWAY=192.168.15.1
  PUBLIC_OK=1
  IPV6_AVAILABLE=1 IPV6_PING_LOSS="100" IPV6_AAAA_OK=1 IPV6_TCP_OK=1
  DIAG=(); DIAG_SEV=(); DIAG_RULE=(); MAX_SEVERITY=0
  diagnosis_run >/dev/null
  [[ " ${DIAG_RULE[*]:-} " == *" V6-1 "* ]] || return 1
}

@test "D3 fires when primary DNS latency exceeds threshold" {
  . "$REPO/lib/diagnosis.sh"
  GATEWAY=192.168.15.1 PUBLIC_OK=1 DNS_OK=1 SYS_RES="192.168.15.1" SYS_RES_MS=300
  DIAG=(); DIAG_SEV=(); DIAG_RULE=(); MAX_SEVERITY=0
  diagnosis_run >/dev/null
  [[ " ${DIAG_RULE[*]:-} " == *" D3 "* ]] || return 1
}

@test "D3 stays silent when primary DNS latency is fast" {
  . "$REPO/lib/diagnosis.sh"
  GATEWAY=192.168.15.1 PUBLIC_OK=1 DNS_OK=1 SYS_RES="1.1.1.1" SYS_RES_MS=25
  DIAG=(); DIAG_SEV=(); DIAG_RULE=(); MAX_SEVERITY=0
  diagnosis_run >/dev/null
  [[ " ${DIAG_RULE[*]:-} " != *" D3 "* ]] || return 1
}

@test "D4 fires when DNS NXDOMAIN is hijacked to an IP" {
  . "$REPO/lib/diagnosis.sh"
  GATEWAY=192.168.15.1 PUBLIC_OK=1 DNS_OK=1 SYS_RES="192.168.15.1" DNS_NXDOMAIN_HIJACK_IP="198.105.254.11"
  DIAG=(); DIAG_SEV=(); DIAG_RULE=(); MAX_SEVERITY=0
  diagnosis_run >/dev/null
  [[ " ${DIAG_RULE[*]:-} " == *" D4 "* ]] || return 1
}

@test "V6-2 fires when configured IPv6 DNS resolver is unresponsive" {
  . "$REPO/lib/diagnosis.sh"
  GATEWAY=192.168.15.1 PUBLIC_OK=1 DNS_OK=1 IPV6_DNS_FAIL="2001:4860:4860::8888"
  DIAG=(); DIAG_SEV=(); DIAG_RULE=(); MAX_SEVERITY=0
  diagnosis_run >/dev/null
  [[ " ${DIAG_RULE[*]:-} " == *" V6-2 "* ]] || return 1
}

@test "_run_per_hop_fallback preserves traceroute hop numbers when intermediate hops time out" {
  . "$REPO/lib/mtr.sh"
  ping_parse_summary() { printf '0|10.5|0.5'; }
  ping() { :; }
  with_timeout() { shift; "$@"; }
  TRACE_LINES=$'1|192.168.1.1|1.2\n2||\n3|100.64.0.1|8.5\n'
  HOPS=("192.168.1.1" "100.64.0.1")
  _run_per_hop_fallback >/dev/null
  [ "${HOP_NUMS[0]}" -eq 1 ]
  [ "${HOP_NUMS[1]}" -eq 3 ]
  [ "${HOP_IPS[0]}" = "192.168.1.1" ]
  [ "${HOP_IPS[1]}" = "100.64.0.1" ]
}

@test "Tailscale without exit node does not set VPN_ACTIVE=1" {
  . "$REPO/lib/vpn.sh"
  scutil() { printf ''; }
  tailscale() {
    printf '{"BackendState":"Running","Self":{"HostName":"my-mac"},"ExitNodeStatus":null}'
  }
  INTERFACE="en0"
  vpn_detect
  [ "$VPN_ACTIVE" -eq 0 ]
  [ -z "$VPN_TYPE" ]
}

@test "Tailscale with active exit node sets VPN_ACTIVE=1" {
  . "$REPO/lib/vpn.sh"
  scutil() { printf ''; }
  tailscale() {
    printf '{"BackendState":"Running","Self":{"HostName":"my-mac"},"ExitNodeStatus":{"Online":true,"TailscaleIPs":["100.64.1.2"]}}'
  }
  INTERFACE="en0"
  vpn_detect
  [ "$VPN_ACTIVE" -eq 1 ]
  [ "$VPN_TYPE" = "tailscale-exit-node" ]
  [[ "$VPN_NAME" == *"100.64.1.2"* ]]
}

@test "wifi_disconnect_run ignores CoreWiFi GET LINK DOWN STATUS queries and counts real disconnects" {
  . "$REPO/lib/wifi_disconnect.sh"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat <<'EOF' > "$BATS_TEST_TMPDIR/bin/log"
#!/bin/sh
cat <<'LOG'
2026-11-22 16:21:07.123456+0700 0x100 Default 0x0 819 0 WiFiAgent: (CoreWiFi) [com.apple.WiFiManager:] [corewifi] BEGIN REQ [GET LINK DOWN STATUS] (pid=819 proc=WiFiAgent)
2026-11-22 16:21:07.123595+0700 0x100 Default 0x0 819 0 WiFiAgent: (CoreWiFi) [com.apple.WiFiManager:] [corewifi] END REQ [GET LINK DOWN STATUS] took 0.000139417s (pid=819 proc=WiFiAgent)
LOG
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/log"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" IS_WIFI=1 QUICK=0 WIFI_DISCONNECT_WINDOW_HOURS=1
  WIFI_DISCONNECT_COUNT=0
  wifi_disconnect_run >/dev/null
  [ "$WIFI_DISCONNECT_COUNT" -eq 0 ]

  cat <<'EOF' > "$BATS_TEST_TMPDIR/bin/log"
#!/bin/sh
cat <<'LOG'
2026-11-22 16:21:07.123456+0700 0x100 Default 0x0 819 0 WiFiAgent: (CoreWiFi) [com.apple.WiFiManager:] [corewifi] BEGIN REQ [GET LINK DOWN STATUS] (pid=819 proc=WiFiAgent)
2026-11-22 16:21:07.123595+0700 0x100 Default 0x0 819 0 WiFiAgent: (CoreWiFi) [com.apple.WiFiManager:] [corewifi] END REQ [GET LINK DOWN STATUS] took 0.000139417s (pid=819 proc=WiFiAgent)
2026-11-22 16:22:01.000000+0700 0x101 Default 0x0 470 0 airportd: Info: disassociated from HomeNet reason=8
2026-11-22 16:23:05.000000+0700 0x102 Default 0x0 470 0 airportd: Info: en0 link down
LOG
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/log"
  WIFI_DISCONNECT_COUNT=0
  wifi_disconnect_run >/dev/null
  [ "$WIFI_DISCONNECT_COUNT" -eq 2 ]
}

@test "informational rules FW-1, PX-1, DH-2, W3, and W6 carry no impacts and do not degrade suitability" {
  run "$REPO/bin/hopwatch" --rules-catalog
  [ "$status" -eq 0 ]
  printf '%s' "$output" | python3 -c '
import json, os, sys
sys.path.insert(0, os.path.join("'"$REPO"'", "helpers"))
from suitability import project

by_id = {r["id"]: r for r in json.load(sys.stdin)["rules"]}
for rid in ("FW-1", "PX-1", "DH-2", "W3", "W6"):
    assert "impacts" not in by_id[rid], f"{rid} should not carry impacts: {by_id[rid]}"

out = project(
    fired=["VPN-1", "VPN-2", "FW-1", "PX-1", "DH-2", "W3", "W6", "WAN-1b"],
    measured={"bufferbloat", "loss", "speed", "mtu", "path"},
)
assert all(e["verdict"] == "good" for e in out), out
'
}

@test "chained home routers record passive double_nat telemetry without emitting NAT-1 diagnosis or warning" {
  # shellcheck source=../lib/wan.sh
  . "$REPO/lib/wan.sh"
  TRACE_LINES=$'1|192.168.1.1|1.2\n2|192.168.0.1|2.4\n3|1.1.1.1|12.5\n'
  GATEWAY="192.168.1.1"
  WAN_DOUBLE_NAT=0
  WAN_DOUBLE_NAT_CHAIN=""
  WAN_LB_ACTIVE=0
  WAN_LB_ASNS=""
  DIAG=(); DIAG_SEV=(); DIAG_RULE=(); MAX_SEVERITY=0

  wan_double_nat_run >/dev/null
  [ "$WAN_DOUBLE_NAT" -eq 1 ]

  wan_diagnosis_run
  [ "${#DIAG[@]}" -eq 0 ]
  [ "$MAX_SEVERITY" -eq 0 ]
}

@test "emit_json build_tcp_reach splits IPv6 literal targets on the last colon" {
  run env NETDIAG_TCP_REACH_LINES=$'1.1.1.1:443|OK|12\n2606:4700:4700::1111:443|OK|18\n' \
    python3 "$REPO/helpers/emit_json.py"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | python3 -c '
import json, sys
rows = json.load(sys.stdin)["tcp_reach"]
assert len(rows) == 2, rows
assert rows[1]["host"] == "2606:4700:4700::1111", rows[1]
assert rows[1]["port"] == 443, rows[1]
assert rows[1]["ok"] is True, rows[1]
assert rows[1]["elapsed_ms"] == 18.0, rows[1]
'
}

@test "traceroute _parse_trace_lines parses IPv6 hops alongside IPv4 hops" {
  # shellcheck source=../lib/traceroute.sh
  . "$REPO/lib/traceroute.sh"
  local sample=$' 1  2606:4700:4700::1  4.123 ms\n 2  *\n 3  2606:4700:4700::1111  14.567 ms\n'
  run _parse_trace_lines <<<"$sample"
  [ "$status" -eq 0 ]
  [ "$output" = $'1|2606:4700:4700::1|4.123\n2||\n3|2606:4700:4700::1111|14.567' ]
}

@test "wan_diagnosis_run does not mistake dual-stack IPv4+IPv6 for WAN-1b CGNAT" {
  # shellcheck source=../lib/wan.sh
  . "$REPO/lib/wan.sh"
  WAN_DOUBLE_NAT=0
  WAN_NAT_ISP_COUNT=0
  WAN_LB_ACTIVE=0
  WAN_LB_ASNS="AS13335"
  WAN_LB_IPS="203.0.113.42 2001:db8:77::5"
  DIAG=(); DIAG_SEV=(); DIAG_RULE=(); MAX_SEVERITY=0

  wan_diagnosis_run
  [ "${#DIAG[@]}" -eq 0 ]

  WAN_LB_IPS="198.51.100.10 198.51.100.11"
  wan_diagnosis_run
  [ "${#DIAG[@]}" -eq 1 ]
  [ "${DIAG_RULE[0]}" = "WAN-1b" ]
}

@test "path_parse_network_extensions ignores terminated and uninstalled extensions" {
  # shellcheck source=../lib/path.sh
  . "$REPO/lib/path.sh"
  local input=$'--- com.apple.system_extension.network_extension\nenabled\tactive\tteamID\tbundleID (version)\tname\t[state]\n*\t*\tTEAM1\tcom.example.active (1.0/1)\tActive Filter\t[activated enabled]\n\t\tTEAM2\tcom.example.removed (1.0/1)\tOld Filter\t[terminated waiting to uninstall on reboot]\n\t\tTEAM3\tcom.example.gone (1.0/1)\tGone Filter\t[uninstalled]\n'
  run path_parse_network_extensions "$input"
  [ "$status" -eq 0 ]
  [ "$output" = "com.example.active" ]
}

@test "--help lists restart-lookups repair and does not duplicate --install-recorder" {
  run "$REPO/bin/hopwatch" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"restart-lookups"* ]]
  local count
  count="$(printf '%s\n' "$output" | grep -c -- '--install-recorder')"
  [ "$count" -eq 1 ]
}

@test "D7 diagnosis uses singular pronoun for one domain and plural for multiple domains" {
  # shellcheck source=../lib/diagnosis.sh
  . "$REPO/lib/diagnosis.sh"
  GATEWAY="192.168.1.1"
  PUBLIC_OK=1
  PUBLIC_CHECKED=1
  GW_LOSS=0
  DNS_OK=1
  DNS_SYS_FAIL=1

  DNS_SYS_FAIL_NAMES="apple.com"
  DIAG=(); DIAG_SEV=(); DIAG_RULE=(); MAX_SEVERITY=0
  diagnosis_run >/dev/null
  [[ "${DIAG[0]}" == *"failing to look it up"* ]]

  DNS_SYS_FAIL_NAMES="apple.com, cloudflare.com"
  DIAG=(); DIAG_SEV=(); DIAG_RULE=(); MAX_SEVERITY=0
  diagnosis_run >/dev/null
  [[ "${DIAG[0]}" == *"failing to look them up"* ]]
}

@test "_parse_trace_lines preserves scoped IPv6 link-local addresses" {
  # shellcheck source=../lib/traceroute.sh
  . "$REPO/lib/traceroute.sh"
  run _parse_trace_lines <<'EOF'
 1  fe80::1%en0  4.123 ms
 2  2001:4860:4860::8888  12.456 ms
 3  *
EOF
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "1|fe80::1%en0|4.123" ]
  [ "${lines[1]}" = "2|2001:4860:4860::8888|12.456" ]
  [ "${lines[2]}" = "3||" ]
}
