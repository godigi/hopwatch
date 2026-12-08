# shellcheck shell=bash
# lib/dns.sh — DNS resolution checks against system resolver + 1.1.1.1 +
# 8.8.8.8 for apple.com, cloudflare.com, and (if set) $TARGET.
#
# Reads:  TARGET, DHCP_DNS_SERVERS
# Writes: DNS_OK, DNS_LINES, SYS_RES, SYS_RES_ALL, SYS_RES_MS, DNS_NXDOMAIN_HIJACK_IP, IPV6_DNS_FAIL,
#         DNS_PRIMARY_FAIL, DNS_FALLBACK_OK, PRIMARY_DNS, SECONDARY_DNS,
#         DNS_SYS_FAIL, DNS_SYS_FAIL_NAMES,
#         DNS_LOCAL_FAIL, DNS_LOCAL_BIND, DNS_UDP_SOCKETS, DNS_UDP_HOLDERS,
#         DNS_UDP_TOP_SHARE_PCT, DNS_UDP_TOP_APP_BUNDLE, DNS_UDP_TOP_APP_NAME,
#         DNS_TCP_DNS_OK (see dns_probe in lib/common.sh)
# Entry:  dns_run
#
# Safe to run in parallel — does not contend on the WAN link.

dns_run() {
  hdr "DNS"
  local name dns_fail=0 dns_names
  local _primary_total_count=0 _primary_fail_count=0
  # A probe that comes back empty may mean "the resolver did not answer" or
  # "this Mac could not send the question". dns_probe tells them apart and
  # records the second as DNS_LOCAL_FAIL — see SOCK-1.
  dns_local_reset
  dns_check() {
    local r="$1" n="$2" o
    dns_probe "$r" "$n" || true
    o="$DNS_PROBE_ANSWER"
    if [ -n "$o" ]; then
      ok "$r → $n = $o"
      DNS_LINES+="${r}|${n}|${o}|OK"$'\n'
      return 0
    fi
    bad "$r → $n FAILED"
    DNS_LINES+="${r}|${n}||FAIL"$'\n'
    return 1
  }
  # scutil prints one resolver block per scope, so the same nameserver shows
  # up several times — dedupe but keep configured order. SYS_RES stays the
  # first entry (the one dig is aimed at, scope suffix and all); SYS_RES_ALL
  # is what the DHCP comparison needs, because on a dual-stack network the
  # DHCP-handed server sits at index 1 behind the router's link-local.
  SYS_RES_ALL="$(scutil --dns 2>/dev/null \
    | awk '/nameserver\[[0-9]+\]/ && !seen[$3]++ { printf "%s%s", (n++ ? " " : ""), $3 }')"
  SYS_RES="${SYS_RES_ALL%% *}"
  # shellcheck disable=SC2206 # intentional word splitting of space-separated resolver IP addresses
  local -a _res_list=( $SYS_RES_ALL )
  [ -n "$SYS_RES_ALL" ] && info "System resolvers: $SYS_RES_ALL"
  if dns_is_manual_override "$DHCP_DNS_SERVERS" "$SYS_RES_ALL"; then
    warn "DHCP handed out '$DHCP_DNS_SERVERS' but the system is using $(dns_routable_resolvers "$SYS_RES_ALL") — manual DNS override?"
  fi
  dns_names=( apple.com cloudflare.com )
  if [ -n "$TARGET" ]; then
    # Skip querying TARGET as a forward DNS name if it is an IP literal.
    # An IP address cannot resolve as an A record; querying it causes false
    # DNS lookup failures, lowers DNS_OK, and trips CONN-1.
    if [[ ! "$TARGET" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ && "$TARGET" != *":"* ]]; then
      dns_names+=( "$TARGET" )
    fi
  fi
  local -a _sys_ok_names=()
  DNS_SYS_FAIL=0
  DNS_SYS_FAIL_NAMES=""
  for name in "${dns_names[@]}"; do
    if [ -n "$SYS_RES" ]; then
      _primary_total_count=$((_primary_total_count+1))
      if dns_check "$SYS_RES" "$name"; then
        _sys_ok_names+=( "$name" )
      else
        dns_fail=$((dns_fail+1))
        _primary_fail_count=$((_primary_fail_count+1))
      fi
    fi
    dns_check 1.1.1.1 "$name" || dns_fail=$((dns_fail+1))
    dns_check 8.8.8.8 "$name" || dns_fail=$((dns_fail+1))
  done
  [ "$dns_fail" -eq 0 ] && DNS_OK=1

  # When TARGET is a bare apex domain (e.g. amazon.com), browsers typically
  # redirect immediately to www.<TARGET>. If SYS_RES resolves www.<TARGET>,
  # include it in the macOS lookup-service comparison so a stale negative
  # cache on the www subdomain is caught even when the user passed the apex.
  if [ -n "$TARGET" ] && [ -n "$SYS_RES" ] \
     && [[ ! "$TARGET" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ && "$TARGET" != *":"* ]] \
     && [[ "$TARGET" != www.* && "$TARGET" == *.* ]]; then
    local _dots="${TARGET//[^.]/}"
    if [ "${#_dots}" -eq 1 ]; then
      if dns_probe "$SYS_RES" "www.${TARGET}"; then
        _sys_ok_names+=( "www.${TARGET}" )
      fi
    fi
  fi

  # Compare macOS's own lookup service (mDNSResponder) against the names
  # SYS_RES already resolved via direct dig. dig bypasses mDNSResponder, so
  # a domain SYS_RES answers directly while dscacheutil returns nothing
  # proves a local lookup-service wedge or stale negative cache (D7).
  if [ "${#_sys_ok_names[@]}" -gt 0 ] && declare -f dns_sys_lookup >/dev/null 2>&1; then
    local _sn _s_rc
    for _sn in "${_sys_ok_names[@]}"; do
      _s_rc=0
      dns_sys_lookup "$_sn" || _s_rc=$?
      if [ "$_s_rc" -eq 2 ]; then
        break
      elif [ "$_s_rc" -eq 1 ]; then
        DNS_SYS_FAIL=1
        DNS_SYS_FAIL_NAMES+="${DNS_SYS_FAIL_NAMES:+, }${_sn}"
        warn "macOS lookup service (mDNSResponder) failed to resolve ${_sn} while ${SYS_RES} answered directly"
      fi
    done
  fi

  # Check for unresponsive primary resolver with silent secondary fallback (D5)
  if [ "$_primary_total_count" -gt 0 ] && [ "$_primary_fail_count" -eq "$_primary_total_count" ]; then
    DNS_PRIMARY_FAIL=1
    PRIMARY_DNS="$SYS_RES"
    local sec_r sec_ans
    for sec_r in "${_res_list[@]:1}"; do
      dns_probe "$sec_r" cloudflare.com || true
      sec_ans="$DNS_PROBE_ANSWER"
      if [ -n "$sec_ans" ]; then
        DNS_FALLBACK_OK=1
        SECONDARY_DNS="$sec_r"
        break
      fi
    done
    # Direct public-resolver answers above prove only those resolvers
    # work. They cannot establish fallback to a configured secondary.
  fi

  # Latency check on primary system resolver
  if [ -n "$SYS_RES" ]; then
    local t0 t1 probe_ans
    t0="${EPOCHREALTIME:-}"
    dns_probe "$SYS_RES" cloudflare.com || true
    probe_ans="$DNS_PROBE_ANSWER"
    t1="${EPOCHREALTIME:-}"
    if [ -n "$t0" ] && [ -n "$t1" ] && [ -n "$probe_ans" ]; then
      SYS_RES_MS="$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.0f", (b-a)*1000}')"
    fi
  fi

  # NXDOMAIN hijacking probe against SYS_RES
  if [ -n "$SYS_RES" ]; then
    local nx_probe="probe-nx-$$-$RANDOM-$RANDOM.example.invalid"
    local nx_ans
    nx_ans="$(with_timeout 3 dig +time=2 +tries=1 +short @"$SYS_RES" "$nx_probe" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
    if [ -n "$nx_ans" ]; then
      DNS_NXDOMAIN_HIJACK_IP="$nx_ans"
      warn "DNS hijacking detected: $SYS_RES resolved non-existent domain $nx_probe to $nx_ans"
    fi
  fi

  # IPv6 nameserver check
  if [ -n "$SYS_RES_ALL" ]; then
    for r in $SYS_RES_ALL; do
      if [[ "$r" == *":"* ]]; then
        local v6_ans
        dns_probe "$r" apple.com || true
        v6_ans="$DNS_PROBE_ANSWER"
        if [ -z "$v6_ans" ]; then
          IPV6_DNS_FAIL="$r"
          warn "IPv6 DNS resolver $r is configured but not responding"
          break
        fi
      fi
    done
  fi

  # If launched via launch_parallel, persist the writes back across the
  # subshell boundary. setvar is a no-op when called from a normal sync
  # function (no NETDIAG_PAR_VARS), so this is safe either way.
  if [ -n "${NETDIAG_PAR_VARS:-}" ]; then
    setvar DNS_OK "$DNS_OK"
    setvar DNS_LINES "$DNS_LINES"
    setvar SYS_RES "$SYS_RES"
    setvar SYS_RES_ALL "$SYS_RES_ALL"
    setvar SYS_RES_MS "$SYS_RES_MS"
    setvar DNS_NXDOMAIN_HIJACK_IP "$DNS_NXDOMAIN_HIJACK_IP"
    setvar IPV6_DNS_FAIL "$IPV6_DNS_FAIL"
    setvar DNS_PRIMARY_FAIL "$DNS_PRIMARY_FAIL"
    setvar DNS_FALLBACK_OK "$DNS_FALLBACK_OK"
    setvar PRIMARY_DNS "$PRIMARY_DNS"
    setvar SECONDARY_DNS "$SECONDARY_DNS"
    setvar DNS_SYS_FAIL "$DNS_SYS_FAIL"
    setvar DNS_SYS_FAIL_NAMES "$DNS_SYS_FAIL_NAMES"
    setvar DNS_LOCAL_FAIL "$DNS_LOCAL_FAIL"
    setvar DNS_LOCAL_BIND "$DNS_LOCAL_BIND"
    setvar DNS_UDP_SOCKETS "$DNS_UDP_SOCKETS"
    setvar DNS_UDP_HOLDERS "$DNS_UDP_HOLDERS"
    setvar DNS_UDP_TOP_SHARE_PCT "$DNS_UDP_TOP_SHARE_PCT"
    setvar DNS_UDP_TOP_APP_BUNDLE "$DNS_UDP_TOP_APP_BUNDLE"
    setvar DNS_UDP_TOP_APP_NAME "$DNS_UDP_TOP_APP_NAME"
    setvar DNS_TCP_DNS_OK "$DNS_TCP_DNS_OK"
  fi
}
