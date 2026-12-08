#!/usr/bin/env bats
# tests/test_dns.bats — unit tests for DNS diagnostic rules: D5, D1, D2

setup() {
  REPO="${BATS_TEST_DIRNAME}/.."
  JSON_MODE=0 QUIET=0 QUICK=0 EXPERT=0 LOG=/dev/null
  . "$REPO/lib/thresholds.sh"
  . "$REPO/lib/common.sh"
  . "$REPO/lib/globals.sh"
  . "$REPO/lib/traffic.sh"
  . "$REPO/lib/diagnosis.sh"
}

dns_baseline() {
  GATEWAY=192.168.1.1
  GW_LOSS=0 GW_LATENCY=2.5 GW_JITTER=0.3
  PUBLIC_OK=1 PUBLIC_CHECKED=1
  DNS_OK=1 DNS_LINES="192.168.1.1|apple.com|17.253.144.10|OK"$'\n'
  INET_LOSS=0 INET_LOSS_ALT=0
  IS_WIFI=1
  TCP_REACH_ANY_OK=1
  WIFI_SSID="HomeNet"
  WIFI_RSSI=-50
  WIFI_SNR=35
  WIFI_TX=866
  DNS_PRIMARY_FAIL=0
  DNS_FALLBACK_OK=0
  PRIMARY_DNS=""
  SECONDARY_DNS=""
  DIAG=(); DIAG_SEV=(); DIAG_RULE=(); MAX_SEVERITY=0
}

diag_has() {
  local rule="$1"
  for r in "${DIAG_RULE[@]}"; do [ "$r" = "$rule" ] && return 0; done
  return 1
}

diag_text_for() {
  local rule="$1" i
  for i in "${!DIAG_RULE[@]}"; do
    if [ "${DIAG_RULE[$i]}" = "$rule" ]; then printf '%s\n' "${DIAG[$i]}"; return 0; fi
  done
  return 1
}

diag_sev_for() {
  local rule="$1" i
  for i in "${!DIAG_RULE[@]}"; do
    if [ "${DIAG_RULE[$i]}" = "$rule" ]; then printf '%s\n' "${DIAG_SEV[$i]}"; return 0; fi
  done
  return 1
}

assert_contains() {
  case "$1" in (*"$2"*) return 0 ;; *) echo "expected '$1' to contain '$2'" >&2; return 1 ;; esac
}

@test "dns: working direct public resolvers cannot invent a configured fallback" {
  dns_baseline
  . "$REPO/lib/dns.sh"
  DNS_OK=0 DNS_LINES="" TARGET=""
  scutil() {
    printf 'nameserver[0] : 192.0.2.1\nnameserver[1] : 192.0.2.2\n'
  }
  with_timeout() { shift; "$@"; }
  dig() {
    case "$*" in
      *@1.1.1.1*|*@8.8.8.8*) printf '203.0.113.10\n' ;;
    esac
  }
  dns_run >/dev/null || true
  [ "$DNS_PRIMARY_FAIL" -eq 1 ]
  [ "$DNS_FALLBACK_OK" -eq 0 ]
  [ -z "$SECONDARY_DNS" ]
  diagnosis_run >/dev/null
  ! diag_has D5 || { echo "D5 named a resolver that never answered"; return 1; }
  diag_has D1
}

@test "diagnosis: D5 fires when primary DNS fails but secondary resolver responds" {
  dns_baseline
  DNS_OK=0
  DNS_PRIMARY_FAIL=1
  DNS_FALLBACK_OK=1
  PRIMARY_DNS="192.168.1.1"
  SECONDARY_DNS="8.8.8.8"
  DNS_LINES="192.168.1.1|apple.com||FAIL"$'\n'"8.8.8.8|apple.com|17.253.144.10|OK"$'\n'
  diagnosis_run >/dev/null
  diag_has D5 || { echo "rules: ${DIAG_RULE[*]}"; return 1; }
  [ "$(diag_sev_for D5)" = "warn" ]
  assert_contains "$(diag_text_for D5)" "primary DNS server (192.168.1.1) is not responding"
  assert_contains "$(diag_text_for D5)" "silently falling back to secondary DNS (8.8.8.8)"
  ! diag_has D1 || { echo "D1 fired alongside D5!"; return 1; }
}

@test "diagnosis: D5 stays silent when primary DNS resolver is healthy" {
  dns_baseline
  DNS_OK=1
  diagnosis_run >/dev/null
  ! diag_has D5 || { echo "D5 fired on healthy primary DNS"; return 1; }
  ! diag_has D1 || { echo "D1 fired on healthy DNS"; return 1; }
}

@test "diagnosis: D5 yields to D2 when internet is down and all lookups fail" {
  dns_baseline
  DNS_OK=0
  PUBLIC_OK=0
  TCP_REACH_ANY_OK=0 INET_LOSS=100 INET_LOSS_ALT=100
  DNS_PRIMARY_FAIL=1
  DNS_FALLBACK_OK=0
  DNS_LINES="192.168.1.1|apple.com||FAIL"$'\n'"8.8.8.8|apple.com||FAIL"$'\n'
  diagnosis_run >/dev/null
  diag_has D2 || { echo "D2 did not fire when internet was down"; return 1; }
  ! diag_has D5 || { echo "D5 fired when internet was down"; return 1; }
}

@test "diagnosis: D1 fires when lookups are flaky but not an exclusive primary fallback" {
  dns_baseline
  DNS_OK=0
  PUBLIC_OK=1
  DNS_PRIMARY_FAIL=0
  DNS_FALLBACK_OK=0
  DNS_LINES="1.1.1.1|apple.com||FAIL"$'\n'"1.1.1.1|cloudflare.com|104.16.132.229|OK"$'\n'
  diagnosis_run >/dev/null
  diag_has D1 || { echo "D1 did not fire for flaky DNS; rules: ${DIAG_RULE[*]}"; return 1; }
  ! diag_has D5 || { echo "D5 fired without primary failure"; return 1; }
}

@test "dns: D7 fires when SYS_RES answers dig but macOS lookup service returns empty" {
  dns_baseline
  . "$REPO/lib/dns.sh"
  . "$REPO/lib/repairs.sh"
  DNS_OK=0 DNS_LINES="" TARGET=""
  scutil() { printf 'nameserver[0] : 1.1.1.1\n'; }
  with_timeout() { shift; "$@"; }
  dig() { printf '17.253.144.10\n'; }
  dscacheutil() {
    case "$*" in
      *cloudflare.com*) return 0 ;;  # empty = mDNSResponder No Such Record
      *) printf 'ip_address: 17.253.144.10\n' ;;
    esac
  }
  dns_run >/dev/null
  [ "$DNS_OK" -eq 1 ]
  [ "$DNS_SYS_FAIL" -eq 1 ]
  [ "$DNS_SYS_FAIL_NAMES" = "cloudflare.com" ]
  diagnosis_run >/dev/null
  diag_has D7 || { echo "D7 did not fire; rules: ${DIAG_RULE[*]}"; return 1; }
  [ "$(diag_sev_for D7)" = "warn" ]
  assert_contains "$(diag_text_for D7)" "cloudflare.com"
  assert_contains "$(diag_text_for D7)" "mDNSResponder"
  assert_contains "$REPAIR_OFFERS" "D7"$'\x1f'"restart-lookups"
}

@test "dns: D7 catches stale www.<TARGET> negative cache when user targets apex domain" {
  dns_baseline
  . "$REPO/lib/dns.sh"
  DNS_OK=0 DNS_LINES="" TARGET="amazon.com"
  scutil() { printf 'nameserver[0] : 100.100.100.100\n'; }
  with_timeout() { shift; "$@"; }
  dig() { printf '98.87.170.71\n'; }
  dscacheutil() {
    case "$*" in
      *www.amazon.com*) return 0 ;;  # stale negative cache on www redirect target
      *) printf 'ip_address: 98.87.170.71\n' ;;
    esac
  }
  dns_run >/dev/null
  [ "$DNS_SYS_FAIL" -eq 1 ]
  [ "$DNS_SYS_FAIL_NAMES" = "www.amazon.com" ]
  diagnosis_run >/dev/null
  diag_has D7 || { echo "D7 did not fire for www.amazon.com; rules: ${DIAG_RULE[*]}"; return 1; }
  assert_contains "$(diag_text_for D7)" "www.amazon.com"
}

@test "diagnosis: D7 stays silent when lookup service is healthy or suppressed by SOCK-1 / CP-1" {
  dns_baseline
  DNS_SYS_FAIL=0
  diagnosis_run >/dev/null
  ! diag_has D7 || { echo "D7 fired when DNS_SYS_FAIL=0"; return 1; }

  dns_baseline
  DNS_SYS_FAIL=1 DNS_SYS_FAIL_NAMES="www.amazon.com" DNS_LOCAL_FAIL=1
  diagnosis_run >/dev/null
  ! diag_has D7 || { echo "D7 fired alongside SOCK-1"; return 1; }

  dns_baseline
  DNS_SYS_FAIL=1 DNS_SYS_FAIL_NAMES="www.amazon.com" CAPTIVE_PORTAL=1 PUBLIC_OK=0
  diagnosis_run >/dev/null
  ! diag_has D7 || { echo "D7 fired alongside CP-1"; return 1; }
}
