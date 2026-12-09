# shellcheck shell=bash
# lib/monitor.sh — `netdiag --monitor`: a long-lived process that emits one
# compact JSON object per line on stdout, flushed per sample.
#
# This is the machine-readable sibling of --watch. --watch re-runs --quick
# on an interval and prints prose for a human watching a terminal;
# --monitor never prints prose, never writes a log, never touches
# baseline.jsonl, and emits a deliberately *smaller* shape than a full run
# (documented in docs/JSON-SCHEMA.md). The menu-bar app consumes it; a
# person would not enjoy reading it.
#
# Reads:  MONITOR_* interval flags set by bin/netdiag's argparse
# Entry:  monitor_run (loops until SIGINT/SIGTERM or stdout closes)
# Shell:  bash 5+ only (BASH_REMATCH, `+=`, EPOCHSECONDS). bin/hopwatch
#         re-execs under Homebrew bash when launched by an older one; this
#         file is not zsh-compatible and is not sourced from zsh.
#
# ── Three cadence tiers ────────────────────────────────────────────────
# Probing everything on the fastest interval would be both rude to the
# network and pointless: a public-IP lookup answers a question that
# changes hourly, a gateway ping one that changes second to second.
#
#   fast   gateway ping, VPN state, link/SSID     10 s (5 s when degraded)
#   medium DNS resolve, TCP/443, RSSI/SNR         60 s
#   slow   public IP, ISP, ASN, country, portal   300 s + on network change
#
# The slow tier is the only one making an external call, so it is the only
# one where rate-limit politeness is at stake — hence 300 s, and hence the
# network-change trigger, because a changed public IP is the one thing
# worth knowing immediately after joining somewhere new.
#
# ── The monitor computes rules, not verdicts ───────────────────────────
# Each sample carries status.rules: the IDs from docs/DIAGNOSIS-RULES.md
# that *would* fire on this sample, evaluated here in bash against
# lib/thresholds.sh — the same constants lib/diagnosis.sh reads. The GUI
# renders that list and never re-derives a threshold. If the two ever
# disagree about what "lossy" means, the app contradicts the report it
# links to and the user has no way to tell which lied.
#
# ── Power is the GUI's problem, but pausing is ours ────────────────────
# The monitor stays dumb about sleep and battery: NSWorkspace delivers
# those events to the app for free, where bash would have to poll pmset.
# The app decides *when* to pause; this file implements *how*.
#
#   SIGUSR1  pause  — stop probing, keep the process alive
#   SIGUSR2  resume
#   SIGTERM / SIGINT  exit cleanly
#
# Pausing is a signal handler here rather than SIGSTOP from the caller,
# and that is not a stylistic choice — SIGSTOP is actively unsafe for this
# process. POSIX says that when a process group becomes newly orphaned and
# any member of it is stopped, the kernel delivers SIGHUP followed by
# SIGCONT to the whole group. A SIGSTOPped monitor still has children (the
# two-second gateway ping, the with_timeout killer subshells); the instant
# one of them exits, the group orphans, the SIGHUP lands, and the monitor
# dies. Measured: it survived about 2.1 s of every SIGSTOP under a GUI
# parent, exactly the length of one ping probe. It never happened under a
# shell, because a controlling terminal keeps the group non-orphaned —
# which is precisely why the bug would have shipped.
#
# Handling it in-process also makes the pause testable, and lets a paused
# monitor say so rather than going mysteriously silent.
#
# The one thing it manages by itself is a dead link: with no default route
# there is nothing to probe, so it stops probing and emits a minimal N1
# sample at the fast cadence. It deliberately does *not* exit — a stream
# that dies at the instant WiFi drops cannot report that WiFi dropped,
# which is the single event the app exists to announce.
#
# ── It exits when whoever started it goes away ─────────────────────────
# A stream exists for a consumer. If the consumer is gone there is nobody
# to stream to, and a network probe running forever with no reader is the
# single most likely reason an always-on tool gets uninstalled.
#
# The obvious mechanism — writing to a closed pipe and taking the EPIPE —
# is not sufficient on its own. Measured: SIGKILL the GUI and the monitor
# was still probing 30 s later, because a pipe fd survives in ways this
# process cannot audit. So the parent is checked explicitly each cycle.
#
# `kill -0` rather than re-reading $PPID: bash captures PPID once at
# startup and never updates it, so after re-parenting to launchd it still
# reports the pid of a process that no longer exists. `kill -0` is a
# builtin, costs nothing, and flips the moment the parent is reaped.

# The WiFi scrapes are shared with the scanner; one parser per upstream
# format means a macOS release that moves a label is fixed once.
# shellcheck source=lib/wifi_common.sh
. "$(dirname "${BASH_SOURCE[0]}")/wifi_common.sh"

# ── Sample state ─────────────────────────────────────────────────────────
# All MON_* — a distinct namespace from the scanner's globals so that
# sourcing both (as bin/netdiag does) can't have one silently read the
# other's value.
MON_SEQ=0
MON_INTERFACE=""
MON_IFACE_TYPE=""
MON_LINK_UP=0
MON_GATEWAY=""
MON_GW_MAC=""
# What the network id is built from: this cycle's gateway MAC, SSID and
# interface type when it read them, otherwise those of the last cycle that
# read a MAC on this same network. Kept apart from MON_GW_MAC / MON_SSID /
# MON_IFACE_TYPE, which report what this cycle's probes actually returned.
MON_ID_GW_MAC=""
MON_ID_SSID=""
MON_ID_IFACE_TYPE=""
# What the last successful ARP lookup learned, and where and when, for
# _mon_hold_gw_mac. KNOWN_AT is wall-clock seconds, so a Mac that slept
# ages it by the sleep.
MON_KNOWN_GW_MAC=""
MON_KNOWN_GW=""
MON_KNOWN_IFACE=""
MON_KNOWN_SSID=""
MON_KNOWN_IFACE_TYPE=""
MON_KNOWN_AT=0
MON_SSID=""
MON_BSSID=""
MON_LOCAL_IP=""
MON_NETWORK_ID=""
MON_NETWORK_LABEL=""
MON_NETWORK_GROUP=""
MON_VPN_ACTIVE=0
MON_VPN_TYPE=""
MON_VPN_NAME=""
MON_GW_LOSS=""
MON_GW_LAST_LOSS=""
MON_INET_LOSS=""
MON_INET_LAST_LOSS=""
MON_INET_LOSS_ALT=""
MON_INET_LAST_LOSS_ALT=""
MON_GW_RTT=""
# Read by _mon_emit even on a cycle that never probed (the "paused" sample
# the loop announces before its first probe), and bin/hopwatch runs under
# `set -u`: an unset one aborted the monitor with "unbound variable".
MON_INET_RTT=""
MON_GW_JITTER=""
MON_INET_JITTER=""
# How many consecutive cycles the warn-band loss condition has held for
# each leg — gateway and internet — used to confirm G3/L2 before either
# fires (see THRESH_MON_LOSS_CONFIRM_CYCLES in lib/thresholds.sh). Declared
# here, not just assigned inside _mon_rules, because bin/netdiag runs under
# `set -u` and the very first cycle reads them before ever writing them.
MON_GW_LOSS_STREAK=0
MON_INET_LOSS_STREAK=0
# CONN-1 / D1 confirmation (THRESH_MON_CONN_CONFIRM_CYCLES). Unlike the loss
# streaks these count *medium-tier* samples — DNS and TCP are only probed
# there — so they advance only on a cycle that took one (MON_MEDIUM_FRESH),
# and hold their value across the fast cycles between. Declared here for the
# same `set -u` reason as the loss streaks.
#   MON_CONN_STREAK   consecutive samples in which any new-connection probe
#                     (the DNS lookup or a TCP/443 connect) failed
#   MON_CONN_SAW_*    what failed somewhere in that streak: a lookup, a
#                     connect, or two resolvers on the same sample
#   MON_CONN_CLEAN    consecutive samples in which nothing failed
#   MON_CONN_ACTIVE   CONN-1 is confirmed; held until MON_CONN_CLEAN confirms
#                     recovery, so an intermittent fault does not flash
#   MON_DNS_STREAK    consecutive samples in which the lookup alone failed
#   MON_CONN_PENDING  a failure is waiting for its confirmation; the main
#                     loop re-probes at the fast cadence instead of waiting
#                     out the 60 s medium tier
MON_CONN_STREAK=0
MON_CONN_SAW_DNS=0
MON_CONN_SAW_TCP=0
MON_CONN_SAW_PAIR=0
MON_CONN_CLEAN=0
MON_CONN_ACTIVE=0
MON_DNS_STREAK=0
MON_CONN_PENDING=0
MON_MEDIUM_FRESH=1
# HOG-1 (THRESH_MON_HOG_CONFIRM_CYCLES, THRESH_MON_HOG_RECHECK_S). Unlike the
# CONN-1 streaks these count fast-tier cycles, because latency is measured
# there, and the capture they gate costs ~7 s.
#   MON_HOG_STREAK        consecutive cycles with latency degraded, ping clean
#   MON_HOG_CLEAN         consecutive cycles without
#   MON_HOG_ACTIVE        a capture found one app using up the connection;
#                         withdrawn by a capture that does not, or by
#                         MON_HOG_CLEAN reaching the confirmation count
#   MON_HOG_LAST_CAPTURE  EPOCHSECONDS of the last capture, so a gate that
#                         stays open costs one capture per recheck interval
MON_HOG_STREAK=0
MON_HOG_CLEAN=0
MON_HOG_ACTIVE=0
MON_HOG_LAST_CAPTURE=0
MON_HOG_REFRESHED=0
MON_HOG_OBSERVED_AT=""
MON_HOG_APP_NAME="" MON_HOG_APP_BUNDLE="" MON_HOG_PROC=""
MON_HOG_DIR="" MON_HOG_RATE="" MON_HOG_DOM_PCT=""
MON_HOG_GW_RTT="" MON_HOG_GW_JITTER="" MON_HOG_INET_JITTER=""
# Rolling loss windows, one per leg: newest-last "sent:lost" pairs, one per
# completed probe, trimmed to MONITOR_LOSS_WINDOW_PROBES entries. Plain
# space-separated scalars rather than arrays: they are trimmed and summed in
# one awk pass, and a string survives being handed between functions and
# tests without array-copy ceremony. (This file is bash-only — it uses
# BASH_REMATCH, `+=` and EPOCHSECONDS — and is not zsh-compatible, whatever
# the plain scalars might suggest.) The reported MON_GW_LOSS / MON_INET_LOSS are computed over
# the whole window, which is what makes the percentage a property of the
# link rather than of one burst; see _mon_loss_summarize.
MON_GW_HIST=""
MON_INET_HIST=""
MON_INET_HIST_ALT=""
MON_INET_LOSS_ALT=""
MON_WIFI_RSSI=""
MON_WIFI_NOISE=""
MON_WIFI_SNR=""
MON_WIFI_CHAN=""
MON_WIFI_TX_RATE=""
MON_DNS_OK=""
# The same question put to a second, unrelated resolver, asked only after the
# first went unanswered (rule CONN-1). "" = not asked.
MON_DNS_ALT_OK=""
MON_DNS_RESOLVER=""
MON_DNS_MS=""
# Whether macOS's own lookup service (mDNSResponder) failed to resolve a name
# that MON_DNS_RESOLVER just answered via direct dig (rule D7). "" = not checked.
MON_DNS_SYS_FAIL=""
# Whether this Mac could send a DNS question at all (rule SOCK-1). "" = the
# probe has not run, 0 = it ran and a UDP socket was available, 1 = the
# kernel refused one. The evidence alongside is captured only on a fault,
# because that is when a reboot is about to erase it.
MON_DNS_LOCAL_FAIL=""
MON_DNS_LOCAL_BIND=""
MON_DNS_UDP_SOCKETS=""
MON_DNS_UDP_HOLDERS=""
MON_DNS_UDP_TOP_SHARE_PCT=""
MON_DNS_TCP_DNS_OK=""
MON_TCP_OK=""
MON_TCP_LINES=""
# A small HTTPS reachability probe runs with the fast tier. It answers the
# question users actually care about — whether ordinary internet traffic can
# leave the Mac — rather than treating Wi-Fi association or ICMP replies as
# proof that websites will load.
MON_WEB_OK=""
MON_PUB_IP=""
MON_PUB_ISP=""
MON_PUB_ASN=""
MON_PUB_CC=""
MON_PUB_CC_ISO=""
MON_PUB_CITY=""
MON_PUBLIC_OK=""
MON_CAPTIVE=""
MON_CAPTIVE_URL=""
MON_RULES=""
MON_CLEARABLE_RULES=""
MON_BROWSER_CHECKED=0
MON_SEVERITY="ok"
# `ok` severity means no diagnosis rule fired. It does not mean the probes
# succeeded; keep measurement availability separate so the GUI can avoid a
# green "all good" card when the link could not be tested.
MON_MEASUREMENT_STATE="unknown"
MON_ICMP_FILTERED=0
MON_DEGRADED=0
MON_REFRESHED=""
MON_STOP=0
MON_PAUSED=0
MON_REFRESH_REQUESTED=0
# The pid of the interruptible sleep in _mon_sleep, so a stop signal can end it.
MON_SLEEP_PID=""
MON_WAIT_RC=0
# The type ("wifi" / "wired") of the link as of the last cycle it was up, so a
# drop can be attributed to the right kind of link; see _mon_wired_drop.
MON_LAST_LINK_TYPE=""
# Set when _mon_emit failed and the loop stopped on it; see the end of
# monitor_run.
MON_EMIT_FAILED=0
MON_HW_PORTS=""
# launchd's pid. Named rather than written as a bare 1 so the orphan check
# below reads as the sentinel it is, and so tests/test_thresholds.bats's
# "no inline cutoff" guard stays a useful signal instead of something this
# file has to be excused from.
MON_INIT_PID=1

# Offline diagnosis and context tracking
MON_DOWN_SINCE=""
MON_DOWN_SINCE_EPOCH=0
MON_OFFLINE_REASON=""
MON_OFFLINE_PRECURSOR=""
MON_LAST_NETWORK=""
MON_LAST_GW_LOSS_TIME=0
MON_LAST_INET_LOSS_TIME=0
# When the Wi-Fi link was first seen associated-but-addressless in this
# stretch of observation (0 = it is not), for DH-3's grace period. Separate
# from MON_DOWN_SINCE_EPOCH, which counts from the moment the route went
# away and so would count time spent not joined at all as time spent
# waiting for an address.
MON_NOADDR_SINCE_EPOCH=0

# Automatic Wi-Fi reconnect (status.auto_reconnect). The monitor is the one
# long-running process, so it holds the counters and makes the decision; the
# app only checks its own setting. See _mon_auto_reconnect.
#   MON_AR_REASON    "" (nothing warranted now) or wifi-dropped, no-address,
#                    wedged-gateway — emitted only on the sample that warrants
#                    an attempt, not on every sample the condition holds
#   MON_AR_RULE      the rule behind it (WJ-1, DH-3, G2)
#   MON_AR_ATTEMPT / MON_AR_MAX   which attempt this is, of how many
MON_AR_REASON=""
MON_AR_RULE=""
MON_AR_ATTEMPT=0
MON_AR_MAX=0
MON_AR_WJ_SINCE=0
MON_AR_WJ_FIRED=0
MON_AR_RADIO_TOUCHED=0
MON_AR_DHCP_TRIES=0
MON_AR_DHCP_LAST=0
MON_AR_WEDGED_STREAK=0
MON_AR_WEDGED_FIRED=0

# What survives a restart of this process (status.carry). The app restarts the
# monitor on every network event, and a Wi-Fi drop is one, so the process that
# sees the outage is usually not the one that saw what led to it. Each sample
# publishes an opaque record of the state below; the app hands the latest one
# to the next process in HOPWATCH_MONITOR_CARRY (with the last-network name
# beside it in HOPWATCH_MONITOR_LAST_NETWORK, since the record holds no
# names), which parses it here and no one else does. _mon_carry_stage validates it into MON_CARRY_*; _mon_carry_apply
# decides, on the first cycle, whether it still describes this link.
MON_CARRY_VALID=0
MON_CARRY_NET=0 MON_CARRY_SSID=0
MON_CARRY_GW_LOSS=0 MON_CARRY_INET_LOSS=0
MON_CARRY_DOWN=0 MON_CARRY_PRECURSOR=0
MON_CARRY_WJ_SINCE=0 MON_CARRY_WJ_FIRED=0 MON_CARRY_TOUCHED=0 MON_CARRY_WEDGED=0
MON_CARRY_TRIES=0 MON_CARRY_DHCP_LAST=0 MON_CARRY_NOADDR=0
# The fingerprint, in the record, of the last-network name (MON_LAST_NETWORK),
# and the name the app handed back (HOPWATCH_MONITOR_LAST_NETWORK) which
# _mon_carry_apply adopts only if the two agree. The name is not part of the
# record: the record holds integers, the name is passed beside it.
MON_CARRY_LABEL=0
MON_CARRY_NAME=""
MON_CARRY_OUT=""
# Memo for _mon_cksum, one slot per thing hashed, so the sample loop forks
# cksum when an identity changes and not on every cycle.
MON_CK_NET_IN="" MON_CK_NET=0 MON_CK_SSID_IN="" MON_CK_SSID=0
MON_CK_LAST_IN="" MON_CK_LAST=0

# Previous-sample identity, for the schema-2 changes array. Snapshotted
# by _mon_snapshot_prev after every successful emit; MON_HAVE_PREV=0
# suppresses a spurious "everything changed" on the first sample.
MON_HAVE_PREV=0
MON_PREV_PUB_IP=""
MON_PREV_PUB_IPV4=""
MON_PREV_PUB_IPV6=""
MON_PREV_PUB_CC=""
MON_PREV_PUB_ISP=""
MON_PREV_VPN_ACTIVE=""
MON_PREV_VPN_NAME=""
MON_PREV_SSID=""
MON_PREV_BSSID=""
# The wall-clock second the previous cycle began, and the cadence it was
# scheduled at — the two inputs _mon_gap_seconds compares.
MON_PREV_CYCLE_TS=""
MON_PREV_CADENCE=""
MON_GAP_S=""
MON_PREV_INTERFACE=""
MON_PREV_RULES=""
# What the monitor was on, and what was firing there, when it moved to a
# different network this cycle; empty on every other cycle. See the network
# change in monitor_run: it is what lets the journal close the old network's
# episodes. MON_PREV_NETWORK_LABEL is the label of the network as of the last
# emitted sample, kept because by the time a change is noticed the label
# variable already holds the new one.
MON_LEFT_NETWORK=""
MON_LEFT_LABEL=""
MON_LEFT_RULES=""
MON_PREV_NETWORK_LABEL=""

# ── Fast tier ────────────────────────────────────────────────────────────

# Offline reason classifier when there is no default route.
_mon_probe_offline() {
  MON_OFFLINE_REASON=""
  local wifi_dev=""
  if type wifi_primary_device >/dev/null 2>&1; then
    wifi_dev="$(wifi_primary_device "$MON_HW_PORTS")"
  fi
  [ -n "$wifi_dev" ] || wifi_dev="en0"
  local power_out if_out
  power_out="$(networksetup -getairportpower "$wifi_dev" 2>/dev/null || true)"
  if [[ "$power_out" =~ :[[:space:]]*Off ]]; then
    MON_OFFLINE_REASON="wifi-off"
    [ -n "$MON_ID_IFACE_TYPE" ] && MON_INTERFACE="$wifi_dev"
    return 0
  fi
  if_out="$(ifconfig "$wifi_dev" 2>/dev/null || true)"
  local is_active=0 ip=""
  if printf '%s\n' "$if_out" | grep -q 'status: active'; then
    is_active=1
  fi
  ip="$(printf '%s\n' "$if_out" | awk '/inet /{print $2; exit}')"
  if [ "$is_active" -eq 0 ]; then
    MON_OFFLINE_REASON="wifi-not-joined"
  elif [ -z "$ip" ]; then
    MON_OFFLINE_REASON="wifi-no-address"
  elif [[ "$ip" == 169.254.* ]]; then
    MON_OFFLINE_REASON="self-assigned"
  else
    MON_OFFLINE_REASON="no-route"
    # Joined, and holding a real lease, with no default route: this is N1c's
    # state. _mon_probe_link only reads an address through the default
    # route's interface, so with no route MON_LOCAL_IP was always empty here
    # and _mon_rules fell through to N1, "nothing joined", the false claim
    # N1c exists to avoid. The address read just above is the evidence.
    [ -n "$MON_LOCAL_IP" ] || MON_LOCAL_IP="$ip"
  fi
  if [ -n "$MON_ID_IFACE_TYPE" ]; then
    MON_INTERFACE="$wifi_dev"
  fi
}

# True when the link that was lost was a wired one. Wi-Fi-specific verdicts
# (WJ-1 "Wi-Fi dropped and has not rejoined", the automatic Wi-Fi reconnect)
# are about the radio, and _mon_probe_offline looks at the Wi-Fi device
# whatever was lost: an Ethernet-only Mac with the radio on and no network in
# range reads "wifi-not-joined" the moment its cable or switch goes. The type
# comes from the held identity, and failing that from the last cycle the link
# was up; unknown stays unknown and leaves the Wi-Fi path as it was, since
# "wired" is a claim about a port that was actually looked at.
_mon_wired_drop() {
  local kind="${MON_ID_IFACE_TYPE:-$MON_LAST_LINK_TYPE}"
  [ "$kind" = "wired" ]
}

# One `route -n get default` for both fields: it is a syscall to the
# routing table, but two of them per sample forever adds up and they can
# disagree if the route changes between the calls.
_mon_probe_link() {
  local route_out
  route_out="$(route -n get default 2>/dev/null || true)"
  MON_INTERFACE="$(printf '%s\n' "$route_out" | awk '/interface:/{print $2; exit}')"
  MON_GATEWAY="$(printf '%s\n' "$route_out"  | awk '/gateway:/{print $2; exit}')"
  if [ -n "$MON_INTERFACE" ] && [ -n "$MON_GATEWAY" ]; then
    MON_LINK_UP=1
  else
    MON_LINK_UP=0
  fi
  MON_LOCAL_IP=""
  [ -n "$MON_INTERFACE" ] && MON_LOCAL_IP="$(ipconfig getifaddr "$MON_INTERFACE" 2>/dev/null || true)"

  # Hardware-port list is static for the life of the machine, so read it
  # once. networksetup is ~100 ms — affordable at startup, not every 10 s.
  if [ -z "$MON_HW_PORTS" ]; then
    MON_HW_PORTS="$(networksetup -listallhardwareports 2>/dev/null || true)"
  fi
  # No interface means no way to ask what kind it is. "wired" is a claim
  # about a port we looked at, not a default: with the route withdrawn it
  # read as "wired" and the app showed "Ethernet" for a dropped Wi-Fi link.
  # Left empty here; _mon_hold_gw_mac below may fill it from the held
  # identity, and otherwise it is emitted as null.
  MON_IFACE_TYPE=""
  MON_SSID=""; MON_BSSID=""
  if [ -n "$MON_INTERFACE" ]; then
    MON_IFACE_TYPE="wired"
    local hw_port ssid bssid
    hw_port="$(wifi_hw_port_for_device "$MON_INTERFACE" "$MON_HW_PORTS")"
    if wifi_port_is_wireless "$hw_port"; then
      MON_IFACE_TYPE="wifi"
      local summary
      summary="$(ipconfig getsummary "$MON_INTERFACE" 2>/dev/null || true)"
      {
        IFS="$WIFI_FS" read -r ssid bssid _
      } <<<"$(wifi_parse_ipconfig_summary "$summary")"
      MON_SSID="$ssid"
      MON_BSSID="$bssid"
      # Deliberately NOT falling back to NETDIAG_SSID_HINT the way
      # lib/wifi.sh does. The hint is captured once, by the calling app,
      # at spawn time — fresh for a scan that lasts seconds, stale for a
      # monitor that lives as long as the app does. Adopting it here would
      # label every future network with the name of the one the user
      # happened to be on when the monitor started, and that name feeds
      # netid_run below, so the *identity* would be wrong and not just the
      # caption. A generic label is the better failure.
    fi
  fi

  # Gateway MAC from the ARP cache — a local table read, no packets. This
  # is the strongest identity a network has and the thing "you're not on
  # the network you think you are" keys off.
  #
  # macOS with ifscoped routes (standard for Wi-Fi) reports entries in `arp -an`
  # but `arp -n <ip>` returns "-- no entry". Check `arp -an` first, then fall back.
  MON_GW_MAC=""
  if [ -n "$MON_GATEWAY" ]; then
    MON_GW_MAC="$(arp -an 2>/dev/null \
      | awk -v gw="$MON_GATEWAY" '
          / at / && $4 != "(incomplete)" {
            ip = $2
            gsub(/[()]/, "", ip)
            if (ip == gw) { print $4; exit }
          }')"
    if [ -z "$MON_GW_MAC" ]; then
      MON_GW_MAC="$(arp -n "$MON_GATEWAY" 2>/dev/null \
        | awk '/ at /{ if ($4 != "(incomplete)") print $4; exit }')"
    fi
    if [ -z "$MON_GW_MAC" ] && [ -n "$MON_INTERFACE" ]; then
      local ipconfig_out
      ipconfig_out="$(ipconfig getsummary "$MON_INTERFACE" 2>/dev/null || true)"
      MON_GW_MAC="$(printf '%s\n' "$ipconfig_out" | awk '
        /SERVERID.*Addr/ { print $NF; exit }
        /source link-address option.*:/ { print $NF; exit }
      ')"
    fi
  fi
  _mon_hold_gw_mac "$EPOCHSECONDS"
  # What the network id was built from is also the best answer to "what kind
  # of link was this" when there is no interface to ask: the held type, or
  # empty (null in the sample) when none is held. Never invented.
  [ -n "$MON_INTERFACE" ] || MON_IFACE_TYPE="$MON_ID_IFACE_TYPE"
  _mon_identity
}

# Which gateway MAC the network id is built from: this cycle's, or — when the
# lookup came back empty — the one last read on the same network.
#
# The id is derived afresh every cycle, and the two things it is derived from
# go quiet exactly when a router is struggling: the default route is withdrawn
# while Wi-Fi re-associates (no gateway, so no ARP lookup, so no id at all),
# and the gateway's ARP entry is gone until the next reply repopulates it (so
# the id falls back to the bare gateway address). Measured on a real journal,
# those two accounted for 230 of its 235 id changes, 210 of them inside one
# monitor process. The journal and the app key every fault on the id, so each
# flip cut one fault in two. A lookup that fails is absence of evidence, not
# evidence of a different network.
#
# So the MAC is held, but only while nothing contradicts it:
#   - a MAC read this cycle replaces it outright;
#   - a different gateway address, interface, or visible SSID ends it for good
#     (an unreadable SSID is not a different one — macOS hides it without
#     Location Services, which is the usual case here);
#   - and it expires THRESH_MON_IDENTITY_HOLD_S after the last MAC read, which
#     is also what makes a Mac that slept and woke elsewhere start fresh.
# What this does not do is prove the network is the same. Two networks that
# both use 192.168.1.1, joined within the hold with the new router's ARP entry
# still empty, are the same network for as long as that takes the first reply
# to land — one fast cycle — and then the MAC read corrects it.
#
# $1 is the clock, an argument so tests need not wait out the hold.
_mon_hold_gw_mac() {
  local now="$1"
  MON_ID_GW_MAC="$MON_GW_MAC"
  MON_ID_SSID="$MON_SSID"
  MON_ID_IFACE_TYPE="$MON_IFACE_TYPE"
  if [ -n "$MON_GW_MAC" ]; then
    MON_KNOWN_GW_MAC="$MON_GW_MAC"
    MON_KNOWN_GW="$MON_GATEWAY"
    MON_KNOWN_IFACE="$MON_INTERFACE"
    MON_KNOWN_SSID="$MON_SSID"
    MON_KNOWN_IFACE_TYPE="$MON_IFACE_TYPE"
    MON_KNOWN_AT="$now"
    return 0
  fi
  [ -n "$MON_KNOWN_GW_MAC" ] || { MON_KNOWN_IFACE_TYPE=""; MON_KNOWN_SSID=""; return 0; }

  if [ $((now - MON_KNOWN_AT)) -gt "$THRESH_MON_IDENTITY_HOLD_S" ] \
    || { [ -n "$MON_GATEWAY" ]   && [ "$MON_GATEWAY"   != "$MON_KNOWN_GW" ]; } \
    || { [ -n "$MON_INTERFACE" ] && [ "$MON_INTERFACE" != "$MON_KNOWN_IFACE" ]; } \
    || { [ -n "$MON_SSID" ] && [ -n "$MON_KNOWN_SSID" ] \
         && [ "$MON_SSID" != "$MON_KNOWN_SSID" ]; }; then
    MON_KNOWN_GW_MAC=""
    return 0
  fi
  MON_ID_GW_MAC="$MON_KNOWN_GW_MAC"
  # The interface type and SSID are read through the same route, so they go
  # missing with it: a withdrawn route reads as "wired" (there is no
  # interface to ask), which would turn `wifi:mac=…` into `lan:mac=…`.
  # Hold the type whenever there is no interface to read it from; hold the
  # SSID whenever it comes back unreadable.
  [ -z "$MON_INTERFACE" ] && MON_ID_IFACE_TYPE="$MON_KNOWN_IFACE_TYPE"
  [ -z "$MON_SSID" ] && MON_ID_SSID="$MON_KNOWN_SSID"
  return 0
}

# Reuse lib/netid.sh rather than reimplementing precedence. Identity has to
# be byte-identical to what a scan records or the app cannot join a live
# sample to the history it charts.
_mon_identity() {
  # netid_run reads these four by name and writes the three below. They look
  # unused to shellcheck because the read happens in another file through
  # dynamic scope, which is exactly the point: the precedence logic stays
  # in one place.
  # shellcheck disable=SC2034
  local IS_WIFI=0 WIFI_SSID="$MON_ID_SSID" GW_MAC="$MON_ID_GW_MAC" GATEWAY="$MON_GATEWAY"
  local NETWORK_ID="" NETWORK_LABEL="" NETWORK_GROUP=""
  # shellcheck disable=SC2034
  [ "$MON_ID_IFACE_TYPE" = "wifi" ] && IS_WIFI=1
  netid_run
  MON_NETWORK_ID="$NETWORK_ID"
  MON_NETWORK_LABEL="$NETWORK_LABEL"
  # The history group key, not the raw record id — this is the id the
  # app joins against --history's networks with. See netid.sh.
  MON_NETWORK_GROUP="$NETWORK_GROUP"
}

_mon_probe_vpn() {
  # Reuse the scan's detector, including Tailscale. Dynamic locals keep the
  # shared function from mutating scanner globals in the monitor process.
  # shellcheck disable=SC2034
  local INTERFACE="$MON_INTERFACE" VPN_ACTIVE=0 VPN_TYPE="" VPN_NAME=""
  vpn_detect
  MON_VPN_ACTIVE="$VPN_ACTIVE"
  MON_VPN_TYPE="$VPN_TYPE"
  MON_VPN_NAME="$VPN_NAME"
}

# ── Rolling loss window ──────────────────────────────────────────────────
# A loss percentage is only as fine as its denominator: at 20 packets per
# probe one dropped packet reads 5%, at 10 it reads 10%, and either way the
# instrument swings on a single packet and back — movement of the probe,
# not of the network. So the reported figure is accumulated across probes:
# each leg keeps its last MONITOR_LOSS_WINDOW_PROBES results and reports
# lost×100÷sent over the whole window. At the defaults that is five
# 20-packet probes — a 100-packet denominator, 1% quantum — refreshed
# every fast cycle, so real loss ramps smoothly toward the thresholds and
# routine noise contributes a fraction of a percent that then decays out.
#
# Counts, not percentages, are what accumulate: averaging ratios weights a
# short run equally with a long one. The probes send fixed counts today,
# but the arithmetic stays honest if that ever changes.

# Fold one probe's "sent:lost" into a history string and summarise it:
# prints "<trimmed history>|<total sent>|<total lost>", keeping only the
# newest MONITOR_LOSS_WINDOW_PROBES entries. Pure: no globals read or
# written, so both legs share it and tests can drive it directly.
_mon_loss_summarize() {
  printf '%s' "$1" | awk -v k="$MONITOR_LOSS_WINDOW_PROBES" '
    { n = split($0, f, / /); start = n - k + 1; if (start < 1) start = 1;
      ts = ""; s = 0; l = 0;
      for (i = start; i <= n; i++) {
        split(f[i], p, /:/); s += p[1]; l += p[2];
        ts = (ts == "" ? "" : ts " ") f[i]
      }
      print ts "|" s "|" l }'
}

# Report a leg's windowed loss percentage from its totals. Kept separate
# so the rounding rule lives in exactly one place.
_mon_loss_pct() {
  awk -v s="$1" -v l="$2" \
      -v one="$MONITOR_LOSS_ONE_DROP_MIN_SENT" \
      -v two="$MONITOR_LOSS_TWO_DROP_MIN_SENT" 'BEGIN {
    if (s <= 0) exit
    # Suppress quantization spikes on warm-up samples when denominator is small
    # so routine 1-2 drop bursts do not falsely swing the percentage into warning bands.
    # Both floors live in lib/thresholds.sh (MONITOR_LOSS_ONE_DROP_MIN_SENT,
    # MONITOR_LOSS_TWO_DROP_MIN_SENT): they decide how much real loss the
    # monitor is allowed to hide, so they are judgement cutoffs like any other.
    if (l == 1 && s < one) { print "0"; exit }
    if (l == 2 && s < two) { print "0"; exit }
    printf "%.0f", l * 100 / s
  }'
}

# Compute the single-probe loss percentage from the newest "sent:lost" pair
# in a rolling history string. Prints nothing when the history is empty.
_mon_last_probe_loss_from_hist() {
  local hist="$1"
  [ -n "$hist" ] || return 0
  local latest="${hist##* }"
  local sent="${latest%%:*}"
  local lost="${latest##*:}"
  case "$sent" in ''|*[!0-9]*|0) return 0 ;; esac
  case "$lost" in ''|*[!0-9]*) return 0 ;; esac
  awk -v s="$sent" -v l="$lost" 'BEGIN { printf "%.0f", l * 100 / s }'
}

# Clear both windows: a dead link or a different network invalidates every
# reading in them. Stale packets from before the change would dilute a
# fresh problem; a window half full of the old network is measuring
# neither network.
_mon_loss_reset() {
  MON_GW_HIST=""
  MON_INET_HIST=""
  MON_INET_HIST_ALT=""
  MON_GW_LAST_LOSS=""
  MON_INET_LAST_LOSS=""
  MON_INET_LAST_LOSS_ALT=""
}

# Parse ping's -q summary into raw counts, fold it into a leg's history,
# and report the windowed percentage. Pure: takes the current history
# string, prints "<new history>|<loss pct>", and prints "|"" on a probe
# that produced no parseable summary — clearing the window rather than
# leaving it frozen, because "could not measure" must not read as
# "measured, clean", and a window reporting last cycle's answer forever is
# the stale-data bug this file has already been burned by once.
# Args: history string, ping output, expected sent count.
_mon_loss_fold() {
  local hist="$1" out="$2" expect="$3"
  local sent="" recv="" summary totals sent_t lost_t
  if [[ "$out" =~ ([0-9]+)[[:space:]]+packets?[[:space:]]+transmitted,[[:space:]]+([0-9]+)[[:space:]]+(packets?[[:space:]]+)?received ]]; then
    sent="${BASH_REMATCH[1]}"
    recv="${BASH_REMATCH[2]}"
  fi
  case "$sent" in ''|*[!0-9]*) sent="" ;; esac
  case "$recv" in ''|*[!0-9]*) recv="" ;; esac
  if [ -z "$sent" ] || [ -z "$recv" ] || [ "$recv" -gt "$sent" ] \
     || [ "$sent" -ne "$expect" ]; then
    printf '|'
    return 0
  fi
  summary="$(_mon_loss_summarize "${hist:+$hist }${sent}:$((sent - recv))")"
  totals="${summary#*|}"
  sent_t="${totals%%|*}"
  lost_t="${totals##*|}"
  printf '%s|%s' "${summary%%|*}" "$(_mon_loss_pct "$sent_t" "$lost_t")"
}

_mon_probe_gateway() {
  MON_GW_LOSS=""; MON_GW_LAST_LOSS=""; MON_GW_RTT=""; MON_GW_JITTER=""
  [ -n "$MON_GATEWAY" ] || return 0
  local out summary
  # -q: summary only. The scanner keeps the per-packet lines because it
  # logs them; nothing here reads them.
  #
  # MONITOR_PING_COUNT is 10, not the 3 or 5 a "quick liveness check"
  # suggests, and the reason is quantisation rather than accuracy. At 3
  # packets the only reportable losses are 0/33/67/100%, so one dropped
  # packet reads as 33% — comfortably past the 20% critical floor. At 5 it
  # reads as exactly 20%, which still trips it. Per-probe quantisation no
  # longer decides anything by itself — the reported figure accumulates
  # over the rolling window (_mon_loss_fold) — but a wider burst still
  # fills the window faster and costs little at 0.2 s spacing. Cost is 2 s
  # of a 10 s cycle, at one packet per second average.
  #
  # -W bounds the wait for the last reply; without it macOS ping sits ~10 s
  # past the final packet before printing statistics, and with_timeout 6
  # killed it first. The statistics line is the measurement, so losing it
  # meant a dead gateway reported "not measured" rather than 100% loss.
  # See PING_REPLY_WAIT_MS in lib/thresholds.sh.
  out="$(with_timeout 6 ping -q -c "$MONITOR_PING_COUNT" -i "$MONITOR_PING_INTERVAL" \
    -W "$PING_REPLY_WAIT_MS" "$MON_GATEWAY" 2>/dev/null || true)"
  summary="$(_mon_loss_fold "$MON_GW_HIST" "$out" "$MONITOR_PING_COUNT")"
  MON_GW_HIST="${summary%%|*}"
  MON_GW_LOSS="${summary#*|}"
  MON_GW_LAST_LOSS="$(_mon_last_probe_loss_from_hist "$MON_GW_HIST")"
  local _gw_parsed
  _gw_parsed="$(ping_parse_summary "$out")"
  MON_GW_RTT="$(printf '%s' "$_gw_parsed" | cut -d'|' -f2)"
  is_numeric "$MON_GW_RTT"  || MON_GW_RTT=""
  MON_GW_JITTER="$(printf '%s' "$_gw_parsed" | cut -d'|' -f3)"
  is_numeric "$MON_GW_JITTER" || MON_GW_JITTER=""
}

# ── Medium tier ──────────────────────────────────────────────────────────

_mon_probe_dns() {
  MON_DNS_OK=""; MON_DNS_ALT_OK=""; MON_DNS_RESOLVER=""; MON_DNS_MS=""
  MON_DNS_SYS_FAIL=""
  MON_DNS_LOCAL_FAIL=""; MON_DNS_LOCAL_BIND=""; MON_DNS_UDP_SOCKETS=""
  MON_DNS_UDP_HOLDERS=""; MON_DNS_UDP_TOP_SHARE_PCT=""; MON_DNS_TCP_DNS_OK=""
  [ "$MON_LINK_UP" -eq 1 ] || return 0
  MON_DNS_RESOLVER="$(scutil --dns 2>/dev/null \
    | awk '/nameserver\[0\]/{print $3; exit}')"
  [ -n "$MON_DNS_RESOLVER" ] || return 0
  local t0
  t0="$EPOCHREALTIME"
  # dns_probe (lib/common.sh) shares the scanner's reading of an empty dig:
  # only after one does it ask the kernel for a UDP socket, so a healthy
  # cycle pays nothing, and "this Mac could not send the question" is never
  # mistaken for "the resolver did not answer" (D1).
  dns_local_reset
  dns_probe "$MON_DNS_RESOLVER" cloudflare.com || true
  MON_DNS_MS="$(awk -v a="$t0" -v b="$EPOCHREALTIME" 'BEGIN{printf "%.0f", (b-a)*1000}')"
  if [ -n "$DNS_PROBE_ANSWER" ]; then MON_DNS_OK=1; else MON_DNS_OK=0; fi
  # When dig answered via the configured resolver, verify macOS's own lookup
  # service (mDNSResponder) resolves the same name (D7). A retry rules out a
  # momentary race right after a network transition.
  if [ "$MON_DNS_OK" = "1" ] && declare -f dns_sys_lookup >/dev/null 2>&1; then
    local _sys_rc=0
    dns_sys_lookup cloudflare.com || _sys_rc=$?
    if [ "$_sys_rc" -eq 0 ]; then
      MON_DNS_SYS_FAIL=0
    elif [ "$_sys_rc" -eq 1 ]; then
      sleep 0.2
      _sys_rc=0
      dns_sys_lookup cloudflare.com || _sys_rc=$?
      if [ "$_sys_rc" -eq 1 ]; then
        MON_DNS_SYS_FAIL=1
      elif [ "$_sys_rc" -eq 0 ]; then
        MON_DNS_SYS_FAIL=0
      fi
    fi
  fi
  # One lookup that went unanswered is one sample. Ask a second, unrelated
  # resolver before settling on what it means: both silent at once is the
  # path out of this Mac (CONN-1), one silent is that resolver (D1). Paid only
  # after a failure, and not at all when the failure was local (SOCK-1) —
  # there was no socket to ask with.
  if [ "$MON_DNS_OK" = "0" ] && [ "${DNS_LOCAL_FAIL:-0}" -ne 1 ]; then
    local _alt_resolver=1.1.1.1
    [ "$MON_DNS_RESOLVER" = "1.1.1.1" ] && _alt_resolver=8.8.8.8
    dns_probe "$_alt_resolver" cloudflare.com || true
    if [ -n "$DNS_PROBE_ANSWER" ]; then MON_DNS_ALT_OK=1; else MON_DNS_ALT_OK=0; fi
  fi
  MON_DNS_LOCAL_FAIL="$DNS_LOCAL_FAIL"
  MON_DNS_LOCAL_BIND="$DNS_LOCAL_BIND"
  MON_DNS_UDP_SOCKETS="$DNS_UDP_SOCKETS"
  MON_DNS_UDP_HOLDERS="$DNS_UDP_HOLDERS"
  MON_DNS_UDP_TOP_SHARE_PCT="$DNS_UDP_TOP_SHARE_PCT"
  MON_DNS_TCP_DNS_OK="$DNS_TCP_DNS_OK"
}

# Wait for one background probe, and keep waiting when a trapped signal ends
# the `wait` instead of the probe. bash returns from `wait` with a status
# above 128 the moment USR1/USR2/ALRM/INT/TERM arrives, with the child still
# running; taking that for the child's own status turned a refresh nudge
# mid-probe into a failed TCP check (with_timeout reports any >128 as a
# timeout) or into an empty ping file that wiped the loss window. The child
# is told apart from its status by whether it still exists: an interrupted
# wait leaves it running or an unreaped zombie, a finished one is reaped.
# A stop in progress abandons the wait, as the interrupted `wait` always did,
# so SIGTERM is not held up behind a probe. Sets MON_WAIT_RC.
_mon_wait_pid() {
  local pid="$1" rc
  MON_WAIT_RC=0
  while :; do
    # `|| rc=$?`, not a bare wait: a probe's non-zero exit is its answer, and
    # must not abort a caller that runs under errexit.
    rc=0
    wait "$pid" 2>/dev/null || rc=$?
    # 128 and below is an exit status. Above it is a signal, and only when
    # the probe is still there was it the wait that the signal ended.
    if [ "$rc" -le 128 ] || ! kill -0 "$pid" 2>/dev/null; then
      MON_WAIT_RC="$rc"
      return 0
    fi
    if [ "$MON_STOP" -ne 0 ]; then MON_WAIT_RC=124; return 0; fi
  done
}

_mon_probe_tcp() {
  MON_TCP_OK=""; MON_TCP_LINES=""
  [ "$MON_LINK_UP" -eq 1 ] || return 0
  # TCP-1 exists because hotel and corporate networks block ICMP wholesale.
  # Without a TCP probe alongside the ping, a monitor on such a network
  # reports 100% loss forever and every loss alert it can raise is a false
  # one. Two independent targets so a single unreachable host doesn't read
  # as "the internet is gone".
  local entry host port t0 ms any=0
  for entry in "1.1.1.1:443" "8.8.8.8:443"; do
    host="${entry%:*}"; port="${entry##*:}"
    t0="$EPOCHREALTIME"
    # In a background subshell, then _mon_wait_pid: with_timeout run directly
    # in this shell reports a trapped signal arriving mid-probe as a timeout.
    # `set +e` because the `if` this used to sit in is what kept errexit off
    # inside with_timeout, whose reaping `wait` of its own killer returns the
    # killer's SIGTERM status.
    ( set +e; with_timeout 4 nc -G 3 -z "$host" "$port" ) >/dev/null 2>&1 &
    _mon_wait_pid "$!"
    if [ "$MON_WAIT_RC" -eq 0 ]; then
      ms="$(awk -v a="$t0" -v b="$EPOCHREALTIME" 'BEGIN{printf "%.0f", (b-a)*1000}')"
      MON_TCP_LINES+="${host}|${port}|1|${ms}"$'\n'
      any=1
    else
      MON_TCP_LINES+="${host}|${port}|0|"$'\n'
    fi
  done
  MON_TCP_OK="$any"
}

_mon_probe_internet() {
  MON_INET_LOSS=""; MON_INET_LAST_LOSS=""; MON_INET_LOSS_ALT=""; MON_INET_LAST_LOSS_ALT=""; MON_INET_RTT=""; MON_INET_JITTER=""
  [ "$MON_LINK_UP" -eq 1 ] || return 0
  local out out_alt summary summary_alt tmp_dir target target_alt
  target="${INET_TARGET:-1.1.1.1}"
  target_alt="${INET_TARGET_ALT:-8.8.8.8}"
  # MONITOR_INET_PING_COUNT, not a token burst: at five packets one dropped
  # packet reads as exactly LOSS_CRIT_PCT, so a single routine drop at a
  # rate-limiting resolver fired L1 as an immediate critical — the red card
  # flashed for one cycle and cleared on the next. Twenty packets is the
  # scanner's own count; see lib/thresholds.sh. The reported figure is the
  # rolling window over the last MONITOR_LOSS_WINDOW_PROBES probes
  # (_mon_loss_fold), so the percentage's denominator is ~100 packets and
  # one drop moves it one point, not twenty. The two independent targets run
  # concurrently, matching internet_ping.sh's scanner path; L1 is allowed
  # only when both windows agree.
  netdiag_mktemp_dir monitor-inet || return 0
  tmp_dir="$NETDIAG_TMP_DIR"
  # -W for the same reason as the gateway probe above: 20 packets at 0.2 s
  # is 4 s of sending, and macOS ping's ~10 s tail wait put the statistics
  # line outside with_timeout 8 on exactly the dead paths it describes.
  with_timeout 8 ping -q -c "$MONITOR_INET_PING_COUNT" -i "$LOSS_PROBE_INTERVAL" \
    -W "$PING_REPLY_WAIT_MS" "$target" >"$tmp_dir/primary" 2>/dev/null &
  local pid_a=$!
  with_timeout 8 ping -q -c "$MONITOR_INET_PING_COUNT" -i "$LOSS_PROBE_INTERVAL" \
    -W "$PING_REPLY_WAIT_MS" "$target_alt" >"$tmp_dir/alternate" 2>/dev/null &
  local pid_b=$!
  _mon_wait_pid "$pid_a"
  _mon_wait_pid "$pid_b"
  out="$(cat "$tmp_dir/primary" 2>/dev/null || true)"
  out_alt="$(cat "$tmp_dir/alternate" 2>/dev/null || true)"
  rm -rf "$tmp_dir"
  netdiag_tmp_forget "$tmp_dir"
  summary="$(_mon_loss_fold "$MON_INET_HIST" "$out" "$MONITOR_INET_PING_COUNT")"
  MON_INET_HIST="${summary%%|*}"
  MON_INET_LOSS="${summary#*|}"
  MON_INET_LAST_LOSS="$(_mon_last_probe_loss_from_hist "$MON_INET_HIST")"
  summary_alt="$(_mon_loss_fold "$MON_INET_HIST_ALT" "$out_alt" "$MONITOR_INET_PING_COUNT")"
  MON_INET_HIST_ALT="${summary_alt%%|*}"
  MON_INET_LOSS_ALT="${summary_alt#*|}"
  MON_INET_LAST_LOSS_ALT="$(_mon_last_probe_loss_from_hist "$MON_INET_HIST_ALT")"
  local _inet_parsed
  _inet_parsed="$(ping_parse_summary "$out")"
  MON_INET_RTT="$(printf '%s' "$_inet_parsed" | cut -d'|' -f2)"
  is_numeric "$MON_INET_RTT"  || MON_INET_RTT=""
  MON_INET_JITTER="$(printf '%s' "$_inet_parsed" | cut -d'|' -f3)"
  is_numeric "$MON_INET_JITTER" || MON_INET_JITTER=""
}

# Probe normal HTTPS traffic, not just Wi-Fi association or ICMP. A Mac can
# remain associated at full RSSI while a wall/interference makes data traffic
# unusable. Two independent 204 canaries keep one blocked endpoint from
# becoming an ISP verdict; a captive portal normally returns a redirect or a
# 200 page instead of the expected 204 and is therefore not counted as web
# reachability.
_mon_probe_web() {
  MON_WEB_OK=""
  [ "$MON_LINK_UP" -eq 1 ] || return 0
  command -v curl >/dev/null 2>&1 || return 0

  local tmp_dir code_a code_b
  netdiag_mktemp_dir monitor-web || return 0
  tmp_dir="$NETDIAG_TMP_DIR"
  curl -4 -sS -o /dev/null -w '%{http_code}' \
    --connect-timeout 1 --max-time 2 \
    https://cp.cloudflare.com/generate_204 >"$tmp_dir/cloudflare" 2>/dev/null &
  local pid_a=$!
  curl -4 -sS -o /dev/null -w '%{http_code}' \
    --connect-timeout 1 --max-time 2 \
    https://www.gstatic.com/generate_204 >"$tmp_dir/google" 2>/dev/null &
  local pid_b=$!
  _mon_wait_pid "$pid_a"
  _mon_wait_pid "$pid_b"

  code_a="$(cat "$tmp_dir/cloudflare" 2>/dev/null || true)"
  code_b="$(cat "$tmp_dir/google" 2>/dev/null || true)"
  rm -rf "$tmp_dir"
  netdiag_tmp_forget "$tmp_dir"

  MON_WEB_OK="$(_mon_web_verdict "$code_a" "$code_b")"
}

# Turn two canary status codes into a reachability verdict: "1" reachable,
# "0" answered but intercepted, "" nothing answered. Pure, so the three-way
# distinction is testable without a network.
#
# 000 is curl's code for a request that never completed — DNS failure,
# refused connection, timeout. It is the *absence* of an answer, and reading
# it as one is what let a dead link report as a captive portal and, worse,
# satisfy the "measurement" gate: the app's own "checking" card then could
# not appear on the outage it was written for. A real portal answers with a
# redirect or a login page, which is a genuine response and still reads 0.
_mon_web_verdict() {
  local a="$1" b="$2"
  [ "$a" = "000" ] && a=""
  [ "$b" = "000" ] && b=""
  if [ "$a" = "204" ] || [ "$b" = "204" ]; then
    printf '1'
  elif [ -n "$a" ] || [ -n "$b" ]; then
    printf '0'
  fi
}

_mon_probe_wifi_signal() {
  MON_WIFI_RSSI=""; MON_WIFI_NOISE=""; MON_WIFI_SNR=""; MON_WIFI_CHAN=""; MON_WIFI_TX_RATE=""
  [ "$MON_IFACE_TYPE" = "wifi" ] || return 0
  local out=""
  local helper="${HELPERS_DIR:-$(dirname "${BASH_SOURCE[0]}")/../helpers}/wifi_telemetry.py"
  if [ -f "$helper" ]; then
    out="$(with_timeout 2 python3 "$helper" 2>/dev/null || true)"
  fi
  # Last resort, opt-in only: see hopwatch_sudo_allowed in lib/common.sh.
  # Never on a default run, and never before the CoreWLAN helper has failed.
  if [ -z "$out" ] && hopwatch_sudo_allowed; then
    local raw
    raw="$(with_timeout 4 sudo -n wdutil info 2>/dev/null || true)"
    [ -n "$raw" ] && out="$(wifi_parse_wdutil "$raw")"
  fi
  [ -n "$out" ] || return 0
  local rssi noise chan tx_rate _
  {
    # Fields 1-4 (rssi, noise, channel, tx_rate); the SSID/BSSID tail is scanner policy.
    IFS="$WIFI_FS" read -r rssi noise chan tx_rate _
  } <<<"$out"
  is_numeric "$rssi"  || rssi=""
  is_numeric "$noise" || noise=""
  is_numeric "$tx_rate" || tx_rate=""
  MON_WIFI_RSSI="$rssi"
  MON_WIFI_NOISE="$noise"
  MON_WIFI_CHAN="$chan"
  MON_WIFI_TX_RATE="$tx_rate"
  if [ -n "$rssi" ] && [ -n "$noise" ]; then
    MON_WIFI_SNR=$((rssi - noise))
  fi
}

_mon_probe_browser() {
  MON_BROWSER_DESYNC_COUNT=0
  MON_BROWSER_CHECKED=0
  local helper="${HELPERS_DIR:-$(dirname "${BASH_SOURCE[0]}")/../helpers}/browser_check.py"
  [ -f "$helper" ] || return 0
  local out
  out="$(with_timeout 2 python3 "$helper" 2>/dev/null || true)"
  [ -n "$out" ] || return 0
  local status count _
  IFS=$'\037' read -r status count _ <<< "$out"
  case "$status" in
    OK) MON_BROWSER_CHECKED=1 ;;
    DESYNC) [[ "$count" =~ ^[0-9]+$ ]] && [ "$count" -gt 0 ] \
              && MON_BROWSER_CHECKED=1 ;;
    *) return 0 ;;
  esac
  if [ "$MON_BROWSER_CHECKED" -eq 1 ] && [ "$status" = "DESYNC" ]; then
    MON_BROWSER_DESYNC_COUNT="$count"
  fi
}

# ── Slow tier ────────────────────────────────────────────────────────────

_mon_probe_public() {
  MON_PUBLIC_OK=""; MON_CAPTIVE=""; MON_CAPTIVE_URL=""
  # Cleared before the fetch, not only when it returns a body: a lookup that
  # fails (captive portal, certificate error, timeout) must not leave the
  # previous network's IP, ISP and country in the sample as if current.
  # _mon_snapshot_prev keeps the last known values for the change diff.
  MON_PUB_IP=""; MON_PUB_ISP=""; MON_PUB_ASN=""
  MON_PUB_CITY=""; MON_PUB_CC=""; MON_PUB_CC_ISO=""
  [ "$MON_LINK_UP" -eq 1 ] || return 0
  local out
  out="$(curl -4 -s -m 4 https://ifconfig.co/json 2>/dev/null || curl -s -m 4 https://ifconfig.co/json 2>/dev/null || true)"
  if [ -n "$out" ]; then
    [[ "$out" =~ \"ip\":[[:space:]]*\"([^\"]*)\" ]] && MON_PUB_IP="${BASH_REMATCH[1]}"
    [[ "$out" =~ \"asn_org\":[[:space:]]*\"([^\"]*)\" ]] && MON_PUB_ISP="${BASH_REMATCH[1]}"
    [[ "$out" =~ \"asn\":[[:space:]]*\"([^\"]*)\" ]] && MON_PUB_ASN="${BASH_REMATCH[1]}"
    [[ "$out" =~ \"city\":[[:space:]]*\"([^\"]*)\" ]] && MON_PUB_CITY="${BASH_REMATCH[1]}"
    [[ "$out" =~ \"country\":[[:space:]]*\"([^\"]*)\" ]] && MON_PUB_CC="${BASH_REMATCH[1]}"
    [[ "$out" =~ \"country_iso\":[[:space:]]*\"([^\"]*)\" ]] && MON_PUB_CC_ISO="${BASH_REMATCH[1]}"
    if [ -n "$MON_PUB_IP" ]; then
      MON_PUBLIC_OK=1
    else
      MON_PUBLIC_OK=0
    fi
  else
    MON_PUBLIC_OK=0
  fi
  # Body captured for the same reason lib/public.sh captures it: a portal
  # that answers 200 with its login page is invisible in the status alone.
  local captive_raw captive_code captive_body captive_url=""
  captive_raw="$(curl -s -m 3 -w $'\n__METADATA__\n%{http_code}\n%{redirect_url}\n' \
    "$CAPTIVE_CANARY_URL" 2>/dev/null || true)"
  captive_body="${captive_raw%%$'\n'__METADATA__*}"
  local captive_meta="${captive_raw##*$'\n'__METADATA__$'\n'}"
  { read -r captive_code || true; read -r captive_url || true; } <<< "$captive_meta"
  # Same classifier lib/public.sh uses — see lib/common.sh.
  case "$(captive_portal_classify "$captive_code" "$captive_body")" in
    ok)
      MON_CAPTIVE=0
      MON_CAPTIVE_URL=""
      ;;
    portal)
      MON_CAPTIVE=1
      MON_CAPTIVE_URL="${captive_url:-}"
      ;;
    *)
      # Primary canary probe failed (unknown) — often due to custom DNS blocking resolution.
      # Fallback 1: Query DHCP-provided DNS server or gateway directly for canary host
      local dhcp_dns=""
      if [ -n "$MON_INTERFACE" ]; then
        dhcp_dns="$(ipconfig getoption "$MON_INTERFACE" domain_name_server 2>/dev/null | awk '{print $1; exit}' || true)"
      fi
      [ -n "$dhcp_dns" ] || dhcp_dns="$MON_GATEWAY"
      local resolved_ip=""
      if [ -n "$dhcp_dns" ] && type dig >/dev/null 2>&1; then
        resolved_ip="$(with_timeout 3 dig @"$dhcp_dns" +short +time=1 +tries=1 "$CAPTIVE_CANARY_HOST" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1 || true)"
      fi
      if [ -n "$resolved_ip" ]; then
        local fb_raw fb_body fb_meta fb_code fb_url
        fb_raw="$(curl -s -m 3 -w $'\n__METADATA__\n%{http_code}\n%{redirect_url}\n' \
          --resolve "$CAPTIVE_CANARY_HOST:80:$resolved_ip" "$CAPTIVE_CANARY_URL" 2>/dev/null || true)"
        fb_body="${fb_raw%%$'\n'__METADATA__*}"
        fb_meta="${fb_raw##*$'\n'__METADATA__$'\n'}"
        { read -r fb_code || true; read -r fb_url || true; } <<< "$fb_meta"
        case "$(captive_portal_classify "$fb_code" "$fb_body")" in
          ok)
            MON_CAPTIVE=0
            MON_CAPTIVE_URL=""
            ;;
          portal)
            MON_CAPTIVE=1
            MON_CAPTIVE_URL="${fb_url:-}"
            ;;
        esac
      fi

      # Fallback 2: Check macOS DynamicStore CaptiveNetwork state
      if [ -z "$MON_CAPTIVE" ] && [ -n "$MON_INTERFACE" ]; then
        local sc_out
        sc_out="$(echo "get State:/Network/Interface/$MON_INTERFACE/CaptiveNetwork"$'\n'"d.show" | scutil 2>/dev/null || true)"
        if [[ "$sc_out" =~ Stage[[:space:]]*:[[:space:]]*(Captive|Redirect) ]] || [[ "$sc_out" =~ WaitingOnUI[[:space:]]*:[[:space:]]*(TRUE|1) ]]; then
          MON_CAPTIVE=1
          [ -z "$MON_CAPTIVE_URL" ] && [ -n "$MON_GATEWAY" ] && MON_CAPTIVE_URL="http://${MON_GATEWAY}"
        fi
      fi
      ;;
  esac
  if [ "${MON_CAPTIVE:-0}" -eq 1 ]; then
    MON_PUBLIC_OK=0
  fi
}

# ── Rule evaluation ──────────────────────────────────────────────────────
# A deliberately partial mirror of lib/diagnosis.sh: only the rules whose
# inputs a between-scans probe actually measures. NT-1, DI-*, DH-1 and BL-1
# are scan-only and are never claimed here — the app triggers a real scan
# for those rather than have the monitor guess.
#
# Every cutoff comes from lib/thresholds.sh. Nothing in this function may
# contain a numeric literal.

_mon_add_rule() {
  local sev="$1" rule="$2"
  MON_RULES+="${rule} "
  case "$sev" in
    critical) MON_SEVERITY="critical" ;;
    warn)     [ "$MON_SEVERITY" = "critical" ] || MON_SEVERITY="warn" ;;
    info)     case "$MON_SEVERITY" in ok) MON_SEVERITY="info" ;; esac ;;
  esac
  return 0
}

# Empty every variable a probe fills and the sample emits, for a cycle in
# which the link is down.
#
# Each probe resets its own outputs only when it is *called*, and a dead link
# is exactly when the loop does not call them (the fast tier skips the
# gateway/internet/web probes, and the medium and slow tiers are skipped
# whole). So the previous cycle's readings sat in these variables and went
# out in the sample: link Down beside 10% router loss, 3 ms jitter, a green
# internet tile and the old country. The stream's contract is that null means
# "not measured this cycle" (docs/JSON-SCHEMA.md); a link-down sample has
# measured none of this.
#
# What is cleared and why, by kind:
#   - gateway / internet / web / DNS / TCP / captive-portal readings, and the
#     jitter derived from them: measurements of a path that no longer exists;
#   - Wi-Fi RSSI/noise/SNR/channel: only ever read in the medium tier, which
#     is skipped, so after a drop they are the last good link's radio;
#   - the public IP, ISP, ASN, city and country: a property of the network we
#     just left. Nulled rather than flagged stale because there is no stale
#     marker in the schema and a consumer that renders them at all would be
#     presenting them as current. The change diff is unaffected —
#     _mon_snapshot_prev keeps the last known value, so a different country
#     on the far side of the outage still reports "Location changed".
# Kept: interface, SSID/BSSID, gateway and network id. Those are identity
# and are already recomputed from this cycle's route table by _mon_probe_link.
#
# The probes that refill these are forced to run on the cycle the link comes
# back (see monitor_run), so clearing here does not leave the tiles blank for
# up to MONITOR_SLOW_INTERVAL afterwards.
_mon_clear_measurements() {
  MON_GW_LOSS=""; MON_GW_LAST_LOSS=""; MON_GW_RTT=""; MON_GW_JITTER=""
  MON_INET_LOSS=""; MON_INET_LAST_LOSS=""; MON_INET_LOSS_ALT=""; MON_INET_LAST_LOSS_ALT=""; MON_INET_RTT=""; MON_INET_JITTER=""
  MON_WEB_OK=""
  MON_DNS_OK=""; MON_DNS_ALT_OK=""; MON_DNS_RESOLVER=""; MON_DNS_MS=""
  MON_DNS_SYS_FAIL=""
  MON_DNS_LOCAL_FAIL=""; MON_DNS_LOCAL_BIND=""; MON_DNS_UDP_SOCKETS=""
  MON_DNS_UDP_HOLDERS=""; MON_DNS_UDP_TOP_SHARE_PCT=""; MON_DNS_TCP_DNS_OK=""
  MON_TCP_OK=""; MON_TCP_LINES=""
  MON_WIFI_RSSI=""; MON_WIFI_NOISE=""; MON_WIFI_SNR=""; MON_WIFI_CHAN=""; MON_WIFI_TX_RATE=""
  MON_PUBLIC_OK=""; MON_CAPTIVE=""; MON_CAPTIVE_URL=""
  MON_PUB_IP=""; MON_PUB_ISP=""; MON_PUB_ASN=""
  MON_PUB_CITY=""; MON_PUB_CC=""; MON_PUB_CC_ISO=""
}

# Forget the CONN-1 / D1 streaks. A link drop or a different network ends
# them: failures seen on the old path say nothing about the new one.
_mon_conn_reset() {
  MON_CONN_STREAK=0; MON_CONN_SAW_DNS=0; MON_CONN_SAW_TCP=0
  MON_CONN_SAW_PAIR=0; MON_CONN_CLEAN=0; MON_CONN_ACTIVE=0
  MON_DNS_STREAK=0; MON_CONN_PENDING=0
}

# Fold this cycle's DNS and TCP samples into the CONN-1 / D1 streaks. Runs on
# a cycle that took a fresh medium-tier sample and nothing else: the fast
# cycles between reuse the last DNS and TCP result, and counting a stale
# result again would let one bad sample confirm itself.
_mon_conn_observe() {
  MON_CONN_PENDING=0
  [ "$MON_MEDIUM_FRESH" -eq 1 ] || return 0
  [ -n "$MON_DNS_OK" ] || return 0
  local dns_failed=0 tcp_failed=0
  # A refused UDP bind is SOCK-1's, not a lookup that went unanswered.
  [ "$MON_DNS_OK" = "0" ] && [ "${MON_DNS_LOCAL_FAIL:-}" != "1" ] && dns_failed=1
  case "$MON_TCP_LINES" in *"|0|"*) tcp_failed=1 ;; esac
  [ "${MON_TCP_OK:-}" = "0" ] && tcp_failed=1

  if [ "$dns_failed" -eq 1 ]; then
    MON_DNS_STREAK=$((MON_DNS_STREAK + 1))
  else
    MON_DNS_STREAK=0
  fi
  if [ "$dns_failed" -eq 1 ] || [ "$tcp_failed" -eq 1 ]; then
    MON_CONN_STREAK=$((MON_CONN_STREAK + 1))
    MON_CONN_CLEAN=0
    [ "$dns_failed" -eq 1 ] && MON_CONN_SAW_DNS=1
    [ "$tcp_failed" -eq 1 ] && MON_CONN_SAW_TCP=1
    [ "$dns_failed" -eq 1 ] && [ "$MON_DNS_ALT_OK" = "0" ] && MON_CONN_SAW_PAIR=1
  else
    MON_CONN_STREAK=0
    MON_CONN_SAW_DNS=0; MON_CONN_SAW_TCP=0; MON_CONN_SAW_PAIR=0
    MON_CONN_CLEAN=$((MON_CONN_CLEAN + 1))
  fi

  if [ "$MON_CONN_STREAK" -ge "$THRESH_MON_CONN_CONFIRM_CYCLES" ] \
     && { [ "$MON_CONN_SAW_PAIR" -eq 1 ] \
          || { [ "$MON_CONN_SAW_DNS" -eq 1 ] && [ "$MON_CONN_SAW_TCP" -eq 1 ]; }; }; then
    MON_CONN_ACTIVE=1
  elif [ "$MON_CONN_ACTIVE" -eq 1 ] \
       && [ "$MON_CONN_CLEAN" -ge "$THRESH_MON_CONN_CONFIRM_CYCLES" ]; then
    MON_CONN_ACTIVE=0
  fi
  # A first failure is a question, not an answer: ask again soon.
  if [ "$MON_CONN_STREAK" -gt 0 ] && [ "$MON_CONN_ACTIVE" -eq 0 ] \
     && [ "$MON_CONN_STREAK" -lt "$THRESH_MON_CONN_CONFIRM_CYCLES" ]; then
    MON_CONN_PENDING=1
  fi
  return 0
}

# Forget the HOG-1 state. A link drop or a different network ends it: an app
# that was filling the old path says nothing about the new one.
_mon_hog_reset() {
  MON_HOG_STREAK=0; MON_HOG_CLEAN=0; MON_HOG_ACTIVE=0
  MON_HOG_REFRESHED=0; MON_HOG_OBSERVED_AT=""
}

# HOG-1 — the monitor's half. It never saturates the link; it notices that latency has gone bad while ping is clean, and only
# once that has held for THRESH_MON_HOG_CONFIRM_CYCLES fast cycles does it
# take ONE nettop capture (hog_capture_evidence, the scan's own function) to
# see whether a single app on this Mac explains it. Hopwatch's own full check
# is excluded by that capture, so a check the app runs does not accuse
# itself. The Quit button comes from the quick scan the app runs once the
# severity turns warn. Captures also carry attribution into the event stream.
#
# It runs after the tiers and before _mon_rules, and only on a cycle whose
# fast tier ran: latency is carried between cycles otherwise, and a stale
# reading must not count twice toward a streak. The monitor has no speed-test
# figure, so hog_judge gets none and uses the absolute stand-in.
_mon_probe_hog() {
  MON_HOG_REFRESHED=0
  [ "$MON_LINK_UP" -eq 1 ] || return 0
  case " $MON_REFRESHED " in *" fast "*) ;; *) return 0 ;; esac
  local gate=0 now="$EPOCHSECONDS"
  if [ "${MON_CAPTIVE:-}" != "1" ] && [ "${MON_DNS_LOCAL_FAIL:-}" != "1" ] \
     && hog_ping_clean "$MON_GW_LOSS" "$MON_INET_LOSS" "$MON_INET_LOSS_ALT" \
     && hog_latency_degraded "$MON_GW_RTT" "${MON_GW_JITTER:-}" "${MON_INET_JITTER:-}"; then
    gate=1
  fi
  if [ "$gate" -eq 0 ]; then
    MON_HOG_STREAK=0
    MON_HOG_CLEAN=$((MON_HOG_CLEAN + 1))
    if [ "$MON_HOG_ACTIVE" -eq 1 ] && [ "$MON_HOG_CLEAN" -ge "$THRESH_MON_HOG_CONFIRM_CYCLES" ]; then
      MON_HOG_ACTIVE=0
    fi
    return 0
  fi
  MON_HOG_STREAK=$((MON_HOG_STREAK + 1))
  MON_HOG_CLEAN=0
  [ "$MON_HOG_STREAK" -ge "$THRESH_MON_HOG_CONFIRM_CYCLES" ] || return 0
  [ $((now - MON_HOG_LAST_CAPTURE)) -ge "$THRESH_MON_HOG_RECHECK_S" ] || return 0
  MON_HOG_LAST_CAPTURE="$now"
  hog_capture_evidence || true
  hog_judge "" ""
  MON_HOG_ACTIVE="$HOG_FIRES"
  if [ "$HOG_FIRES" -eq 1 ]; then
    MON_HOG_REFRESHED=1
    MON_HOG_OBSERVED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    MON_HOG_APP_NAME="$HOG_APP_NAME" MON_HOG_APP_BUNDLE="$HOG_APP_BUNDLE"
    MON_HOG_PROC="$HOG_PROC" MON_HOG_DIR="$HOG_DIR" MON_HOG_RATE="$HOG_RATE"
    MON_HOG_DOM_PCT="$HOG_DOM_PCT"
    MON_HOG_GW_RTT="$MON_GW_RTT" MON_HOG_GW_JITTER="${MON_GW_JITTER:-}"
    MON_HOG_INET_JITTER="${MON_INET_JITTER:-}"
  fi
  return 0
}

_mon_rules() {
  MON_RULES=""
  # A rule can clear only when this cycle measured the inputs that decide it.
  # Link and VPN state are observed every cycle, even when traffic is not.
  MON_CLEARABLE_RULES="N1 N1c VPN-1 WF-1 WJ-1 DH-3 "
  MON_SEVERITY="ok"
  MON_ICMP_FILTERED=0
  MON_MEASUREMENT_STATE="unknown"

  if [ "$MON_LINK_UP" -eq 0 ]; then
    if [ "$MON_OFFLINE_REASON" = "no-route" ] && { [ -n "$MON_LOCAL_IP" ] || [ -n "$MON_SSID" ]; }; then
      _mon_add_rule critical N1c
    else
      _mon_add_rule critical N1
    fi
    local down_duration=0
    [ "$MON_DOWN_SINCE_EPOCH" -gt 0 ] && down_duration=$(( EPOCHSECONDS - MON_DOWN_SINCE_EPOCH ))
    if [ "$MON_OFFLINE_REASON" = "wifi-off" ]; then
      _mon_add_rule critical WF-1
    elif [ "$MON_OFFLINE_REASON" = "wifi-not-joined" ] && ! _mon_wired_drop; then
      if [ "$down_duration" -ge "$THRESH_WIFI_REJOIN_GRACE_S" ]; then
        _mon_add_rule critical WJ-1
      fi
    elif [ "$MON_OFFLINE_REASON" = "self-assigned" ] || [ "$MON_OFFLINE_REASON" = "wifi-no-address" ]; then
      # Associated but addressless is the normal state for the first seconds
      # of every join, wake and roam, so DH-3 waits for it to persist.
      local noaddr_duration=0
      [ "$MON_NOADDR_SINCE_EPOCH" -gt 0 ] && noaddr_duration=$(( EPOCHSECONDS - MON_NOADDR_SINCE_EPOCH ))
      if [ "$noaddr_duration" -ge "$THRESH_DHCP_ADDRESS_GRACE_S" ]; then
        _mon_add_rule critical DH-3
      fi
    fi
    MON_DEGRADED=1
    MON_MEASUREMENT_STATE="link-down"
    _mon_clear_measurements
    # No link means neither leg was probed this cycle — a streak the link
    # drop interrupted is not a streak that held.
    MON_GW_LOSS_STREAK=0
    MON_INET_LOSS_STREAK=0
    _mon_conn_reset
    _mon_hog_reset
    return 0
  fi

  # This is data availability, not a health verdict. A healthy RSSI is not
  # evidence that traffic is usable, and an empty ping summary is not
  # evidence of zero loss. The state is emitted separately from severity so
  # the GUI can say "checking" instead of claiming that everything is good.
  #
  # A loss figure is non-empty only when _mon_loss_fold parsed a complete
  # transmitted/received pair, so 100 counts here exactly as 0 does: both
  # are answers. What does not count is a probe that produced nothing —
  # including MON_WEB_OK, which is now empty rather than 0 when curl's
  # request never completed (see _mon_web_verdict).
  if [ -n "$MON_GW_LOSS" ] || [ -n "$MON_INET_LOSS" ] || [ -n "$MON_WEB_OK" ]; then
    MON_MEASUREMENT_STATE="measured"
  fi

  # Check whether TCP reachability is fresh on this cycle. TCP is measured
  # on the medium tier; on fast cycles it retains its previous value. Relying
  # on a stale MON_TCP_OK=1 when gateway pings suddenly drop causes transient
  # TCP-1 false alarms during interface handshakes and network drops.
  local _mon_tcp_fresh=0
  if [ -n "${MON_REFRESHED:-}" ]; then
    case " $MON_REFRESHED " in
      *" medium "*) _mon_tcp_fresh=1 ;;
    esac
  elif [ "${MON_MEDIUM_FRESH:-0}" -eq 1 ]; then
    _mon_tcp_fresh=1
  fi
  local _mon_tcp_usable=0
  if [ "$_mon_tcp_fresh" -eq 1 ] || [[ " ${MON_PREV_RULES:-} " == *" TCP-1 "* ]]; then
    [ "${MON_TCP_OK:-0}" = "1" ] && _mon_tcp_usable=1
  fi

  # Prefer the fast HTTPS reachability result when it has run. Fall back to
  # the slower public probe for compatibility with the first sample and with
  # older test/CLI inputs that do not provide MON_WEB_OK.
  local _mon_public_ok="${MON_WEB_OK:-$MON_PUBLIC_OK}"
  # A failed HTTPS probe does not prove the internet is down when other
  # public traffic succeeds. Match the full scan's outage interpretation.
  if [ "$_mon_tcp_usable" -eq 1 ] \
     || loss_below "$MON_INET_LOSS" "$THRESH_ICMP_TOTAL_LOSS_PCT" \
     || loss_below "$MON_INET_LOSS_ALT" "$THRESH_ICMP_TOTAL_LOSS_PCT"; then
    _mon_public_ok=1
  fi

  # Is the gateway's ping loss filtering rather than fault? Decided before
  # the loss rules below because it decides whether they run at all, and
  # evaluated identically in lib/diagnosis.sh — the two engines must name
  # the same rules for the same link (tests/test_monitor.bats's parity
  # block) or the app shows a green dot over a red report.
  #
  # An earlier version of this block let G1/G2/G3 fire anyway and left the
  # alert engine to decline the notification. That kept the user from being
  # *pinged*, but the report still printed "reboot your router (unplug it
  # for 30 seconds)" directly above "the network is up; don't worry about
  # the ping numbers above", let the critical one own the headline, and
  # exited 2 on every hotel and corporate network. TCP reaching 1.1.1.1:443
  # means packets are crossing the gateway, so the gateway is forwarding and
  # merely declining to answer pings itself; TCP-1's own prose still quotes
  # the loss figure, so suppressing the contradiction loses no number.
  #
  # That inference holds only while nothing but the gateway's own replies is
  # missing. TCP connects through 60% loss because it retransmits, so when
  # the internet-side pings are lossy too the loss is on the forwarded path
  # and TCP-1 must stay silent — see loss_corroborates_gateway (lib/common.sh).
  local _mon_gw_filtered=0 _mon_gw_corroborated=0
  loss_corroborates_gateway "$MON_INET_LOSS" "$MON_INET_LOSS_ALT" \
    && _mon_gw_corroborated=1
  if [ "$_mon_tcp_usable" -eq 1 ] \
     && [ "$_mon_gw_corroborated" -eq 0 ] \
     && loss_at_least "$MON_GW_LOSS" "$THRESH_ICMP_FILTERED_LOSS_PCT"; then
    _mon_gw_filtered=1
    MON_ICMP_FILTERED=1
    _mon_add_rule info TCP-1
  fi

  # G1/G2/G3, evaluated exactly as lib/diagnosis.sh evaluates them.
  # G3 is confirmed rather than immediate: a single cycle's loss is a blip
  # (see THRESH_MON_LOSS_CONFIRM_CYCLES), so the warn band only fires once
  # it has held for THRESH_MON_LOSS_CONFIRM_CYCLES consecutive cycles.
  # Critical never waits — a real outage must not sit behind a confirmation
  # window — and any cycle that is not in the warn band (clean, or escalated
  # to critical) resets the streak, so a one-off blip followed by a clean
  # cycle can never quietly accumulate toward firing later.
  if [ "$_mon_gw_filtered" -eq 1 ]; then
    # TCP-1 already described this link. Reset both streaks: filtered cycles
    # are not evidence toward a confirmed G3.
    MON_GW_LOSS_STREAK=0
  elif [ "${MON_CAPTIVE:-}" = "1" ]; then
    # CP-1 owns the portal case. Router loss on an unauthenticated captive
    # network is an artifact of the portal firewalling/dropping packets or
    # dropping ICMP to the gateway, not a failing home router.
    MON_GW_LOSS_STREAK=0
  elif loss_at_least "$MON_GW_LOSS" "$THRESH_GW_LOSS_CRIT_PCT"; then
    # Maintain warn confirmation across critical->warn recovery transitions
    # so easing from G1/G2 into the G3 band does not flash a false-clean cycle.
    MON_GW_LOSS_STREAK="$THRESH_MON_LOSS_CONFIRM_CYCLES"
    if [ -n "$MON_WIFI_RSSI" ] && is_numeric "$MON_WIFI_RSSI" && [ "$MON_WIFI_RSSI" -le "$THRESH_WIFI_RSSI_G1_DBM" ]; then
      _mon_add_rule critical G1
    else
      _mon_add_rule critical G2
    fi
  elif loss_at_least "$MON_GW_LOSS" "$LOSS_WARN_PCT"; then
    MON_GW_LOSS_STREAK=$((MON_GW_LOSS_STREAK + 1))
    if [ "$MON_GW_LOSS_STREAK" -ge "$THRESH_MON_LOSS_CONFIRM_CYCLES" ]; then
      _mon_add_rule warn G3
    fi
  else
    MON_GW_LOSS_STREAK=0
  fi

  # P1/P2 need a current public reach result. The fast HTTPS canary is
  # authoritative once it has run; the slower public-IP probe remains the
  # compatibility fallback. An unmeasured value is "" and must not read as
  # an outage — the same distinction that JSON-SCHEMA.md draws between null
  # and 0.
  # Mirrors lib/diagnosis.sh: CP-1 owns the portal case on both sides, or
  # the stream and the report disagree about what to tell the user.
  if [ "$_mon_public_ok" = "0" ] && [ "${MON_CAPTIVE:-}" != "1" ] \
     && loss_below "$MON_GW_LOSS" "$THRESH_GW_LOSS_CRIT_PCT"; then
    if [ "${MON_DNS_OK:-}" = "0" ]; then
      _mon_add_rule critical P1
    else
      _mon_add_rule critical P2
    fi
  fi

  # CONN-1 — new connections refused or dropped while ping is clean. The
  # same observation lib/diagnosis.sh makes, with the monitor's addition that
  # it must hold for THRESH_MON_CONN_CONFIRM_CYCLES samples: one dig and one
  # connect are each a single sample of something that fails 10-60% of the
  # time. The ping-clean test is the scan's: the gateway measured and under
  # the warn cutoff, an unmeasured internet leg not counting against it.
  _mon_conn_observe
  local _mon_conn_fault=0
  if [ "$MON_CONN_ACTIVE" -eq 1 ] && [ "$_mon_public_ok" = "1" ] \
     && [ "${MON_CAPTIVE:-}" != "1" ] && [ "${MON_DNS_LOCAL_FAIL:-}" != "1" ] \
     && loss_below "$MON_GW_LOSS" "$LOSS_WARN_PCT" \
     && ! loss_at_least "$MON_INET_LOSS" "$LOSS_WARN_PCT" \
     && ! loss_at_least "$MON_INET_LOSS_ALT" "$LOSS_WARN_PCT"; then
    _mon_conn_fault=1
    _mon_add_rule warn CONN-1
  fi

  # HOG-1 — one app on this Mac is using up the connection. Held state, set
  # by _mon_probe_hog from a nettop capture; the same guards as the scan's
  # (ping clean, real traffic getting through, no portal, no refused socket)
  # apply every cycle. The scan can name the app and offer to quit it; the
  # stream only says the rule is on.
  if [ "$MON_HOG_ACTIVE" -eq 1 ] && [ "$_mon_public_ok" = "1" ] \
     && [ "${MON_CAPTIVE:-}" != "1" ] && [ "${MON_DNS_LOCAL_FAIL:-}" != "1" ] \
     && hog_ping_clean "$MON_GW_LOSS" "$MON_INET_LOSS" "$MON_INET_LOSS_ALT"; then
    _mon_add_rule warn HOG-1
  fi

  # SOCK-1 — this Mac cannot open a UDP socket, so no lookup can be sent.
  # Mirrors lib/diagnosis.sh, including the suppression: D1's evidence (an
  # empty dig) is void when the question never left the machine.
  if [ "${MON_DNS_LOCAL_FAIL:-}" = "1" ]; then
    _mon_add_rule critical SOCK-1
  # CONN-1 owns a lookup that failed alongside other new connections.
  elif [ "$_mon_conn_fault" -eq 1 ]; then
    :
  # D1 — resolution failing while the internet itself is reachable. Held
  # for the same confirmation as CONN-1: when it would fire alone, it is one
  # failed lookup until a second one agrees.
  elif [ "${MON_DNS_OK:-}" = "0" ] && [ "$_mon_public_ok" = "1" ] \
       && [ "$MON_DNS_STREAK" -ge "$THRESH_MON_CONN_CONFIRM_CYCLES" ]; then
    _mon_add_rule warn D1
  fi

  # D7 — dig answered via the configured resolver, but macOS's own lookup
  # service (mDNSResponder) failed to resolve the same name.
  if [ "${MON_DNS_LOCAL_FAIL:-}" != "1" ] && [ "${MON_CAPTIVE:-}" != "1" ] \
     && [ "${MON_DNS_SYS_FAIL:-}" = "1" ]; then
    _mon_add_rule warn D7
  fi

  if [ "${MON_CAPTIVE:-}" = "1" ]; then
    if [ "$_mon_public_ok" = "0" ]; then
      _mon_add_rule critical CP-1
    else
      _mon_add_rule warn CP-1
    fi
  fi

  if [ "$MON_VPN_ACTIVE" -eq 1 ]; then
    _mon_add_rule info VPN-1
  fi

  # W4 — Wi-Fi rate collapse: negotiated transmit rate collapsed despite strong RSSI.
  # Evaluated identically to lib/diagnosis.sh against lib/thresholds.sh.
  if [ "$MON_IFACE_TYPE" = "wifi" ] \
     && [ -n "${MON_WIFI_TX_RATE:-}" ] && is_numeric "${MON_WIFI_TX_RATE:-}" \
     && [ -n "${MON_WIFI_RSSI:-}" ] && is_numeric "${MON_WIFI_RSSI:-}" \
     && [ "$MON_WIFI_RSSI" -ge "$THRESH_WIFI_COLLAPSE_MIN_RSSI" ] \
     && [ "$MON_WIFI_TX_RATE" -lt "$THRESH_WIFI_TX_COLLAPSE_MBPS" ]; then
    _mon_add_rule warn W4
  fi

  # TCP-1 is decided above the gateway loss rules, because it decides
  # whether they fire at all.

  # ── L1 / L2 — internet-side packet loss ────────────────────────────────
  local _mon_icmp_filtered=0
  if [ "$_mon_public_ok" = "1" ] && [ "${MON_TCP_OK:-0}" = "1" ] \
     && loss_at_least "$MON_INET_LOSS" "$THRESH_ICMP_TOTAL_LOSS_PCT" \
     && loss_at_least "$MON_INET_LOSS_ALT" "$THRESH_ICMP_TOTAL_LOSS_PCT"; then
    _mon_icmp_filtered=1
    _mon_add_rule info ICMP-1
  fi

  # L2 is confirmed the same way G3 is, and for the same reason; L1 stays
  # immediate. Falling out of the gateway-is-quiet guard above also resets
  # the streak — a cycle where the condition could not even be evaluated is
  # not a cycle where it held.
  if [ "$_mon_icmp_filtered" -eq 0 ] && loss_below "$MON_GW_LOSS" "$LOSS_WARN_PCT"; then
    if loss_at_least "$MON_INET_LOSS" "$LOSS_CRIT_PCT" \
       && loss_at_least "$MON_INET_LOSS_ALT" "$LOSS_CRIT_PCT"; then
      MON_INET_LOSS_STREAK="$THRESH_MON_LOSS_CONFIRM_CYCLES"
      _mon_add_rule critical L1
    elif loss_at_least "$MON_INET_LOSS" "$LOSS_WARN_PCT" \
         || loss_at_least "$MON_INET_LOSS_ALT" "$LOSS_WARN_PCT"; then
      MON_INET_LOSS_STREAK=$((MON_INET_LOSS_STREAK + 1))
      if [ "$MON_INET_LOSS_STREAK" -ge "$THRESH_MON_LOSS_CONFIRM_CYCLES" ]; then
        _mon_add_rule warn L2
      fi
    else
      MON_INET_LOSS_STREAK=0
    fi
  else
    MON_INET_LOSS_STREAK=0
  fi

  # BR-1 — Browser may not work correctly after background update
  if [ "${MON_BROWSER_DESYNC_COUNT:-0}" -gt 0 ]; then
    _mon_add_rule warn BR-1
  fi

  # A rule's absence is recovery only when this cycle could evaluate that
  # rule. A healthy gateway ping cannot resolve last cycle's L1 if both
  # public ping summaries are missing. A restarted confirmation streak
  # cannot resolve G3/L2 while loss remains in their warning bands.
  if [ -n "$MON_GW_LOSS" ]; then
    MON_CLEARABLE_RULES+="G1 G2 "
    if ! loss_at_least "$MON_GW_LOSS" "$LOSS_WARN_PCT" \
       || loss_at_least "$MON_GW_LOSS" "$THRESH_GW_LOSS_CRIT_PCT"; then
      MON_CLEARABLE_RULES+="G3 "
    fi
    # Corroborated loss decides TCP-1 absent without consulting TCP, so it
    # can clear even at gateway loss >= 50 on a cycle the medium tier skipped.
    if loss_below "$MON_GW_LOSS" "$THRESH_ICMP_FILTERED_LOSS_PCT" \
       || [ "$_mon_gw_corroborated" -eq 1 ]; then
      MON_CLEARABLE_RULES+="TCP-1 "
    else
      case " $MON_REFRESHED " in
        *" medium "*) [ -n "$MON_TCP_OK" ] && MON_CLEARABLE_RULES+="TCP-1 " ;;
      esac
    fi
  fi
  if [ -n "$MON_GW_LOSS" ] && [ -n "$MON_INET_LOSS" ] \
     && [ -n "$MON_INET_LOSS_ALT" ]; then
    MON_CLEARABLE_RULES+="L1 "
    if ! loss_below "$MON_GW_LOSS" "$LOSS_WARN_PCT" \
       || { ! loss_at_least "$MON_INET_LOSS" "$LOSS_WARN_PCT" \
            && ! loss_at_least "$MON_INET_LOSS_ALT" "$LOSS_WARN_PCT"; } \
       || { loss_at_least "$MON_INET_LOSS" "$LOSS_CRIT_PCT" \
            && loss_at_least "$MON_INET_LOSS_ALT" "$LOSS_CRIT_PCT"; } \
       || [ "$_mon_icmp_filtered" -eq 1 ]; then
      MON_CLEARABLE_RULES+="L2 "
    fi
    if loss_below "$MON_INET_LOSS" "$THRESH_ICMP_TOTAL_LOSS_PCT" \
       || loss_below "$MON_INET_LOSS_ALT" "$THRESH_ICMP_TOTAL_LOSS_PCT"; then
      MON_CLEARABLE_RULES+="ICMP-1 "
    fi
  fi
  if [ "$_mon_public_ok" = "1" ] \
     || { [ -n "$MON_GW_LOSS" ] \
          && { [ -n "$MON_WEB_OK" ] || [ -n "$MON_PUBLIC_OK" ]; }; }; then
    MON_CLEARABLE_RULES+="P1 P2 "
  fi
  [ -n "$MON_CAPTIVE" ] && MON_CLEARABLE_RULES+="CP-1 "
  if [ "$MON_DNS_OK" = "1" ] \
     || { [ "$MON_DNS_OK" = "0" ] && [ "$_mon_public_ok" = "0" ] \
          && [ -n "$MON_GW_LOSS" ]; } \
     || [ "${MON_DNS_LOCAL_FAIL:-}" = "1" ] \
     || [ "$_mon_conn_fault" -eq 1 ]; then
    MON_CLEARABLE_RULES+="D1 "
  fi
  if [ "${MON_DNS_SYS_FAIL:-}" = "0" ] \
     || [ "${MON_DNS_LOCAL_FAIL:-}" = "1" ] \
     || [ "${MON_CAPTIVE:-}" = "1" ]; then
    MON_CLEARABLE_RULES+="D7 "
  fi
  # CONN-1's presence is decided entirely from state held across cycles plus
  # this cycle's ping, so its absence means recovery whenever both were
  # measured. A stale DNS result cannot mislead: the held state only moves on
  # a fresh sample.
  if [ -n "$MON_DNS_OK" ] && [ -n "$MON_GW_LOSS" ]; then
    MON_CLEARABLE_RULES+="CONN-1 "
  fi
  # HOG-1's presence is held state, so its absence means recovery whenever
  # the gateway was measured this cycle (the gate that withdraws it reads it).
  [ -n "$MON_GW_LOSS" ] && MON_CLEARABLE_RULES+="HOG-1 "
  # SOCK-1 clears only on a cycle whose DNS probe ran and found a socket
  # available; a cycle that did not probe (""), or a tier that was not due,
  # says nothing either way.
  [ "${MON_DNS_LOCAL_FAIL:-}" = "0" ] && MON_CLEARABLE_RULES+="SOCK-1 "
  case " $MON_REFRESHED " in
    *" medium "*) [ "$MON_BROWSER_CHECKED" -eq 1 ] \
                     && MON_CLEARABLE_RULES+="BR-1 " ;;
  esac
  if [ "$MON_IFACE_TYPE" != "wifi" ] \
     || { [ -n "${MON_WIFI_RSSI:-}" ] && [ -n "${MON_WIFI_TX_RATE:-}" ]; }; then
    MON_CLEARABLE_RULES+="W4 "
  fi

  # Preserve unresolved last-known rules in the public sample as well as
  # the private snapshot. Otherwise the GUI sees rules=[] and severity=ok
  # and announces a recovery that the journal correctly refused to record.
  local current_severity="$MON_SEVERITY" prior unresolved=0
  for prior in $MON_PREV_RULES; do
    case " $MON_RULES " in *" $prior "*) continue ;; esac
    case " $MON_CLEARABLE_RULES " in *" $prior "*) continue ;; esac
    case "$prior" in
      N1|G1|G2|P1|P2|L1|SOCK-1) _mon_add_rule critical "$prior" ;;
      G3|D1|D7|CP-1|L2|BR-1|CONN-1|HOG-1|W4)
        if [ "$prior" = "CP-1" ] && [ "$_mon_public_ok" = "0" ]; then
          _mon_add_rule critical "$prior"
        else
          _mon_add_rule warn "$prior"
        fi
        ;;
      *) _mon_add_rule info "$prior" ;;
    esac
    unresolved=1
  done
  if [ "$unresolved" -eq 1 ]; then
    case "$current_severity" in
      ok|info) MON_MEASUREMENT_STATE="unknown" ;;
      *) [ "$current_severity" != "$MON_SEVERITY" ] \
           && MON_MEASUREMENT_STATE="unknown" ;;
    esac
  fi

  # Cadence follows severity, not rule count: an info-level VPN notice is
  # not a reason to probe twice as often.
  case "$MON_SEVERITY" in
    warn|critical) MON_DEGRADED=1 ;;
    *)             MON_DEGRADED=0 ;;
  esac
  return 0
}

# ── Automatic Wi-Fi reconnect ────────────────────────────────────────────
# The only place Hopwatch decides to repair something unprompted, and only
# ever as advice: the verdict goes out as status.auto_reconnect and the app
# acts on it if, and only if, the user switched "Automatically reconnect
# Wi-Fi" on (default off). Nothing here runs a repair. See CLAUDE.md
# (Permissions) and docs/design/2026-10-07-repair-actions-design.md.
#
# Three situations, and for each the question is the same: is this the
# network failing, or the user doing something on purpose?
#
#   wifi-dropped    WJ-1 — Wi-Fi is on but did not rejoin. Warranted only
#                   when the router stopped answering just before the drop
#                   (the precursor), the radio was never switched off during
#                   the outage, and the link stayed unjoined past the rejoin
#                   grace. Once per outage.
#   no-address      DH-3 — joined, no usable address, past the grace
#                   period. Every THRESH_AUTORECONNECT_RETRY_S, at most
#                   THRESH_AUTORECONNECT_MAX_RETRIES per outage.
#   wedged-gateway  link up, good signal, the router answers nobody: G2 for
#                   THRESH_AUTORECONNECT_WEDGED_SAMPLES consecutive samples.
#                   Once per episode.
#
# What cannot be told apart from here: a user who chooses "Disconnect" in
# the Wi-Fi menu right after the router misbehaved looks exactly like the
# router dropping them. Both leave the radio on, unjoined, with the same
# precursor. Telling them apart needs the user's intent, which macOS does
# not expose to an unprivileged process.

# Forget everything an episode accumulated. Called when the link comes back,
# when the network changes, and after any gap in observation (sleep, pause):
# a counter that survived a night's sleep would describe an outage that
# ended hours ago.
_mon_auto_reconnect_reset() {
  MON_AR_WJ_SINCE=0
  MON_AR_WJ_FIRED=0
  MON_AR_RADIO_TOUCHED=0
  MON_AR_DHCP_TRIES=0
  MON_AR_DHCP_LAST=0
  MON_AR_WEDGED_STREAK=0
  MON_AR_WEDGED_FIRED=0
  MON_NOADDR_SINCE_EPOCH=0
}

# A short, stable fingerprint of an identity string (the network id, an SSID)
# for the carry record. It lets the new process ask "is this still the network
# the record was about?" without the record containing a name, and without a
# name's quotes or colons ever reaching the strict shape check. Not a security
# measure: a collision would need the same outage on a colliding network.
# 0 means "none" — the empty string, or no cksum to ask.
_mon_cksum() {
  local out=""
  [ -n "${1:-}" ] && out="$(printf '%s' "$1" | cksum 2>/dev/null)"
  out="${out%% *}"
  [[ "$out" =~ ^[0-9]{1,10}$ ]] && printf '%s' "$((10#$out))" || printf '0'
}

# Is $1 fit to be shown to a person as "the network you were last on"? The
# shape check for a name that arrived from outside the process (and for the
# one this process made): not a placeholder (netid_label_is_name), not blank,
# no longer than THRESH_MON_NETWORK_NAME_MAX_BYTES bytes, no control
# character (a newline in it would split a stream the app reads by line).
# Bytes, not characters: the locale is pinned for the length and the class.
_mon_name_ok() {
  local LC_ALL=C name="${1:-}"
  netid_label_is_name "$name" || return 1
  [[ "$name" =~ ^[[:space:]]*$ ]] && return 1
  [ "${#name}" -le "$THRESH_MON_NETWORK_NAME_MAX_BYTES" ] || return 1
  [[ "$name" != *[[:cntrl:]]* ]] || return 1
  return 0
}

# Remember, while the link is up, the name of the network it is up on, for
# the "last on Y" clause of the outage that may follow. A name or nothing:
# never the raw network id, and never a placeholder ("unknown network",
# "WiFi (SSID hidden by macOS)"). Nothing, not the previous value: a new
# network that cannot be named must not leave the old one's name behind.
_mon_note_last_network() {
  if _mon_name_ok "$MON_NETWORK_LABEL"; then
    MON_LAST_NETWORK="$MON_NETWORK_LABEL"
  else
    MON_LAST_NETWORK=""
  fi
}

# Build this sample's carry record into MON_CARRY_OUT. $1 = now.
#   v2:AT:NET:SSID:GWLOSS:INETLOSS:DOWN:PREC:WJSINCE:WJFIRED:TOUCHED:WEDGED:TRIES:DHCPLAST:NOADDR:LAST
# Fifteen unsigned integers after the version. AT is when it was written;
# NET and SSID fingerprint the network the state belongs to, and LAST the
# name of the network the link was last up on (MON_LAST_NETWORK, 0 = none),
# so the name the app hands back can be checked against the record without
# the record containing it. v1 had no LAST and is refused whole. GWLOSS/INETLOSS
# are when the router / the internet last stopped answering (what a later drop
# is matched to); DOWN is when the link went down (0 = up) and PREC its
# precursor (0 none, 1 router-unreachable, 2 internet-unreachable), both
# decided once, at the drop; the rest are the counters of _mon_auto_reconnect.
# Every time in it is the original, so a restart never makes evidence look
# fresher than it is.
_mon_carry_build() {
  local at="${1:-$EPOCHSECONDS}" prec=0 ssid="${MON_ID_SSID:-}"
  case "$MON_OFFLINE_PRECURSOR" in
    router-unreachable)   prec=1 ;;
    internet-unreachable) prec=2 ;;
  esac
  [ "$ssid" != "<redacted>" ] || ssid=""
  if [ "${MON_NETWORK_ID:-}" != "$MON_CK_NET_IN" ]; then
    MON_CK_NET_IN="${MON_NETWORK_ID:-}"; MON_CK_NET="$(_mon_cksum "$MON_CK_NET_IN")"
  fi
  if [ "$ssid" != "$MON_CK_SSID_IN" ]; then
    MON_CK_SSID_IN="$ssid"; MON_CK_SSID="$(_mon_cksum "$ssid")"
  fi
  if [ "$MON_LAST_NETWORK" != "$MON_CK_LAST_IN" ]; then
    MON_CK_LAST_IN="$MON_LAST_NETWORK"; MON_CK_LAST="$(_mon_cksum "$MON_CK_LAST_IN")"
  fi
  MON_CARRY_OUT="v2:${at}:${MON_CK_NET}:${MON_CK_SSID}"
  MON_CARRY_OUT+=":${MON_LAST_GW_LOSS_TIME}:${MON_LAST_INET_LOSS_TIME}"
  MON_CARRY_OUT+=":${MON_DOWN_SINCE_EPOCH}:${prec}"
  MON_CARRY_OUT+=":${MON_AR_WJ_SINCE}:${MON_AR_WJ_FIRED}:${MON_AR_RADIO_TOUCHED}:${MON_AR_WEDGED_FIRED}"
  MON_CARRY_OUT+=":${MON_AR_DHCP_TRIES}:${MON_AR_DHCP_LAST}:${MON_NOADDR_SINCE_EPOCH}"
  MON_CARRY_OUT+=":${MON_CK_LAST}"
}

# Validate the previous process's record into MON_CARRY_*. $1 = the record
# (HOPWATCH_MONITOR_CARRY), $2 = now, $3 = the last-network name the app held
# alongside it (HOPWATCH_MONITOR_LAST_NETWORK; only kept, never judged here:
# _mon_carry_apply decides). Strict: exactly that shape, bounded
# digits, read as decimal (10# so a leading zero is not octal), not from the
# future, not older than THRESH_MON_CARRY_S, no time later than the record
# itself, every flag and count in range. Anything else leaves MON_CARRY_VALID
# at 0 and the process starts from a clean slate — which is always the safe
# answer, since a clean slate warrants nothing (WJ-1 needs a precursor it
# will not have). It never errors, because the value came from outside.
_mon_carry_stage() {
  local carry="${1:-}" now="${2:-$EPOCHSECONDS}" f i
  MON_CARRY_VALID=0
  MON_CARRY_NAME="${3:-}"
  [[ "$carry" =~ ^v2(:[0-9]{1,12}){15}$ ]] || return 0
  IFS=: read -r -a f <<<"$carry"
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do f[i]=$((10#${f[i]})); done
  # f: 1 at, 2 net, 3 ssid, 4 gw, 5 inet, 6 down, 7 prec, 8 wjsince, 9 wjfired,
  #    10 touched, 11 wedged, 12 tries, 13 dhcplast, 14 noaddr, 15 last-name
  [ "${f[1]}" -le "$now" ] || return 0
  [ $(( now - f[1] )) -le "$THRESH_MON_CARRY_S" ] || return 0
  for i in 4 5 6 8 13 14; do [ "${f[i]}" -le "${f[1]}" ] || return 0; done
  [ "${f[7]}" -le 2 ] || return 0
  for i in 9 10 11; do [ "${f[i]}" -le 1 ] || return 0; done
  [ "${f[12]}" -le "$THRESH_AUTORECONNECT_MAX_RETRIES" ] || return 0
  MON_CARRY_NET="${f[2]}" MON_CARRY_SSID="${f[3]}"
  MON_CARRY_GW_LOSS="${f[4]}" MON_CARRY_INET_LOSS="${f[5]}"
  MON_CARRY_DOWN="${f[6]}" MON_CARRY_PRECURSOR="${f[7]}"
  MON_CARRY_WJ_SINCE="${f[8]}" MON_CARRY_WJ_FIRED="${f[9]}"
  MON_CARRY_TOUCHED="${f[10]}" MON_CARRY_WEDGED="${f[11]}"
  MON_CARRY_TRIES="${f[12]}" MON_CARRY_DHCP_LAST="${f[13]}" MON_CARRY_NOADDR="${f[14]}"
  MON_CARRY_LABEL="${f[15]}"
  MON_CARRY_VALID=1
}

# Adopt the staged record, once, on the first cycle — after the link has been
# probed, because only then is there anything to check it against. It is
# refused whole when this link is demonstrably not the one it described:
#   link up   the network id must fingerprint the same (a record of a network
#             this one cannot be shown to be is evidence about another);
#   link down there is usually no identity left to compare, so it is taken on
#             trust unless an SSID is readable and is a different one.
# A refusal costs a clean slate and nothing else. What is adopted keeps its
# original times: the precursor window is measured from the real loss, and the
# rejoin grace from the real start of the outage, not from this restart.
_mon_carry_apply() {
  local name="$MON_CARRY_NAME"
  MON_CARRY_NAME=""
  [ "$MON_CARRY_VALID" -eq 1 ] || return 0
  MON_CARRY_VALID=0
  local ssid="${MON_SSID:-}"
  if [ "$MON_LINK_UP" -eq 1 ]; then
    if [ "$MON_CARRY_NET" -ne 0 ] \
       && [ "$(_mon_cksum "${MON_NETWORK_ID:-}")" != "$MON_CARRY_NET" ]; then
      return 0
    fi
  elif [ -n "$ssid" ] && [ "$ssid" != "<redacted>" ] && [ "$MON_CARRY_SSID" -ne 0 ] \
       && [ "$(_mon_cksum "$ssid")" != "$MON_CARRY_SSID" ]; then
    return 0
  fi
  MON_LAST_GW_LOSS_TIME="$MON_CARRY_GW_LOSS"
  MON_LAST_INET_LOSS_TIME="$MON_CARRY_INET_LOSS"
  MON_AR_WEDGED_FIRED="$MON_CARRY_WEDGED"
  # The rest describes an outage; a link that is up has none (the link-up
  # branches reset all of it anyway).
  [ "$MON_LINK_UP" -eq 0 ] || return 0
  # The name of the network that was lost, handed back by the app beside the
  # record. Taken only when it is the very name the record fingerprints, so a
  # name can never be shown for a network other than the one the record is
  # about, and only if it has the shape of a name. Anything else leaves it
  # empty, which the card renders as no "last on" clause at all.
  if [ -z "$MON_LAST_NETWORK" ] && [ "$MON_CARRY_LABEL" -ne 0 ] \
     && _mon_name_ok "$name" \
     && [ "$(_mon_cksum "$name")" = "$MON_CARRY_LABEL" ]; then
    MON_LAST_NETWORK="$name"
  fi
  if [ "$MON_CARRY_DOWN" -gt 0 ]; then
    MON_DOWN_SINCE_EPOCH="$MON_CARRY_DOWN"
    MON_DOWN_SINCE="$(date -u -r "$MON_CARRY_DOWN" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"
    case "$MON_CARRY_PRECURSOR" in
      1) MON_OFFLINE_PRECURSOR="router-unreachable" ;;
      2) MON_OFFLINE_PRECURSOR="internet-unreachable" ;;
      *) MON_OFFLINE_PRECURSOR="" ;;
    esac
  fi
  MON_AR_WJ_SINCE="$MON_CARRY_WJ_SINCE"
  MON_AR_WJ_FIRED="$MON_CARRY_WJ_FIRED"
  MON_AR_RADIO_TOUCHED="$MON_CARRY_TOUCHED"
  MON_AR_DHCP_TRIES="$MON_CARRY_TRIES"
  MON_AR_DHCP_LAST="$MON_CARRY_DHCP_LAST"
  MON_NOADDR_SINCE_EPOCH="$MON_CARRY_NOADDR"
  return 0
}

# DH-3's grace clock: starts the first cycle the Wi-Fi link is seen
# associated without a usable address, and stops the moment it is not.
# $1 = now, in epoch seconds.
_mon_noaddr_track() {
  case "$MON_OFFLINE_REASON" in
    self-assigned|wifi-no-address)
      [ "$MON_NOADDR_SINCE_EPOCH" -gt 0 ] || MON_NOADDR_SINCE_EPOCH="${1:-$EPOCHSECONDS}" ;;
    *) MON_NOADDR_SINCE_EPOCH=0 ;;
  esac
}

# Decide, for this cycle, whether an automatic reconnect is warranted now.
# Runs after _mon_rules (it reads MON_RULES) and before the sample is
# emitted. Sets MON_AR_REASON / RULE / ATTEMPT / MAX; REASON is empty on
# every cycle that warrants nothing. $1 = now, in epoch seconds.
_mon_auto_reconnect() {
  local now="${1:-$EPOCHSECONDS}"
  MON_AR_REASON=""; MON_AR_RULE=""; MON_AR_ATTEMPT=0; MON_AR_MAX=0
  [ "$MON_PAUSED" -eq 0 ] || return 0
  local rules=" ${MON_RULES:-} "

  if [ "$MON_LINK_UP" -eq 1 ]; then
    # The outage, if there was one, is over. The wedged latch is the
    # exception: it ends on recovered *gateway loss*, below, because a
    # router that is still wedged after our power cycle also looks "up".
    MON_AR_WJ_SINCE=0; MON_AR_WJ_FIRED=0; MON_AR_RADIO_TOUCHED=0
    MON_AR_DHCP_TRIES=0; MON_AR_DHCP_LAST=0
    if [ "$MON_IFACE_TYPE" = "wifi" ] \
       && is_numeric "${MON_WIFI_RSSI:-}" \
       && [ "$MON_WIFI_RSSI" -ge "$THRESH_AUTORECONNECT_WEDGED_RSSI_MIN_DBM" ] \
       && loss_at_least "$MON_GW_LOSS" "$THRESH_AUTORECONNECT_WEDGED_LOSS_PCT" \
       && [[ "$rules" == *" G2 "* ]]; then
      MON_AR_WEDGED_STREAK=$((MON_AR_WEDGED_STREAK + 1))
      if [ "$MON_AR_WEDGED_STREAK" -ge "$THRESH_AUTORECONNECT_WEDGED_SAMPLES" ] \
         && [ "$MON_AR_WEDGED_FIRED" -eq 0 ]; then
        MON_AR_WEDGED_FIRED=1
        MON_AR_REASON="wedged-gateway"; MON_AR_RULE="G2"
        MON_AR_ATTEMPT=1; MON_AR_MAX=1
      fi
    else
      # Consecutive means consecutive: any sample that does not meet every
      # condition starts the count again.
      MON_AR_WEDGED_STREAK=0
      if loss_below "$MON_GW_LOSS" "$THRESH_AUTORECONNECT_WEDGED_RECOVER_PCT"; then
        MON_AR_WEDGED_FIRED=0
      fi
    fi
    return 0
  fi

  MON_AR_WEDGED_STREAK=0

  # The user switched the radio off themselves. Whatever follows in this
  # outage is theirs to finish — unless it was our own repair that did it,
  # which is why this only counts before the first attempt.
  if [ "$MON_OFFLINE_REASON" = "wifi-off" ] \
     && [ "$MON_AR_WJ_FIRED" -eq 0 ] && [ "$MON_AR_DHCP_TRIES" -eq 0 ]; then
    MON_AR_RADIO_TOUCHED=1
  fi

  if [ "$MON_OFFLINE_REASON" = "wifi-not-joined" ] && ! _mon_wired_drop; then
    [ "$MON_AR_WJ_SINCE" -gt 0 ] || MON_AR_WJ_SINCE="$now"
  else
    MON_AR_WJ_SINCE=0
  fi
  [ "$MON_AR_RADIO_TOUCHED" -eq 0 ] || return 0

  if [[ "$rules" == *" WJ-1 "* ]] \
     && [ "$MON_AR_WJ_FIRED" -eq 0 ] \
     && [ "$MON_OFFLINE_PRECURSOR" = "router-unreachable" ] \
     && [ "$MON_AR_WJ_SINCE" -gt 0 ] \
     && [ $(( now - MON_AR_WJ_SINCE )) -ge "$THRESH_WIFI_REJOIN_GRACE_S" ]; then
    MON_AR_WJ_FIRED=1
    MON_AR_REASON="wifi-dropped"; MON_AR_RULE="WJ-1"
    MON_AR_ATTEMPT=1; MON_AR_MAX=1
  elif [[ "$rules" == *" DH-3 "* ]] \
       && [ "$MON_AR_DHCP_TRIES" -lt "$THRESH_AUTORECONNECT_MAX_RETRIES" ] \
       && { [ "$MON_AR_DHCP_LAST" -eq 0 ] \
            || [ $(( now - MON_AR_DHCP_LAST )) -ge "$THRESH_AUTORECONNECT_RETRY_S" ]; }; then
    MON_AR_DHCP_TRIES=$((MON_AR_DHCP_TRIES + 1))
    MON_AR_DHCP_LAST="$now"
    MON_AR_REASON="no-address"; MON_AR_RULE="DH-3"
    MON_AR_ATTEMPT="$MON_AR_DHCP_TRIES"; MON_AR_MAX="$THRESH_AUTORECONNECT_MAX_RETRIES"
  fi
  return 0
}

# ── Previous-sample snapshot ─────────────────────────────────────────────
# Called after each successful emit, so the next sample diffs against
# what the consumer actually saw.
#
# Identity fields keep their last KNOWN value: the diff in
# monitor_sample.py suppresses comparisons where either side is null,
# so an empty value here (a link-down sample, a fetch that failed)
# must not erase the baseline — otherwise en0 → "" → en5 never
# reports interface-changed. A missing rule is meaningful only after its
# own inputs were measured; otherwise retain it for the next cycle that
# can evaluate recovery. The VPN flag is observed independently of traffic.
_mon_snapshot_prev() {
  if [ -n "$MON_PUB_IP" ]; then
    MON_PREV_PUB_IP="$MON_PUB_IP"
    if [[ "$MON_PUB_IP" == *:* ]]; then
      MON_PREV_PUB_IPV6="$MON_PUB_IP"
    elif [[ "$MON_PUB_IP" == *.* ]]; then
      MON_PREV_PUB_IPV4="$MON_PUB_IP"
    fi
  fi
  [ -n "$MON_PUB_CC" ]    && MON_PREV_PUB_CC="$MON_PUB_CC"
  [ -n "$MON_PUB_ISP" ]   && MON_PREV_PUB_ISP="$MON_PUB_ISP"
  [ -n "$MON_VPN_NAME" ]  && MON_PREV_VPN_NAME="$MON_VPN_NAME"
  [ -n "$MON_SSID" ]      && MON_PREV_SSID="$MON_SSID"
  [ -n "$MON_BSSID" ]     && MON_PREV_BSSID="$MON_BSSID"
  [ -n "$MON_INTERFACE" ] && MON_PREV_INTERFACE="$MON_INTERFACE"
  MON_PREV_VPN_ACTIVE="$MON_VPN_ACTIVE"
  local prior rule next_rules="$MON_RULES"
  for prior in $MON_PREV_RULES; do
    case " $MON_CLEARABLE_RULES " in
      *" $prior "*) ;;
      *) case " $next_rules " in
           *" $prior "*) ;;
           *) next_rules="${next_rules}${prior} " ;;
         esac ;;
    esac
  done
  MON_PREV_RULES="$next_rules"
  MON_PREV_NETWORK_LABEL="$MON_NETWORK_LABEL"
  # Reported by the emit this follows, and only that one.
  MON_LEFT_NETWORK=""; MON_LEFT_LABEL=""; MON_LEFT_RULES=""
  MON_HAVE_PREV=1
  return 0
}

# ── Emit ─────────────────────────────────────────────────────────────────
# Through python3 rather than bash printf. An SSID may contain a quote, a
# backslash, or a newline, and a JSON-escaping bug in a stream the GUI
# parses forever is a far worse trade than ~50 ms of interpreter startup
# once per cycle. At the 10 s fast cadence that is 0.5% duty.
_mon_emit() {
  _mon_carry_build "$EPOCHSECONDS"
  # The sibling import (rules_catalog.py) must not write __pycache__ into a
  # sealed app bundle: newer Homebrew pythons do so by default, and inside
  # the signed .app that mutates a resource the signature covers.
  PYTHONDONTWRITEBYTECODE=1 \
  NETDIAG_MON_SCHEMA=2 \
  NETDIAG_MON_VERSION="$NETDIAG_VERSION" \
  NETDIAG_MON_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  NETDIAG_MON_SEQ="$MON_SEQ" \
  NETDIAG_MON_GAP_S="$MON_GAP_S" \
  NETDIAG_MON_REFRESHED="$MON_REFRESHED" \
  NETDIAG_MON_LINK_UP="$MON_LINK_UP" \
  NETDIAG_MON_INTERFACE="$MON_INTERFACE" \
  NETDIAG_MON_IFACE_TYPE="$MON_IFACE_TYPE" \
  NETDIAG_MON_LOCAL_IP="$MON_LOCAL_IP" \
  NETDIAG_MON_GATEWAY="$MON_GATEWAY" \
  NETDIAG_MON_GW_MAC="$MON_GW_MAC" \
  NETDIAG_MON_SSID="$MON_SSID" \
  NETDIAG_MON_BSSID="$MON_BSSID" \
  NETDIAG_MON_NETWORK_ID="$MON_NETWORK_ID" \
  NETDIAG_MON_NETWORK_LABEL="$MON_NETWORK_LABEL" \
  NETDIAG_MON_NETWORK_GROUP="$MON_NETWORK_GROUP" \
  NETDIAG_MON_VPN_ACTIVE="$MON_VPN_ACTIVE" \
  NETDIAG_MON_VPN_TYPE="$MON_VPN_TYPE" \
  NETDIAG_MON_VPN_NAME="$MON_VPN_NAME" \
  NETDIAG_MON_GW_LOSS="$MON_GW_LOSS" \
  NETDIAG_MON_GW_LAST_LOSS="$MON_GW_LAST_LOSS" \
  NETDIAG_MON_GW_RTT="$MON_GW_RTT" \
  NETDIAG_MON_GW_JITTER="${MON_GW_JITTER:-}" \
  NETDIAG_MON_INET_LOSS="$MON_INET_LOSS" \
  NETDIAG_MON_INET_LAST_LOSS="$MON_INET_LAST_LOSS" \
  NETDIAG_MON_INET_LOSS_ALT="$MON_INET_LOSS_ALT" \
  NETDIAG_MON_INET_LAST_LOSS_ALT="$MON_INET_LAST_LOSS_ALT" \
  NETDIAG_MON_LOSS_CRIT_PCT="$LOSS_CRIT_PCT" \
  NETDIAG_MON_INET_RTT="$MON_INET_RTT" \
  NETDIAG_MON_INET_JITTER="${MON_INET_JITTER:-}" \
  NETDIAG_MON_WIFI_RSSI="$MON_WIFI_RSSI" \
  NETDIAG_MON_WIFI_NOISE="$MON_WIFI_NOISE" \
  NETDIAG_MON_WIFI_SNR="$MON_WIFI_SNR" \
  NETDIAG_MON_WIFI_CHAN="$MON_WIFI_CHAN" \
  NETDIAG_MON_WIFI_TX_RATE="$MON_WIFI_TX_RATE" \
  NETDIAG_MON_DNS_OK="$MON_DNS_OK" \
  NETDIAG_MON_DNS_RESOLVER="$MON_DNS_RESOLVER" \
  NETDIAG_MON_DNS_MS="$MON_DNS_MS" \
  NETDIAG_MON_DNS_LOCAL_FAIL="$MON_DNS_LOCAL_FAIL" \
  NETDIAG_MON_DNS_LOCAL_BIND="$MON_DNS_LOCAL_BIND" \
  NETDIAG_MON_DNS_UDP_SOCKETS="$MON_DNS_UDP_SOCKETS" \
  NETDIAG_MON_DNS_UDP_HOLDERS="$MON_DNS_UDP_HOLDERS" \
  NETDIAG_MON_DNS_UDP_TOP_SHARE_PCT="$MON_DNS_UDP_TOP_SHARE_PCT" \
  NETDIAG_MON_DNS_TCP_DNS_OK="$MON_DNS_TCP_DNS_OK" \
  NETDIAG_MON_TCP_OK="$MON_TCP_OK" \
  NETDIAG_MON_TCP_LINES="$MON_TCP_LINES" \
  NETDIAG_MON_WEB_OK="$MON_WEB_OK" \
  NETDIAG_MON_PUBLIC_OK="$MON_PUBLIC_OK" \
  NETDIAG_MON_PUB_IP="$MON_PUB_IP" \
  NETDIAG_MON_PUB_ISP="$MON_PUB_ISP" \
  NETDIAG_MON_PUB_ASN="$MON_PUB_ASN" \
  NETDIAG_MON_PUB_CITY="$MON_PUB_CITY" \
  NETDIAG_MON_PUB_CC="$MON_PUB_CC" \
  NETDIAG_MON_PUB_CC_ISO="$MON_PUB_CC_ISO" \
  NETDIAG_MON_CAPTIVE="$MON_CAPTIVE" \
  NETDIAG_MON_CAPTIVE_URL="$MON_CAPTIVE_URL" \
  NETDIAG_MON_RULES="$MON_RULES" \
  NETDIAG_MON_HOG_REFRESHED="$MON_HOG_REFRESHED" \
  NETDIAG_MON_HOG_OBSERVED_AT="$MON_HOG_OBSERVED_AT" \
  NETDIAG_MON_HOG_APP_NAME="$MON_HOG_APP_NAME" \
  NETDIAG_MON_HOG_APP_BUNDLE="$MON_HOG_APP_BUNDLE" \
  NETDIAG_MON_HOG_PROCESS="$MON_HOG_PROC" \
  NETDIAG_MON_HOG_DIRECTION="$MON_HOG_DIR" \
  NETDIAG_MON_HOG_RATE_MBPS="$MON_HOG_RATE" \
  NETDIAG_MON_HOG_DOMINANCE_PCT="$MON_HOG_DOM_PCT" \
  NETDIAG_MON_HOG_GATEWAY_RTT_MS="$MON_HOG_GW_RTT" \
  NETDIAG_MON_HOG_GATEWAY_JITTER_MS="$MON_HOG_GW_JITTER" \
  NETDIAG_MON_HOG_INTERNET_JITTER_MS="$MON_HOG_INET_JITTER" \
  NETDIAG_MON_CLEARABLE_RULES="$MON_CLEARABLE_RULES" \
  NETDIAG_MON_SEVERITY="$MON_SEVERITY" \
  NETDIAG_MON_MEASUREMENT_STATE="$MON_MEASUREMENT_STATE" \
  NETDIAG_MON_ICMP_FILTERED="$MON_ICMP_FILTERED" \
  NETDIAG_MON_DEGRADED="$MON_DEGRADED" \
  NETDIAG_MON_PAUSED="$MON_PAUSED" \
  NETDIAG_MON_CADENCE_S="$1" \
  NETDIAG_MON_HAVE_PREV="$MON_HAVE_PREV" \
  NETDIAG_MON_PREV_PUB_IP="$MON_PREV_PUB_IP" \
  NETDIAG_MON_PREV_PUB_IPV4="$MON_PREV_PUB_IPV4" \
  NETDIAG_MON_PREV_PUB_IPV6="$MON_PREV_PUB_IPV6" \
  NETDIAG_MON_PREV_PUB_CC="$MON_PREV_PUB_CC" \
  NETDIAG_MON_PREV_PUB_ISP="$MON_PREV_PUB_ISP" \
  NETDIAG_MON_PREV_VPN_ACTIVE="$MON_PREV_VPN_ACTIVE" \
  NETDIAG_MON_PREV_VPN_NAME="$MON_PREV_VPN_NAME" \
  NETDIAG_MON_PREV_SSID="$MON_PREV_SSID" \
  NETDIAG_MON_PREV_BSSID="$MON_PREV_BSSID" \
  NETDIAG_MON_PREV_INTERFACE="$MON_PREV_INTERFACE" \
  NETDIAG_MON_PREV_RULES="$MON_PREV_RULES" \
  NETDIAG_MON_LEFT_NETWORK="$MON_LEFT_NETWORK" \
  NETDIAG_MON_LEFT_LABEL="$MON_LEFT_LABEL" \
  NETDIAG_MON_LEFT_RULES="$MON_LEFT_RULES" \
  NETDIAG_MON_OFFLINE_REASON="$MON_OFFLINE_REASON" \
  NETDIAG_MON_OFFLINE_DOWN_SINCE="$MON_DOWN_SINCE" \
  NETDIAG_MON_OFFLINE_DOWN_DURATION_S="$(( MON_DOWN_SINCE_EPOCH > 0 ? EPOCHSECONDS - MON_DOWN_SINCE_EPOCH : 0 ))" \
  NETDIAG_MON_OFFLINE_PRECURSOR="$MON_OFFLINE_PRECURSOR" \
  NETDIAG_MON_OFFLINE_LAST_NETWORK="$MON_LAST_NETWORK" \
  NETDIAG_MON_AUTO_RECONNECT_REASON="$MON_AR_REASON" \
  NETDIAG_MON_AUTO_RECONNECT_RULE="$MON_AR_RULE" \
  NETDIAG_MON_AUTO_RECONNECT_ATTEMPT="$MON_AR_ATTEMPT" \
  NETDIAG_MON_AUTO_RECONNECT_MAX="$MON_AR_MAX" \
  NETDIAG_MON_CARRY="$MON_CARRY_OUT" \
  NETDIAG_MON_CARRY_NETWORK="$MON_LAST_NETWORK" \
  python3 "$HELPERS_DIR/monitor_sample.py"
}

# ── Loop ─────────────────────────────────────────────────────────────────

# ── Sleep and stall detection ────────────────────────────────────────────
#
# The seconds lost between two consecutive cycles, or empty when the
# elapsed time is within tolerance. $1 = elapsed seconds since the
# previous cycle started, $2 = the cadence that cycle was scheduled at.
#
# The header of this file says the monitor stays dumb about sleep and
# leaves it to the GUI's NSWorkspace notifications. That is right for the
# GUI and wrong for every other consumer: `--monitor` is documented as a
# stream for *any* program, and a laptop lid closed for eight hours emits
# two samples eight hours apart with nothing marking the discontinuity.
# A program reading that stream sees an eight-hour outage that never
# happened — the loss and latency figures either side are both fine, and
# the silence between them is indistinguishable from a dead link.
#
# Reports the elapsed time rather than a boolean, because "how long was I
# not looking" is the question a consumer actually has to answer, and it
# is the difference between a hiccup and an overnight sleep.
#
# Pure: no clock reads, no state. Both inputs come from the caller.
_mon_gap_seconds() {
  local elapsed="${1:-}" cadence="${2:-}"
  case "$elapsed" in ''|*[!0-9]*) return 0 ;; esac
  case "$cadence" in ''|*[!0-9]*|0) return 0 ;; esac
  local tolerance=$((cadence * THRESH_MON_GAP_FACTOR))
  # A short cadence must not shrink the tolerance below a legitimate cycle:
  # the probes take as long at a 2 s cadence as at a 10 s one.
  [ "$tolerance" -ge "$THRESH_MON_GAP_MIN_S" ] || tolerance="$THRESH_MON_GAP_MIN_S"
  [ "$elapsed" -gt "$tolerance" ] || return 0
  printf '%s' "$elapsed"
}

# Interruptible sleep. A bare `sleep` swallows the signal until it returns,
# so a GUI sending SIGTERM would wait up to a full cadence for the process
# to die; backgrounding it and waiting makes the trap fire immediately.
_mon_sleep() {
  # A refresh already requested ends the rest period now, and the flag is
  # left set. Only the top of monitor_run's loop turns it into "every tier
  # is due"; clearing it here, as this once did, consumed the request
  # without acting on it, so a SIGALRM or SIGUSR2 that landed mid-probe
  # produced a probe-less duplicate sample and no early refresh at all.
  if [ "$MON_REFRESH_REQUESTED" -eq 1 ]; then
    return 0
  fi
  # Redirected away from the stream: a background child inherits stdout, and
  # a `sleep` still holding the GUI's pipe after SIGTERM kept the reader from
  # seeing EOF for up to a whole cadence (measured 16.5 s) even though this
  # process had already exited.
  sleep "$1" >/dev/null 2>&1 &
  MON_SLEEP_PID=$!
  wait "$MON_SLEEP_PID" 2>/dev/null || true
  MON_SLEEP_PID=""
}

# End the interruptible sleep now, if one is running. Called from the signal
# handlers: the sleep is ours to kill, and leaving it behind would orphan a
# process for up to one cadence.
_mon_kill_sleep() {
  if [ -n "$MON_SLEEP_PID" ]; then
    kill "$MON_SLEEP_PID" 2>/dev/null || true
  fi
}

# Record that _mon_emit failed, unless a stop was already requested. A
# process-group SIGINT/SIGTERM (Ctrl-C, launchctl stop) also lands on the
# monitor_sample.py child mid-write, so the emit that failed was a
# casualty of the shutdown, not a fault: that is a clean exit 0, as it was
# before the emit failure was made loud. Only a failure with no stop
# pending is a real one (exit 3).
_mon_note_emit_failed() {
  if [ "$MON_STOP" -eq 0 ]; then
    MON_EMIT_FAILED=1
  fi
  return 0
}

# All three are reached via trap, an indirect dispatch static analysis
# can't follow.
# shellcheck disable=SC2317,SC2329
_mon_on_signal() { MON_STOP=1; _mon_kill_sleep; }
# shellcheck disable=SC2317,SC2329
_mon_on_pause()  { MON_PAUSED=1; }
# shellcheck disable=SC2317,SC2329
_mon_on_resume() {
  MON_PAUSED=0
  # A scan or sleep can outlast cached DNS/TCP/radio/public evidence.
  # Refresh every tier before the first post-pause sample is accepted.
  MON_REFRESH_REQUESTED=1
  _mon_loss_reset
  MON_GW_LOSS_STREAK=0 MON_INET_LOSS_STREAK=0
}
# shellcheck disable=SC2317,SC2329
_mon_on_refresh() { MON_REFRESH_REQUESTED=1; }

monitor_run() {
  local now next_fast=0 next_medium=0 next_slow=0 cadence
  local prev_network_id="" prev_network_id_before="" network_changed announced_pause=0
  local link_was_down=0 link_restored
  # Identity-adjacent state last seen by the fast tier, to notice a VPN
  # toggle or a roam. Empty until first observed, so the first cycle (which
  # runs every tier anyway) never counts as a change.
  local seen_vpn_active="" seen_vpn_name="" seen_bssid="" vpn_changed roamed
  local dns_recheck_pending=0
  local inet_crit_forced=0
  MON_EMIT_FAILED=0
  MON_BROWSER_DESYNC_COUNT=0
  _mon_carry_stage "${HOPWATCH_MONITOR_CARRY:-}" "$EPOCHSECONDS" "${HOPWATCH_MONITOR_LAST_NETWORK:-}"
  # Read once; nothing this process starts needs it.
  unset HOPWATCH_MONITOR_LAST_NETWORK
  # Captured once: bash never updates PPID, so this is the pid of whoever
  # started us and stays that way even after re-parenting.
  local parent_pid="$PPID"
  trap _mon_on_signal INT TERM
  trap _mon_on_pause  USR1
  trap _mon_on_resume USR2
  # The GUI uses SIGALRM as a cheap "sample now" nudge after a network
  # transition. Bash's default action is to terminate the monitor, so this
  # must stay an explicit, harmless flag rather than an untrapped signal.
  trap _mon_on_refresh ALRM

  while :; do
    [ "$MON_STOP" -eq 0 ] || break

    # A refresh request interrupts the remainder of the cadence. The signal
    # is intentionally handled between cycles: a probe already in flight
    # must finish and be emitted as a coherent sample before the next one.
    if [ "$MON_REFRESH_REQUESTED" -eq 1 ]; then
      MON_REFRESH_REQUESTED=0
      next_fast=0
      next_medium=0
      next_slow=0
    fi
    # Checked even while paused — a paused monitor whose consumer died is
    # exactly as orphaned as a running one, and rather harder to notice.
    # A parent of MON_INIT_PID means we were started by launchd, or were
    # already orphaned before the loop began; either way there is no
    # meaningful parent left to watch.
    if [ "$parent_pid" -gt "$MON_INIT_PID" ] && ! kill -0 "$parent_pid" 2>/dev/null; then
      break
    fi

    # Paused: probe nothing, emit nothing, but stay alive and responsive.
    # One sample announces the pause so a consumer — or a person watching
    # the stream in a terminal — sees why it went quiet, rather than being
    # left to wonder whether the process died.
    if [ "$MON_PAUSED" -eq 1 ]; then
      if [ "$announced_pause" -eq 0 ]; then
        announced_pause=1
        MON_REFRESHED=""
        # Nothing was measured, so there is no gap to report. Left alone
        # this re-emitted the previous cycle's gap_s, already reported once
        # by the cycle that saw it.
        MON_GAP_S=""
        # A paused sample decides nothing, and a pause is a gap in
        # observation: counters from before it are not evidence now.
        MON_AR_REASON=""; MON_AR_RULE=""; MON_AR_ATTEMPT=0; MON_AR_MAX=0
        _mon_auto_reconnect_reset
        MON_CLEARABLE_RULES=""
        MON_RULES="$MON_PREV_RULES"
        MON_SEQ=$((MON_SEQ + 1))
        _mon_emit "$MONITOR_FAST_INTERVAL" || { _mon_note_emit_failed; break; }
        _mon_snapshot_prev
      fi
      # One second at a time so SIGUSR2 resumes promptly. The trap fires
      # during _mon_sleep's `wait`, so the real latency is immediate; this
      # bound only covers the gap between iterations.
      _mon_sleep 1
      continue
    fi
    announced_pause=0

    now="$EPOCHSECONDS"
    # How long since the previous cycle began, against what that cycle was
    # scheduled for. Computed here rather than after the probes so it
    # excludes the time *this* cycle's own work is about to take. It does
    # include the previous cycle's work (it is start-to-start), which is why
    # _mon_gap_seconds has a floor rather than a pure multiple of the
    # cadence: measuring from the end of the previous cycle instead would
    # miss a sleep that began mid-probe.
    MON_GAP_S=""
    if [ -n "$MON_PREV_CYCLE_TS" ] && [ -n "$MON_PREV_CADENCE" ]; then
      MON_GAP_S="$(_mon_gap_seconds \
        "$((now - MON_PREV_CYCLE_TS))" "$MON_PREV_CADENCE")"
      if [ -n "$MON_GAP_S" ]; then
        # A gap means the machine slept or stalled. Discard pre-sleep packet
        # history so old packets do not dilute or distort the post-wake connection.
        _mon_loss_reset
        MON_GW_LOSS_STREAK=0 MON_INET_LOSS_STREAK=0
        _mon_auto_reconnect_reset
      fi
    fi
    MON_REFRESHED=""
    MON_MEDIUM_FRESH=0
    link_restored=0
    vpn_changed=0
    roamed=0
    network_changed=0

    # Fast tier drives everything: it establishes whether there is a link
    # at all, and the identity the other tiers are scoped to.
    if [ "$now" -ge "$next_fast" ]; then
      MON_REFRESHED+="fast "
      _mon_probe_link
      if [ "$MON_NETWORK_ID" != "$prev_network_id" ]; then
        network_changed=1
        prev_network_id_before="$prev_network_id"
        prev_network_id="$MON_NETWORK_ID"
        # Reset before probing: the first packets on this connection must
        # not be folded into the previous network's rolling windows.
        _mon_loss_reset
        MON_GW_LOSS_STREAK=0 MON_INET_LOSS_STREAK=0
        _mon_conn_reset
        _mon_hog_reset
        _mon_clear_measurements
        # What was firing on the network being left is not carried into the
        # new one, but it has to end somewhere: with no clear for the old
        # network the journal reader kept each of those episodes open to the
        # end of the file, and availability counted the days in between as
        # one outage. Handed to the emit, which journals it against the old
        # network and keeps it out of the stream's `changes`.
        MON_LEFT_NETWORK="$prev_network_id_before"
        MON_LEFT_LABEL="$MON_PREV_NETWORK_LABEL"
        MON_LEFT_RULES="$MON_PREV_RULES"
        MON_PREV_RULES=""
        MON_PREV_PUB_IPV4="" MON_PREV_PUB_IPV6=""
        # Not on the first cycle: every network is "new" to a process that
        # has just started, and that would discard the carried-over attempt.
        [ -z "$prev_network_id_before" ] || _mon_auto_reconnect_reset
      fi
      # Once, on the first cycle: take over what the previous process knew,
      # now that there is a probed link to check it against. After the reset
      # above on purpose — on the first cycle that reset is skipped, and on a
      # later one there is nothing staged.
      _mon_carry_apply
      _mon_probe_vpn
      # A VPN toggle moves the public IP/ISP/country, and the DNS and TCP
      # paths with it; a roam moves RSSI, noise and channel. Left to the
      # timers those readings stay the old ones for up to 300 s / 60 s, so
      # either change pulls the tiers that own them forward. Compared against
      # the last *known* value only (a link-down cycle reads an empty BSSID
      # and must not look like a roam), and nothing extra runs when nothing
      # changed.
      if [ -n "$seen_vpn_active" ] \
         && { [ "$MON_VPN_ACTIVE" != "$seen_vpn_active" ] \
              || [ "$MON_VPN_NAME" != "$seen_vpn_name" ]; }; then
        vpn_changed=1
      fi
      seen_vpn_active="$MON_VPN_ACTIVE"; seen_vpn_name="$MON_VPN_NAME"
      if [ -n "$MON_BSSID" ]; then
        # Same network only: a different network already forces the tiers
        # through network_changed, and its first BSSID is not a roam.
        if [ -n "$seen_bssid" ] && [ "$MON_BSSID" != "$seen_bssid" ] \
           && [ "$MON_NETWORK_ID" = "$prev_network_id" ]; then
          roamed=1
        fi
        seen_bssid="$MON_BSSID"
      fi
      if [ "$MON_LINK_UP" -eq 1 ]; then
        # The cycle after a drop starts with every medium/slow reading
        # cleared (_mon_clear_measurements); refill them now rather than
        # leaving DNS, TCP, Wi-Fi signal and the public identity blank until
        # their timers next come due. Same-network recoveries need this
        # explicitly: network_changed below only fires when the id moved.
        [ "$link_was_down" -eq 1 ] && link_restored=1
        link_was_down=0
        _mon_probe_gateway
        _mon_probe_internet
        _mon_probe_web
        if loss_at_least "$MON_GW_LOSS" "$LOSS_CRIT_PCT"; then
          MON_LAST_GW_LOSS_TIME="$now"
        fi
        if loss_at_least "$MON_INET_LOSS" "$LOSS_CRIT_PCT"; then
          MON_LAST_INET_LOSS_TIME="$now"
        fi
        _mon_note_last_network
        MON_LAST_LINK_TYPE="$MON_IFACE_TYPE"
        MON_DOWN_SINCE=""
        MON_DOWN_SINCE_EPOCH=0
        MON_OFFLINE_PRECURSOR=""
        MON_NOADDR_SINCE_EPOCH=0
      else
        link_was_down=1
        # No link, no valid window: every packet in it predates the drop.
        _mon_loss_reset
        if [ "$MON_DOWN_SINCE_EPOCH" -eq 0 ]; then
          MON_DOWN_SINCE_EPOCH="$now"
          MON_DOWN_SINCE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
          if [ "$MON_LAST_GW_LOSS_TIME" -gt 0 ] && [ $(( now - MON_LAST_GW_LOSS_TIME )) -le "$THRESH_MON_PRECURSOR_S" ]; then
            MON_OFFLINE_PRECURSOR="router-unreachable"
          elif [ "$MON_LAST_INET_LOSS_TIME" -gt 0 ] && [ $(( now - MON_LAST_INET_LOSS_TIME )) -le "$THRESH_MON_PRECURSOR_S" ]; then
            MON_OFFLINE_PRECURSOR="internet-unreachable"
          else
            MON_OFFLINE_PRECURSOR=""
          fi
        fi
        _mon_probe_offline
        _mon_noaddr_track "$now"
      fi
    fi

    # A dead link means nothing to probe. Skipping the other tiers here is
    # the monitor's only power decision, and it is about pointlessness
    # rather than battery: a DNS query with no default route cannot
    # succeed, it can only cost four seconds of timeout per cycle.
    if [ "$MON_LINK_UP" -eq 1 ]; then
      if [ "$now" -ge "$next_medium" ] || [ "$network_changed" -eq 1 ] \
         || [ "$link_restored" -eq 1 ] || [ "$vpn_changed" -eq 1 ] \
         || [ "$roamed" -eq 1 ]; then
        MON_REFRESHED+="medium "
        _mon_probe_dns
        _mon_probe_tcp
        MON_MEDIUM_FRESH=1
        _mon_probe_wifi_signal
        _mon_probe_browser
        next_medium=$((now + MONITOR_MEDIUM_INTERVAL))
      fi
      # The slow tier is the only external call, so it is the only one
      # where being polite matters — but a network change is exactly when
      # its answer has certainly gone stale, so that overrides the timer.
      if [ "$now" -ge "$next_slow" ] || [ "$network_changed" -eq 1 ] \
         || [ "$link_restored" -eq 1 ] || [ "$vpn_changed" -eq 1 ]; then
        MON_REFRESHED+="slow "
        _mon_probe_public
        if [ "${MON_PUBLIC_OK:-0}" -eq 1 ]; then
          next_slow=$((now + MONITOR_SLOW_INTERVAL))
        else
          local retry_slow="$THRESH_MON_PUBLIC_RETRY_S"
          [ "$MONITOR_SLOW_INTERVAL" -lt "$retry_slow" ] && retry_slow="$MONITOR_SLOW_INTERVAL"
          next_slow=$((now + retry_slow))
        fi
      fi
    fi

    # ── Freshness on internet-side loss ───────────────────────────────────
    # The fast tier pings the internet every cycle; the TCP and public
    # probes run on the medium (60 s) and slow (300 s) tiers and are
    # carried over stale between refreshes. A real internet outage —
    # gateway quiet, internet ping at critical loss — therefore reads, for
    # up to a minute, exactly like an ICMP-filtering hotel network: TCP and
    # public still "ok" from before the drop, so _mon_rules concludes
    # ICMP-1 (info) instead of L1 (critical), severity stays info, the
    # menu-bar dot stays green, and no connection-lost alert fires. A
    # manual scan is the only thing that forces fresh probes — which is why
    # alerts appeared only after the user pressed "Check My Connection".
    #
    # Forcing a fresh TCP probe the moment the fast tier sees the outage
    # breaks that stale-data lock within one cycle. If TCP now fails too,
    # _mon_rules names L1 (critical), degraded engages, and the fast tier
    # drops to its 5 s cadence for the duration of the outage. Public is
    # forced the same way so P1/P2 (which gate on MON_PUBLIC_OK) do not sit
    # behind the 300 s slow timer either. Gated on the tier not having
    # already run this cycle, so a cycle that hit the medium/slow timers on
    # its own pays nothing extra, and during a sustained outage the forced
    # path fires only on cycles the scheduled tiers skipped.
    if [ "$MON_LINK_UP" -eq 1 ] \
       && loss_at_least "$MON_INET_LOSS" "$LOSS_CRIT_PCT" \
       && loss_below "$MON_GW_LOSS" "$LOSS_WARN_PCT"; then
      if [ "$inet_crit_forced" -eq 0 ]; then
        inet_crit_forced=1
        if ! printf '%s' "$MON_REFRESHED" | grep -qw medium; then
          MON_REFRESHED+="medium "
          _mon_probe_tcp
          # Deliberately leave MON_MEDIUM_FRESH=0 here: only TCP was probed,
          # not DNS. Setting MON_MEDIUM_FRESH=1 would let _mon_conn_observe
          # recount a stale MON_DNS_OK failure and trigger a spurious recheck.
        fi
        if ! printf '%s' "$MON_REFRESHED" | grep -qw slow; then
          MON_REFRESHED+="slow "
          _mon_probe_public
          if [ "${MON_PUBLIC_OK:-0}" -eq 1 ]; then
            next_slow=$((now + MONITOR_SLOW_INTERVAL))
          else
            local retry_slow="$THRESH_MON_PUBLIC_RETRY_S"
            [ "$MONITOR_SLOW_INTERVAL" -lt "$retry_slow" ] && retry_slow="$MONITOR_SLOW_INTERVAL"
            next_slow=$((now + retry_slow))
          fi
        fi
      fi
    else
      inet_crit_forced=0
    fi

    _mon_probe_hog
    _mon_rules
    # Only a cycle that probed the link decides anything: _mon_auto_reconnect
    # counts consecutive samples, and an iteration that measured nothing is
    # not a sample. It still clears the verdict, so a stale attempt is never
    # re-emitted.
    if [[ "$MON_REFRESHED" == *"fast "* ]]; then
      _mon_auto_reconnect "$now"
    else
      MON_AR_REASON=""; MON_AR_RULE=""; MON_AR_ATTEMPT=0; MON_AR_MAX=0
    fi
    # A failure still waiting for its confirmation is re-probed next cycle
    # rather than after the rest of the 60 s medium interval.
    if [ "$MON_CONN_PENDING" -eq 1 ]; then next_medium=0; fi
    # If a fresh DNS lookup showed elevated latency (>= 200 ms) without being
    # confirmed yet, re-probe once next cycle so a transient wake or cold-cache
    # hiccup does not lock onto the screen for the entire 60 s medium interval.
    if [ "$MON_MEDIUM_FRESH" -eq 1 ] && [ -n "$MON_DNS_MS" ] \
       && is_numeric "$MON_DNS_MS" && [ "$MON_DNS_MS" -ge "$THRESH_DNS_LATENCY_WARN_MS" ] \
       && [ "$dns_recheck_pending" -eq 0 ]; then
      dns_recheck_pending=1
      next_medium=0
    else
      dns_recheck_pending=0
    fi

    cadence="$MONITOR_FAST_INTERVAL"
    [ "$MON_DEGRADED" -eq 1 ] && cadence="$MONITOR_DEGRADED_INTERVAL"
    next_fast=$((now + cadence))

    MON_SEQ=$((MON_SEQ + 1))
    MON_PREV_CYCLE_TS="$now"
    MON_PREV_CADENCE="$cadence"
    # A failed emit usually means stdout is gone — the GUI exited, or a
    # `| head -5` closed the pipe — and there is no one left to talk to. It
    # can equally be monitor_sample.py failing, which looks identical from
    # here, so the stop is reported (stderr, exit 3) rather than passed off
    # as a clean exit 0: a recorder agent that quietly stopped sampling
    # looked exactly like one that had finished.
    _mon_emit "$cadence" || { _mon_note_emit_failed; break; }
    _mon_snapshot_prev

    if [ "$MONITOR_COUNT" -gt 0 ] && [ "$MON_SEQ" -ge "$MONITOR_COUNT" ]; then
      break
    fi
    [ "$MON_STOP" -eq 0 ] || break

    # Sleep only the remainder: the probes themselves take 2-6 s, and
    # sleeping a full interval on top would make the real cadence drift
    # well past what the app's Settings slider claims.
    # Enforce a minimal rest pause (1-2s) so we never hammer the interface
    # in an unthrottled back-to-back loop when probes run close to the cadence.
    local spent remain min_rest=2
    spent=$((EPOCHSECONDS - now))
    remain=$((cadence - spent))
    [ "$cadence" -le 2 ] && min_rest=1
    [ "$remain" -lt "$min_rest" ] && remain="$min_rest"
    _mon_sleep "$remain"
  done
  _mon_kill_sleep
  if [ "$MON_EMIT_FAILED" -eq 1 ]; then
    printf 'hopwatch: monitor stopped: a sample could not be written (the reader closed the stream, or monitor_sample.py failed)\n' >&2
    return 3
  fi
  return 0
}
