# shellcheck shell=bash
# lib/common.sh — shared infrastructure: globals, printing, diagnosis
# accumulator, timeout wrapper, parallel-launch helpers.
#
# Sourced once from bin/netdiag after argparse has set $JSON_MODE, $QUIET,
# $QUICK, $TARGET, $LOG, etc. Every module file expects these to be set.
#
# Entry points used elsewhere:
#   say/hdr/ok/warn/bad/info     — colour-aware printing (writes to $LOG too)
#   log_pipe                     — pipeline target equivalent to `tee -a $LOG`
#   add_diag <sev> <msg>         — append a diagnosis, update $MAX_SEVERITY
#   is_numeric <value>           — guard before [ -lt ] / $(( )) / awk math
#   grade_bufferbloat <delta_ms> — A/B/C/D/F from the Waveform thresholds
#   with_timeout <secs> <cmd...> — kill cmd if it runs past secs; returns 124
#   launch_parallel <name> <fn>  — fan out a check; results collected later
#   collect_parallel             — fan in: print buffers, source variable files
#   setvar <name> <value>        — persist a var across the parallel boundary
#   progress_*                   — the --progress event stream on fd 3

# ── Colours ──────────────────────────────────────────────────────────────
# Suppressed under --json or --quiet (stdout consumers don't want them).
if [ "$JSON_MODE" -eq 0 ] && [ -t 1 ]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_BLU=$'\033[34m'; C_DIM=$'\033[2m'
else
  C_RESET=; C_BOLD=; C_RED=; C_GRN=; C_YEL=; C_BLU=; C_DIM=
fi

# ── Printing ─────────────────────────────────────────────────────────────
# Stdout gating per mode:
#   --json       : nothing on stdout (JSON object is emitted separately)
#   --quiet      : only the diagnoses (no Report card, no section bodies)
#   --expert     : every section body, plus Report card + diagnoses
#   default      : Report card + diagnoses; section bodies silent
# The log file gets ANSI-stripped raw text in every mode.
#
# DIAGNOSIS_REACHED flips to 1 when hdr() sees one of the "punchline"
# section names (Report / Summary / Diagnosis / What we found). After that,
# all say() calls reach stdout regardless of mode (except --json).
DIAGNOSIS_REACHED=0
_should_print_stdout() {
  [ "$JSON_MODE" -eq 0 ] || return 1
  # Past the punchline → always print (unless JSON).
  [ "$DIAGNOSIS_REACHED" -eq 1 ] && return 0
  # Before the punchline: --quiet wins (silent), then --expert (verbose),
  # then default (silent).
  [ "$QUIET" -eq 1 ]  && return 1
  [ "$EXPERT" -eq 1 ] && return 0
  return 1
}
# ── Redaction ────────────────────────────────────────────────────────────
# A netdiag report is something people paste into forum threads and support
# tickets, and it carries their public IP, SSID, BSSID, city and IPv6
# prefix. --redact masks those on the way to stdout and in --json.
#
# The local log deliberately keeps full detail: it lives on the user's own
# machine and is the thing they'd want when debugging later. stdout and
# JSON are what get shared, so that's what gets masked.
#
# Substring replacement over the known values, rather than field-by-field
# rewriting, so a value is masked wherever it appears — including inside a
# diagnosis sentence that interpolated it. ASN and ISP are deliberately
# kept: they're needed to reason about the fault and identify a provider,
# not a person. Country code and private RFC1918 addresses are kept too —
# the former is too short to replace safely, the latter isn't identifying.
_redact_line() {
  local s="$1" v
  # IPV6_GATEWAY is masked even though it is link-local and unroutable: a
  # fe80:: address is EUI-64-derived from the router's MAC, so publishing
  # it leaks the very GW_MAC listed on the line below.
  #
  # WAN_LB_IPS is a space-separated list of every public address a
  # load-balanced WAN handed out, and WAN-1b's prose interpolates them
  # (an IPv6 there identifies a household), so each word is masked. The
  # watcher's program path names the user's checkout.
  local -a _lb_ips=()
  read -r -a _lb_ips <<< "${WAN_LB_IPS:-}"
  for v in "${PUB_IP:-}" "${LOCAL_IP:-}" "${WIFI_SSID:-}" "${WIFI_BSSID:-}" \
           "${IPV6_GLOBAL_ADDR:-}" "${IPV6_GATEWAY:-}" "${GW_MAC:-}" \
           "${PUB_CITY:-}" "${WATCHER_PROGRAM:-}" "${_lb_ips[@]+"${_lb_ips[@]}"}"; do
    # Skip empties (would match everywhere) and 1-2 char values (too short
    # to replace without corrupting unrelated text).
    [ "${#v}" -ge 3 ] || continue
    s="${s//"$v"/[redacted]}"
  done
  # $HOME carries the account name (/Users/<name>/net-diag/...log in the
  # header and the "Report saved to:" line). Shown as ~, which reads as a
  # path and says nothing about who owns it. Done last so a longer value
  # under $HOME (the watcher path) is masked whole first.
  local _tilde="~"
  v="${HOME:-}"
  if [ "${#v}" -ge 3 ]; then
    s="${s//"$v"/$_tilde}"
  fi
  printf '%s' "$s"
}

say() {
  if _should_print_stdout; then
    if [ "${REDACT:-0}" -eq 1 ]; then
      printf '%s\n' "$(_redact_line "$*")"
    else
      printf '%s\n' "$*"
    fi
  fi
  printf '%s\n' "$*" | sed $'s/\033\\[[0-9;]*m//g' >> "$LOG" 2>/dev/null || true
}
# tell() prints regardless of EXPERT/QUIET — used for the "netdiag" header
# and other always-visible lines that should appear even in compact-default
# output. JSON_MODE still suppresses stdout.
tell() {
  if [ "$JSON_MODE" -eq 0 ]; then
    if [ "${REDACT:-0}" -eq 1 ]; then
      printf '%s\n' "$(_redact_line "$*")"
    else
      printf '%s\n' "$*"
    fi
  fi
  printf '%s\n' "$*" | sed $'s/\033\\[[0-9;]*m//g' >> "$LOG" 2>/dev/null || true
}
hdr() {
  # The "punchline" section names flip the QUIET / default gate so the
  # Report card and diagnoses always show even when section bodies were
  # suppressed. Non-punchline sections start an animated spinner on
  # stderr so the user has something to watch during the long wait
  # (bufferbloat: 10 s, mtr-under-sudo: 12 s, etc.). Each hdr stops the
  # previous spinner before starting a new one.
  progress_spin_stop
  case "$*" in
    Diagnosis*|Summary*|Report*|"What we found"*|"What should work here"*)
      DIAGNOSIS_REACHED=1
      progress_clear
      ;;
    *)
      # Not under --expert: there every section body is printed to stdout as
      # it finishes, on the same terminal, so a spinner repainting its caption
      # on stderr every 100 ms lands in front of each printed line, and the
      # last one (the Timing section) was never stopped before the report
      # footer. The scrolling output is already the activity indicator.
      [ "${EXPERT:-0}" -eq 1 ] || progress_spin_start "$*"
      ;;
  esac
  say ""
  say "${C_BOLD}${C_BLU}── $* ──${C_RESET}"
}

# ── Progress indicator (stderr) ──────────────────────────────────────────
# Writes an overwriting status line to stderr so the user sees activity
# during the 25-40 s wait that the default-compact mode would otherwise
# show as silence. Stays out of stdout so JSON / piped consumers aren't
# affected. Suppressed under --json, --watch-child, or non-TTY stderr.
_progress_active() {
  [ -t 2 ] || return 1
  [ "$JSON_MODE" -eq 0 ] || return 1
  [ "${WATCH_CHILD:-0}" -eq 0 ] || return 1
  return 0
}
progress_clear() {
  _progress_active || return 0
  printf '\r\e[K' >&2
}

# Animated spinner for the parallel batch — fork a background process
# that overwrites the progress line every 100 ms. Caller is responsible
# for calling progress_spin_stop before returning.
_progress_spinner_pid=""
progress_spin_start() {
  _progress_active || return 0
  # Idempotent by design. _progress_spinner_pid holds exactly one pid, so
  # starting a spinner while another is running used to overwrite the only
  # handle we had on the old one: it was never killed, kept repainting its
  # own label every 100 ms, and the terminal flickered between two captions
  # at 10 Hz. Because nothing else tracked it, the orphan also outlived the
  # run and went on writing to the user's shell after netdiag had exited.
  # hdr() already stops the previous spinner; the direct callers in
  # bin/netdiag (the parallel batch, --wifi-only) did not.
  progress_spin_stop
  local label="$1"
  (
    local frames=( '⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏' )
    local i=0
    while true; do
      printf '\r\e[K%s%s %s…%s' "${C_DIM}" "${frames[$((i % 10))]}" "$label" "${C_RESET}" >&2
      sleep 0.1
      i=$((i + 1))
    done
  ) &
  _progress_spinner_pid=$!
}
progress_spin_stop() {
  if [ -n "$_progress_spinner_pid" ]; then
    kill "$_progress_spinner_pid" 2>/dev/null || true
    wait "$_progress_spinner_pid" 2>/dev/null || true
    _progress_spinner_pid=""
  fi
  progress_clear
}

# ── Progress events (fd 3) ───────────────────────────────────────────────
# A second progress channel, and deliberately not a second spinner: the
# block above paints a caption for a person on stderr, this one emits one
# JSON object per line for a program (the menu-bar app, a wrapper script).
#
# It goes on fd 3 rather than stderr because launch_parallel runs each
# parallel check in a subshell that does `exec 1>"$out" 2>&1`. A parallel
# check's progress written to stderr lands inside that per-check buffer,
# where nobody reads it until the check finishes — which is the exact
# moment progress stops being worth having. fd 3 survives that redirect.
# It cannot go on stdout either: --json promises exactly one object there.
#
# bin/netdiag points fd 3 at stderr under --progress and at /dev/null
# otherwise. The PROGRESS guard below is not redundant with that: the bats
# suite sources this file directly, without bin/netdiag, and there fd 3 was
# never opened at all — an unguarded write would print "Bad file
# descriptor" for every phase of every test.
#
# Every event is emitted with a single printf of a short line. A write to a
# pipe is atomic only up to PIPE_BUF (512 bytes on macOS) and all the
# parallel subshells share this one fd, so an event assembled from two
# writes could interleave with another check's and produce a line that
# parses as neither.
PROGRESS="${PROGRESS:-0}"
progress_emit() {
  [ "${PROGRESS:-0}" -eq 1 ] || return 0
  printf '%s\n' "$1" >&3
}

# A bash string as a JSON string literal: clamp first, then escape.
#
# Clamping is the PIPE_BUF rule — a `why` carrying a diagnosis-length
# sentence would push its event past the atomic-write limit and let it
# interleave with a parallel check's. Clamping *after* escaping would be
# worse than not clamping at all: the cut can land between a backslash and
# the character it escapes, and the line stops being JSON.
PROGRESS_TEXT_MAX=120
progress_json_str() {
  local s="${1:0:$PROGRESS_TEXT_MAX}"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  # A raw control character is not legal inside a JSON string, and a raw
  # newline would additionally split one event into two unparseable lines.
  s="${s//[[:cntrl:]]/ }"
  printf '"%s"' "$s"
}

# The phases each mode will attempt, in the order it attempts them.
#
# A declared list drifts from the code the first time a check is added, so
# tests/test_progress.bats asserts both directions: every name bin/netdiag
# passes to run_timed or launch_parallel appears in some mode's plan, and
# every name in a plan is one bin/netdiag actually passes.
#
# full and quick declare the same phases on purpose. --quick does not skip
# a *call site*: bufferbloat_run, mtr_run and the rest are invoked either
# way and return early, so they report `skip` with a reason. Dropping them
# from the plan would hide that they were considered, and "17 of 25" would
# stop adding up.
progress_plan_phases() {
  case "$1" in
    full|quick)
      printf '%s\n' iface vpn wifi gateway arp netid dhcp public \
        dns ipv6 tcp_reach ntp hosts browser wifi_scan wifi_disconnect \
        wan_lb wan_upnp path traffic parallel_batch internet_ping bufferbloat mtu \
        traceroute nat mtr watchdog availability speedtest ;;
    mtu-only)   printf '%s\n' iface netid public mtu ;;
    wifi-only)  printf '%s\n' iface wifi netid wifi_scan wifi_disconnect ;;
    speed-only) printf '%s\n' iface gateway arp wifi netid public speedtest ;;
    dns-only)   printf '%s\n' iface dhcp netid dns ;;
    ping-only)  printf '%s\n' iface gateway arp wifi netid internet_ping ;;
    bufferbloat-only) printf '%s\n' iface gateway arp wifi netid public bufferbloat ;;
  esac
}

# A plan, not a percentage — on this side of the wire. --json produces
# nothing until the very end, so this stream has no quantity to offer a
# percentage *of*; a named list of phases lets a consumer say "17 of 25,
# testing under load", which is true.
#
# A consumer that keeps its own history can go further, and netdiag.app
# now does: the `ms` on each `done` event below is what it accumulates,
# per phase per mode, to weight a real progress bar. That is a fact this
# stream supplies rather than one it asserts — the CLI still never emits
# a percentage. See gui/Sources/NetdiagGUI/Support/PhaseWeights.swift and
# docs/design/watching-it-happen.md.
progress_plan() {
  local mode="$1" phases="" p
  # Phase names are internal identifiers ([a-z_]), so they need no
  # escaping — progress_json_str is for free text like a skip reason.
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    phases+="${phases:+,}\"$p\""
  done < <(progress_plan_phases "$mode")
  progress_emit "{\"t\":\"plan\",\"phases\":[$phases],\"mode\":\"$mode\"}"
}

progress_phase_start() {
  progress_emit "{\"t\":\"phase\",\"name\":\"$1\",\"state\":\"start\"}"
}
progress_phase_done() {
  progress_emit "{\"t\":\"phase\",\"name\":\"$1\",\"state\":\"done\",\"rc\":$2,\"ms\":$3}"
}
progress_phase_skip() {
  progress_emit "{\"t\":\"phase\",\"name\":\"$1\",\"state\":\"skip\",\"why\":$(progress_json_str "$2")}"
}
progress_run_done() {
  progress_emit "{\"t\":\"run\",\"state\":\"done\",\"exit\":$1}"
}

# Sub-progress inside one phase. Every field is nullable and an unmeasured
# one is null, never 0 — a speed test that has not reached the download
# stage has no throughput, which is a different fact from 0 Mbps.
progress_speed() {
  progress_emit "{\"t\":\"speed\",\"stage\":$(progress_json_str "$1"),\"progress\":${2:-null},\"mbps\":${3:-null},\"ms\":${4:-null}}"
}

# Called by a check that decided not to do any work, so its phase resolves
# as `skip` with a reason instead of a `done` in 0 ms — which reads as
# "measured, instantly" rather than "never ran".
#
# It records only the reason. The name belongs to whichever wrapper is
# running the check, and having the check name itself would be a second
# copy of a string that already has an owner, free to drift from it.
NETDIAG_PHASE_SKIP=""
progress_skip() {
  NETDIAG_PHASE_SKIP="${1:-skipped}"
}

ok()   { say "  ${C_GRN}✓${C_RESET} $*"; }
warn() { say "  ${C_YEL}⚠${C_RESET} $*"; }
bad()  { say "  ${C_RED}✗${C_RESET} $*"; }
info() { say "  ${C_DIM}·${C_RESET} $*"; }

# ── DHCP-vs-system DNS comparison ────────────────────────────────────────
# Lives here rather than in lib/dns.sh because lib/diagnosis.sh needs the
# same predicate and must not depend on the DNS module being sourced.
#
# A link-local resolver is always the router's own RA/RDNSS advertisement:
# macOS won't accept a scoped fe80::…%en0 address typed into System
# Settings, so such an entry can never be a user override. Strip them
# before reporting or comparing.
dns_routable_resolvers() {
  local s out=""
  local -a sys_arr=()
  read -r -a sys_arr <<<"${1//,/ }"
  for s in "${sys_arr[@]:-}"; do
    case "$s" in
      ""|fe80:*|FE80:*) continue ;;
    esac
    out+="${out:+ }$s"
  done
  printf '%s' "$out"
}

# True (exit 0) only when the system resolver list is a genuine *manual*
# replacement of what DHCP handed out — i.e. not one of the DHCP-supplied
# servers is actually in use. Three ways the original test (is nameserver[0]
# a substring of the DHCP list?) got this wrong on an ordinary dual-stack
# home network:
#   - macOS configures several resolvers. Where the router sends IPv6 RAs,
#     its link-local lands at nameserver[0] and the DHCP-handed v4 server
#     at nameserver[1], so reading only [0] reported an override that had
#     never happened — the router's own DNS was in use the whole time.
#   - DHCPv4 option 6 cannot carry IPv6 addresses, so a v6 resolver can
#     never match it. Comparing the two families is a category error.
#   - grep -F matches substrings: a system resolver of 192.168.15.1
#     "matched" a DHCP list of 192.168.15.10 and hid a real override.
# Args: $1 = DHCP-handed server list, $2 = full system resolver list.
#       Either may be space- and/or comma-separated.
dns_is_manual_override() {
  local s d routable
  local -a dhcp_arr=() sys_arr=()
  read -r -a dhcp_arr <<<"${1//,/ }"
  routable="$(dns_routable_resolvers "$2")"
  read -r -a sys_arr <<<"$routable"
  # No DHCP offer or no routable resolver means no evidence either way.
  # Silence beats a confident guess about the user's own configuration.
  [ "${#dhcp_arr[@]}" -gt 0 ] && [ -n "${dhcp_arr[0]:-}" ] || return 1
  [ "${#sys_arr[@]}" -gt 0 ] || return 1
  for s in "${sys_arr[@]}"; do
    for d in "${dhcp_arr[@]}"; do
      [ "$s" = "$d" ] && return 1
    done
  done
  return 0
}

# ── DNS probing, and telling "no answer" from "could not ask" ────────────
# Every DNS probe used to be `dig ... 2>/dev/null` with an empty answer read
# as "the resolver did not answer". That conflates two different faults. On
# 2026-10-07 this Mac could not open a UDP socket (`dig: isc_socket_bind:
# address not available`, ephemeral-port exhaustion), every probe came back
# empty, and D1 told the user to restart a router that was fine. The shared
# probe below keeps dig's stderr and, only when an answer is missing, asks
# the kernel directly whether a UDP socket can be bound (helpers/sockcheck.py)
# — see SOCK-1 in docs/DIAGNOSIS-RULES.md.
#
# Lives here, not in lib/dns.sh, because the scanner (lib/dns.sh) and the
# monitor (lib/monitor.sh) probe the same way and must reach the same
# conclusion; neither may depend on the other being sourced.
#
# State, all reset by dns_local_reset at the start of a probing pass:
#   DNS_LOCAL_FAIL   0 = no local fault seen, 1 = this Mac cannot open UDP
#   DNS_LOCAL_BIND   "" = never checked (the healthy path: every dig
#                    answered), else `ok` / an errno name / `unavailable`
#   DNS_UDP_SOCKETS  UDP socket count system-wide (netstat), fault only
#   DNS_UDP_HOLDERS  "process|pid|count" lines, biggest first (lsof; sudo-
#                    free, so only the user's own processes are visible)
#   DNS_UDP_TOP_SHARE_PCT  the top holder's share of DNS_UDP_SOCKETS
#   DNS_UDP_TOP_APP_BUNDLE / DNS_UDP_TOP_APP_NAME  the regular GUI app the
#                    top holder belongs to (its bundle id and the name the
#                    user knows it by), or empty when the top holder is not
#                    an app the user can quit. lsof gives a truncated
#                    process name and a pid, which is not enough to ask an
#                    app to quit; see dns_resolve_gui_app.
#   DNS_TCP_DNS_OK   1/0 — does DNS over TCP still work (it needs no UDP
#                    socket, which is what separates this fault from a
#                    resolver outage)
dns_local_reset() {
  DNS_LOCAL_FAIL=0
  DNS_LOCAL_BIND=""
  DNS_UDP_SOCKETS=""
  DNS_UDP_HOLDERS=""
  DNS_UDP_TOP_SHARE_PCT=""
  DNS_UDP_TOP_APP_BUNDLE=""
  DNS_UDP_TOP_APP_NAME=""
  DNS_TCP_DNS_OK=""
}

# A bundle id Hopwatch will put into an AppleScript string. Reverse-DNS
# names are letters, digits, dots and hyphens; anything else is refused
# rather than cleaned up. It must start with a letter or digit so it can
# never be read as an option.
repair_bundle_id_valid() {
  [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] && [ "${#1}" -le 255 ]
}

# Whether a repair may ask this app to quit. Not the pieces of macOS the
# desktop is built from — quitting those is not "freeing a socket", it is
# breaking the session — and not Hopwatch itself, which would end the very
# flow that asked.
repair_bundle_quittable() {
  repair_bundle_id_valid "${1:-}" || return 1
  case "$1" in
    com.apple.finder|com.apple.loginwindow|com.apple.dock|com.apple.systemuiserver|com.godigi.hopwatch)
      return 1 ;;
  esac
  return 0
}

# dns_resolve_gui_app PID — print "bundle id|display name" for the regular
# GUI app that process PID belongs to, or print nothing and return 1.
#
# lsof reports the process that owns a socket, and for most big apps that is
# a helper (Chrome's network service, an Electron renderer), which macOS does
# not know as an app. So: ask about the pid; if it is not a Foreground app,
# try its parent, a few levels up. `lsappinfo` and `ps` are built in and
# need no privilege.
dns_resolve_gui_app() {
  local pid="${1:-}" depth=0 info type bundle name
  while is_numeric "$pid" && [ "$pid" -gt 1 ] && [ "$depth" -lt 5 ]; do
    info="$(with_timeout 3 lsappinfo info -only bundleid,name,ApplicationType "$pid" 2>/dev/null || true)"
    type="$(printf '%s\n' "$info" | sed -n 's/^"ApplicationType"="\(.*\)"$/\1/p' | head -1)"
    if [ "$type" = Foreground ]; then
      bundle="$(printf '%s\n' "$info" | sed -n 's/^"CFBundleIdentifier"="\(.*\)"$/\1/p' | head -1)"
      name="$(printf '%s\n' "$info" | sed -n 's/^"LSDisplayName"="\(.*\)"$/\1/p' | head -1)"
      name="$(printf '%s' "$name" | tr -d '[:cntrl:]|' | cut -c1-60)"
      if repair_bundle_quittable "$bundle"; then
        printf '%s|%s' "$bundle" "${name:-$bundle}"
        return 0
      fi
      return 1
    fi
    pid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ' || true)"
    depth=$((depth + 1))
  done
  # The parent walk finds nothing for a helper that outlived its app or was
  # re-parented to launchd. Fall back to where the executable lives.
  dns_resolve_app_by_path "$1"
}

# dns_resolve_app_by_path PID — print "bundle id|display name" for the .app
# bundle PID's executable sits inside, when that app is running and may be
# quit; otherwise print nothing and return 1.
#
# Stremio is the case this exists for: its torrent engine is a `node`
# binary at Stremio.app/Contents/MacOS/, and lsof reports "node", which no
# one can be asked to quit. The bundle's Info.plist knows the app's real id
# and name. The outermost .app is the one wanted (a helper app inside a
# bundle is not something the user launched). Running is checked with
# lsappinfo, so an executable merely *named* like an app never offers to
# quit one that is not open.
dns_resolve_app_by_path() {
  local pid="${1:-}" exe app plist bundle name
  is_numeric "$pid" && [ "$pid" -gt 1 ] || return 1
  exe="$(ps -o comm= -p "$pid" 2>/dev/null || true)"
  case "$exe" in
    *.app/*) app="${exe%%.app/*}.app" ;;
    *) return 1 ;;
  esac
  plist="$app/Contents/Info.plist"
  [ -f "$plist" ] || return 1
  bundle="$(plutil -extract CFBundleIdentifier raw -o - "$plist" 2>/dev/null || true)"
  repair_bundle_quittable "$bundle" || return 1
  [ -n "$(with_timeout 3 lsappinfo find "bundleid=$bundle" 2>/dev/null || true)" ] || return 1
  name="$(plutil -extract CFBundleDisplayName raw -o - "$plist" 2>/dev/null \
          || plutil -extract CFBundleName raw -o - "$plist" 2>/dev/null || true)"
  [ -n "$name" ] || name="$(basename "$app" .app)"
  name="$(printf '%s' "$name" | tr -d '[:cntrl:]|' | cut -c1-60)"
  printf '%s|%s' "$bundle" "${name:-$bundle}"
}

# A resolver address that is a well-known public one. Used to tell "the
# router-supplied resolver" apart from one the user already chose.
dns_is_public_resolver() {
  case "$1" in
    1.1.1.1|1.0.0.1|8.8.8.8|8.8.4.4|9.9.9.9|149.112.112.112) return 0 ;;
  esac
  return 1
}

# Gather what a reboot would erase. Runs once per fault, never on the
# healthy path. Every command here is read-only and sudo-free.
# shellcheck disable=SC2034 # the DNS_UDP_* / DNS_TCP_DNS_OK results are read by lib/diagnosis.sh, lib/output.sh and lib/monitor.sh
dns_capture_socket_evidence() {
  local raw top_count
  DNS_UDP_SOCKETS="$(netstat -an -p udp 2>/dev/null | awk '/^udp/{n++} END{print n+0}')"
  # lsof sees only the caller's own processes without root; a holder that
  # belongs to the system is simply not in this list, and the summary
  # says so by dropping the "quit <app>" clause rather than guessing.
  raw="$(with_timeout 5 lsof -nP -iUDP 2>/dev/null || true)"
  DNS_UDP_HOLDERS="$(printf '%s\n' "$raw" | awk '
    NR > 1 && NF >= 2 { name = $1; gsub(/\\x20/, " ", name); c[name "|" $2]++ }
    END { for (k in c) print k "|" c[k] }' \
    | sort -t'|' -k3,3 -rn | head -5)"
  DNS_UDP_TOP_SHARE_PCT=0
  top_count="$(printf '%s\n' "$DNS_UDP_HOLDERS" | head -1 | awk -F'|' '{print $3+0}')"
  if is_numeric "$DNS_UDP_SOCKETS" && [ "$DNS_UDP_SOCKETS" -gt 0 ] \
     && is_numeric "$top_count" && [ "$top_count" -gt 0 ]; then
    DNS_UDP_TOP_SHARE_PCT="$(awk -v t="$top_count" -v n="$DNS_UDP_SOCKETS" \
      'BEGIN { p = int(t * 100 / n); if (p > 100) p = 100; print p }')"
  fi
  # Which app owns the top holder, when it is one the user can quit. This
  # is what lets SOCK-1 offer "Quit <app>" with a real bundle id rather than
  # naming a truncated process.
  DNS_UDP_TOP_APP_BUNDLE=""; DNS_UDP_TOP_APP_NAME=""
  local top_pid app
  top_pid="$(printf '%s\n' "$DNS_UDP_HOLDERS" | head -1 | awk -F'|' '{print $(NF-1)}')"
  if app="$(dns_resolve_gui_app "$top_pid")"; then
    DNS_UDP_TOP_APP_BUNDLE="${app%%|*}"
    DNS_UDP_TOP_APP_NAME="${app#*|}"
  fi
  raw="$(with_timeout 4 dig +tcp +time=2 +tries=1 +short @1.1.1.1 apple.com 2>/dev/null \
         | grep -v '^;;' | head -1 || true)"
  if [ -n "$raw" ]; then DNS_TCP_DNS_OK=1; else DNS_TCP_DNS_OK=0; fi
}

# conn_capture_holder_evidence — who on this Mac is opening the most new
# connections, for rule CONN-1. Runs once per fault, only when CONN-1 is
# about to fire — never on a healthy path — and is read-only and sudo-free.
#
# What a flood of new flows looks like from user space: connections stuck in
# SYN_SENT (asked to open, not yet answered) and UDP sockets. Both are
# counted per process with lsof, which without root sees only the caller's
# own processes; a holder that belongs to the system is simply absent, and
# the rule then names no app rather than guessing. The denominator is the
# system-wide count from netstat, which needs no privilege either, so a
# process's share is of everything, not of what lsof happened to show.
#
#   CONN_HOLDERS        "process|pid|flows|syn_sent" lines, biggest first
#   CONN_FLOWS_TOTAL    system-wide UDP sockets + connections in SYN_SENT
#   CONN_HOLDER_TOP_SHARE_PCT  the top holder's share of CONN_FLOWS_TOTAL
#   CONN_HOLDER_APP_BUNDLE / CONN_HOLDER_APP_NAME  the regular GUI app the
#                       top holder belongs to (dns_resolve_gui_app), or ""
# shellcheck disable=SC2034 # read by lib/diagnosis.sh
conn_capture_holder_evidence() {
  local udp_n syn_n udp_raw syn_raw top_pid top_flows app
  CONN_HOLDERS=""; CONN_FLOWS_TOTAL=""; CONN_HOLDER_TOP_SHARE_PCT=0
  CONN_HOLDER_APP_BUNDLE=""; CONN_HOLDER_APP_NAME=""
  udp_n="$(netstat -an -p udp 2>/dev/null | awk '/^udp/{n++} END{print n+0}')"
  syn_n="$(netstat -an -p tcp 2>/dev/null | awk '$NF == "SYN_SENT" {n++} END{print n+0}')"
  CONN_FLOWS_TOTAL=$((udp_n + syn_n))
  udp_raw="$(with_timeout 5 lsof -nP -iUDP 2>/dev/null || true)"
  syn_raw="$(with_timeout 5 lsof -nP -iTCP -sTCP:SYN_SENT 2>/dev/null || true)"
  CONN_HOLDERS="$({
      printf '%s\n' "$udp_raw" | awk 'NR > 1 && NF >= 2 { print "U\t" $1 "\t" $2 }'
      printf '%s\n' "$syn_raw" | awk 'NR > 1 && NF >= 2 { print "S\t" $1 "\t" $2 }'
    } | awk -F'\t' '
      { name = $2; gsub(/\\x20/, " ", name); gsub(/\|/, "_", name)
        k = name "|" $3; f[k]++; if ($1 == "S") s[k]++ }
      END { for (k in f) print k "|" f[k] "|" (s[k] + 0) }' \
    | sort -t'|' -k3,3 -rn | head -5)"
  IFS='|' read -r _ top_pid top_flows _ <<<"$(printf '%s\n' "$CONN_HOLDERS" | head -1)"
  if is_numeric "$CONN_FLOWS_TOTAL" && [ "$CONN_FLOWS_TOTAL" -gt 0 ] \
     && is_numeric "$top_flows" && [ "$top_flows" -gt 0 ]; then
    CONN_HOLDER_TOP_SHARE_PCT="$(awk -v t="$top_flows" -v n="$CONN_FLOWS_TOTAL" \
      'BEGIN { p = int(t * 100 / n); if (p > 100) p = 100; print p }')"
  fi
  if app="$(dns_resolve_gui_app "$top_pid")"; then
    CONN_HOLDER_APP_BUNDLE="${app%%|*}"
    CONN_HOLDER_APP_NAME="${app#*|}"
  fi
  return 0
}

# conn_dns_lines_facts LINES — "total failed answered together" for the
# resolver|name|answer|OK-or-FAIL lines dns_run records. `together` is 1 when
# some one name went unanswered by THRESH_CONN_RESOLVERS_TOGETHER or more
# different resolvers: independent operators dropping the same question is
# the signature of the path out of this Mac, not of any one resolver. Shared
# by lib/diagnosis.sh; the monitor measures the same thing live (a second
# resolver is asked only after the first fails).
conn_dns_lines_facts() {
  printf '%s\n' "${1:-}" | awk -F'|' -v want="${THRESH_CONN_RESOLVERS_TOGETHER:-0}" '
    NF >= 4 && $1 != "" {
      total++
      if ($4 == "OK") ok++
      else {
        fail++
        if (!(($2 SUBSEP $1) in seen)) { seen[$2 SUBSEP $1] = 1; nf[$2]++ }
        if (want > 0 && nf[$2] >= want) together = 1
      }
    }
    END { printf "%d %d %d %d\n", total + 0, fail + 0, ok + 0, together + 0 }'
}

# conn_tcp_reach_facts LINES — "failed total" over the TCP-reach lines whose
# target is an IPv4 literal on port 443. Hostnames are left out on purpose:
# connecting to github.com:443 resolves github.com first, so a DNS failure
# would be counted as a refused connection and both legs would be one fault.
conn_tcp_reach_facts() {
  printf '%s\n' "${1:-}" | awk -F'|' '
    ($1 == "1.1.1.1:443" || $1 == "8.8.8.8:443") { total++; if ($2 == "FAIL") fail++ }
    END { printf "%d %d\n", fail + 0, total + 0 }'
}

# ── HOG-1: one app is using up the connection ──────────────────────────────
# Shared by lib/diagnosis.sh (the scan) and lib/monitor.sh (the stream), so
# the two cannot disagree about what a hog is. Design and the reasons behind
# every cutoff: docs/design/2026-10-08-upload-hog-design.md.

# hog_ping_clean GW_LOSS INET_LOSS INET_LOSS_ALT — the same "ping is clean"
# test CONN-1 uses: the router measured and under the warn cutoff, an
# unmeasured internet leg not counting against it. A hog fills the queue; it
# does not drop pings, and a link that drops them belongs to the loss rules.
hog_ping_clean() {
  loss_below "${1:-}" "$LOSS_WARN_PCT" \
    && ! loss_at_least "${2:-}" "$LOSS_WARN_PCT" \
    && ! loss_at_least "${3:-}" "$LOSS_WARN_PCT"
}

# hog_latency_degraded GW_RTT_MS GW_JITTER_MS INET_JITTER_MS — true when
# pings are slow or uneven; HOG_LAT_CLAUSE then holds what was measured, in
# words ("pings to your router are taking about 84 ms"). Nothing unmeasured
# is ever put in the clause.
# shellcheck disable=SC2034 # HOG_LAT_CLAUSE is read by lib/diagnosis.sh and lib/monitor.sh
hog_latency_degraded() {
  local rtt="${1:-}" gj="${2:-}" ij="${3:-}"
  HOG_LAT_CLAUSE=""
  if is_numeric "$rtt" && awk -v v="$rtt" -v t="$THRESH_HOG_GW_RTT_MS" 'BEGIN{exit !(v + 0 >= t + 0)}'; then
    HOG_LAT_CLAUSE="pings to your router are taking about $(awk -v v="$rtt" 'BEGIN{printf "%.0f", v}') ms"
  elif is_numeric "$gj" && awk -v v="$gj" -v t="$THRESH_HOG_JITTER_MS" 'BEGIN{exit !(v + 0 >= t + 0)}'; then
    HOG_LAT_CLAUSE="pings to your router vary by about $(awk -v v="$gj" 'BEGIN{printf "%.0f", v}') ms from one to the next"
  elif is_numeric "$ij" && awk -v v="$ij" -v t="$THRESH_HOG_JITTER_MS" 'BEGIN{exit !(v + 0 >= t + 0)}'; then
    HOG_LAT_CLAUSE="pings to the internet vary by about $(awk -v v="$ij" 'BEGIN{printf "%.0f", v}') ms from one to the next"
  else
    return 1
  fi
  return 0
}

# hog_capture_evidence — who on this Mac is moving the most data right now,
# for rule HOG-1. Runs once per fault, only when the cheap gate (latency
# degraded, ping clean) already passed — never on a healthy path — and is
# read-only and sudo-free. Any failure (no nettop, no output, one snapshot, no
# python) leaves HOG_MEASURED=0 and returns 1: the rule then stays silent.
#
# nettop reports every process's cumulative bytes; helpers/hog.py differences
# consecutive snapshots into rates, leaves out Hopwatch's own processes (see
# its header) and says how much it left out. The biggest processes are then
# resolved to the GUI app they belong to, and folded together by app, because
# an app is not one process: Dropbox, a browser and Stremio's engine are each
# several, and the Quit button quits an app.
#
# For D in UP, DOWN (the direction of the data, as seen from this Mac):
#   HOG_D_RATE / HOG_D_MIN   the top app's Mb/s over the whole window / in its
#                            slowest interval
#   HOG_D_DOM_PCT            its share of everything not Hopwatch's, 0-100
#   HOG_D_PROC               the biggest process behind it, by nettop's name
#   HOG_D_BUNDLE / _NAME     the quittable GUI app it belongs to, or ""
#   HOG_D_TOTAL              all non-Hopwatch Mb/s in that direction
#   HOG_D_EXCLUDED           Hopwatch's own plus unreadable Mb/s there
# shellcheck disable=SC2034 # read by hog_judge and lib/diagnosis.sh
hog_capture_evidence() {
  local d
  HOG_MEASURED=0
  for d in UP DOWN; do
    printf -v "HOG_${d}_RATE" '%s' 0;   printf -v "HOG_${d}_MIN" '%s' 0
    printf -v "HOG_${d}_DOM_PCT" '%s' 0; printf -v "HOG_${d}_PROC" '%s' ""
    printf -v "HOG_${d}_BUNDLE" '%s' ""; printf -v "HOG_${d}_NAME" '%s' ""
    printf -v "HOG_${d}_TOTAL" '%s' 0;  printf -v "HOG_${d}_EXCLUDED" '%s' 0
  done
  command -v nettop >/dev/null 2>&1 || return 1
  command -v python3 >/dev/null 2>&1 || return 1
  local secs="$THRESH_HOG_SAMPLE_S" snaps="$THRESH_HOG_SNAPSHOTS" raw parsed
  raw="$(with_timeout $((secs * snaps + 12)) \
    nettop -P -L "$snaps" -s "$secs" -J bytes_in,bytes_out 2>/dev/null || true)"
  [ -n "$raw" ] || return 1
  parsed="$(printf '%s\n' "$raw" | python3 "$HELPERS_DIR/hog.py" "$secs" "$$" 2>/dev/null || true)"
  local head n_snaps tdown tup edown eup
  head="$(printf '%s\n' "$parsed" | sed -n '1p')"
  case "$head" in M\|*) ;; *) return 1 ;; esac
  IFS='|' read -r _ n_snaps tdown tup edown eup <<<"$head"
  is_numeric "$n_snaps" && [ "$n_snaps" -ge 2 ] || return 1
  is_numeric "$tdown" && is_numeric "$tup" && is_numeric "$edown" && is_numeric "$eup" || return 1
  HOG_MEASURED=1
  HOG_UP_TOTAL="$tup";     HOG_DOWN_TOTAL="$tdown"
  HOG_UP_EXCLUDED="$eup";  HOG_DOWN_EXCLUDED="$edown"

  # Resolve the processes big enough to matter to the app they belong to,
  # then fold by app. Bash 3.2 has no associative arrays, so awk does it.
  local line pid name dav dmin uav umin big app bundle appname annotated=""
  while IFS= read -r line; do
    case "$line" in P\|*) ;; *) continue ;; esac
    IFS='|' read -r _ pid name dav dmin uav umin <<<"$line"
    if ! { is_numeric "$pid" && is_numeric "$dav" && is_numeric "$dmin" \
           && is_numeric "$uav" && is_numeric "$umin"; }; then
      continue
    fi
    big="$(awk -v a="$dav" -v b="$uav" -v t="$THRESH_HOG_MIN_MBPS" \
      'BEGIN{print ((a + 0 >= t + 0 || b + 0 >= t + 0) ? 1 : 0)}')"
    bundle=""; appname=""
    if [ "$big" -eq 1 ] && app="$(dns_resolve_gui_app "$pid")"; then
      bundle="${app%%|*}"; appname="${app#*|}"
    fi
    annotated+="${pid}|${name}|${dav}|${dmin}|${uav}|${umin}|${bundle}|${appname}"$'\n'
  done <<<"$parsed"

  for d in UP DOWN; do
    local col_avg col_min best
    if [ "$d" = UP ]; then col_avg=5; col_min=6; else col_avg=3; col_min=4; fi
    # key|avg|min|proc|bundle|appname — the app's members summed, the process
    # shown being the biggest member.
    best="$(printf '%s' "$annotated" | awk -F'|' -v ca="$col_avg" -v cm="$col_min" '
      NF >= 8 && $ca + 0 > 0 {
        k = ($7 != "") ? $7 : "proc:" $2
        a[k] += $ca; m[k] += $cm
        if ($ca + 0 > top[k] + 0) { top[k] = $ca; proc[k] = $2; app[k] = $8 }
        bun[k] = $7
      }
      END {
        for (k in a) if (a[k] > bestv) { bestv = a[k]; bk = k }
        if (bk != "") printf "%s|%.3f|%.3f|%s|%s|%s\n", bk, a[bk], m[bk], proc[bk], bun[bk], app[bk]
      }')"
    [ -n "$best" ] || continue
    local _k rate rmin proc _b _n total dom
    IFS='|' read -r _k rate rmin proc _b _n <<<"$best"
    eval "total=\$HOG_${d}_TOTAL"
    dom="$(awk -v r="$rate" -v t="$total" \
      'BEGIN{ p = (t + 0 > 0) ? int(r * 100 / t) : 0; if (p > 100) p = 100; print p }')"
    printf -v "HOG_${d}_RATE" '%s' "$rate";   printf -v "HOG_${d}_MIN" '%s' "$rmin"
    printf -v "HOG_${d}_DOM_PCT" '%s' "$dom"; printf -v "HOG_${d}_PROC" '%s' "$proc"
    printf -v "HOG_${d}_BUNDLE" '%s' "$_b";   printf -v "HOG_${d}_NAME" '%s' "$_n"
  done
  return 0
}

# hog_judge CAP_UP_MBPS CAP_DOWN_MBPS — decide from the evidence whether one
# app is using up the connection. The capacities are the speed test's
# measured figures, or "" when there are none (--quick, the monitor).
#
# Sets HOG_FIRES (0/1) and, when 1, HOG_DIR (up/down), HOG_RATE, HOG_DOM_PCT,
# HOG_PROC, HOG_APP_BUNDLE, HOG_APP_NAME and HOG_SHARE_PCT ("" when the link's
# capacity was not measured). Picks the direction with the bigger rate among
# those that qualify.
# shellcheck disable=SC2034 # the HOG_* results are read by lib/diagnosis.sh and lib/monitor.sh
hog_judge() {
  local cap_up="${1:-}" cap_down="${2:-}" d best_d="" best_rate=0
  HOG_FIRES=0; HOG_DIR=""; HOG_RATE=""; HOG_DOM_PCT=""; HOG_PROC=""
  HOG_APP_BUNDLE=""; HOG_APP_NAME=""; HOG_SHARE_PCT=""
  [ "${HOG_MEASURED:-0}" -eq 1 ] || return 0
  for d in UP DOWN; do
    local rate rmin dom excl cap share
    eval "rate=\$HOG_${d}_RATE rmin=\$HOG_${d}_MIN dom=\$HOG_${d}_DOM_PCT excl=\$HOG_${d}_EXCLUDED"
    if [ "$d" = UP ]; then cap="$cap_up"; else cap="$cap_down"; fi
    # Traffic that is Hopwatch's, or that nobody could vouch for, as big as
    # the floor: the latency has an explanation that is not this app.
    awk -v e="$excl" -v t="$THRESH_HOG_MIN_MBPS" 'BEGIN{exit !(e + 0 >= t + 0)}' && continue
    # Sustained: the slowest interval, not the average, must clear the bar.
    # With a measured capacity the bar is the app's share of the link;
    # without one it is the absolute stand-in.
    share=""
    if is_numeric "$cap" && awk -v c="$cap" 'BEGIN{exit !(c + 0 > 0)}'; then
      awk -v r="$rmin" -v t="$THRESH_HOG_MIN_MBPS" 'BEGIN{exit !(r + 0 >= t + 0)}' || continue
      share="$(awk -v r="$rate" -v c="$cap" 'BEGIN{printf "%d", r * 100 / (r + c)}')"
      [ "$share" -ge "$THRESH_HOG_LINK_SHARE_PCT" ] || continue
    else
      awk -v r="$rmin" -v t="$THRESH_HOG_UNKNOWN_CAPACITY_MBPS" 'BEGIN{exit !(r + 0 >= t + 0)}' || continue
    fi
    [ "$dom" -ge "$THRESH_HOG_DOMINANCE_PCT" ] || continue
    if awk -v r="$rate" -v b="$best_rate" 'BEGIN{exit !(r + 0 > b + 0)}'; then
      best_d="$d"; best_rate="$rate"; HOG_SHARE_PCT="$share"
    fi
  done
  [ -n "$best_d" ] || { HOG_SHARE_PCT=""; return 0; }
  HOG_FIRES=1
  if [ "$best_d" = UP ]; then HOG_DIR=up; else HOG_DIR=down; fi
  eval "HOG_RATE=\$HOG_${best_d}_RATE HOG_DOM_PCT=\$HOG_${best_d}_DOM_PCT HOG_PROC=\$HOG_${best_d}_PROC HOG_APP_BUNDLE=\$HOG_${best_d}_BUNDLE HOG_APP_NAME=\$HOG_${best_d}_NAME"
  return 0
}

# Called with dig's stderr after a probe came back empty. Two independent
# signals, either of which is enough: the kernel refusing a UDP bind
# (helpers/sockcheck.py), and dig itself saying so. Idempotent within a
# pass — the bind is checked once however many probes fail, so a dead
# resolver costs one extra process, not one per probe.
dns_local_fault_check() {
  local err="${1:-}" helper bind=""
  case "$err" in
    *socket_bind*|*"address not available"*) DNS_LOCAL_FAIL=1 ;;
  esac
  if [ -z "${DNS_LOCAL_BIND:-}" ]; then
    helper="${HELPERS_DIR:-$(dirname "${BASH_SOURCE[0]}")/../helpers}/sockcheck.py"
    if [ -f "$helper" ]; then
      bind="$(with_timeout 3 python3 "$helper" 2>/dev/null | head -1 || true)"
    fi
    DNS_LOCAL_BIND="${bind:-unavailable}"
    # An errno name is a refusal by the kernel. `ok`, `error` and
    # `unavailable` are not evidence of a fault and must never read as one.
    case "$DNS_LOCAL_BIND" in
      E[A-Z0-9]*) DNS_LOCAL_FAIL=1 ;;
    esac
  fi
  if [ "${DNS_LOCAL_FAIL:-0}" -eq 1 ] && [ -z "${DNS_UDP_SOCKETS:-}" ]; then
    dns_capture_socket_evidence
  fi
  return 0
}

# dns_probe RESOLVER NAME — one UDP lookup. Sets DNS_PROBE_ANSWER (first
# answer line, empty when none). Returns 0 on an answer. Not a $(...) function on purpose: it has to set
# the local-fault state in the caller's shell.
#
# Lines starting `;;` are discarded. BIND 9.10's `+short` prints "connection
# timed out; no servers could be reached" on *stdout*, so a resolver that
# never answered used to be recorded as having answered with that sentence.
dns_probe() {
  local raw line err=""
  DNS_PROBE_ANSWER=""
  raw="$(with_timeout 3 dig +time=2 +tries=1 +short @"$1" "$2" 2>&1 || true)"
  while IFS= read -r line; do
    case "$line" in
      ""|";;"*) ;;
      "dig:"*|*"isc_"*) err+="${err:+; }$line" ;;
      *) [ -n "$DNS_PROBE_ANSWER" ] || DNS_PROBE_ANSWER="$line" ;;
    esac
  done <<<"$raw"
  if [ -n "$DNS_PROBE_ANSWER" ]; then
    return 0
  fi
  dns_local_fault_check "$err"
  return 1
}

# dns_sys_lookup NAME — resolve NAME through macOS's own lookup service
# (mDNSResponder via dscacheutil), the exact path browsers and curl use.
# Returns: 0 = resolved (has at least one IPv4 or IPv6 address),
#          1 = lookup service returned no address (NXDOMAIN / negative cache / stuck),
#          2 = dscacheutil unavailable (not measured).
dns_sys_lookup() {
  local name="$1" out
  type dscacheutil >/dev/null 2>&1 || return 2
  out="$(with_timeout 3 dscacheutil -q host -a name "$name" 2>/dev/null || true)"
  if printf '%s\n' "$out" | grep -qE '^(ip_address|ipv6_address):[[:space:]]+[^[:space:]]'; then
    return 0
  fi
  return 1
}

# Pipeline-target replacement for `tee -a "$LOG"`. Writes to log unconditionally;
# also writes to stdout iff _should_print_stdout would.
#
# Under --redact the stdout copy is filtered line by line, same rule as
# say(): the log keeps the real values, stdout does not.
log_pipe() {
  if _should_print_stdout; then
    if [ "${REDACT:-0}" -eq 1 ]; then
      local line
      while IFS= read -r line; do
        printf '%s\n' "$line" >> "$LOG" 2>/dev/null || true
        printf '%s\n' "$(_redact_line "$line")"
      done
    else
      tee -a "$LOG" 2>/dev/null || cat
    fi
  else
    cat >> "$LOG" 2>/dev/null || cat
  fi
}

# ── Diagnosis accumulator ────────────────────────────────────────────────
DIAG=()
DIAG_SEV=()
DIAG_RULE=()
MAX_SEVERITY=0  # exit code on a clean run: 0=healthy, 1=warn, 2=critical
# Severity tiers:
#   info     — heads-up only, doesn't bump exit code
#   warn     — exit 1 if nothing more severe was seen
#   critical — exit 2
#
# Usage: add_diag <severity> <rule-id> <message…>
#
# The rule ID (W1, NAT-1, BL-1, …) matches a section heading in
# docs/DIAGNOSIS-RULES.md. It rides along into the JSON so output is
# greppable and a user can look up why a threshold fired, instead of
# having to reverse-engineer it from the prose.
add_diag() {
  local sev="$1" rule="$2"; shift 2
  DIAG+=("$*")
  DIAG_SEV+=("$sev")
  DIAG_RULE+=("$rule")
  case "$sev" in
    critical) [ "$MAX_SEVERITY" -lt 2 ] && MAX_SEVERITY=2 ;;
    warn)     [ "$MAX_SEVERITY" -lt 1 ] && MAX_SEVERITY=1 ;;
  esac
  # The case arms above are `[ … ] && assign`, which evaluates false — and
  # so returns 1 — whenever the severity is already at or above the new
  # one. Adding a second critical therefore made add_diag report failure.
  # Nothing noticed because bin/netdiag runs under `set -u` alone, but any
  # caller with `set -e` (the bats suite, for one) aborted mid-rule-set and
  # silently truncated the diagnosis list. Recording a diagnosis always
  # succeeds; say so explicitly.
  return 0
}

# ── Captive-portal classification ────────────────────────────────────────
# One classifier for the same probe run in two places (lib/public.sh in a
# scan, lib/monitor.sh between scans) so they cannot disagree about what
# the answer means. $1 is curl's %{http_code}; prints ok | portal | unknown.
# A failed probe is unknown, never "no portal" — silence beats a guess.
# Classify a captive-portal canary probe. $1 = HTTP status, $2 = response
# body. Prints "ok" | "portal" | "unknown".
#
# The body is load-bearing, not decorative. This used to classify on the
# status alone — 3xx portal, 2xx ok — and both callers passed
# `curl -o /dev/null`, so a portal that answers 200 OK with its own login
# page (a hotel splash, a terms-of-service checkbox: the common case, not
# an edge case) was reported to the user as "No captive portal."
#
# Apple's own captive check works the same way this now does: request the
# canary, and treat anything that is not the literal success page as an
# interception. The marker below is the whole of that page's title element
# and is stable across every macOS release netdiag supports.
#
# "unknown" on an unreadable body is deliberate: a 200 with nothing
# captured means the probe failed to read a body, not that the network is
# clean, and silence beats a confident wrong answer. Callers already treat
# unknown as "say nothing".
CAPTIVE_CANARY_MARKER='<TITLE>Success</TITLE>'
# The page that probe fetches. One definition, because the repair that opens
# the sign-in page (lib/repairs.sh) must open the very page detection used.
# shellcheck disable=SC2034 # read by lib/public.sh, lib/monitor.sh and lib/repairs.sh
CAPTIVE_CANARY_URL='http://captive.apple.com/hotspot-detect.html'
# shellcheck disable=SC2034 # read by lib/public.sh and lib/monitor.sh
CAPTIVE_CANARY_HOST='captive.apple.com'
captive_portal_classify() {
  local http_status="${1:-}" body="${2:-}"
  case "$http_status" in
    511)                printf 'portal'; return ;;
    3[0-9][0-9])        printf 'portal'; return ;;
    2[0-9][0-9])        ;;
    *)                  printf 'unknown'; return ;;
  esac
  if [ -z "$body" ]; then
    printf 'unknown'
  elif printf '%s' "$body" | grep -qiF "$CAPTIVE_CANARY_MARKER"; then
    printf 'ok'
  else
    printf 'portal'
  fi
}

# ── Loss-percentage predicates ───────────────────────────────────────────
# ping reports loss as a decimal ("12.5% packet loss"), so the obvious
# [ "$loss" -ge 20 ] is a syntax error on exactly the values that matter.
# The existing rules dodged that with ${loss%.*} truncation, which silently
# rounds 19.9 down to 19 — fine for a 20% floor, wrong for a 5% one where
# 5.0 is a legitimate single-packet reading. These compare as floats.
#
# Both predicates treat an unmeasured value (empty, or non-numeric because
# the probe failed) as "no". That distinction is the whole substance of the
# ping6 bug fixed in v0.5.2: a failed measurement rendered as 100% loss is
# a confident false statement about the user's network.

# True when $1 is a number we actually measured.
loss_measured() {
  [[ "${1:-}" =~ ^[0-9]+(\.[0-9]+)?$ ]]
}

# True when $1 was measured AND is >= $2.
loss_at_least() {
  loss_measured "${1:-}" || return 1
  awk -v v="$1" -v t="$2" 'BEGIN{exit !(v + 0 >= t + 0)}'
}

# True when $1 is at least $3 percent of $2. All three may be floats.
#
# Kept here rather than inline so the arithmetic exists once: the 100 is
# the percent scale, not a cutoff, and the cutoff itself always arrives
# as $3 from lib/thresholds.sh. Returns false unless all three are real
# numbers and $2 is positive — an unmeasured value must never satisfy a
# comparison, and dividing by a zero PHY rate would.
pct_at_least() {
  is_numeric "${1:-}" || return 1
  is_numeric "${2:-}" || return 1
  is_numeric "${3:-}" || return 1
  awk -v v="$1" -v total="$2" -v pct="$3" \
    'BEGIN{ if (total + 0 <= 0) exit 1; exit !(v + 0 >= (total + 0) * (pct + 0) / 100) }'
}

# True when $1 was measured AND is < $2. Distinct from ! loss_at_least,
# which is also true for an unmeasured value — a rule that needs "the
# gateway is provably clean" must not fire when the gateway was never
# pinged at all.
loss_below() {
  loss_measured "${1:-}" || return 1
  awk -v v="$1" -v t="$2" 'BEGIN{exit !(v + 0 < t + 0)}'
}

# True when the internet-side ping legs ($1 and $2: the two public targets'
# loss) show the loss is on the forwarded path, not just at the gateway.
#
# This is what stops TCP-1 ("only ping is filtered, the network is fine")
# from firing over a link that is really losing packets. TCP connects through
# 60% loss because it retransmits, so "a connect succeeded" proves nothing
# about a link that is dropping most of what it carries; and a gateway that
# only rate-limits its own replies does not also drop 60% of the pings it
# forwards to 1.1.1.1. Shared by lib/diagnosis.sh and lib/monitor.sh so the
# two engines cannot decide TCP-1 differently.
#
# Corroborated means every leg that was measured is at least LOSS_WARN_PCT,
# at least one leg was measured, and the legs are not both at
# THRESH_ICMP_TOTAL_LOSS_PCT. Total loss on both targets is ICMP blocked
# wholesale (ICMP-1) — the one internet-side picture that is consistent with
# a healthy forwarding path — so it does not corroborate.
#
# Nothing measured (--quick skips the internet probe) is "no": the inference
# then stays exactly as it was. When only one leg was measured the verdict
# rests on that leg; a single leg at total loss is not corroboration (we
# cannot tell it from ICMP-1), a single partial one is. The monitor probes
# both targets every fast cycle, so a missing leg there means one ping
# produced no summary at all, and ignoring the other leg's evidence for that
# would hide a real lossy link.
loss_corroborates_gateway() {
  local a="${1:-}" b="${2:-}" measured=0
  if loss_measured "$a"; then
    loss_at_least "$a" "$LOSS_WARN_PCT" || return 1
    measured=$((measured + 1))
  fi
  if loss_measured "$b"; then
    loss_at_least "$b" "$LOSS_WARN_PCT" || return 1
    measured=$((measured + 1))
  fi
  [ "$measured" -ge 1 ] || return 1
  if [ "$measured" -eq 1 ]; then
    # A lone leg at total loss reads the same as ICMP being blocked.
    loss_below "${a:-$b}" "$THRESH_ICMP_TOTAL_LOSS_PCT" || return 1
    return 0
  fi
  # Both measured and both >= warn: only wholesale total loss is not evidence.
  ! { loss_at_least "$a" "$THRESH_ICMP_TOTAL_LOSS_PCT" \
      && loss_at_least "$b" "$THRESH_ICMP_TOTAL_LOSS_PCT"; }
}

# ── Timing instrumentation ───────────────────────────────────────────────
# The spec promises ≤ 30 s for a full run and ≤ 8 s for --quick, and until
# now nothing measured whether that held. Worst-case arithmetic says it
# doesn't: the MTU walk, traceroute (25 s cap) and mtr (20 s cap) alone can
# exceed the full-run budget on a bad path. Record per-phase elapsed time
# so the claim is checkable on real hardware instead of asserted.
#
# TIMING_LINES accumulates "phase|seconds" rows; emit_json turns them into
# the JSON `timings` object and --expert prints them as a closing section.
TIMING_LINES=""
RUN_STARTED_AT="$EPOCHREALTIME"

# Wall-clock since $1, as "<seconds to 2dp> <whole milliseconds>". One awk
# for both because the callers want both and a second fork per phase would
# be pure overhead: the log wants seconds, the progress stream wants ms.
_elapsed_pair() {
  awk -v a="$1" -v b="$EPOCHREALTIME" 'BEGIN{d=b-a; printf "%.2f %d", d, d*1000+0.5}'
}

# run_timed <phase-name> <command…> — run it, record wall-clock, preserve
# the command's exit status so callers see no behavioural difference.
#
# Also the first of the two places the --progress stream comes from.
# Instrumenting the wrapper rather than the checks covers every check at
# once, including the ones added after this was written, which is the
# failure it exists to prevent: a new check that nobody remembers to
# instrument shows up as a gap the UI renders as "didn't run".
run_timed() {
  local name="$1"; shift
  local t0 rc secs ms
  NETDIAG_PHASE_SKIP=""
  progress_phase_start "$name"
  t0="$EPOCHREALTIME"
  "$@"
  rc=$?
  read -r secs ms < <(_elapsed_pair "$t0")
  TIMING_LINES+="${name}|${secs}"$'\n'
  if [ -n "$NETDIAG_PHASE_SKIP" ]; then
    progress_phase_skip "$name" "$NETDIAG_PHASE_SKIP"
  else
    progress_phase_done "$name" "$rc" "$ms"
  fi
  NETDIAG_PHASE_SKIP=""
  return "$rc"
}

# Total wall-clock since the run began, as a decimal string.
run_elapsed_s() {
  awk -v a="$RUN_STARTED_AT" -v b="$EPOCHREALTIME" 'BEGIN{printf "%.2f", b-a}'
}

# ── Numeric guard ────────────────────────────────────────────────────────
# Succeeds iff the argument is a plain signed decimal number.
#
# Every metric in this script is scraped out of another tool's text output,
# and those formats drift between macOS releases. Without a guard, a parse
# that lands on the wrong field feeds a string into `[ -lt ]` ("integer
# expression expected" on stderr), into `$(( ))` (a syntax error), or into
# an awk comparison — where it silently degrades to a *string* compare and
# produces a confidently wrong diagnosis. Parsers should gate on this and
# blank the variable instead, so the section reports "unknown" rather than
# a fabricated number.
is_numeric() {
  [[ "${1:-}" =~ ^[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)$ ]]
}

# Parse the common macOS ping summary once for every caller. The output is
# loss percentage, average RTT, and standard deviation separated by pipes;
# each field is intentionally empty when that part of the summary is absent.
# An absent summary means "not measured", not 100% loss.
ping_parse_summary() {
  local out="${1:-}" loss="" avg="" jitter=""
  if [[ "$out" =~ ([0-9]+(\.[0-9]+)?)%[[:space:]]+packet[[:space:]]+loss ]]; then
    loss="${BASH_REMATCH[1]}"
  fi
  if [[ "$out" =~ (round-trip|rtt)[^=]*=[[:space:]]*([0-9.]+)/([0-9.]+)/([0-9.]+)/([0-9.]+) ]]; then
    avg="${BASH_REMATCH[3]}"
    jitter="${BASH_REMATCH[5]}"
  fi
  printf '%s|%s|%s' "$loss" "$avg" "$jitter"
}

# Extracts max RTT from ping summary: round-trip min/avg/max/stddev = ...
ping_parse_max() {
  local out="${1:-}"
  if [[ "$out" =~ (round-trip|rtt)[^=]*=[[:space:]]*([0-9.]+)/([0-9.]+)/([0-9.]+)/([0-9.]+) ]]; then
    printf '%s' "${BASH_REMATCH[4]}"
  fi
}

# ── Bufferbloat grading ──────────────────────────────────────────────────
# Waveform/DSLReports thresholds, held in lib/thresholds.sh alongside every
# other cutoff a diagnosis rule fires on: A < +5ms, B < +30ms, C < +60ms,
# D < +200ms, F ≥ +200ms. B1/B2 warn at C and go critical at D or F.
grade_bufferbloat() {
  awk -v d="$1" -v a="$THRESH_BUFFERBLOAT_A_MS" -v b="$THRESH_BUFFERBLOAT_B_MS" \
      -v c="$THRESH_BUFFERBLOAT_C_MS" -v e="$THRESH_BUFFERBLOAT_D_MS" 'BEGIN{
    if (d+0 < a) { print "A"; exit }
    if (d+0 < b) { print "B"; exit }
    if (d+0 < c) { print "C"; exit }
    if (d+0 < e) { print "D"; exit }
    print "F";
  }'
}

# ── Timeout wrapper ──────────────────────────────────────────────────────
# Run a command with a wall-clock timeout. Returns the command's exit code,
# or 124 if killed by timeout (matches GNU timeout(1)). stdout/stderr pass
# through, so $(with_timeout 3 dig +short ...) works as a drop-in.
#
# Subtlety: the killer subshell's stdout/stderr are forced to /dev/null
# so its orphaned `sleep` child can't pin open the command-substitution
# pipe — otherwise $() would block for the full timeout duration even
# after the wrapped command completed.
#
# Second subtlety: `wait` can return >128 for two different reasons. The
# ordinary one is the killer's TERM landing on the command (timeout —
# report 124). The other is a trapped signal (INT/TERM under --monitor)
# interrupting the wait while the command is still running. In that case
# the command must be reaped before returning, or a probe outlives the
# cycle that spawned it and keeps sampling a link this tool promised was
# quiet. Either way anything above 128 reports as 124: the caller only
# needs "it did not finish in its budget".
#
# Known limit: TERM goes to the direct child only. A wrapper that doesn't
# relay signals can leave grandchildren alive; every probe this repo wraps
# is a single self-bounded binary, so no process-group kill is attempted
# (the subshell shares the script's process group — killing it would take
# netdiag down with it).
with_timeout() {
  local secs="$1"; shift
  ( "$@" ) &
  local cmd_pid=$!
  # Wait on the child sleep inside a TERM trap so killing killer_pid also
  # kills sleep instead of reparenting an orphaned sleep to PID 1.
  (
    sp=""
    trap 'kill "$sp" 2>/dev/null; exit 0' TERM
    sleep "$secs" & sp=$!; wait "$sp"
    kill -TERM "$cmd_pid" 2>/dev/null
  ) >/dev/null 2>&1 &
  local killer_pid=$!
  wait "$cmd_pid" 2>/dev/null
  local rc=$?
  if [ "$rc" -gt 128 ]; then
    # The wait ended without the command ending it: reap the command and
    # the pending killer before reporting the timeout.
    kill -TERM "$cmd_pid" 2>/dev/null
    wait "$cmd_pid" 2>/dev/null
    kill -TERM "$killer_pid" 2>/dev/null
    wait "$killer_pid" 2>/dev/null
    return 124
  fi
  kill -TERM "$killer_pid" 2>/dev/null
  wait "$killer_pid" 2>/dev/null
  return "$rc"
}

# Run a ping that cannot be given -W and print its output, ending it with
# SIGINT after SECS so it prints its statistics line. ping6 on macOS is the
# case: its -W is a boolean, and it otherwise waits ~10 s after the last
# packet, which any with_timeout (SIGTERM, no summary) loses. Usage:
#   ping_sigint_bound SECS ping6 -c 5 -i 0.2 ADDR
# SECS should be (packets x interval) + the longest reply wait to count.
# SIGTERM follows 2 s later if SIGINT was somehow ignored.
ping_sigint_bound() {
  local secs="$1" dir saved_dir="${NETDIAG_TMP_DIR:-}"
  shift
  # The output file lives in a registered scratch directory, so an abort
  # (Ctrl-C, SIGHUP) that reaches a shell holding the registry still has it
  # removed by the EXIT trap. NETDIAG_TMP_DIR is every caller's "the dir I
  # just made" handoff, so leave it as it was found.
  netdiag_mktemp_dir hopwatch-ping || return 1
  dir="$NETDIAG_TMP_DIR"
  NETDIAG_TMP_DIR="$saved_dir"
  # The work runs in a subshell of its own because this is normally called
  # inside `$( … )`, whose shell the registry never reaches: the subshell
  # carries its own trap, so a signal that ends it also ends the ping, the
  # killer and the scratch dir instead of leaving them behind.
  (
    local pid="" killer=""
    # shellcheck disable=SC2317,SC2329  # reached via the trap below
    _ping_bound_cleanup() {
      # Each step is allowed to fail (the group signal that got us here has
      # usually killed them already) without stopping the ones after it,
      # including under a caller's `set -e`.
      if [ -n "$killer" ]; then kill "$killer" 2>/dev/null || true; fi
      if [ -n "$pid" ]; then kill -TERM "$pid" 2>/dev/null || true; fi
      rm -rf "$dir"
    }
    trap _ping_bound_cleanup EXIT
    trap 'exit 130' INT TERM HUP
    # A background job in a non-interactive shell starts with SIGINT ignored
    # (and a shell script cannot re-enable it). ping and ping6 install their
    # own SIGINT handler, which overrides the inherited ignore, so the signal
    # still lands; the `trap - INT` only covers a launcher that set a trap.
    ( trap - INT; exec "$@" ) >"$dir/out" 2>/dev/null &
    pid=$!
    # The killer waits on its own `sleep` so that ending the killer (TERM)
    # also ends the sleep: killing a subshell that is mid-`sleep $secs`
    # left that sleep running, orphaned, for up to $secs more seconds.
    (
      sp=""
      trap 'kill "$sp" 2>/dev/null; exit 0' TERM
      sleep "$secs" & sp=$!; wait "$sp"
      kill -INT "$pid" 2>/dev/null
      sleep 2 & sp=$!; wait "$sp"
      kill -TERM "$pid" 2>/dev/null
    ) >/dev/null 2>&1 &
    killer=$!
    wait "$pid" 2>/dev/null
    kill "$killer" 2>/dev/null
    wait "$killer" 2>/dev/null
    killer=""; pid=""
    cat "$dir/out"
  )
  rm -rf "$dir"
  netdiag_tmp_forget "$dir"
  return 0
}

# ── Opt-in privileged fallback ───────────────────────────────────────────
# Monitoring and scans are sudo-free: every check has an unprivileged path
# and that is the only one used by default. `sudo` is a last resort that a
# user must ask for, with HOPWATCH_ALLOW_SUDO=1 (or `--allow-sudo`), and even
# then it is reached only after the unprivileged path produced nothing.
#
# `sudo -n` never prompts, which is the reason it used to be called freely:
# "it can't hurt". It can — it quietly runs a privileged command whenever
# sudo credentials happen to be cached or NOPASSWD is configured, on every
# monitor cycle, for a user who never asked for that.
#
# Returns 0 only when the user opted in AND sudo would run without a
# prompt (or we already are root). Never asks for a password.
hopwatch_sudo_allowed() {
  [ "${HOPWATCH_ALLOW_SUDO:-0}" = "1" ] || return 1
  # sudo has to exist even for root: the caller goes on to run `sudo -n …`,
  # which fails with "command not found" where sudo is not installed, so a
  # root session answering yes here sent every gated caller down a path
  # that could not work.
  command -v sudo >/dev/null 2>&1 || return 1
  [ "$(id -u)" -eq 0 ] && return 0
  sudo -n true 2>/dev/null
}

# ── Temp-dir registry ────────────────────────────────────────────────────
# The orchestrator owns the parallel scratch directory. On an abort
# (Ctrl-C, SIGHUP, or a killed parallel check) collect_parallel never gets
# to its normal cleanup, so register that directory for bin/netdiag's EXIT
# trap. A directory created inside a parallel child cannot update the
# parent's shell variables; those modules still clean up on their success
# path, while this registry covers the long-lived parent-owned directory.
_NETDIAG_TMP_DIRS=""
NETDIAG_TMP_DIR=""
netdiag_mktemp_dir() {
  local d
  d="$(mktemp -d "${TMPDIR:-/tmp}/${1:-netdiag}.XXXXXX")" || return 1
  NETDIAG_TMP_DIR="$d"
  _NETDIAG_TMP_DIRS+="$d"$'\n'
}
netdiag_tmp_forget() {
  local target="$1" d kept=""
  while IFS= read -r d; do
    [ -n "$d" ] && [ "$d" != "$target" ] && kept+="$d"$'\n'
  done <<<"$_NETDIAG_TMP_DIRS"
  _NETDIAG_TMP_DIRS="$kept"
  [ "$NETDIAG_TMP_DIR" = "$target" ] && NETDIAG_TMP_DIR=""
}
_netdiag_tmp_cleanup() {
  local d
  # shellcheck disable=SC2034
  while IFS= read -r d; do
    [ -n "$d" ] && [ -d "$d" ] && rm -rf "$d"
  done <<<"$_NETDIAG_TMP_DIRS"
  _NETDIAG_TMP_DIRS=""
}

# ── Parallel-launch helpers ──────────────────────────────────────────────
# Fan out: each parallel check runs as a subshell, with its stdout buffered
# to a per-check file and any variables it wants to persist appended to a
# per-check vars file. Fan in: collect_parallel iterates in launch order,
# printing the stdout buffer to terminal+LOG and sourcing the vars file.
#
# Inside a parallel-launched function, callers MUST:
#   - use say/hdr/ok/warn/info as usual (they're overridden to buffer-only)
#   - call setvar NAME "value" to persist a variable across the boundary
PAR_NAMES=()
PAR_PIDS=()
PAR_TMP=""
launch_parallel() {
  local name="$1" fn="$2"
  if [ -z "$PAR_TMP" ]; then
    netdiag_mktemp_dir netdiag-par || return 1
    PAR_TMP="$NETDIAG_TMP_DIR"
  fi
  PAR_NAMES+=("$name")
  # The subshell below intentionally redefines say/hdr/etc. The launched
  # function $fn invokes them via name resolution at call time, so SC2329
  # ("function never invoked") and SC2317 ("command unreachable") are both
  # false positives — shellcheck can't see the indirect "$fn" dispatch.
  # SC2030 / SC2031 on NETDIAG_PAR_OUT/PAR_VARS are by design: they're
  # scoped to the subshell on purpose so each check writes its own files.
  progress_phase_start "$name"
  # shellcheck disable=SC2030
  (
    NETDIAG_PAR_OUT="$PAR_TMP/$name.out"
    NETDIAG_PAR_VARS="$PAR_TMP/$name.vars"
    : >"$NETDIAG_PAR_OUT"
    : >"$NETDIAG_PAR_VARS"
    exec 1>"$NETDIAG_PAR_OUT" 2>&1
    # The parent registry contains PAR_TMP itself. Give this child a fresh
    # registry so its module scratch dirs can be removed on SIGTERM/abort
    # without deleting the files collect_parallel still needs to read.
    _NETDIAG_TMP_DIRS=""
    NETDIAG_TMP_DIR=""
    trap _netdiag_tmp_cleanup EXIT
    # fd 3 is deliberately NOT part of the redirect above, which is the
    # whole reason the progress stream is on it: this check's result is
    # announced the moment it lands, not when collect_parallel gets round
    # to replaying its buffer.
    NETDIAG_PHASE_SKIP=""
    # shellcheck disable=SC2329,SC2317
    say()  { printf '%s\n' "$*"; }
    # shellcheck disable=SC2329,SC2317
    hdr()  { say ""; say "${C_BOLD}${C_BLU}── $* ──${C_RESET}"; }
    # shellcheck disable=SC2329,SC2317
    ok()   { say "  ${C_GRN}✓${C_RESET} $*"; }
    # shellcheck disable=SC2329,SC2317
    warn() { say "  ${C_YEL}⚠${C_RESET} $*"; }
    # shellcheck disable=SC2329,SC2317
    bad()  { say "  ${C_RED}✗${C_RESET} $*"; }
    # shellcheck disable=SC2329,SC2317
    info() { say "  ${C_DIM}·${C_RESET} $*"; }
    # shellcheck disable=SC2329,SC2317
    log_pipe() { cat; }
    _par_t0="$EPOCHREALTIME"
    "$fn"
    _par_rc=$?
    # Seconds are discarded here. TIMING_LINES lives in the orchestrator
    # and this is a subshell, so a row appended here would vanish; the
    # parallel_batch phase already accounts for this check's wall-clock.
    read -r _ _par_ms < <(_elapsed_pair "$_par_t0")
    if [ -n "$NETDIAG_PHASE_SKIP" ]; then
      progress_phase_skip "$name" "$NETDIAG_PHASE_SKIP"
    else
      progress_phase_done "$name" "$_par_rc" "$_par_ms"
    fi
  ) &
  PAR_PIDS+=("$!")
}

# Persist a variable across the parallel boundary. Appends `NAME=quoted-VALUE`
# to the vars file; the orchestrator sources it on collect. Also sets the
# variable in the current subshell so downstream code in the same function
# can read it. When called outside a parallel-launched subshell
# ($NETDIAG_PAR_VARS unset), the file write is skipped and only the local
# assignment runs — modules can call setvar unconditionally regardless of
# whether they're invoked sync or parallel.
setvar() {
  local name="$1" val="$2"
  # NETDIAG_PAR_VARS is set inside the launch_parallel subshell (SC2031
  # is the same false positive as in launch_parallel above).
  # shellcheck disable=SC2031
  if [ -n "${NETDIAG_PAR_VARS:-}" ]; then
    # shellcheck disable=SC2031
    printf '%s=%q\n' "$name" "$val" >>"$NETDIAG_PAR_VARS"
  fi
  printf -v "$name" '%s' "$val"
}

# Wait for all background launches, then in launch order: replay each
# section's stdout buffer to terminal+LOG and source its vars file. The
# stdout replay uses _should_print_stdout so section bodies stay hidden
# in default-compact mode while expert mode shows everything.
collect_parallel() {
  # Wait only on the section PIDs, not on every background job — the
  # progress spinner is a separate child process that runs concurrently
  # and would otherwise pin `wait` indefinitely.
  local pid
  for pid in "${PAR_PIDS[@]}"; do
    wait "$pid" 2>/dev/null || true
  done
  PAR_PIDS=()
  local name out vars
  for name in "${PAR_NAMES[@]}"; do
    out="$PAR_TMP/$name.out"
    vars="$PAR_TMP/$name.vars"
    if [ -s "$out" ]; then
      if _should_print_stdout; then
        if [ "${REDACT:-0}" -eq 1 ]; then
          while IFS= read -r line || [ -n "$line" ]; do
            printf '%s\n' "$(_redact_line "$line")"
          done < "$out"
        else
          cat "$out"
        fi
      fi
      sed $'s/\033\\[[0-9;]*m//g' "$out" >> "$LOG" 2>/dev/null || true
    fi
    if [ -s "$vars" ]; then
      # shellcheck disable=SC1090
      . "$vars"
    fi
  done
  PAR_NAMES=()
  if [ -n "$PAR_TMP" ] && [ -d "$PAR_TMP" ]; then
    rm -rf "$PAR_TMP"
    netdiag_tmp_forget "$PAR_TMP"
    PAR_TMP=""
  fi
}
