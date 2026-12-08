# shellcheck shell=bash
# lib/output.sh — JSON build, baseline regression check, "Report saved to"
# line, and the text report's "What should work here" section. Always
# builds JSON (the baseline helper needs it); rebuilds after the
# regression check so regressions surface inside the JSON's diagnosis
# array too.
#
# Reads:  almost every module global
# Writes: BASELINE_JSON, MOST_LIKELY_ROOT_CAUSE (recomputed),
#         DIAGNOSIS_LINES (extended with regressions), MAX_SEVERITY
#         (extended via add_diag), $LOG_DIR/baseline.jsonl (file)
# Entry:  output_run, suitability_run (called from diagnosis_run — see
#         suitability_run's own comment for why it lives here but is
#         invoked from lib/diagnosis.sh rather than from output_run)

build_json() {
  # Most-likely root cause = first critical diagnosis, else warn (BR-1 outranks
  # other warnings because it breaks active browsing), else info. Preserve what
  # diagnosis_run computed unless empty.
  if [ -z "$MOST_LIKELY_ROOT_CAUSE" ]; then
    local i s
    for i in "${!DIAG[@]}"; do
      if [ "${DIAG_SEV[$i]}" = "critical" ]; then
        MOST_LIKELY_ROOT_CAUSE="${DIAG[$i]}"
        break
      fi
    done
    if [ -z "$MOST_LIKELY_ROOT_CAUSE" ]; then
      for i in "${!DIAG[@]}"; do
        if [ "${DIAG_SEV[$i]}" = "warn" ] && [ "${DIAG_RULE[$i]}" = "BR-1" ]; then
          MOST_LIKELY_ROOT_CAUSE="${DIAG[$i]}"
          break
        fi
      done
    fi
    if [ -z "$MOST_LIKELY_ROOT_CAUSE" ]; then
      for s in warn info; do
        for i in "${!DIAG[@]}"; do
          if [ "${DIAG_SEV[$i]}" = "$s" ]; then
            MOST_LIKELY_ROOT_CAUSE="${DIAG[$i]}"
            break 2
          fi
        done
      done
    fi
  fi

  NETDIAG_VERSION="$NETDIAG_VERSION" \
  NETDIAG_TIMESTAMP="$TIMESTAMP_ISO" \
  NETDIAG_RUN_MODE="${RUN_MODE:-}" \
  NETDIAG_INTERFACE="$INTERFACE" \
  NETDIAG_LOCAL_IP="${LOCAL_IP:-}" \
  NETDIAG_GATEWAY="$GATEWAY" \
  NETDIAG_LINK_STATUS="${LINK_STATUS:-}" \
  NETDIAG_LINK_UP="${LINK_UP:-0}" \
  NETDIAG_LINK_SELF_ASSIGNED="${LINK_SELF_ASSIGNED:-0}" \
  NETDIAG_LINK_MEDIA_MBPS="${LINK_MEDIA_MBPS:-}" \
  NETDIAG_LINK_MEDIA_MAX_MBPS="${LINK_MEDIA_MAX_MBPS:-}" \
  NETDIAG_LINK_DUPLEX="${LINK_DUPLEX:-}" \
  NETDIAG_LINK_SERVICE="${LINK_SERVICE:-}" \
  NETDIAG_LINK_METERED="${LINK_METERED:-0}" \
  NETDIAG_LINK_METERED_CERTAIN="${LINK_METERED_CERTAIN:-0}" \
  NETDIAG_LINK_DHCP_ROUTER="${LINK_DHCP_ROUTER:-}" \
  NETDIAG_IS_WIFI="$IS_WIFI" \
  NETDIAG_WIFI_SSID="$WIFI_SSID" \
  NETDIAG_WIFI_SSID_SOURCE="${WIFI_SSID_SOURCE:-}" \
  NETDIAG_WIFI_BSSID="$WIFI_BSSID" \
  NETDIAG_WIFI_SEC="$WIFI_SEC" \
  NETDIAG_WIFI_RSSI="${WIFI_RSSI:-}" \
  NETDIAG_WIFI_NOISE="${WIFI_NOISE:-}" \
  NETDIAG_WIFI_SNR="${WIFI_SNR:-}" \
  NETDIAG_WIFI_CHAN="$WIFI_CHAN" \
  NETDIAG_WIFI_PHY="$WIFI_PHY" \
  NETDIAG_WIFI_TX="$WIFI_TX" \
  NETDIAG_VPN_ACTIVE="$VPN_ACTIVE" \
  NETDIAG_VPN_TYPE="$VPN_TYPE" \
  NETDIAG_VPN_NAME="$VPN_NAME" \
  NETDIAG_GW_LOSS="${GW_LOSS:-}" \
  NETDIAG_GW_LATENCY="${GW_LATENCY:-}" \
  NETDIAG_GW_JITTER="${GW_JITTER:-}" \
  NETDIAG_INET_RTT_AVG="${INET_RTT_AVG:-}" \
  NETDIAG_INET_RTT_JITTER="${INET_RTT_JITTER:-}" \
  NETDIAG_INET_LOSS="${INET_LOSS:-}" \
  NETDIAG_INET_TARGET="${INET_TARGET:-}" \
  NETDIAG_INET_TARGET_ALT="${INET_TARGET_ALT:-}" \
  NETDIAG_INET_RTT_AVG_ALT="${INET_RTT_AVG_ALT:-}" \
  NETDIAG_INET_LOSS_ALT="${INET_LOSS_ALT:-}" \
  NETDIAG_HOSTS_CUSTOM_COUNT="${HOSTS_CUSTOM_COUNT:-0}" \
  NETDIAG_HOSTS_SUSPICIOUS_LINES="${HOSTS_SUSPICIOUS_LINES:-}" \
  NETDIAG_BROWSER_DESYNC_COUNT="${BROWSER_DESYNC_COUNT:-0}" \
  NETDIAG_BROWSER_DESYNC_APP="${BROWSER_DESYNC_APP:-}" \
  NETDIAG_BROWSER_DESYNC_RUNNING_VER="${BROWSER_DESYNC_RUNNING_VER:-}" \
  NETDIAG_BROWSER_DESYNC_DISK_VER="${BROWSER_DESYNC_DISK_VER:-}" \
  NETDIAG_BROWSER_DESYNC_PID="${BROWSER_DESYNC_PID:-}" \
  NETDIAG_PUB_IP="$PUB_IP" \
  NETDIAG_PUB_ASN="$PUB_ASN" \
  NETDIAG_PUB_ISP="$PUB_ISP" \
  NETDIAG_PUB_CITY="$PUB_CITY" \
  NETDIAG_PUB_CC="$PUB_CC" \
  NETDIAG_PUB_CC_ISO="$PUB_CC_ISO" \
  NETDIAG_CAPTIVE_PORTAL="$CAPTIVE_PORTAL" \
  NETDIAG_CAPTIVE_PORTAL_URL="$CAPTIVE_PORTAL_URL" \
  NETDIAG_BUFFERBLOAT_IDLE_GW_RTT="$BUFFERBLOAT_IDLE_GW_RTT" \
  NETDIAG_BUFFERBLOAT_LOADED_GW_RTT="$BUFFERBLOAT_LOADED_GW_RTT" \
  NETDIAG_BUFFERBLOAT_IDLE_INET_RTT="$BUFFERBLOAT_IDLE_INET_RTT" \
  NETDIAG_BUFFERBLOAT_LOADED_INET_RTT="$BUFFERBLOAT_LOADED_INET_RTT" \
  NETDIAG_BUFFERBLOAT_GW_DELTA="$BUFFERBLOAT_GW_DELTA" \
  NETDIAG_BUFFERBLOAT_INET_DELTA="$BUFFERBLOAT_INET_DELTA" \
  NETDIAG_BUFFERBLOAT_GW_GRADE="$BUFFERBLOAT_GW_GRADE" \
  NETDIAG_BUFFERBLOAT_INET_GRADE="$BUFFERBLOAT_INET_GRADE" \
  NETDIAG_MTU_EFFECTIVE="$MTU_EFFECTIVE" \
  NETDIAG_MTU_PATH_SIZE="$MTU_PATH_SIZE" \
  NETDIAG_DNS_LINES="$DNS_LINES" \
  NETDIAG_DNS_LOCAL_FAIL="$DNS_LOCAL_FAIL" \
  NETDIAG_DNS_LOCAL_BIND="$DNS_LOCAL_BIND" \
  NETDIAG_DNS_UDP_SOCKETS="$DNS_UDP_SOCKETS" \
  NETDIAG_DNS_UDP_HOLDERS="$DNS_UDP_HOLDERS" \
  NETDIAG_DNS_UDP_TOP_SHARE_PCT="$DNS_UDP_TOP_SHARE_PCT" \
  NETDIAG_DNS_TCP_DNS_OK="$DNS_TCP_DNS_OK" \
  NETDIAG_IPV6_AVAILABLE="$IPV6_AVAILABLE" \
  NETDIAG_IPV6_GLOBAL_ADDR="$IPV6_GLOBAL_ADDR" \
  NETDIAG_IPV6_GATEWAY="$IPV6_GATEWAY" \
  NETDIAG_IPV6_PING_LOSS="$IPV6_PING_LOSS" \
  NETDIAG_IPV6_AAAA_OK="$IPV6_AAAA_OK" \
  NETDIAG_IPV6_TRACE_HOPS="$IPV6_TRACE_HOPS" \
  NETDIAG_IPV6_TCP_OK="$IPV6_TCP_OK" \
  NETDIAG_IPV6_ONLY="${IPV6_ONLY:-0}" \
  NETDIAG_IPV6_CLAT="${IPV6_CLAT:-0}" \
  NETDIAG_TCP_REACH_LINES="$TCP_REACH_LINES" \
  NETDIAG_PATH_SPLIT_TUNNEL="${PATH_SPLIT_TUNNEL:-0}" \
  NETDIAG_PATH_SPLIT_TUNNEL_IFACES="${PATH_SPLIT_TUNNEL_IFACES:-}" \
  NETDIAG_PATH_PROXY="${PATH_PROXY:-0}" \
  NETDIAG_PATH_PROXY_DETAIL="${PATH_PROXY_DETAIL:-}" \
  NETDIAG_PATH_FILTERS="${PATH_FILTERS:-}" \
  NETDIAG_PATH_PRIVATE_RELAY="${PATH_PRIVATE_RELAY:-0}" \
  NETDIAG_PATH_ENCRYPTED_DNS="${PATH_ENCRYPTED_DNS:-0}" \
  NETDIAG_PATH_ENCRYPTED_DNS_SERVER="${PATH_ENCRYPTED_DNS_SERVER:-}" \
  NETDIAG_WIFI_SCAN_CURRENT_CHANNEL="$WIFI_SCAN_CURRENT_CHANNEL" \
  NETDIAG_WIFI_SCAN_CURRENT_BAND="$WIFI_SCAN_CURRENT_BAND" \
  NETDIAG_WIFI_SCAN_NEIGHBOR_COUNT="$WIFI_SCAN_NEIGHBOR_COUNT" \
  NETDIAG_WIFI_SCAN_CURRENT_CHANNEL_NEIGHBORS="$WIFI_SCAN_CURRENT_CHANNEL_NEIGHBORS" \
  NETDIAG_WIFI_DISCONNECT_WINDOW_HOURS="$WIFI_DISCONNECT_WINDOW_HOURS" \
  NETDIAG_WIFI_DISCONNECT_COUNT="$WIFI_DISCONNECT_COUNT" \
  NETDIAG_WIFI_DISCONNECT_LINES="${WIFI_DISCONNECT_LINES:-}" \
  NETDIAG_WIFI_PRIVILEGED="${WIFI_PRIVILEGED:-0}" \
  NETDIAG_WIFI_NAME_HIDDEN="${WIFI_NAME_HIDDEN:-0}" \
  NETDIAG_SPEEDTEST_DOWN_MBPS="$SPEEDTEST_DOWN_MBPS" \
  NETDIAG_SPEEDTEST_UP_MBPS="$SPEEDTEST_UP_MBPS" \
  NETDIAG_SPEEDTEST_LATENCY_MS="$SPEEDTEST_LATENCY_MS" \
  NETDIAG_SPEEDTEST_JITTER_MS="$SPEEDTEST_JITTER_MS" \
  NETDIAG_SPEEDTEST_SERVER="$SPEEDTEST_SERVER" \
  NETDIAG_NTP_DRIFT_S="$NTP_DRIFT_S" \
  NETDIAG_NTP_USING_NETWORK_TIME="$NTP_USING_NETWORK_TIME" \
  NETDIAG_NTP_SERVER="$NTP_SERVER" \
  NETDIAG_DHCP_SERVER="$DHCP_SERVER" \
  NETDIAG_DHCP_LEASE_START="$DHCP_LEASE_START" \
  NETDIAG_DHCP_LEASE_END="$DHCP_LEASE_END" \
  NETDIAG_DHCP_TIME_REMAINING_S="${DHCP_TIME_REMAINING_S:-}" \
  NETDIAG_DHCP_DNS_SERVERS="$DHCP_DNS_SERVERS" \
  NETDIAG_ARP_DUPLICATE_IPS="$ARP_DUPLICATE_IPS" \
  NETDIAG_ARP_ACTIVE_COUNT="$ARP_ACTIVE_COUNT" \
  NETDIAG_GW_MAC="$GW_MAC" \
  NETDIAG_NETWORK_ID="$NETWORK_ID" \
  NETDIAG_NETWORK_LABEL="$NETWORK_LABEL" \
  NETDIAG_NETWORK_CHANGED_MID_RUN="${NETWORK_CHANGED_MID_RUN:-0}" \
  NETDIAG_ARP_GW_INCOMPLETE="$ARP_GW_INCOMPLETE" \
  NETDIAG_MTR_FIRST_LOSSY_HOP="$MTR_FIRST_LOSSY_HOP" \
  NETDIAG_TARGET="$TARGET" \
  NETDIAG_TARGET_PING_LOSS="$TARGET_PING_LOSS" \
  NETDIAG_TARGET_PING_RTT="$TARGET_PING_RTT" \
  NETDIAG_TRACE_LINES="$TRACE_LINES" \
  NETDIAG_TARGET_TRACE_LINES="$TARGET_TRACE_LINES" \
  NETDIAG_PER_HOP_LINES="$PER_HOP_LINES" \
  NETDIAG_BASELINE_JSON="$BASELINE_JSON" \
  NETDIAG_AV_MEASURED="${AV_MEASURED:-0}" \
  NETDIAG_AV_WINDOW_HOURS="${AV_WINDOW_HOURS:-}" \
  NETDIAG_AV_OUTAGE_COUNT="${AV_OUTAGE_COUNT:-}" \
  NETDIAG_AV_DOWNTIME_S="${AV_DOWNTIME_S:-}" \
  NETDIAG_AV_LONGEST_S="${AV_LONGEST_S:-}" \
  NETDIAG_AV_FLAP_COUNT="${AV_FLAP_COUNT:-}" \
  NETDIAG_AV_UNOBSERVED_PCT="${AV_UNOBSERVED_PCT:-}" \
  NETDIAG_TRAFFIC_MEASURED="${TRAFFIC_MEASURED:-0}" \
  NETDIAG_TRAFFIC_DOWN_MBPS="${TRAFFIC_DOWN_MBPS:-}" \
  NETDIAG_TRAFFIC_UP_MBPS="${TRAFFIC_UP_MBPS:-}" \
  NETDIAG_TRAFFIC_SAMPLED_S="${TRAFFIC_SAMPLED_S:-}" \
  NETDIAG_TRAFFIC_TOP_JSON="${TRAFFIC_TOP_JSON:-[]}" \
  NETDIAG_WATCHER_INSTALLED="${WATCHER_INSTALLED:-0}" \
  NETDIAG_WATCHER_STATE="${WATCHER_STATE:-absent}" \
  NETDIAG_WATCHER_PROGRAM="${WATCHER_PROGRAM:-}" \
  NETDIAG_WATCHER_PLIST_INTERVAL_S="${WATCHER_PLIST_INTERVAL_S:-}" \
  NETDIAG_WATCHER_LAST_EXIT="${WATCHER_LAST_EXIT:-}" \
  NETDIAG_WATCHER_HEARTBEAT_AGE_S="${WATCHER_HEARTBEAT_AGE_S:-}" \
  NETDIAG_WATCHER_INSTALLED_AGE_S="${WATCHER_INSTALLED_AGE_S:-}" \
  NETDIAG_WATCHER_PATH_BLOCKED="${WATCHER_PATH_BLOCKED:-0}" \
  NETDIAG_DIAGNOSIS_LINES="$DIAGNOSIS_LINES" \
  NETDIAG_REPAIR_OFFERS="${REPAIR_OFFERS:-}" \
  NETDIAG_MOST_LIKELY_ROOT_CAUSE="${MOST_LIKELY_ROOT_CAUSE:-}" \
  NETDIAG_WAN_LB_ASNS="$WAN_LB_ASNS" \
  NETDIAG_WAN_LB_IPS="$WAN_LB_IPS" \
  NETDIAG_WAN_LB_ACTIVE="$WAN_LB_ACTIVE" \
  NETDIAG_WAN_DOUBLE_NAT="$WAN_DOUBLE_NAT" \
  NETDIAG_WAN_DOUBLE_NAT_CHAIN="$WAN_DOUBLE_NAT_CHAIN" \
  NETDIAG_WAN_NAT_HOME_CHAIN="$WAN_NAT_HOME_CHAIN" \
  NETDIAG_WAN_NAT_HOME_COUNT="$WAN_NAT_HOME_COUNT" \
  NETDIAG_WAN_NAT_ISP_CHAIN="$WAN_NAT_ISP_CHAIN" \
  NETDIAG_WAN_NAT_ISP_COUNT="$WAN_NAT_ISP_COUNT" \
  NETDIAG_WAN_UPNP_STATE="$WAN_UPNP_STATE" \
  NETDIAG_WAN_UPNP_DEVICE="$WAN_UPNP_DEVICE" \
  NETDIAG_WAN_UPNP_URL="$WAN_UPNP_URL" \
  NETDIAG_WAN_UPNP_TESTED_VIA="$WAN_UPNP_TESTED_VIA" \
  NETDIAG_TIMING_LINES="$TIMING_LINES" \
  NETDIAG_RUN_ELAPSED_S="${_run_elapsed_frozen:-$(run_elapsed_s)}" \
  NETDIAG_QUICK="$QUICK" \
  NETDIAG_NO_SPEED="${NO_SPEED:-0}" \
  NETDIAG_SPEED_EXPLICIT="${SPEED_EXPLICIT:-0}" \
  THRESH_RUN_BUDGET_QUICK_S="$THRESH_RUN_BUDGET_QUICK_S" \
  THRESH_RUN_BUDGET_NO_SPEED_S="$THRESH_RUN_BUDGET_NO_SPEED_S" \
  THRESH_RUN_BUDGET_FULL_S="$THRESH_RUN_BUDGET_FULL_S" \
  NETDIAG_REDACT="$REDACT" \
  python3 "$HELPERS_DIR/emit_json.py"
}

# ── The canonical, private snapshot ──────────────────────────────────────
# build_json honours $REDACT, which is right for stdout and wrong for
# everything that stays on this machine. `output_run` appended the emitted
# JSON to baseline.jsonl *after* redaction, so every `--redact` run wrote a
# record whose public IP, SSID, gateway MAC and — fatally — network.id had
# all been replaced with "[redacted]". Eleven such records exist in the
# author's own history, two of them written by v0.5.2.
#
# The damage is worse than a few masked fields. network.id is the join key
# helpers/baseline.py scopes history by, so a redacted record can never
# match a real one: it is dead weight in the file, and it drags the
# retention cap down for the records that still mean something. The GUI's
# "Copy shareable report" runs --redact, so this would have fired on every
# use.
#
# baseline.jsonl is a local, private file. Redaction exists for the copy
# that *leaves* the machine, so the comparison input, the history append,
# and the archive all read the unredacted build; only the stdout rendition
# under --json is masked, and it is built separately at the end of the run.
#
# Save/restore rather than a subshell: build_json assigns
# MOST_LIKELY_ROOT_CAUSE as a global, and a subshell would drop it.
build_json_private() {
  local _saved_redact="$REDACT"
  REDACT=0
  build_json
  REDACT="$_saved_redact"
}

# ── "What should work here" ──────────────────────────────────────────────
# The suitability array alone, for the text report. Reuses the same
# document build the --json path uses so the text report and the JSON can
# never disagree about a verdict — the same reason build_json_private
# exists rather than a second hand-rolled record.
build_suitability_json() {
  build_json | python3 -c 'import json,sys; json.dump(json.load(sys.stdin)["suitability"], sys.stdout)'
}

# Five one-line verdicts — will a video call, a stream, a match, a VPN
# session or ordinary browsing hold up on this network — rendered as the
# headline above the Diagnosis paragraphs.
#
# Called from diagnosis_run() (lib/diagnosis.sh), immediately before that
# function's own "What we found" header, rather than from output_run()
# here: it needs `because` to name every rule diagnosis_run's own add_diag
# calls just decided to fire, and DIAGNOSIS_LINES — what build_json reads
# that list from — is only complete once diagnosis_run has run every rule
# in its body. Calling this any earlier would render five rows computed
# from zero fired rules; calling it from output_run (which does run after)
# would put it below the Diagnosis section it is meant to lead.
#
# Returns 0 silently on any failure — no python3, an empty document, a
# build_json that doesn't carry `suitability` yet. A report that loses one
# section is better than a report that dies rendering it, and the
# Diagnosis section right after this one does not depend on it.
#
# This function chooses a colour and a word per verdict and nothing else.
# The labels, the ordering, the reasons and the verdicts are all
# helpers/suitability.py's — CLAUDE.md's rule that the GUI holds no
# diagnostic logic applies here too: no sentence about the network gets
# composed in this file, only translated into the printer already in use
# for every other section.
suitability_run() {
  local rows
  # Stream build_json directly into python3 in a single pass: avoids spawning
  # an intermediate python process to slice "suitability" plus buffering in bash.
  rows="$(build_json 2>/dev/null | python3 -c '
import json, sys
data = json.load(sys.stdin)
for row in data.get("suitability", []):
    reason = row.get("unmeasured_reason") or ""
    if not reason and row.get("because"):
        reason = "because " + " ".join(row["because"])
    print(row["label"] + "\t" + row["verdict"] + "\t" + reason)
' 2>/dev/null)" || return 0
  [ -n "$rows" ] || return 0

  hdr "What should work here"
  local label verdict reason word
  while IFS=$'\t' read -r label verdict reason; do
    [ -n "$label" ] || continue
    case "$verdict" in
      good)       word="fine" ;;
      degraded)   word="rough" ;;
      broken)     word="won't hold up" ;;
      unmeasured) word="not measured" ;;
      *)          word="$verdict" ;;
    esac
    case "$verdict" in
      good)     ok   "$label: $word" ;;
      degraded) warn "$label: $word" ;;
      broken)   bad  "$label: $word" ;;
      *)        info "$label: $word" ;;
    esac
    # The reason is subordinate to the verdict, and has to look it. Sent
    # through `say` with a deeper indent and no glyph rather than through
    # `info`, which prints the same "  · " prefix the unmeasured verdicts
    # above already use: five activities rendered as nine identically
    # bulleted lines, where a reason reads as a sixth activity. The
    # dimming is the same treatment `info` gives its body, so this is a
    # change of rank, not of palette.
    #
    # `if` rather than `[ … ] && …`: this is the last command in the loop
    # body, so with the trailing-and form the function's exit status is
    # the test's — and the last of the five activities usually has no
    # reason, so `suitability_run` returned 1 on the ordinary healthy
    # path. `bin/netdiag` only sets `set -u` so production survived, but
    # `lib/diagnosis.sh` calls this from inside an `if` body, and a
    # function that is the last command of an if-body is not exempt from
    # `set -e`. The first bats test to source both files and call
    # `diagnosis_run` would have aborted silently at the section
    # boundary — see `tests/test_watchdog.bats`, which already exercises
    # library functions under `set -eu` for this reason.
    if [ -n "$reason" ]; then
      say "      ${C_DIM}${reason}${C_RESET}"
    fi
  done <<<"$rows"
}

# ── Retention ────────────────────────────────────────────────────────────
# Nothing bounded ~/net-diag before this. The launchd watcher runs every
# 15 min — 96 timestamped .log files and 96 appended JSONL records a day,
# forever — and both baseline.py and summary.py parse the *entire* JSONL
# on every run, so the cost grows without limit.
#
# Both caps are overridable by env var for users who want deeper history:
#   NETDIAG_KEEP_LOGS=0      → keep every log file
#   NETDIAG_KEEP_HISTORY=0   → never truncate baseline.jsonl
# Baseline history is kept much deeper than logs: it's one line per run and
# the thing regressions are actually computed from.
NETDIAG_KEEP_LOGS="${NETDIAG_KEEP_LOGS:-200}"
NETDIAG_KEEP_HISTORY="${NETDIAG_KEEP_HISTORY:-2000}"

# Where prune_history rolls the lines it takes off the front. Derived from
# the live file so a caller pointing at a test path gets a test archive:
# baseline.jsonl → baseline-archive.jsonl.
history_archive_path() {
  printf '%s-archive.jsonl' "${1%.jsonl}"
}

# Truncating the live history used to *delete* the oldest runs. That is the
# wrong trade for a file whose whole value is depth: at the launchd
# watcher's 15-minute cadence the 2000-line cap is about three weeks, and
# the first lines to go are always the oldest — the ones a history chart is
# for. The author's own file was at 1,968 of the 2,200 trigger when this
# was written, with 2.5 months of runs about to be discarded.
#
# So the head rolls into baseline-archive.jsonl instead. `--history` reads
# archive + live and dedupes on timestamp; helpers/baseline.py still reads
# only the live file, so the per-run comparison cost stays bounded by the
# cap while nothing is ever actually lost.
#
# The archive is deliberately uncapped. It is one line per run of a file
# that took two months to reach 5 MB, and "the retention policy quietly ate
# your history" is the failure this exists to prevent.
#
# Order matters: append to the archive first, truncate second. Crashing
# between the two duplicates records rather than dropping them, and
# helpers/history.py dedupes on timestamp precisely so that the safe
# failure is also the harmless one.
_history_lock_acquire() {
  local lock="${1}.lock" pid attempt
  local max_attempts="${2:-50}"
  for ((attempt = 0; attempt < max_attempts; attempt++)); do
    if mkdir "$lock" 2>/dev/null; then
      printf '%s\n' "$$" >"$lock/pid" 2>/dev/null || true
      return 0
    fi
    # Recover a lock left by a killed process, but never disturb a live one.
    if [ -r "$lock/pid" ]; then
      pid="$(cat "$lock/pid" 2>/dev/null || true)"
      if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
        rm -f "$lock/pid" 2>/dev/null || true
        rmdir "$lock" 2>/dev/null || true
        continue
      fi
    fi
    [ $((attempt + 1)) -lt "$max_attempts" ] && sleep 0.05
  done
  return 1
}

_history_lock_release() {
  local lock="${1}.lock"
  rm -f "$lock/pid" 2>/dev/null || true
  rmdir "$lock" 2>/dev/null || true
}

prune_history() {
  local file="$1" keep="$2"
  # Appends and pruning share one directory lock so a concurrent pruner can
  # never archive the same head twice or overwrite a concurrent append via mv.
  _history_lock_acquire "$file" 1 || return 0
  _prune_history_locked "$file" "$keep"
  local rc=$?
  _history_lock_release "$file"
  return "$rc"
}

_prune_history_locked() {
  local file="$1" keep="$2" lines tmp archive head_lines
  [ "$keep" -gt 0 ]   || return 0
  [ -f "$file" ]      || return 0
  lines="$(wc -l < "$file" 2>/dev/null | tr -d ' ')"
  is_numeric "$lines" || return 0
  # Only rewrite when meaningfully over the cap, so the common case is a
  # single wc(1) and no file churn.
  [ "$lines" -gt $((keep + keep / 10)) ] || return 0
  head_lines=$((lines - keep))
  archive="$(history_archive_path "$file")"
  # If the archive can't be written, leave the live file alone. A history
  # that is over its cap costs a little parse time; a history whose oldest
  # runs were deleted because an append failed costs the runs.
  head -n "$head_lines" "$file" >> "$archive" 2>/dev/null || return 0
  netdiag_mktemp_dir netdiag-hist || return 0
  tmp="$NETDIAG_TMP_DIR/record"
  if tail -n "$keep" "$file" > "$tmp" 2>/dev/null; then
    mv "$tmp" "$file"
  else
    rm -f "$tmp"
  fi
  rm -rf "$NETDIAG_TMP_DIR"
  netdiag_tmp_forget "$NETDIAG_TMP_DIR"
}

prune_logs() {
  local keep="$1" count
  [ "$keep" -gt 0 ] || return 0
  [ -d "$LOG_DIR" ] || return 0
  # Only the per-run logs, which are named by timestamp (STAMP in
  # bin/hopwatch: YYYY-MM-DD-HHMMSS.log). A bare '*.log' also caught the
  # launchd agents' own watcher.*.log and recorder.stderr.log in this same
  # directory: a quiet stderr log is the oldest file here by construction,
  # so it was the first one deleted, and the long-running recorder then wrote
  # to an unlinked file for the rest of its life.
  local run_log_glob='[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]*.log'
  count="$(find "$LOG_DIR" -maxdepth 1 -name "$run_log_glob" -type f 2>/dev/null | wc -l | tr -d ' ')"
  is_numeric "$count" || return 0
  [ "$count" -gt "$keep" ] || return 0
  # Newest-first, drop everything past the cap. Filenames are generated
  # timestamps (no spaces), and -print0/xargs -0 keeps it safe regardless.
  find "$LOG_DIR" -maxdepth 1 -name "$run_log_glob" -type f -print0 2>/dev/null \
    | xargs -0 ls -t 2>/dev/null \
    | tail -n "+$((keep + 1))" \
    | tr '\n' '\0' \
    | xargs -0 rm -f 2>/dev/null || true
}

output_run() {
  local json_tmp json_tmp_dir baseline_out baseline_lines reg
  # Frozen once, here, before the first render. Every build_json call this
  # run makes — the private snapshot below, its regression rebuild, and
  # the stdout render at the bottom — reads this same value through
  # build_json's `${_run_elapsed_frozen:-$(run_elapsed_s)}`, instead of
  # each one calling run_elapsed_s() itself and getting whatever moment it
  # happened to run at. Un-frozen, the stored record and the stdout render
  # measured different instants and so disagreed on timings.total_s (and,
  # at the boundary, over_budget) — a divergence that used to be silent
  # but that run_id now makes checkable: a consumer can follow the id from
  # stdout into the stored record and find the numbers it was just shown
  # not matching. Every render in one run now carries identical timings,
  # by construction.
  local _run_elapsed_frozen
  _run_elapsed_frozen="$(run_elapsed_s)"
  # Explicitly initialized: read unconditionally below (every JSON_MODE
  # run, not just one that appends), while only *assigned* inside the
  # HISTORY_APPEND branch — under Homebrew bash 5's `set -u`, a bare
  # `local run_id_val` is not enough to make an unconditional read of it
  # safe; the declaration has to carry a value.
  local run_id_val=""
  # Keep the private record in a registered directory so an interrupted run
  # cannot leave a network snapshot behind in the system temp directory.
  if ! netdiag_mktemp_dir netdiag-out; then
    warn "Temporary storage is unavailable; no report was written."
    [ "$JSON_MODE" -eq 1 ] && build_json
    return 0
  fi
  json_tmp_dir="$NETDIAG_TMP_DIR"
  json_tmp="$json_tmp_dir/record.json"
  # Unredacted throughout: this file feeds the baseline comparison and the
  # history append, both of which are local and both of which need the real
  # network.id to be worth anything. See build_json_private.
  build_json_private > "$json_tmp"

  # Baseline comparison: compare current JSON to history, surface any
  # regressions, then rebuild the JSON so they appear in its diagnosis array.
  #
  # Comparing and appending are separate conditions. --quick skips the
  # *comparison* per the spec's 8 s budget: it costs two python3 starts plus
  # a full parse of baseline.jsonl, which is the most expensive thing left
  # in a quick run. It still appends below, so the launchd watcher — which
  # runs --quick — keeps building the history that full runs are measured
  # against. --speed-only is the same trade for a different reason: its
  # numbers are worth storing and its verdict is not worth comparing.
  # A run whose network changed mid-way is compared against nothing and
  # appended nowhere. Both halves matter and for different reasons:
  # comparing a WiFi-to-ethernet blend against either network's history
  # manufactures BL-1 regressions out of the switch, and *storing* it
  # poisons the baseline every future run on that network is judged
  # against. Silently filing it under one of the two networks is the
  # worst option, and was what happened before DQ-1. [DQ-1]
  if [ "${NETWORK_CHANGED_MID_RUN:-0}" -eq 1 ]; then
    NO_BASELINE=1
    HISTORY_APPEND=0
  fi
  if [ "$NO_BASELINE" -eq 0 ] && [ "$BASELINE" -eq 1 ] && [ "$QUICK" -eq 0 ]; then
    mkdir -p "$LOG_DIR"
    # THRESH_SPEED_* judge a speedtest drop the same way THRESH_COMPARE_*
    # judge a --show comparison: through the environment, from
    # lib/thresholds.sh, because a cutoff that decides whether a number is
    # normal lives in exactly one place. baseline.py refuses to run without
    # them rather than carrying a default.
    #
    # THRESH_BASELINE_GW_RTT_FLOOR_MS, LOSS_WARN_PCT and
    # THRESH_BUFFERBLOAT_A_MS are the same kind of export for a different
    # part of baseline.py: the absolute floors that keep a "spike" from
    # firing on a difference that's real but too small to matter. See
    # lib/thresholds.sh's "Baseline absolute floors" section.
    #
    # THRESH_BASELINE_{MIN_RUNS,WINDOW_RUNS,*_SPIKE_FACTOR} are the ratio
    # tests and history depth that used to be literals in baseline.py.
    export THRESH_SPEED_DROP_FACTOR THRESH_SPEED_CONFIRM_RUNS \
           THRESH_BASELINE_GW_RTT_FLOOR_MS LOSS_WARN_PCT THRESH_BUFFERBLOAT_A_MS \
           THRESH_BASELINE_MIN_RUNS THRESH_BASELINE_WINDOW_RUNS \
           THRESH_BASELINE_RTT_SPIKE_FACTOR THRESH_BASELINE_LOSS_SPIKE_FACTOR \
           THRESH_BASELINE_BUFFERBLOAT_SPIKE_FACTOR THRESH_BASELINE_LAN_SPIKE_FACTOR
    baseline_out="$(python3 "$HELPERS_DIR/baseline.py" \
      --history "$LOG_DIR/baseline.jsonl" --current "$json_tmp" --n "$THRESH_BASELINE_WINDOW_RUNS" 2>/dev/null || true)"
    BASELINE_JSON="$baseline_out"
    if [ -n "$baseline_out" ]; then
      baseline_lines="$(printf '%s' "$baseline_out" | python3 -c "
import json, sys

# Plain units, rounded to a whole number — no one needs sub-millisecond
# precision to know their router got slower, and '10.915 vs 3.1525' was
# the raw float pair this used to print. Keyed off the metric path's own
# suffix so a metric added to baseline.py's METRICS table gets its unit
# here for free; mtu.effective is the one that carries its unit in the
# name rather than the suffix.
def unit_for(metric):
    if metric.endswith('_pct'):  return '%'
    if metric.endswith('_ms'):   return ' ms'
    if metric.endswith('_mbps'): return ' Mbps'
    if metric == 'mtu.effective': return ' bytes'
    return ''

def value(v, unit):
    return f'{round(v)}{unit}' if isinstance(v, (int, float)) else f'{v}'

d = json.load(sys.stdin)
for r in d.get('regressions', []):
    kind   = r.get('kind', '?')
    label  = r.get('label', r.get('metric'))
    metric = r.get('metric', '') or ''
    cur    = r.get('current'); med = r.get('median')
    unit   = unit_for(metric)
    cur_s, med_s = value(cur, unit), value(med, unit)
    if kind == 'spike':
        factor = r.get('factor')
        factor_s = f' (×{factor})' if factor else ''
        print(f'{label} is now {cur_s}, normally {med_s}{factor_s}')
    elif kind == 'drop':
        # Same shape as a spike, deliberately: the two differ in which
        # direction is bad, not in what the reader needs to be told.
        print(f'{label} is now {cur_s}, normally {med_s}')
    elif kind == 'change':
        # No 'normally' here — a value that swapped (the ISP, the packet
        # size) did not drift away from a typical reading, it changed.
        print(f'{label} changed to {cur_s} — it was {med_s}')
" 2>/dev/null || true)"
      if [ -n "$baseline_lines" ]; then
        local _had_non_info=0 _di
        for _di in "${!DIAG_SEV[@]}"; do
          if [ "${DIAG_SEV[$_di]}" = "critical" ] || [ "${DIAG_SEV[$_di]}" = "warn" ]; then
            _had_non_info=1
            break
          fi
        done
        while IFS= read -r reg; do
          [ -z "$reg" ] && continue
          add_diag warn BL-1 "Something changed since your last runs: $reg"
          DIAGNOSIS_LINES+="warn|BL-1|Something changed since your last runs: $reg"$'\n'
          warn "Something changed since your last runs: $reg"
        done <<<"$baseline_lines"
        # Escalate an info-level TR-1 to warn now that BL-1 has fired, since
        # BL-1 is added here after diagnosis_run already finished.
        for _di in "${!DIAG_RULE[@]}"; do
          if [ "${DIAG_RULE[$_di]}" = "TR-1" ] && [ "${DIAG_SEV[$_di]}" = "info" ]; then
            local _tr_who="" _tr_warn_msg
            [ -n "${TRAFFIC_TOP_NAME:-}" ] && _tr_who=" — mostly ${TRAFFIC_TOP_NAME}"
            _tr_warn_msg="Your Mac was already using $(traffic_busier_direction) of this connection while the check ran${_tr_who}. That matters for the findings above: a slow or laggy result measured against your own traffic is measuring what was left over, not what the line can do. Stop or pause that transfer and re-run before concluding anything about your router or your ISP."
            DIAG_SEV[_di]="warn"
            DIAG[_di]="$_tr_warn_msg"
            local _new_lines="" _line
            while IFS= read -r _line; do
              [ -z "$_line" ] && continue
              case "$_line" in
                "info|TR-1|"*) _new_lines+="warn|TR-1|${_tr_warn_msg}"$'\n' ;;
                *) _new_lines+="${_line}"$'\n' ;;
              esac
            done <<<"$DIAGNOSIS_LINES"
            DIAGNOSIS_LINES="$_new_lines"
            break
          fi
        done
        # If the previous root cause came only from an info rule, recompute so
        # warn-severity BL-1 outranks it.
        [ "$_had_non_info" -eq 0 ] && MOST_LIKELY_ROOT_CAUSE=""
        # Rebuild JSON now that DIAGNOSIS_LINES has the regressions.
        build_json_private > "$json_tmp"
      fi
    fi
  fi
  # Append final snapshot to history (one record per run). Every record
  # carries run_mode, so a consumer can tell a full check from a spot one
  # instead of counting them alike.
  if [ "$HISTORY_APPEND" -eq 1 ]; then
    mkdir -p "$LOG_DIR"
    # One python3 invocation computes the id AND performs the append, and
    # prints the id only once the append has actually landed. This used to
    # be two calls — compute the id here, append the record there — which
    # let the id "succeed" independently of the write it names: an append
    # failure (a store path that went unwritable mid-run, a full disk)
    # still left run_id_val holding a real-looking id pointing at a record
    # that was never written, so `--show` on it exits 3. That was the
    # hazard, not a safety property; computing and appending together
    # means the id and the record it names now either both exist or
    # neither does.
    #
    # canonical()/run_id() are imported from helpers/history.py rather
    # than reimplemented, so this id and the one --history derives later
    # from the stored bytes can never disagree. json_tmp, the store path,
    # and HELPERS_DIR are passed as sys.argv rather than interpolated into
    # the python source string: an apostrophe anywhere in an install path
    # (a user's home directory, a Homebrew prefix) used to land inside a
    # single-quoted Python string literal and produce a silent
    # SyntaxError, swallowed by 2>/dev/null.
    #
    # A failure anywhere in the script (no python3, an unreadable
    # $json_tmp, an unwritable store path) means nothing is printed before
    # the failure, leaving run_id_val empty — which reaches emit_json.py
    # as a set-but-empty NETDIAG_RUN_ID (present in the environment, empty
    # string), not an unset one: _env() folds "" to None exactly as it
    # would an unset var, so it still renders as `"run_id": null`, per the
    # every-key-present convention the rest of this JSON follows. The
    # overall `|| true` keeps an append failure from ever killing the run.
    local _hist_locked=0
    if _history_lock_acquire "$LOG_DIR/baseline.jsonl" 50; then
      _hist_locked=1
    fi
    run_id_val="$(python3 -c '
import json, sys

json_tmp, store_path, helpers_dir = sys.argv[1:4]
sys.path.insert(0, helpers_dir)
from history import canonical, run_id

rec = json.load(open(json_tmp))
rid = run_id(str(rec.get("timestamp") or ""), canonical(rec))
with open(store_path, "a") as f:
    f.write(json.dumps(rec) + "\n")
print(rid)
' "$json_tmp" "$LOG_DIR/baseline.jsonl" "$HELPERS_DIR" 2>/dev/null || true)"
    if [ "$_hist_locked" -eq 1 ]; then
      _prune_history_locked "$LOG_DIR/baseline.jsonl" "$NETDIAG_KEEP_HISTORY"
      _history_lock_release "$LOG_DIR/baseline.jsonl"
    fi
  fi
  # Prune logs regardless of the baseline flags — a --no-baseline run still
  # wrote a log file, and the watcher is the thing that accumulates them.
  prune_logs "$NETDIAG_KEEP_LOGS"

  # Timing breakdown: only useful to someone already reading the detailed
  # sections, and it's the evidence for the spec's runtime budget.
  if [ "$EXPERT" -eq 1 ] && [ "$JSON_MODE" -eq 0 ] && [ -n "$TIMING_LINES" ]; then
    hdr "Timing"
    printf '%s' "$TIMING_LINES" \
      | awk -F'|' '{printf "      %-16s %6.2f s\n", $1, $2}' \
      | log_pipe
    info "total: ${_run_elapsed_frozen:-$(run_elapsed_s)} s (budget: $(run_budget_s) s)"
  fi

  if [ "$JSON_MODE" -eq 1 ]; then
    # A second render, always — not a copy of $json_tmp. run_id must appear
    # on stdout but must never appear in the bytes that were appended to
    # baseline.jsonl above (history.py derives the id from exactly those
    # bytes), so the build that carries it can't be the build that was
    # stored. build_json already honours $REDACT, so this one call is
    # correct whether or not --redact was passed; see emit_json.py's
    # redact() for why it also nulls run_id specifically rather than
    # letting the ordinary secret-scrub handle it. timings.total_s is
    # frozen (see _run_elapsed_frozen at the top of this function), so
    # this render's timings match the stored record's exactly — run_id
    # isn't the only thing this render and that record now agree on.
    #
    # Rendered straight to stdout rather than rereading the private record:
    # that record intentionally omits run_id, while the public render carries
    # it without changing the bytes history.py hashes.
    NETDIAG_RUN_ID="$run_id_val" build_json
  elif [ "$WATCH_CHILD" -eq 0 ]; then
    say ""
    # Hint about --expert only when we suppressed the section bodies AND
    # the user didn't already ask for the minimal output.
    if [ "$EXPERT" -eq 0 ] && [ "$QUIET" -eq 0 ]; then
      say "${C_DIM}Pass --expert to see the underlying measurements.${C_RESET}"
    fi
    say "${C_DIM}Report saved to: $LOG${C_RESET}"
  fi
  rm -rf "$json_tmp_dir"
  netdiag_tmp_forget "$json_tmp_dir"
}

# The run-time budget for the depth this run actually was, in seconds.
#
# This is the --expert Timing line's budget, and it has to be the same figure
# helpers/emit_json.py (build_timings) judges `timings.over_budget` against,
# or the same run reads "68 s (budget: 30 s)" on screen and over_budget:false
# in the JSON. The old inline `8 || 30` predated the speed test being on by
# default. The three figures live in lib/thresholds.sh; the selection below
# mirrors emit_json.py's and must stay in step with it.
run_budget_s() {
  local mode="${RUN_MODE:-}" focused_without_speed=0
  if [ "$QUICK" -eq 1 ] && [ "${SPEED_EXPLICIT:-0}" -ne 1 ]; then
    printf '%s' "$THRESH_RUN_BUDGET_QUICK_S"; return 0
  fi
  case "$mode" in
    speed-only) ;;
    *-only)     focused_without_speed=1 ;;
  esac
  if [ "${NO_SPEED:-0}" -eq 1 ] || [ "$focused_without_speed" -eq 1 ]; then
    printf '%s' "$THRESH_RUN_BUDGET_NO_SPEED_S"
  else
    printf '%s' "$THRESH_RUN_BUDGET_FULL_S"
  fi
}
