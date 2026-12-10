# shellcheck shell=bash
# lib/diagnosis.sh — apply the rule set, accumulate diagnoses, sort by
# severity, and print the Diagnosis section.
#
# Reads:  most module globals (WIFI_*, GW_*, PUBLIC_OK, DNS_OK, MTU_*,
#         IPV6_*, TCP_REACH_*, NTP_*, ARP_*, DHCP_*, WAN_*)
# Writes: DIAG, DIAG_SEV, MOST_LIKELY_ROOT_CAUSE, DIAGNOSIS_LINES,
#         MAX_SEVERITY (indirectly via add_diag)
# Entry:  diagnosis_run
#
# Rule names match docs/DIAGNOSIS-RULES.md. Every numeric cutoff lives in
# lib/thresholds.sh, not inline here, because lib/monitor.sh judges the
# same conditions between scans and the two must never disagree — a
# menu-bar dot that says "unstable" over a report that says "healthy"
# discredits both.

diagnosis_run() {
  # Offers are rebuilt every pass, like DIAG. Recording one runs nothing —
  # see lib/repairs.sh.
  # shellcheck disable=SC2034 # read by lib/output.sh (build_json), which this file never sources
  REPAIR_OFFERS=""
  # A failed metadata request is refuted by actual public traffic. Keep
  # the original public/captive evidence for CP-1, whose interception
  # diagnosis takes precedence over the wider-outage rules.
  local _public_traffic_ok="$PUBLIC_OK"
  if [ "${TCP_REACH_ANY_OK:-0}" -eq 1 ] \
     || loss_below "${INET_LOSS:-}" "$THRESH_ICMP_TOTAL_LOSS_PCT" \
     || loss_below "${INET_LOSS_ALT:-}" "$THRESH_ICMP_TOTAL_LOSS_PCT"; then
    _public_traffic_ok=1
  fi
  # N1 / N1c — no usable network. Every rule below keys off a measurement
  # that only exists once there IS a link, so without this the most basic
  # failure mode (WiFi off, cable unplugged) fired zero rules and the run
  # ended with "Nothing obviously wrong — your network looks healthy" and
  # exit 0, on a machine with no network whatsoever.
  #
  # The split exists because those two sentences describe opposite
  # situations and N1 used to say the first one in both. "No default
  # route" was read as "nothing is connected", so a Mac sitting on a hotel
  # network at a strong signal with a valid DHCP lease was told it "isn't
  # joined to a WiFi network and has no working ethernet link" — while the
  # same report, three lines higher, printed the SSID and the signal
  # strength. LINK_UP (lib/linkstate.sh) is what tells them apart.
  #
  # N1c leads with the sign-in page rather than listing causes evenly,
  # because among networks that hand out an address and withhold a route
  # the portal is far and away the most common, and it is the only cause
  # with an action the user can take right now. The other causes follow in
  # the same sentence — the rule states what was observed, then what to
  # try, and never claims a portal was detected. CP-1 below is the rule
  # that gets to make that claim, and only when the probe confirms it.
  # V6-3 heads this chain, and that placement is the entire point of the
  # rule. netdiag's GATEWAY comes from `route -n get default`, which is
  # IPv4 — so a network that is IPv6-only *by design* leaves it empty and
  # falls into N1c ("joined with no route out") or N1 ("no network
  # connection at all"). Both are critical, both exit 2, and both are
  # false on a network that is working exactly as intended and carrying
  # the user's traffic perfectly well.
  #
  # V6-1 is the mirror of this and has existed for versions: broken IPv6
  # alongside working IPv4. This direction had no rule at all.
  #
  # The guard demands IPv6 be *proven* — a global address is not enough,
  # since V6-1 exists precisely because half-configured IPv6 is common.
  # A real TCP connection plus a working AAAA lookup is what says this
  # network carries traffic; without both, an absent IPv4 gateway is a
  # genuine outage and N1/N1c should go on saying so.
  if [ "${IPV6_ONLY:-0}" -eq 1 ]; then
    local _xlat=""
    [ "${IPV6_CLAT:-0}" -eq 1 ] && _xlat=" Your Mac has already set up the translation it needs, so older apps and sites that only speak the old protocol keep working."
    add_diag info V6-3 "This network runs on the modern internet protocol (IPv6) only — there is no old-style (IPv4) address here, and that is by design rather than a fault. It is normal on some mobile networks, universities and newer corporate networks.${_xlat} Everything checked out fine over IPv6. If a specific app misbehaves, it is likely one that has not been updated for this kind of network; nothing on your end needs fixing."
  elif [ -z "$GATEWAY" ] && [ "${LINK_UP:-0}" -eq 1 ]; then
    local _where _router_hint
    if [ "${IS_WIFI:-0}" -eq 1 ] && [ -n "${WIFI_SSID:-}" ] && [ "$WIFI_SSID" != "<redacted>" ]; then
      _where="You're connected to the WiFi network \"$WIFI_SSID\""
    elif [ "${IS_WIFI:-0}" -eq 1 ]; then
      _where="You're connected to WiFi"
    else
      _where="Your ethernet cable is connected"
    fi
    _router_hint="ask the network's owner"
    [ -n "${LINK_DHCP_ROUTER:-}" ] && _router_hint="try http://${LINK_DHCP_ROUTER} in a browser"
    add_diag critical N1c "$_where and it gave your Mac an address, but no way out to the internet. Networks in hotels, airports, cafés and offices usually do this until you open a browser and pass their sign-in or terms page — so start there: $_router_hint. If there's no sign-in page, the network handed out an address without a working route, and only its owner can fix that."
    if declare -f repair_offer >/dev/null 2>&1; then
      repair_offer N1c open-sign-in "Open Sign-in Page"
    fi
  elif [ -z "$GATEWAY" ] && [ "${LINK_SELF_ASSIGNED:-0}" -eq 1 ]; then
    # DH-3 — joined, but nothing answered the request for an address, so
    # macOS made one up. It sits between N1c and N1 and is a third thing
    # from both: N1c has a real lease and no route, N1 has no link at all,
    # and this has a link and no lease.
    #
    # Before LINK_SELF_ASSIGNED existed this fell through to N1 and told
    # the user their Mac "has no network connection at all — nothing is
    # joined", on a machine that is associated at full signal. The cause
    # and the fix are both entirely different, so the wrong rule here
    # sends the user to check a cable that is fine.
    local _joined _fix
    if [ "${IS_WIFI:-0}" -eq 1 ] && [ -n "${WIFI_SSID:-}" ] && [ "$WIFI_SSID" != "<redacted>" ]; then
      _joined="Your Mac is connected to the WiFi network \"$WIFI_SSID\""
      _fix="Turning WiFi off and on again, or forgetting and rejoining the network, makes your Mac ask again"
    elif [ "${IS_WIFI:-0}" -eq 1 ]; then
      _joined="Your Mac is connected to WiFi"
      _fix="Turning WiFi off and on again makes your Mac ask for an address again"
    else
      _joined="Your ethernet cable is carrying a link"
      _fix="Unplugging and replugging the cable makes your Mac ask for an address again"
    fi
    add_diag critical DH-3 "$_joined, but the network never gave it an address — so your Mac assigned itself a placeholder one (${LINK_IP:-a self-assigned address}) that can't reach anything. This is almost always the router's address service (DHCP) being down, out of addresses, or still starting up after a reboot. $_fix; if that doesn't work, restart the router. Nothing will work until the network hands out a real address."
    if declare -f repair_offer >/dev/null 2>&1 && [ "${IS_WIFI:-0}" -eq 1 ]; then
      repair_offer DH-3 reconnect-wifi "Reconnect Wi-Fi"
    fi
  elif [ -z "$GATEWAY" ]; then
    add_diag critical N1 "Your Mac has no network connection at all — nothing is joined and no cable is carrying a link. Turn WiFi on and pick a network, or check that the ethernet cable is seated at both ends. Nothing else can be diagnosed until this is fixed."
    if [ "${OFFLINE_REASON:-}" = "wifi-off" ] || [ "${MON_OFFLINE_REASON:-}" = "wifi-off" ]; then
      add_diag critical WF-1 "The Wi-Fi radio on this Mac is switched off while no other network interface carries a connection. Turn Wi-Fi on to reconnect."
      if declare -f repair_offer >/dev/null 2>&1; then
        repair_offer WF-1 reconnect-wifi "Reconnect Wi-Fi"
      fi
    elif [ "${OFFLINE_REASON:-}" = "wifi-not-joined" ] || [ "${MON_OFFLINE_REASON:-}" = "wifi-not-joined" ]; then
      add_diag critical WJ-1 "Your Mac is not connected to any Wi-Fi network even though the Wi-Fi radio is on. Pick a network in Wi-Fi settings or toggle Wi-Fi to prompt it to reconnect."
      if declare -f repair_offer >/dev/null 2>&1; then
        repair_offer WJ-1 reconnect-wifi "Reconnect Wi-Fi"
      fi
    fi
  elif [ "${PUBLIC_CHECKED:-0}" -eq 1 ] && [ "$_public_traffic_ok" -eq 0 ] \
       && [ "${CAPTIVE_PORTAL:-0}" -eq 0 ] && [ -z "$GW_LOSS" ]; then
    # Reachable only from a focused run (--mtu-only), where the gateway
    # section is skipped so P1/P2 below can't evaluate. PUBLIC_CHECKED
    # gates it because --wifi-only never runs public_run at all, and the
    # untouched PUBLIC_OK=0 default made this critical fire — exit 2 — on
    # a network whose internet was fine.
    local _rerun="Re-run plain \`hopwatch\`"
    [ -n "${FOCUS:-}" ] && _rerun="$_rerun (without --${FOCUS}-only)"
    add_diag critical N1b "Your Mac has a router but nothing on the public internet responded. $_rerun for a full picture — it will tell you whether the problem is your router, your ISP, or DNS."
  fi

  # W1/W2/WS-1 — WiFi conditions that are worth reporting even when they
  # have not yet caused packet loss. These rules used to be documented and
  # catalogued but never emitted, so a weak signal or crowded channel could
  # appear in the measurements with no actionable diagnosis.
  if [ "$IS_WIFI" -eq 1 ] && [ -n "$WIFI_RSSI" ] \
     && is_numeric "$WIFI_RSSI" \
     && [ "$WIFI_RSSI" -lt "$THRESH_WIFI_RSSI_WEAK_DBM" ]; then
    add_diag warn W1 "Your WiFi signal is weak (${WIFI_RSSI} dBm), which can cause retransmissions, latency spikes, and dropouts. Move closer to the router, switch to a nearer access point, or try the other WiFi band."
  fi
  if [ "$IS_WIFI" -eq 1 ] && [ -n "$WIFI_SNR" ] \
     && is_numeric "$WIFI_SNR" \
     && [ "$WIFI_SNR" -lt "$THRESH_WIFI_SNR_LOW_DB" ]; then
    add_diag warn W2 "Your WiFi signal is being overwhelmed by interference (SNR ${WIFI_SNR} dB). Try a less crowded channel or move the router away from sources of radio interference."
  fi
  if [ "$IS_WIFI" -eq 1 ] && [ -n "$WIFI_SCAN_CURRENT_CHANNEL_NEIGHBORS" ] \
     && is_numeric "$WIFI_SCAN_CURRENT_CHANNEL_NEIGHBORS" \
     && [ "$WIFI_SCAN_CURRENT_CHANNEL_NEIGHBORS" -gt "$THRESH_WIFI_CHANNEL_NEIGHBOURS" ]; then
    add_diag warn WS-1 "Your WiFi channel is crowded (${WIFI_SCAN_CURRENT_CHANNEL_NEIGHBORS} neighbouring networks). If performance is inconsistent, choose a less busy channel or let the router select one automatically."
  fi
  if [ "$IS_WIFI" -eq 1 ] && [ "${WIFI_MULTI_AP:-0}" -eq 1 ] \
     && [ -n "$WIFI_RSSI" ] && is_numeric "$WIFI_RSSI" \
     && [ "$WIFI_RSSI" -le "$THRESH_WIFI_STICKY_MAX_RSSI" ] \
     && [ -n "$WIFI_CANDIDATE_RSSI" ] && is_numeric "$WIFI_CANDIDATE_RSSI" \
     && [ "$WIFI_CANDIDATE_RSSI" -ge "$THRESH_WIFI_STICKY_CANDIDATE_MIN_RSSI" ] \
     && [ -n "$WIFI_SSID" ] && [ "$WIFI_SSID" != "<redacted>" ] \
     && [ "${WIFI_CANDIDATE_SSID:-$WIFI_SSID}" = "$WIFI_SSID" ] \
     && { [ -z "${WIFI_CANDIDATE_BSSID:-}" ] || [ "${WIFI_CANDIDATE_BSSID:-}" != "${WIFI_BSSID:-}" ]; }; then
    local _sticky_delta=$(( WIFI_CANDIDATE_RSSI - WIFI_RSSI ))
    if [ "$_sticky_delta" -ge "$THRESH_WIFI_STICKY_DELTA_DBM" ]; then
      add_diag info W3 "Your Mac is connected to a distant access point (${WIFI_RSSI} dBm) while a closer access point on \"${WIFI_SSID}\" is available (${WIFI_CANDIDATE_RSSI} dBm, ${_sticky_delta} dBm stronger). Toggle Wi-Fi off and back on to associate with the closer access point."
    fi
  fi

  # W6 — suboptimal Wi-Fi band trapping: connected to 2.4 GHz when 5 GHz is available
  if [ "$IS_WIFI" -eq 1 ] && [ -n "$WIFI_SSID" ] && [ "$WIFI_SSID" != "<redacted>" ] \
     && [ -n "$WIFI_CANDIDATE_5GHZ_RSSI" ] && is_numeric "$WIFI_CANDIDATE_5GHZ_RSSI" \
     && [ "$WIFI_CANDIDATE_5GHZ_RSSI" -ge "$THRESH_WIFI_BAND_5GHZ_MIN_RSSI" ] \
     && [ -n "$WIFI_RSSI" ] && is_numeric "$WIFI_RSSI" \
     && { [ -z "${WIFI_CANDIDATE_5GHZ_BSSID:-}" ] || [ "${WIFI_CANDIDATE_5GHZ_BSSID:-}" != "${WIFI_BSSID:-}" ]; }; then
    local _cur_ch="${WIFI_CHAN:-${WIFI_SCAN_CURRENT_CHANNEL:-}}"
    local _cur_band="${WIFI_SCAN_CURRENT_BAND:-}"
    local _cur_ch_num="${_cur_ch%% *}"
    local _is_24ghz=0
    if [ -n "$_cur_band" ]; then
      case "$_cur_band" in
        *5*|*6*) _is_24ghz=0 ;;
        *2*)     _is_24ghz=1 ;;
      esac
    elif [[ "$_cur_ch" =~ (5|6)[[:space:]]*GHz ]]; then
      _is_24ghz=0
    elif [ -n "$_cur_ch_num" ] && is_numeric "$_cur_ch_num" \
       && [ "$_cur_ch_num" -ge "$THRESH_WIFI_24GHZ_MIN_CHANNEL" ] \
       && [ "$_cur_ch_num" -le "$THRESH_WIFI_24GHZ_MAX_CHANNEL" ]; then
      _is_24ghz=1
    fi
    if [ "$_is_24ghz" -eq 1 ]; then
      local _band_delta=$(( WIFI_RSSI - WIFI_CANDIDATE_5GHZ_RSSI ))
      if [ "$_band_delta" -le "$THRESH_WIFI_BAND_TRAP_MAX_DELTA_DBM" ]; then
        local _tx_str=""
        local _ch_disp="channel ${_cur_ch_num:-2.4 GHz}"
        if [ -n "${WIFI_TX:-}" ] && is_numeric "${WIFI_TX:-}"; then
          _tx_str=", ${WIFI_TX} Mbps"
        fi
        if [ -n "${WIFI_TX:-}" ] && is_numeric "${WIFI_TX:-}" && [ "$WIFI_TX" -le "$THRESH_WIFI_BAND_TRAP_WARN_TX_MBPS" ]; then
          add_diag warn W6 "Your Mac is connected to the 2.4 GHz band (${_ch_disp}${_tx_str}) while a faster 5 GHz band on \"${WIFI_SSID}\" is available with strong signal (${WIFI_CANDIDATE_5GHZ_RSSI} dBm). Toggling Wi-Fi off and back on will prompt your Mac to join 5 GHz."
        else
          add_diag info W6 "Your Mac is connected to the 2.4 GHz band (${_ch_disp}${_tx_str}) while a faster 5 GHz band on \"${WIFI_SSID}\" is available with strong signal (${WIFI_CANDIDATE_5GHZ_RSSI} dBm). Toggling Wi-Fi off and back on will prompt your Mac to join 5 GHz."
        fi
      fi
    fi
  fi

  # W4 — Wi-Fi rate collapse: negotiated transmit rate collapsed despite strong RSSI.
  if [ "$IS_WIFI" -eq 1 ] && [ -n "${WIFI_TX:-}" ] && is_numeric "${WIFI_TX:-}" \
     && [ -n "${WIFI_RSSI:-}" ] && is_numeric "${WIFI_RSSI:-}" \
     && [ "$WIFI_RSSI" -ge "$THRESH_WIFI_COLLAPSE_MIN_RSSI" ] \
     && [ "$WIFI_TX" -lt "$THRESH_WIFI_TX_COLLAPSE_MBPS" ]; then
    add_diag warn W4 "Your Wi-Fi signal power reads strong (${WIFI_RSSI} dBm), but your negotiated transmit rate has collapsed to ${WIFI_TX} Mbps due to physical obstacles or radio interference. Moving closer to your router will restore full throughput."
  fi

  # AWDL-1 — Apple Wireless Direct Link channel hopping: periodic latency spikes
  if [ "$IS_WIFI" -eq 1 ] && [ "${WIFI_AWDL_ACTIVE:-0}" -eq 1 ] \
     && loss_below "$GW_LOSS" "$LOSS_WARN_PCT" \
     && [ -n "${GW_LATENCY:-}" ] && is_numeric "$GW_LATENCY" \
     && [ "${GW_LATENCY%.*}" -le "$THRESH_AWDL_BASE_RTT_MAX_MS" ] \
     && { { [ -n "${GW_RTT_MAX:-}" ] && is_numeric "$GW_RTT_MAX" && [ "${GW_RTT_MAX%.*}" -ge "$THRESH_AWDL_SPIKE_RTT_MIN_MS" ]; } \
       || { [ -n "${GW_JITTER:-}" ] && is_numeric "$GW_JITTER" && [ "${GW_JITTER%.*}" -ge "$THRESH_AWDL_JITTER_MIN_MS" ]; }; }; then
    local _awdl_disp="${GW_RTT_MAX:-${GW_JITTER}}"
    add_diag warn AWDL-1 "Periodic latency spikes (up to ${_awdl_disp%.*} ms) detected matching Apple Wireless Direct Link (AirDrop/Sidecar) channel hopping. Base router ping is fast (${GW_LATENCY} ms avg), but periodic background channel scans stall packets. If experiencing video call freezes or audio stutter, set AirDrop to 'Receiving Off' in Control Center or disconnect Sidecar."
  fi

  # TCP-1 — TCP works, ICMP is filtered. Decided before G1/G2/G3 because it
  # decides whether they fire at all, and mirrored exactly in
  # lib/monitor.sh's _mon_rules (tests/test_monitor.bats holds the two to
  # the same rule set for the same link).
  #
  # Both used to fire together, which put "reboot the router (unplug it for
  # 30 seconds)" and "the network is up; don't worry about the ping numbers
  # above" in one report, let the critical one own the headline, and exited
  # 2 on every hotel and corporate network. TCP reaching 1.1.1.1:443 means
  # packets are crossing the gateway, so the gateway is forwarding and
  # merely declining to answer pings itself — and THRESH_ICMP_FILTERED_LOSS_PCT
  # is deliberately set well above LOSS_CRIT_PCT so that inference is safe.
  # No figure is lost: TCP-1's own prose quotes the gateway loss.
  #
  # The inference holds only while nothing but the gateway's own replies is
  # missing. TCP connects through 60% loss because it retransmits, so when
  # the internet-side pings are lossy too the loss is on the forwarded path
  # and TCP-1 must stay silent (G1/G2/G3 then judge it) — see
  # loss_corroborates_gateway in lib/common.sh. Unmeasured internet loss
  # (--quick) leaves the inference as it was.
  local _gw_icmp_filtered=0
  if [ "$TCP_REACH_ANY_OK" -eq 1 ] && loss_at_least "$GW_LOSS" "$THRESH_ICMP_FILTERED_LOSS_PCT" \
     && ! loss_corroborates_gateway "$INET_LOSS" "$INET_LOSS_ALT"; then
    _gw_icmp_filtered=1
    add_diag info TCP-1 "Actual connections work fine, only the \"ping\" tests fail (${GW_LOSS}% loss to the gateway) — something on the path is blocking pings but not real traffic. Common on hotel WiFi, corporate networks, and some ISPs. The network is up; don't worry about the ping numbers above."
  fi

  # ETH-1 / ETH-2 — the wired link negotiated badly. Decided *before*
  # G1/G2/G3 because a half-duplex link is a cause of gateway loss, and
  # G2's headline advice ("reboot the router") is wrong when it is: the
  # box is fine and the negotiation is not.
  #
  # Both compare two measured values rather than testing a cutoff, so
  # neither needs a threshold: "100 Mb/s" is only a fault relative to a
  # port that can do more, and half duplex is only a fault on a port that
  # advertises full. On a genuinely 100 Mb/s half-duplex-only adapter both
  # stay quiet, because there both numbers are simply the truth.
  local _eth_half=0
  if [ -n "${LINK_MEDIA_MBPS:-}" ] && is_numeric "${LINK_MEDIA_MBPS:-}"; then
    if [ "${LINK_DUPLEX:-}" = "half" ] \
       && [ "${LINK_MEDIA_FULL_DUPLEX_CAPABLE:-0}" -eq 1 ]; then
      _eth_half=1
      add_diag critical ETH-2 "Your ethernet connection has settled on half-duplex — it can only send or receive at any one moment, not both — even though this port supports doing both at once. That causes collisions and heavy packet loss, and it looks exactly like a failing router. It's a failed negotiation, usually because one end (a switch port, or the Mac's own settings) is pinned to a fixed speed instead of automatic. Set both ends back to automatic, and swap the cable if that doesn't take."
    fi
    if [ -n "${LINK_MEDIA_MAX_MBPS:-}" ] && is_numeric "${LINK_MEDIA_MAX_MBPS:-}" \
       && [ "$LINK_MEDIA_MBPS" -lt "$LINK_MEDIA_MAX_MBPS" ]; then
      add_diag warn ETH-1 "Your ethernet connection negotiated ${LINK_MEDIA_MBPS} Mb/s, but this port can do ${LINK_MEDIA_MAX_MBPS} Mb/s — so something is holding the link below what it's capable of, and no speed test can exceed that ceiling no matter how fast your internet plan is. A damaged or low-grade cable is the usual cause (a broken pair drops a gigabit link to a hundred), followed by a cheap dock or hub in the path. Try a different cable, and plug straight into the router if you can."
    fi
  fi

  # G1/G2/G3 — gateway loss. All three describe trouble on the connection
  # between the Mac and the router *inside the home* — never the ISP or the
  # wider internet — and say so in plain words, because a reader who
  # doesn't know the difference between "router" and "internet" reads any
  # mention of packet loss as "my internet is down". Each names the most
  # likely cause too: Wi-Fi signal/interference, asymmetric link, or on
  # ethernet, the cable/port — mirrored from the same branch G3 uses below.
  #
  # G2 over a strong Wi-Fi signal (THRESH_WIFI_ASYMMETRIC_MIN_RSSI) used to be a separate
  # warn-severity rule, W5, that suppressed G2. That made this engine say
  # "warn" for a link lib/monitor.sh called critical — a red dot over an
  # amber report — and let a hypothesis about the cause lower the severity
  # of a measured fact. Loss at or over THRESH_GW_LOSS_CRIT_PCT is critical
  # whatever the cause; the strong signal now only picks G2's cause sentence.
  # W5 is retired and no longer fires (docs/DIAGNOSIS-RULES.md#w5).
  if [ "$_gw_icmp_filtered" -eq 1 ]; then
    : # TCP-1 has already described this link.
  elif [ "${CAPTIVE_PORTAL:-0}" -eq 1 ]; then
    : # CP-1 owns the portal case. Router loss on an unauthenticated captive
      # network is an artifact of the portal firewalling/dropping packets or
      # dropping ICMP to the gateway, not a failing home router.
  elif loss_at_least "$GW_LOSS" "$THRESH_GW_LOSS_CRIT_PCT"; then
    if [ -n "$WIFI_RSSI" ] && is_numeric "$WIFI_RSSI" && [ "$WIFI_RSSI" -le "$THRESH_WIFI_RSSI_G1_DBM" ]; then
      add_diag critical G1 "Your Mac is losing ${GW_LOSS}% of the packets it sends to your router — the box that gives you internet in your home — not out on the wider internet. Your Wi-Fi signal here is weak (${WIFI_RSSI} dBm), which is almost certainly the cause. Try moving closer to the router, or switching to a closer access point if you have one."
    elif [ "$_eth_half" -eq 1 ]; then
      # ETH-2 already named the cause. Repeating "reboot the router" here
      # would send the user to power-cycle a box that is working, so this
      # branch states the loss and points at the diagnosis that explains
      # it rather than offering a second, contradictory fix.
      add_diag critical G2 "Your Mac is losing ${GW_LOSS}% of the packets it sends to your router — the box that gives you internet in your home — not out on the wider internet or with your provider. That is what the half-duplex ethernet link above causes, so fix the negotiation first rather than the router; collisions on a half-duplex link produce exactly this."
    elif [ "$IS_WIFI" -eq 1 ] && [ -n "$WIFI_RSSI" ] && is_numeric "$WIFI_RSSI" \
         && [ "$WIFI_RSSI" -ge "$THRESH_WIFI_ASYMMETRIC_MIN_RSSI" ]; then
      add_diag critical G2 "Your Mac is losing ${GW_LOSS}% of the packets it sends to your router — the box that gives you internet in your home — not out on the wider internet or with your provider. Because the Wi-Fi signal your Mac hears from the router is strong (${WIFI_RSSI} dBm), wireless distance is ruled out: the router or access point hardware itself is overloaded, stalling, or rebooting (or, on hotel and guest networks that block router pings, the upstream provider connection is failing). Try rebooting the router (unplug it for 30 seconds, then plug it back in)."
    else
      add_diag critical G2 "Your Mac is losing ${GW_LOSS}% of the packets it sends to your router — the box that gives you internet in your home — not out on the wider internet or with your provider. Try rebooting the router (unplug it for 30 seconds, then plug it back in) or moving closer to it; on ethernet, check the cable."
    fi
  elif loss_at_least "$GW_LOSS" "$LOSS_WARN_PCT"; then
    # G3 — the band under G1's critical floor. The cause sentence branches
    # exactly like G1/G2 above: a weak signal (or, where it was actually
    # measured, a low SNR) is blamed on the signal; a good signal still
    # points at Wi-Fi interference, the most common cause at this level;
    # ethernet points at the cable or the switch port.
    local _g3_cause
    if [ "$IS_WIFI" -eq 1 ] \
       && { { [ -n "$WIFI_RSSI" ] && is_numeric "$WIFI_RSSI" && [ "$WIFI_RSSI" -le "$THRESH_WIFI_RSSI_WEAK_DBM" ]; } \
         || { [ -n "$WIFI_SNR" ]  && is_numeric "$WIFI_SNR"  && [ "$WIFI_SNR" -lt "$THRESH_WIFI_SNR_LOW_DB" ]; }; }; then
      _g3_cause="Your Wi-Fi signal here is weak, which is the likely cause — try moving closer to the router, or switching to a less crowded band or channel."
    elif [ "$IS_WIFI" -eq 1 ]; then
      _g3_cause="Even with a good signal, Wi-Fi interference — from microwaves, neighboring networks, or distance — is the most common cause at this level; restarting the router can help if it keeps happening."
    elif [ "$_eth_half" -eq 1 ]; then
      _g3_cause="The half-duplex ethernet link above is the likely cause — collisions on a half-duplex link produce exactly this — so fix the negotiation before suspecting anything else."
    else
      _g3_cause="On ethernet this usually points to the cable or the port — try reseating or swapping the cable."
    fi
    add_diag warn G3 "Your Mac is losing about ${GW_LOSS}% of the packets it sends to your router — the box that gives you internet in your home — not to the wider internet, so your internet service itself looks fine from here. It's not enough to break the connection outright, but pages can stall for a second and calls can break up. $_g3_cause"
  fi

  # CP-1 — a captive portal is intercepting this network. Two literal
  # call sites rather than one with a variable severity: every add_diag
  # site in this tree passes its severity as a literal token, and
  # tests/test_rules_catalog.bats extracts them by regex to prove the
  # catalog matches the code.
  #
  # This rule existed for months with no scan call site at all. It lived
  # only in lib/monitor.sh, and docs/DIAGNOSIS-RULES.md argued a scan
  # didn't need one "because P1/P2 fire anyway". They do — and what they
  # say is "almost certainly an outage on your ISP's side, check their
  # status page or call support", which is exactly wrong on a hotel
  # network and sends the user to phone a company that is working fine.
  if [ "${CAPTIVE_PORTAL:-0}" -eq 1 ]; then
    if [ "$PUBLIC_OK" -eq 0 ]; then
      add_diag critical CP-1 "This network wants you to sign in before it will let you online — the check for internet access came back intercepted (HTTP ${CAPTIVE_PORTAL_CODE:-?}) rather than answered. Open a browser and load any plain http:// address; the network's sign-in or terms page should appear. Nothing else will work until you accept it. There is nothing wrong with your Mac, your router, or your internet provider."
    else
      add_diag warn CP-1 "This network is intercepting web requests to show a sign-in or terms page (HTTP ${CAPTIVE_PORTAL_CODE:-?}), even though traffic is currently getting through. Expect connections to break when its session expires — open a browser and complete the page to be safe."
    fi
    # The one fix for a portal is to complete its page. Guarded because the
    # bats suite sources this file without lib/repairs.sh.
    if declare -f repair_offer >/dev/null 2>&1; then
      repair_offer CP-1 open-sign-in ""
    fi
  fi

  # P1/P2 — public unreachable. The gateway guard was `== 0` exactly until
  # G3 landed, which left a hole: an outage measured alongside 8% gateway
  # loss matched neither P1/P2 (loss was not 0) nor G1/G2 (loss was under
  # 20), so a total loss of internet produced no diagnosis at all. The
  # guard now means "the router is not the problem", not "the router is
  # flawless".
  #
  # CP-1 above owns the portal case. Without this guard both fire, and P1's
  # "call your ISP" outranks the one instruction that actually works.
  if [ "${PUBLIC_CHECKED:-0}" -eq 1 ] && [ "$_public_traffic_ok" -eq 0 ] \
     && [ "${CAPTIVE_PORTAL:-0}" -eq 0 ] \
     && loss_below "$GW_LOSS" "$THRESH_GW_LOSS_CRIT_PCT"; then
    if [ "$DNS_OK" -eq 0 ]; then
      add_diag critical P1 "Your local network is working but the wider internet is unreachable, and name lookups are also failing — likely a DNS or upstream-ISP outage. Try opening http://1.1.1.1 in a browser: if it loads, the problem is DNS; if not, it's the ISP."
    else
      add_diag critical P2 "Your local network is healthy and name lookups work, but no public website responds — almost certainly an outage on your ISP's side. Check their status page or call support."
    fi
  fi

  # SOCK-1 — this Mac cannot open a UDP socket, so it cannot ask any DNS
  # server anything. Decided before D1/D2/D5 because it voids them: every
  # one of those rules reads "the resolver did not answer" off an empty
  # dig, and with no socket an empty dig says nothing about the resolver.
  # On 2026-10-07 that produced "your DNS server is flaky, restart your
  # router" for over an hour, advice that could not work. dns_probe
  # (lib/common.sh) sets DNS_LOCAL_FAIL only after the kernel refuses a
  # bind or dig says so itself, so a merely silent resolver never lands
  # here. The same check runs in lib/monitor.sh.
  local _sock_fault=0
  if [ "${DNS_LOCAL_FAIL:-0}" -eq 1 ]; then
    _sock_fault=1
    local _sock_name="" _sock_n="" _sock_clause=" Restart this Mac." _sock_tech _sock_tcp
    local _sock_app_bundle="" _sock_app_name=""
    IFS='|' read -r _sock_name _ _sock_n <<<"$(printf '%s\n' "${DNS_UDP_HOLDERS:-}" | head -1)"
    # Name an app only when it holds enough of the sockets to be the cause
    # (THRESH_SOCK_HOLDER_SHARE_PCT) AND it resolves to a regular GUI app
    # the user can quit (dns_resolve_gui_app: lsof's process name is
    # truncated and is not something an app can be asked to quit by). A
    # system process the user cannot see may be the real holder; lsof
    # without root shows only their own. Anything else says "restart", and
    # offers exactly that below — the sentence and the button must agree.
    if [ -n "$_sock_name" ] && [ -n "${DNS_UDP_TOP_APP_BUNDLE:-}" ] \
       && is_numeric "${DNS_UDP_TOP_SHARE_PCT:-}" \
       && [ "$DNS_UDP_TOP_SHARE_PCT" -ge "$THRESH_SOCK_HOLDER_SHARE_PCT" ]; then
      _sock_app_bundle="$DNS_UDP_TOP_APP_BUNDLE"
      _sock_app_name="${DNS_UDP_TOP_APP_NAME:-$_sock_name}"
      _sock_clause=" Quit ${_sock_app_name} (it is holding ${_sock_n} connections open), or restart this Mac."
    fi
    case "${DNS_TCP_DNS_OK:-}" in
      1) _sock_tcp="; lookups over TCP still work" ;;
      0) _sock_tcp="; lookups over TCP failed too" ;;
      *) _sock_tcp="" ;;
    esac
    _sock_tech="technical: the system refused a new UDP socket (${DNS_LOCAL_BIND:-dig reported a bind error}); ${DNS_UDP_SOCKETS:-an unknown number of} UDP sockets are open${_sock_tcp}"
    add_diag critical SOCK-1 "This Mac has run out of room to make new network connections, so it can't look up website names. That is a fault on this Mac itself, not in your Wi-Fi, router or internet service, so restarting the router will not help.${_sock_clause} (${_sock_tech})"
    if declare -f repair_offer >/dev/null 2>&1; then
      if [ -n "$_sock_app_bundle" ]; then
        repair_offer SOCK-1 quit-app "$_sock_app_name" "bundle_id=${_sock_app_bundle}"
      else
        repair_offer SOCK-1 restart-mac ""
      fi
    fi
  fi

  # CONN-1 — new outbound connections are being refused or dropped while
  # ping is clean. Decided after SOCK-1 and before D6/D1/D5 because it voids
  # them: on 2026-10-08 this Mac's own torrent client flooded the router with
  # new flows, UDP DNS to two unrelated resolvers timed out ~10% of the time
  # and TCP/443 connects were "refused" in 10-40 ms ~60% of the time, with
  # 0% ping loss throughout. That read as "your DNS server is flaky" one
  # moment and "port 443 is blocked" the next, each a verdict on one probe of
  # a single fault, and each naming a cause nobody had measured.
  #
  # Fires on either of two observations, both about name lookups that were
  # *partly* answered (a run in which nothing answered is D1/D2/D5's, not
  # this rule's):
  #   * one name went unanswered by independent resolvers at once, or
  #   * some lookup failed and a TCP/443 connect to a bare IP address did too.
  # And only while ping is clean to the router and to both internet targets
  # (an unmeasured internet leg does not count against it, so the quick check
  # can reach this rule), real traffic is getting through, and neither SOCK-1
  # nor a captive portal owns the symptom. P1/P2 own "nothing gets through",
  # G*/L* own lossy links, TCP-1/ICMP-1 own filtered ping.
  local _conn_fault=0 _cn_total=0 _cn_fail=0 _cn_ok=0 _cn_together=0
  local _cn_tcp_fail=0 _cn_tcp_total=0
  if [ "$_sock_fault" -eq 0 ] && [ "${CAPTIVE_PORTAL:-0}" -eq 0 ] \
     && [ -n "$DNS_LINES" ] && [ "$_public_traffic_ok" -eq 1 ] \
     && loss_below "$GW_LOSS" "$LOSS_WARN_PCT" \
     && ! loss_at_least "$INET_LOSS" "$LOSS_WARN_PCT" \
     && ! loss_at_least "$INET_LOSS_ALT" "$LOSS_WARN_PCT"; then
    read -r _cn_total _cn_fail _cn_ok _cn_together <<<"$(conn_dns_lines_facts "$DNS_LINES")"
    read -r _cn_tcp_fail _cn_tcp_total <<<"$(conn_tcp_reach_facts "${TCP_REACH_LINES:-}")"
    if [ "$_cn_fail" -gt 0 ] && [ "$_cn_ok" -gt 0 ] \
       && { [ "$_cn_together" -eq 1 ] || [ "$_cn_tcp_fail" -gt 0 ]; }; then
      _conn_fault=1
    fi
  fi
  if [ "$_conn_fault" -eq 1 ]; then
    local _cn_obs _cn_clause _cn_tech _cn_name="" _cn_flows="" _cn_syn=""
    local _cn_app_bundle="" _cn_app_name=""
    _cn_obs="${_cn_fail} of ${_cn_total} name lookups got no answer"
    [ "$_cn_tcp_total" -gt 0 ] \
      && _cn_obs+=", and ${_cn_tcp_fail} of ${_cn_tcp_total} direct connections to port 443 were refused or timed out"
    # What the Mac was doing when this fired, gathered now and only now: the
    # healthy path never pays for lsof.
    if declare -f conn_capture_holder_evidence >/dev/null 2>&1; then
      conn_capture_holder_evidence
      IFS='|' read -r _cn_name _ _cn_flows _cn_syn <<<"$(printf '%s\n' "${CONN_HOLDERS:-}" | head -1)"
      # Name an app only when it holds a large enough share of all the
      # Mac's open and half-open flows (THRESH_CONN_HOLDER_SHARE_PCT) AND
      # enough of them in absolute terms (THRESH_CONN_HOLDER_MIN_FLOWS), AND
      # resolves to a regular GUI app the user can quit. Anything else names
      # nothing and offers no button: the sentence and the button must agree,
      # as in SOCK-1.
      if [ -n "$_cn_name" ] && [ -n "${CONN_HOLDER_APP_BUNDLE:-}" ] \
         && is_numeric "$_cn_flows" && [ "$_cn_flows" -ge "$THRESH_CONN_HOLDER_MIN_FLOWS" ] \
         && is_numeric "${CONN_HOLDER_TOP_SHARE_PCT:-}" \
         && [ "$CONN_HOLDER_TOP_SHARE_PCT" -ge "$THRESH_CONN_HOLDER_SHARE_PCT" ]; then
        _cn_app_bundle="$CONN_HOLDER_APP_BUNDLE"
        _cn_app_name="${CONN_HOLDER_APP_NAME:-$_cn_name}"
      fi
    fi
    if [ -n "$_cn_app_bundle" ]; then
      _cn_clause=" ${_cn_app_name} has ${_cn_flows} connections open or still trying to connect, far more than anything else on this Mac. A router can only keep track of so many at once, so quitting ${_cn_app_name} is a quick way to find out whether it is the cause."
    else
      _cn_clause=" If it keeps happening, restarting your router clears its list of open connections."
    fi
    _cn_tech="technical: ${_cn_obs}; packet loss ${GW_LOSS}% to the router and ${INET_LOSS:-not measured}% to the internet"
    [ -n "$_cn_app_bundle" ] && _cn_tech+="; ${_cn_syn:-0} connections from ${_cn_name} stuck waiting for an answer"
    add_diag warn CONN-1 "Some of the new connections your Mac tries to open are being refused or dropped, even though your router and internet connection answer pings normally. You would notice it as pages and apps that hang or fail and then work on a second try. This check did not find what is causing it.${_cn_clause} (${_cn_tech})"
    if declare -f repair_offer >/dev/null 2>&1 && [ -n "$_cn_app_bundle" ]; then
      repair_offer CONN-1 quit-app "$_cn_app_name" "bundle_id=${_cn_app_bundle}"
    fi
  fi

  # HOG-1 — one app on this Mac is using up the connection, and latency has
  # suffered for it. The finding that turns "your latency is high" or a
  # bufferbloat grade into a name and a Quit button, when the traffic that
  # fills the link is this Mac's own. Design: docs/design/2026-10-08-upload-hog-design.md.
  #
  # Two stages, so a healthy scan never pays for the second:
  #   1. a gate made of numbers this scan already has: latency degraded, ping
  #      loss clean (a hog fills the queue, it does not drop pings), real
  #      traffic getting through, and — when the full check's traffic sample
  #      exists — that sample saw the link busy, so the latency and the
  #      traffic are about the same minute;
  #   2. only past the gate, one nettop capture (~5 s) and hog_judge: one app
  #      holding most of a direction on every interval, big enough to
  #      matter. Hopwatch's own processes are never the answer, and when
  #      they or anything unreadable were moving data themselves the latency
  #      has another explanation and the rule stays silent.
  # This is TR-1's finer sibling, not its replacement: TR-1 qualifies the
  # numbers of a full check by process name; this names a quittable app.
  local _hog_gate=0
  HOG_FIRES=0
  if [ "$_sock_fault" -eq 0 ] && [ "${CAPTIVE_PORTAL:-0}" -eq 0 ] \
     && [ "$_public_traffic_ok" -eq 1 ] \
     && hog_ping_clean "$GW_LOSS" "${INET_LOSS:-}" "${INET_LOSS_ALT:-}" \
     && hog_latency_degraded "${GW_LATENCY:-}" "${GW_JITTER:-}" "${INET_RTT_JITTER:-}"; then
    _hog_gate=1
    if [ "${TRAFFIC_MEASURED:-0}" -eq 1 ] && ! traffic_at_least "$THRESH_HOG_MIN_MBPS"; then
      _hog_gate=0
    fi
  fi
  if [ "$_hog_gate" -eq 1 ] && declare -f hog_capture_evidence >/dev/null 2>&1; then
    hog_capture_evidence || true
    hog_judge "${SPEEDTEST_UP_MBPS:-}" "${SPEEDTEST_DOWN_MBPS:-}"
    # The full check's own earlier sample must agree on the direction.
    if [ "$HOG_FIRES" -eq 1 ] && [ "${TRAFFIC_MEASURED:-0}" -eq 1 ]; then
      if [ "$HOG_DIR" = up ]; then
        awk -v v="${TRAFFIC_UP_MBPS:-0}" -v t="$THRESH_HOG_MIN_MBPS" 'BEGIN{exit !(v + 0 >= t + 0)}' || HOG_FIRES=0
      else
        awk -v v="${TRAFFIC_DOWN_MBPS:-0}" -v t="$THRESH_HOG_MIN_MBPS" 'BEGIN{exit !(v + 0 >= t + 0)}' || HOG_FIRES=0
      fi
    fi
  fi
  if [ "$_hog_gate" -eq 1 ] && [ "$HOG_FIRES" -eq 1 ]; then
    local _hg_verb _hg_noun _hg_rate _hg_who _hg_tech _hg_clause _hg_app=""
    if [ "$HOG_DIR" = up ]; then _hg_verb=uploading; _hg_noun=sending; else _hg_verb=downloading; _hg_noun=receiving; fi
    _hg_rate="$(awk -v r="$HOG_RATE" 'BEGIN{printf (r + 0 >= 10 ? "%.0f" : "%.1f"), r}')"
    # The sentence and the button must agree, as in SOCK-1 and CONN-1: a
    # name only when there is a quittable app behind it.
    if [ -n "$HOG_APP_BUNDLE" ]; then
      _hg_app="${HOG_APP_NAME:-$HOG_APP_BUNDLE}"
      _hg_who="${_hg_app} is ${_hg_verb} about ${_hg_rate} Mbps, which is most of what this Mac is ${_hg_noun}, while ${HOG_LAT_CLAUSE}."
      _hg_clause=" Quitting ${_hg_app} is a quick way to find out whether it is the cause; it will pick up again when you start it."
    else
      _hg_who="Something on this Mac is ${_hg_verb} about ${_hg_rate} Mbps, which is most of what this Mac is ${_hg_noun}, while ${HOG_LAT_CLAUSE}. This check could not tell which app it is."
      _hg_clause=" Pausing any backup, sync or large transfer running on this Mac is a quick way to find out whether it is the cause."
    fi
    _hg_tech="technical: ${HOG_PROC:-unknown process} ${_hg_rate} Mbps ${HOG_DIR}, ${HOG_DOM_PCT}% of this Mac's ${HOG_DIR}load (not counting Hopwatch)"
    [ -n "$HOG_SHARE_PCT" ] && _hg_tech+="; about ${HOG_SHARE_PCT}% of the line's measured ${HOG_DIR}load capacity"
    _hg_tech+="; packet loss ${GW_LOSS}% to the router"
    add_diag warn HOG-1 "${_hg_who} A busy ${HOG_DIR}load can make everything else on the connection feel slow, including calls and web pages.${_hg_clause} (${_hg_tech})"
    if declare -f repair_offer >/dev/null 2>&1 && [ -n "$_hg_app" ]; then
      repair_offer HOG-1 quit-app "$_hg_app" "bundle_id=${HOG_APP_BUNDLE}"
    fi
  fi

  # D6 — the router's DNS is failing or slow while a public one works.
  # Guidance only; Hopwatch never changes DNS (read-only, sudo-free). Each
  # guard is a way the advice would be wrong:
  #   SOCK-1            nothing could have answered, switching helps nobody
  #   CONN-1            every resolver dropped the same questions, so the
  #                     router's is not the odd one out
  #   encrypted profile the user is already past this (EDNS-1 says so)
  #   manual override / already a public resolver — it is already their choice
  # "Slow" is D3's own cutoff, not a second one.
  local _d6_fires=0 _d6_state="" _d6_ans=0 _d6_line
  if [ "$_sock_fault" -eq 0 ] && [ "$_conn_fault" -eq 0 ] && [ -n "$DNS_LINES" ] && [ -n "${SYS_RES:-}" ] \
     && [ "${PATH_ENCRYPTED_DNS:-0}" -eq 0 ] \
     && ! dns_is_public_resolver "$SYS_RES" \
     && ! dns_is_manual_override "${DHCP_DNS_SERVERS:-}" "${SYS_RES_ALL:-}"; then
    while IFS= read -r _d6_line; do
      case "$_d6_line" in
        1.1.1.1\|*\|OK|8.8.8.8\|*\|OK) _d6_ans=1 ;;
      esac
    done <<<"$DNS_LINES"
    if [ "$_d6_ans" -eq 1 ]; then
      if [ "${DNS_PRIMARY_FAIL:-0}" -eq 1 ]; then
        _d6_state="is not answering"
      elif [ -n "$SYS_RES_MS" ] && is_numeric "$SYS_RES_MS" && [ "$SYS_RES_MS" -gt "$THRESH_DNS_LATENCY_WARN_MS" ]; then
        _d6_state="is very slow to answer (${SYS_RES_MS} ms)"
      fi
      [ -n "$_d6_state" ] && _d6_fires=1
    fi
  fi

  # D1 / D2 / D5 — name resolution is failing. DNS_LINES proves the check ran;
  # without it a skipped-DNS run would accuse a healthy resolver.
  #
  # D1 is the partial case and requires the internet to be up, because its
  # whole content is "everything else works, so it's your resolver". D2 is
  # the total case and requires nothing of the sort — which is the point.
  # D5 handles the specific silent fallback case: primary resolver is dead
  # and secondary answers, causing multi-second timeout delays on every query.
  #
  # All three are skipped under SOCK-1 and CONN-1 (see above): the lookups
  # they read "the resolver did not answer" off are the symptom those two
  # name, and "your DNS server is flaky" would send the reader to the wrong
  # box. When D6 fires as well,
  # D1 and D5 keep their rule ID, severity and observation but give up their
  # remedy sentence: D6 carries the only remedy, so the report never tells
  # the user two different things about the same fault.
  local _d1_fix=" Restart your router to refresh its DNS cache, or toggle Wi-Fi off and on. For secure lookups without breaking local networks, consider Encrypted DNS in your browser."
  local _d5_fix=" Update your DNS settings or restart your router."
  local _d3_fix=" Restart your router to refresh its DNS proxy, or enable Encrypted DNS in your browser for noticeably snappier browsing."
  if [ "$_d6_fires" -eq 1 ]; then
    _d1_fix=""; _d5_fix=""; _d3_fix=""
  fi
  if [ "$_sock_fault" -eq 1 ] || [ "$_conn_fault" -eq 1 ]; then
    :
  elif [ -n "$DNS_LINES" ] && [ "$DNS_OK" -eq 0 ] && [ "$_public_traffic_ok" -eq 0 ]; then
    add_diag warn D2 "No name lookups are working at all — every DNS server your Mac tried failed to answer. On its own that would point at your DNS settings, but nothing else on the internet is reachable either, so this is most likely a symptom rather than the cause. Fix the connection first; if lookups still fail once it's back, restart your router."
  elif [ "${DNS_PRIMARY_FAIL:-0}" -eq 1 ] && [ "${DNS_FALLBACK_OK:-0}" -eq 1 ]; then
    add_diag warn D5 "Your primary DNS server (${PRIMARY_DNS}) is not responding. macOS is experiencing a multi-second delay waiting for timeouts before silently falling back to secondary DNS (${SECONDARY_DNS:-a secondary resolver}). This causes web pages and links to hesitate for several seconds before opening.${_d5_fix}"
  elif [ -n "$DNS_LINES" ] && [ "$DNS_OK" -eq 0 ] && [ "$_public_traffic_ok" -eq 1 ]; then
    add_diag warn D1 "The internet works but some name lookups are failing — your DNS server is flaky.${_d1_fix}"
  fi

  # D7 — macOS's own lookup service (mDNSResponder) failed to resolve a name
  # that the configured DNS server answered cleanly via direct dig. Because
  # browsers and apps go through mDNSResponder while dig bypasses it, this
  # catches both a wedged lookup service and a stale negative cache entry
  # (e.g. "No Such Record" left over from waking up or switching networks).
  if [ "$_sock_fault" -eq 0 ] && [ "${CAPTIVE_PORTAL:-0}" -eq 0 ] \
     && [ "${DNS_SYS_FAIL:-0}" -eq 1 ]; then
    local _d7_names="${DNS_SYS_FAIL_NAMES:-some websites}"
    local _d7_pronoun="it"
    case "$_d7_names" in *","*|"some websites") _d7_pronoun="them" ;; esac
    add_diag warn D7 "Your DNS server can resolve ${_d7_names}, but macOS's own lookup service (mDNSResponder) is failing to look ${_d7_pronoun} up — usually because of a stale cached failure after waking from sleep or switching networks. Clearing your Mac's DNS cache and restarting the lookup service fixes it."
    if declare -f repair_offer >/dev/null 2>&1; then
      repair_offer D7 restart-lookups ""
    fi
  fi

  # D3 — slow DNS resolver (> 250 ms)
  if [ -n "$SYS_RES_MS" ] && is_numeric "$SYS_RES_MS" && [ "$SYS_RES_MS" -gt "$THRESH_DNS_LATENCY_WARN_MS" ] && [ "${DNS_OK:-0}" -eq 1 ]; then
    add_diag warn D3 "Your DNS server ($SYS_RES) is very slow to respond (${SYS_RES_MS} ms) — every new website or link you click will pause before opening.${_d3_fix}"
  fi

  # D6 is emitted after the rules it supplements so it reads as their remedy.
  if [ "$_d6_fires" -eq 1 ]; then
    add_diag info D6 "Your Mac asks a DNS server to turn website names into addresses — think of it as a phone book. The one your router hands out ($SYS_RES) ${_d6_state}, while public ones answered fine in the same check, so on this network the phone book is the part that's failing. Restarting your router is worth trying first; if it keeps happening, you can point your Mac at a public one instead: in System Settings → Wi-Fi → Details → DNS, add 1.1.1.1 and 8.8.8.8. Before you switch, know the downsides: names that only exist on your own network (a printer, a work intranet, router.lan) can stop working; some networks block outside DNS entirely, which makes things worse; a hotel or café sign-in page may not appear on some networks until you set DNS back; on a Mac this setting applies to every Wi-Fi network you join, not just this one; and a router's parental or content filter is bypassed. To undo it: System Settings → Wi-Fi → Details → DNS, select the servers you added, press the minus button and click OK. Public DNS set this way is NOT encrypted, so other people on the same network can still see which sites you look up. If you want that privacy as well, turning on Secure DNS in your browser's settings is an optional extra; it does not fix this fault on its own. Hopwatch never changes these settings for you."
  fi

  # D4 — DNS hijacking / search redirection
  if [ -n "${DNS_NXDOMAIN_HIJACK_IP:-}" ]; then
    add_diag warn D4 "Your internet provider is intercepting mistyped website addresses and redirecting them to a search/advertising page ($DNS_NXDOMAIN_HIJACK_IP) instead of returning an error. Turn on Encrypted DNS (DNS-over-HTTPS) in your browser, or configure DNS at the router level, to prevent ISP tracking."
  fi

  # B1/B2 — bufferbloat at gateway or ISP hop.
  local _is_fast_pipe=0
  if [ -n "${SPEEDTEST_DOWN_MBPS:-}" ] && is_numeric "${SPEEDTEST_DOWN_MBPS:-}" \
     && [ "${SPEEDTEST_DOWN_MBPS%.*}" -ge "$THRESH_BUFFERBLOAT_FAST_MBPS" ]; then
    _is_fast_pipe=1
  fi

  case "${BUFFERBLOAT_GW_GRADE:-}" in
    C)   add_diag warn B1 "Your router gets a bit sluggish under load — when something is downloading or uploading heavily, calls and games will feel laggy (extra +${BUFFERBLOAT_GW_DELTA} ms delay, bufferbloat grade C). Fix: pause heavy downloads during calls, or enable \"Smart Queue Management\" or \"QoS\" in your router's admin page." ;;
    D|F)
      if [ "$_is_fast_pipe" -eq 1 ]; then
        add_diag warn B1 "Your router gets sluggish under heavy saturation (extra +${BUFFERBLOAT_GW_DELTA} ms delay, bufferbloat grade ${BUFFERBLOAT_GW_GRADE}). On a fast connection, this rarely impacts ordinary usage unless saturated by large simultaneous downloads. Fix: pause heavy background downloads during calls, or enable \"Smart Queue Management\" or \"QoS\" in your router's admin page."
      else
        add_diag critical B1 "Your router delays latency-sensitive traffic under heavy simultaneous downloads or uploads — Zoom / FaceTime / WhatsApp calls will glitch and games will lag badly (extra +${BUFFERBLOAT_GW_DELTA} ms delay, bufferbloat grade ${BUFFERBLOAT_GW_GRADE}). Fix: pause large background downloads during calls, or enable \"Smart Queue Management\" or \"QoS\" in your router's admin page."
      fi
      ;;
  esac
  case "${BUFFERBLOAT_INET_GRADE:-}" in
    C)   add_diag warn B2 "The bottleneck under heavy use is your ISP's equipment, not your router (+${BUFFERBLOAT_INET_DELTA} ms extra delay under load, bufferbloat grade C). Try a modem firmware update if you control it; otherwise this is the ISP's responsibility." ;;
    D|F)
      if [ "$_is_fast_pipe" -eq 1 ]; then
        add_diag warn B2 "Your ISP's equipment adds latency under heavy upload/download saturation (+${BUFFERBLOAT_INET_DELTA} ms extra delay under load, bufferbloat grade ${BUFFERBLOAT_INET_GRADE}). On a fast connection, this rarely impacts ordinary usage unless fully saturated."
      else
        add_diag critical B2 "Your ISP's equipment is the bottleneck — under load your connection adds +${BUFFERBLOAT_INET_DELTA} ms of delay (bufferbloat grade ${BUFFERBLOAT_INET_GRADE}), enough to ruin voice/video calls and multiplayer games. Call your ISP and ask about firmware updates or a plan with better latency."
      fi
      ;;
  esac

  # M1 — path MTU below 1500.
  if [ "${VPN_ACTIVE:-0}" -eq 1 ] || [ "${PATH_SPLIT_TUNNEL:-0}" -eq 1 ]; then
    # VPN awareness: tunnel encryption headers legitimately reduce path MTU (1380-1420 bytes).
    # Suppress warnings for standard tunnel MTUs (1280-1499). Only warn if below IPv6 min (1280).
    if [ -n "$MTU_EFFECTIVE" ] && [ "$MTU_EFFECTIVE" -lt "$THRESH_MTU_CRIT" ]; then
      add_diag warn M1 "Your VPN connection's packet size (${MTU_EFFECTIVE} bytes) is below the standard minimum of 1280 bytes. Some websites and secure services may fail to load. Check your VPN adapter MTU settings."
    fi
  else
    if [ -n "$MTU_EFFECTIVE" ] && [ "$MTU_EFFECTIVE" -lt "$THRESH_MTU_CRIT" ]; then
      add_diag critical M1 "Most websites won't load fully — your network is silently dropping anything bigger than ${MTU_EFFECTIVE} bytes per packet. Cause is usually a VPN or DSL link that hasn't been configured to tell other devices about the smaller size. Disconnect any VPN; if it persists, check your router's WAN settings (technical: path MTU ${MTU_EFFECTIVE} — needs MSS clamping)."
    elif [ -n "$MTU_EFFECTIVE" ] && [ "$MTU_EFFECTIVE" -lt "$THRESH_MTU_STANDARD" ]; then
      add_diag warn M1 "Some websites load fine and others hang forever loading — your network is silently dropping packets above ${MTU_EFFECTIVE} bytes. Usually caused by a VPN, a tunneled connection, or a DSL link. Try disconnecting any VPN; if it persists, ask your ISP or check your router's WAN-MTU / MSS-clamping setting."
    fi
  fi

  # MT1 — first lossy hop.
  if [ -n "$MTR_FIRST_LOSSY_HOP" ]; then
    add_diag warn MT1 "Packet loss starts at $MTR_FIRST_LOSSY_HOP — that hop on the path to the internet is dropping packets. Hops after it usually inherit the problem rather than adding their own. Whoever owns that hop (your router, your ISP, or a transit network) needs to look at it."
  fi

  # V6-1 — IPv6 broken while IPv4 works.
  #
  # Explicitly not evaluated on an IPv6-only network. The two rules
  # contradict each other — "your IPv6 is half-broken" printed directly
  # above "this network is IPv6-only and everything checked out" — and
  # on a v6-only network V6-1 could still fire on ping loss alone, since
  # IPV6_ONLY already requires AAAA and TCP6 to be working. That is the
  # same false alarm ICMP-1 exists to prevent on the v4 side: filtered
  # ICMP is not a broken path when real traffic is getting through.
  if [ "$IPV6_AVAILABLE" -eq 1 ] && [ "${IPV6_ONLY:-0}" -eq 0 ]; then
    local v6_broken=0 aaaa_str tcp6_str
    [ -n "$IPV6_PING_LOSS" ] && [ "${IPV6_PING_LOSS%.*}" -ge "$THRESH_IPV6_LOSS_PCT" ] && v6_broken=1
    [ "$IPV6_AAAA_OK" -eq 0 ] && v6_broken=1
    [ "$IPV6_TCP_OK" -eq 0 ] && v6_broken=1
    if [ "$v6_broken" -eq 1 ] && [ "$_public_traffic_ok" -eq 1 ]; then
      aaaa_str=$([ "$IPV6_AAAA_OK" -eq 1 ] && echo OK || echo FAIL)
      tcp6_str=$([ "$IPV6_TCP_OK" -eq 1 ] && echo OK || echo FAIL)
      add_diag warn V6-1 "Big sites (Google, YouTube, Cloudflare-hosted apps) feel sluggish for the first second of every page load — your network has a half-working modern-internet (IPv6) setup. Your Mac tries the new way, waits ~250 ms for it to fail, then falls back to the old way. Reboot the router; if it persists, ask your ISP whether IPv6 is actually enabled (technical: loss ${IPV6_PING_LOSS}%, AAAA ${aaaa_str}, TCP6 ${tcp6_str} — Happy Eyeballs is masking the failure)."
    fi
  fi

  # V6-2 — unresponsive IPv6 DNS resolver causing fallback stalls
  # Void under SOCK-1: its evidence is an empty dig, which says nothing
  # about a resolver when this Mac cannot open a socket.
  if [ -n "${IPV6_DNS_FAIL:-}" ] && [ "${DNS_OK:-0}" -eq 1 ] && [ "$_sock_fault" -eq 0 ]; then
    add_diag warn V6-2 "Your router gave your Mac an IPv6 DNS server ($IPV6_DNS_FAIL), but it isn't responding. Every website you visit pauses for 2 to 3 seconds while your Mac waits for IPv6 to time out before falling back to IPv4. Restart your router to refresh its IPv6 DNS configuration; no settings changes are needed on your Mac."
  fi

  # VPN-1 — a VPN is carrying the default route. info, never a fault: the
  # point is that every measurement below describes the tunnel rather than
  # the local link, so the user doesn't blame their router for the VPN.
  if [ "$VPN_ACTIVE" -eq 1 ]; then
    add_diag info VPN-1 "A VPN is carrying your traffic right now (${VPN_NAME:-$VPN_TYPE}). Everything measured above — router, latency, traceroute, speed — describes the tunnel and the VPN's exit server, not your own network. If something looks slow here, the VPN is as likely a cause as your ISP. Disconnect it and run netdiag again to see the underlying connection."
  fi

  # TCP-1 is decided above the gateway loss rules, because it decides
  # whether they fire at all.

  # ── L1 / L2 — internet-side packet loss ────────────────────────────────
  # The gap these close: INET_LOSS was measured, written to JSON, and used
  # to colour a Report-card row, but no rule ever read it. Only add_diag
  # moves MAX_SEVERITY, so 40% loss upstream of a clean router printed a
  # red "Latency" row directly above "Nothing obviously wrong — your
  # network looks healthy" and exited 0.
  #
  # P1/P2 cannot cover this: they require public.ok == false, and under
  # heavy-but-partial loss curl still succeeds — TCP just retransmits its
  # way through. That is exactly the state a user calls "the internet is
  # down": everything technically works, nothing finishes.

  # ICMP-1 first. Total loss to *both* public targets while curl and TCP
  # both succeed is not an outage — real 100% loss would take curl with
  # it. It is an ISP or middlebox dropping ICMP wholesale. Without this
  # guard L1 would tell those users their ISP is down on a working link,
  # which is the same false-critical shape as the ping6 bug in v0.5.2.
  local _icmp_filtered=0
  if [ "$_public_traffic_ok" -eq 1 ] && [ "$TCP_REACH_ANY_OK" -eq 1 ] \
     && loss_at_least "$INET_LOSS" "$THRESH_ICMP_TOTAL_LOSS_PCT" \
     && loss_at_least "$INET_LOSS_ALT" "$THRESH_ICMP_TOTAL_LOSS_PCT"; then
    _icmp_filtered=1
    add_diag info ICMP-1 "Ping to the outside world fails completely (${INET_TARGET} and ${INET_TARGET_ALT} both at 100%), but real connections — websites, DNS, TCP — all work. Something upstream is blocking ping specifically, which some ISPs and most corporate or hotel networks do on purpose. Your internet is fine; the latency numbers above just can't be measured."
  fi

  # loss_below rather than ! loss_at_least: a gateway that was never
  # measured must not read as "the router is clean, blame the ISP".
  if [ "$_icmp_filtered" -eq 0 ] && loss_below "$GW_LOSS" "$LOSS_WARN_PCT"; then
    if loss_at_least "$INET_LOSS" "$LOSS_CRIT_PCT" \
       && loss_at_least "$INET_LOSS_ALT" "$LOSS_CRIT_PCT"; then
      add_diag critical L1 "Your internet connection is dropping a large share of the traffic you send over it — ${INET_LOSS}% to ${INET_TARGET} and ${INET_LOSS_ALT}% to ${INET_TARGET_ALT} — while your own router is answering cleanly. Expect pages that hang half-loaded, video calls that freeze and drop, and downloads that crawl or stall. Because the router is fine and both independent test targets agree, the fault is past your front door: the line into your home, the modem, or your ISP. Reboot the modem once; if it comes back, report the loss figures to your ISP — that is the number that gets an engineer sent out."
    elif loss_at_least "$INET_LOSS" "$LOSS_WARN_PCT" \
         || loss_at_least "$INET_LOSS_ALT" "$LOSS_WARN_PCT"; then
      add_diag warn L2 "Your connection is losing some traffic on the way to the internet (${INET_LOSS:-?}% to ${INET_TARGET}, ${INET_LOSS_ALT:-?}% to ${INET_TARGET_ALT}) while your router isn't dropping packets. You'll notice it as calls that glitch for a second, pages that occasionally stall before loading, and stuttering video. It is not bad enough to break the connection, and it may come and go with the time of day if your ISP's local segment is congested. Worth re-running netdiag when it feels worst, and worth reporting if it persists."
    fi
  fi


  # MET-1 — this connection costs money by the megabyte.
  #
  # info, and it fires whether or not the speed test was skipped: every
  # other recommendation in this report changes on a tethered link.
  # "Reboot your router" and "check the cable" are nonsense when the
  # router is a phone in someone's pocket, and a background update
  # kicking off here has a bill attached.
  if [ "${LINK_METERED:-0}" -eq 1 ]; then
    if [ "${LINK_METERED_CERTAIN:-0}" -eq 1 ]; then
      # macOS named the service, so this is a fact, not a guess.
      local _via="a phone or tethered device"
      [ -n "${LINK_SERVICE:-}" ] && _via="\"$LINK_SERVICE\""
      add_diag info MET-1 "You're online through $_via, so this connection is almost certainly metered — data here comes out of a cellular allowance and costs money by the megabyte. Two things follow. Everything else in this report describes the phone's mobile connection, not a home network, so advice about routers and cables doesn't apply. And the speed test is skipped by default here, because it would move hundreds of megabytes of your allowance; pass --speed if you want it run anyway."
    else
      # Inferred from the address range alone. 192.168.43.0/24 is the
      # Android hotspot default, but it is also a range an ordinary home
      # network could be using — so this says what was observed and why
      # it acted, rather than telling the user a fact about their own
      # network that may be false.
      add_diag info MET-1 "This network hands out addresses in a range phones use for their personal hotspot (${LINK_IP:-the local range}), so netdiag has treated it as metered and skipped the speed test — that test moves hundreds of megabytes, which is worth avoiding on a cellular allowance. If this is actually your home or office network, nothing is wrong: run with --speed to test it normally."
    fi
  fi

  # SP-1 — the wireless link is the cap, not the internet plan.
  #
  # The most common wrong conclusion a user draws from this report:
  # "netdiag says 75 Mb/s, I pay for 500, my ISP is cheating me." When
  # the Wi-Fi link itself negotiated 130 Mb/s, 75 is the *most* that link
  # can carry and no ISP could deliver more through it.
  #
  # Both numbers were already being collected and nothing joined them.
  # WIFI_TX needs sudo, so on an unprivileged run this stays silent
  # rather than guessing — an explanation offered on a guess is worse
  # than no explanation.
  #
  # info, not warn: nothing here is broken. It reframes a number the user
  # is about to misread, which is a different job from reporting a fault.
  if [ "$IS_WIFI" -eq 1 ] \
     && pct_at_least "${SPEEDTEST_DOWN_MBPS:-}" "${WIFI_TX:-}" \
                     "$THRESH_WIFI_GOODPUT_CEILING_PCT"; then
    add_diag info SP-1 "Your download speed (${SPEEDTEST_DOWN_MBPS} Mbps) is about as fast as this WiFi connection can physically carry — the link between your Mac and the router negotiated ${WIFI_TX} Mbps, and real-world throughput is always well below that headline figure. So this number is the ceiling of your *wireless* connection, not of your internet plan: a faster plan would not change it. To see what your connection can really do, plug in with an ethernet cable, or move closer to the router and prefer the 5 GHz or 6 GHz band."
  fi

  # VPN-2 / PX-1 / FW-1 — something else is in the path.
  #
  # All three exist because netdiag equates "carries my traffic" with
  # "holds the default route", and macOS stopped honouring that equation
  # years ago. Each of these sits in the datapath without taking the
  # default route, so every measurement above still reads as a clean
  # description of "the network" while a different subset of it is
  # quietly not describing what the user's traffic actually does.
  #
  # All three are `info` and all three are worded as "here is something
  # else in the path", never as an accusation. A split tunnel, a
  # corporate proxy and a content filter are usually working exactly as
  # their owner intended; a network tool crying wolf about them is worse
  # than silence. What they add is the sentence that stops a user
  # trusting a clean report while their work applications are broken.
  if [ "${PATH_SPLIT_TUNNEL:-0}" -eq 1 ]; then
    add_diag info VPN-2 "A VPN tunnel is carrying part of your traffic — some destinations go through it (via ${PATH_SPLIT_TUNNEL_IFACES}) while everything else goes direct. That's how a work VPN is normally set up. It matters here because everything this report measured took the direct path: if the sites that feel broken are the ones behind the VPN, nothing above describes them, and the tunnel is the place to look."
  fi
  if [ "${PATH_PROXY:-0}" -eq 1 ]; then
    add_diag info PX-1 "Your connection is configured to send traffic through a proxy (${PATH_PROXY_DETAIL:-configured on this network}). netdiag's own tests connect directly, so the results above describe the network rather than the path your browser and apps actually take. If pages fail while this report looks clean, the proxy — or the rules deciding what goes through it — is the more likely cause."
  fi
  if [ "${PATH_FILTER_COUNT:-0}" -gt 0 ]; then
    add_diag info FW-1 "Network filtering software is installed and sits in the path of your traffic (${PATH_FILTERS}). This is normal on a managed or security-conscious Mac and is not a fault in itself. It is worth knowing because it can produce exactly the symptoms this report is for — blocked connections, stalls, failures on some sites and not others — and none of those would show up as a problem with your network."
  fi
  if [ "${PATH_PRIVATE_RELAY:-0}" -eq 1 ]; then
    add_diag info PR-1 "iCloud Private Relay is active on this Mac — browser traffic in Safari and Mail routes through Apple's dual-hop privacy relays. netdiag's tests connect directly to measure your physical network, so actual web browsing takes a different path than the results shown here. If browsing feels slow or certain websites fail while this report looks clean, Private Relay is the more likely explanation."
  fi
  if [ "${PATH_ENCRYPTED_DNS:-0}" -eq 1 ]; then
    local _edns_name="${PATH_ENCRYPTED_DNS_SERVER:-configured via profile}"
    add_diag info EDNS-1 "An encrypted DNS profile is installed and active on this Mac (${_edns_name}). DNS queries from your browser and apps are sent over an encrypted channel (DoH/DoT) rather than using standard unencrypted lookups. The DNS measurements above were taken against local and public unencrypted resolvers for diagnostic baseline comparison, and may not reflect the resolver your traffic actually uses."
  fi

  # BR-1 — Browser may not work correctly after background update
  if [ "${BROWSER_DESYNC_COUNT:-0}" -gt 0 ]; then
    add_diag warn BR-1 "We detected that ${BROWSER_DESYNC_APP} may not be working correctly right now. It updated in the background while open, and files its active session needs were removed from disk. This can cause new tabs to crash or show an unhappy face ('Aw, Snap!') instead of loading websites. Quit and reopen ${BROWSER_DESYNC_APP} to finish the update and restore normal browsing."
  fi

  # DQ-1 — this run measured more than one network.
  #
  # Fires first among the informational rules because it changes how
  # every number above it should be read. A run that started on WiFi and
  # ended on ethernet has a latency figure from one link, a speed figure
  # from another, and a single network.id stamped on both.
  #
  # info rather than warn: nothing is broken, and the user did nothing
  # wrong by walking out of range. The value is in not silently
  # presenting a blend as a measurement — and in keeping the run out of
  # the baseline, which lib/output.sh does on the same flag.
  if [ "${NETWORK_CHANGED_MID_RUN:-0}" -eq 1 ]; then
    add_diag info DQ-1 "Your Mac changed networks while this check was running — so these numbers describe the switch, not any one network. Latency, speed and signal here were measured on different connections and can't be compared with each other. This run has been left out of the history for both networks rather than filed under the wrong one. Re-run once you've settled on a connection for a result that means something."
  fi

  # WI-1 — macOS is withholding the network's name.
  #
  # A data-completeness fact, not a network fault, and it is here rather
  # than as a log line because the *stored* consequence is what matters.
  # Every run on a nameless network is filed under "WiFi (SSID hidden by
  # macOS)", so a list of networks reads as a column of identical
  # placeholders and nobody can tell the café from the office.
  #
  # This project has three real WiFi-flapping episodes in its own
  # history — 112, 241 and 173 disassociations in an hour — and cannot
  # confirm they were even on the same network, for exactly this reason.
  # The existing `info` lines in lib/wifi.sh are suppressed in a default
  # run, so nobody saw them until the data was already unusable.
  #
  # Two corrections to what this rule used to say, both of which made it
  # sound worse than it is:
  #
  #   * "history for this network gets mixed in with every other unnamed
  #     network" is false whenever a gateway MAC is known.
  #     helpers/history.py's group_key prefers `mac:` over `ssid:` and
  #     lib/netid.sh writes the MAC into network.id, so the *grouping* is
  #     correct and only the *label* is generic. The claim is only true
  #     with no MAC to fall back on, so the text now splits on that.
  #   * "grant Location Services to your terminal" is wrong when the
  #     caller is netdiag.app or the launchd watcher.
  #
  # A caller that can see the SSID can also just hand it over — see
  # NETDIAG_SSID_HINT in lib/wifi.sh — in which case WIFI_NAME_HIDDEN is
  # never set and this rule does not fire at all. That is the path
  # netdiag.app takes, and it is why the app no longer reports that macOS
  # withheld a name it is displaying at the top of the same window.
  if [ "$IS_WIFI" -eq 1 ] && [ "${WIFI_NAME_HIDDEN:-0}" -eq 1 ]; then
    if [ -n "${GW_MAC:-}" ]; then
      add_diag info WI-1 "macOS isn't telling netdiag which WiFi network you're on, so this check is labelled with a generic name instead of the real one. Nothing is broken and nothing is mis-filed — checks are grouped by your router's hardware address, not by its name — but every unnamed network looks alike in a list, so it's hard to tell one place from another later. Granting Location Services to whatever runs netdiag (System Settings → Privacy & Security → Location Services) fixes the name for future checks."
    else
      add_diag info WI-1 "macOS isn't telling netdiag which WiFi network you're on, and there's no router hardware address to fall back on either, so this check can't be tied to a particular network at all. Nothing is broken, but checks run in different places will be pooled together, which makes comparisons against past results less useful than they should be. Granting Location Services to whatever runs netdiag (System Settings → Privacy & Security → Location Services) fixes it for future checks."
    fi
  fi

  # WD-1 — WiFi flapping.
  if [ "$IS_WIFI" -eq 1 ] && [ "$WIFI_DISCONNECT_COUNT" -gt "$THRESH_WIFI_DISCONNECTS" ]; then
    add_diag warn WD-1 "Your WiFi keeps dropping and reconnecting (${WIFI_DISCONNECT_COUNT} times in the past hour). Common causes: weak signal at your desk, your Mac bouncing between two routers / mesh nodes that overlap, or a router firmware bug. If you have multiple WiFi points, check whether they're set up as a proper mesh."
  fi

  # NT-1 — system clock significantly off. Sub-second drift is round-trip
  # noise and not worth reporting; > 30 s breaks TLS everywhere; the
  # 1-30 s band is a soft warning since some apps tolerate it and some don't.
  if [ -n "$NTP_DRIFT_S" ] && awk -v d="$NTP_DRIFT_S" -v t="$THRESH_NTP_DRIFT_CRIT_S" 'BEGIN{exit !((d<0?-d:d) > t)}'; then
    add_diag critical NT-1 "Your Mac's clock is off by ${NTP_DRIFT_S} seconds — every secure website (anything starting with https://) will refuse to connect because clock-based certificate checks will fail. Fix: open System Settings → General → Date & Time and turn \"Set date and time automatically\" on."
  elif [ -n "$NTP_DRIFT_S" ] && awk -v d="$NTP_DRIFT_S" -v t="$THRESH_NTP_DRIFT_WARN_S" 'BEGIN{exit !((d<0?-d:d) > t)}'; then
    add_diag warn NT-1 "Your Mac's clock is off by ${NTP_DRIFT_S} seconds. Most apps will be fine but some authenticated services (banking apps, work VPNs) may refuse to connect. Turn on \"Set date and time automatically\" in System Settings → General → Date & Time if this persists."
  fi

  # DI-1 — incomplete gateway ARP. Duplicate IPs are DI-2, just below.
  if [ "$ARP_GW_INCOMPLETE" -eq 1 ]; then
    add_diag critical DI-1 "Your Mac can't find your router on the local network — the connection between them is broken at the hardware layer. Check the ethernet cable, the WiFi connection, or that the right router is set as the default. Nothing else above this matters until this is fixed."
  fi
  if [ -n "${ARP_DUPLICATE_IPS//[[:space:]]/}" ]; then
    add_diag critical DI-2 "Another device on your network is using the same IP address as one of these: ${ARP_DUPLICATE_IPS}. Both devices will randomly steal each other's traffic. Cause is usually a manually-set IP that collides with one the router handed out, or a second router on the network. Find and fix the duplicate."
  fi

  # LAN-1 — active device count on the local network.
  if [ -n "$ARP_ACTIVE_COUNT" ] && [ "$ARP_ACTIVE_COUNT" -ge "$THRESH_LAN_ACTIVE_DEVICES" ]; then
    add_diag info LAN-1 "Your local network has $ARP_ACTIVE_COUNT active devices visible in the ARP table. High device density on the same subnet can cause local WiFi channel contention or switch congestion, explaining latency spikes or throughput drops even with a healthy broadband link."
  fi

  # DH-1 — DHCP lease expires soon.
  if [ -n "$DHCP_TIME_REMAINING_S" ] && [ "$DHCP_TIME_REMAINING_S" -gt 0 ] && [ "$DHCP_TIME_REMAINING_S" -lt "$THRESH_DHCP_LEASE_WARN_S" ]; then
    add_diag warn DH-1 "Your Mac's network-address lease has not renewed yet (expires in $((DHCP_TIME_REMAINING_S / 60)) minutes). Normally it renews automatically, but if your router is unresponsive at that moment, you could lose connection. Keep an eye out."
  fi

  # DH-2 — DHCP vs system DNS mismatch. The comparison is deliberately
  # narrow: see dns_is_manual_override in lib/common.sh for why matching
  # only nameserver[0], and matching it as a substring, accused users of an
  # override they hadn't made on any network with IPv6 router adverts.
  if dns_is_manual_override "$DHCP_DNS_SERVERS" "$SYS_RES_ALL"; then
    add_diag info DH-2 "Your router suggested $DHCP_DNS_SERVERS for name lookups, but your Mac is using $(dns_routable_resolvers "$SYS_RES_ALL") instead — somebody manually overrode it. Fine if you did it on purpose (1.1.1.1 and 8.8.8.8 are common choices); surprising if you didn't."
  fi

  # AV-1 / AV-2 — what this network has actually been like, not what it
  # is like in the second this run happened to sample it.
  #
  # A scan is a snapshot, and a snapshot taken at a good moment on a
  # connection that dropped six times last night reports a healthy
  # network — truthfully, and uselessly. These two are the only rules in
  # this file whose evidence comes from outside the run.
  #
  # They fire only when a journal exists. Its absence is not evidence of
  # uptime: without a recorder there is no record, and treating silence
  # as health is the failure ND-1 exists to catch one level down.
  if [ "${AV_MEASURED:-0}" -eq 1 ]; then
    # Count or total, because they catch different faults: several short
    # drops is a flapping link, one long drop is an outage, and a user
    # wants to hear about both.
    if [ "$AV_OUTAGE_COUNT" -ge "$THRESH_AV_OUTAGE_COUNT" ] \
       || [ "$AV_DOWNTIME_S" -ge "$THRESH_AV_DOWNTIME_S" ]; then
      add_diag warn AV-1 "This connection dropped ${AV_OUTAGE_COUNT} time$([ "$AV_OUTAGE_COUNT" -eq 1 ] || printf s) in the last ${AV_WINDOW_HOURS} hours, totalling $(availability_fmt_duration "$AV_DOWNTIME_S") with the longest lasting $(availability_fmt_duration "$AV_LONGEST_S"). Everything else in this report describes the connection as it is right now, which is a different question — and a good reading now does not undo a bad night. If this keeps up it is worth raising with whoever runs the line, and \`netdiag --events=${AV_WINDOW_HOURS}\` prints the exact times to give them.$(availability_observation_note)"
    fi

    # Deliberately independent of AV-1 rather than an else-branch: a link
    # can flap often enough to be unusable while no single drop is long
    # enough to reach the downtime cutoff, and that is precisely the case
    # no individual scan can ever see.
    if [ "$AV_FLAP_COUNT" -ge "$THRESH_AV_FLAP_COUNT" ]; then
      add_diag info AV-2 "This connection has been flapping: ${AV_FLAP_COUNT} of its drops in the last ${AV_WINDOW_HOURS} hours were short enough that a check run before and after would have found nothing wrong both times. Short drops break calls, uploads and remote sessions while leaving every ordinary test clean, which is why they usually go unreported for months.$(availability_observation_note)"
    fi
  fi

  # TR-1 — this Mac was already using the link while we measured it.
  #
  # Every number above assumes the link was otherwise quiet. When it was
  # not, they still describe the link — they just do not describe what it
  # can do. A bufferbloat D earned while a backup uploads is the backup;
  # a speed result taken alongside a sync is the leftovers. Without this
  # rule the report blames the router in the first case and the ISP in
  # the second, and sends the user to argue with the wrong company.
  #
  # It qualifies rather than accuses, so it is `info` on its own. It
  # becomes `warn` only when one of the verdicts it undermines actually
  # fired: at that point the traffic is not context, it is a competing
  # explanation for a finding the user is about to act on.
  if traffic_at_least "$THRESH_TRAFFIC_BUSY_MBPS"; then
    local _tr_sev=info _tr_who="" _tr_rules=" ${DIAG_RULE[*]:-} "
    case "$_tr_rules" in
      *" B1 "*|*" B2 "*|*" SP-1 "*|*" BL-1 "*) _tr_sev=warn ;;
    esac
    if [ -n "$TRAFFIC_TOP_NAME" ]; then _tr_who=" — mostly ${TRAFFIC_TOP_NAME}"; fi
    if [ "$_tr_sev" = warn ]; then
      add_diag warn TR-1 "Your Mac was already using $(traffic_busier_direction) of this connection while the check ran${_tr_who}. That matters for the findings above: a slow or laggy result measured against your own traffic is measuring what was left over, not what the line can do. Stop or pause that transfer and re-run before concluding anything about your router or your ISP."
    else
      add_diag info TR-1 "Your Mac was using $(traffic_busier_direction) of this connection while the check ran${_tr_who}. Nothing here is wrong — it is worth knowing because the speed and latency figures above were measured alongside it, so they describe the connection as it was, not as it would be with nothing else running."
    fi
  fi

  # ND-1 — the background watcher is installed and is not running.
  #
  # The only rule in this file that judges netdiag rather than the
  # network, and it exists because the failure it catches is invisible by
  # construction. A launchd agent that cannot execute writes nothing but
  # a line to a stderr log nobody opens, and its stdout log — the one the
  # install message tells you to tail — stays at zero bytes, which is
  # also what a healthy quiet watcher looks like. On this developer's
  # machine that state lasted seventeen days and 1,386 failed runs.
  #
  # warn, not critical: nothing about the *network* is wrong, and a run
  # that exits 2 because a background job is broken would be crying wolf.
  # But not info either — the user asked for continuous history, has been
  # getting none, and every baseline comparison they have seen since is
  # thinner than they think.
  #
  # Ordered here, last, for the same reason: it is a fact about the tool,
  # and it should never displace a finding about the network.
  # The state itself is decided once, in watchdog_run, so this rule and
  # the Report card row can never describe it differently. Here it is
  # only turned into a sentence.
  local _nd_why="" _nd_where=""
  case "${WATCHER_STATE:-absent}" in
    blocked)
      # The path is an absolute one under $HOME, so it carries the account
      # name. Under --redact it is not quoted: the prose is printed as-is,
      # and no secret list can be relied on to catch a path.
      _nd_where="${WATCHER_PROGRAM}"
      [ "${REDACT:-0}" -eq 1 ] && _nd_where="a folder under your home directory"
      _nd_why="it runs from ${_nd_where}, and macOS keeps background agents out of Documents, Desktop and Downloads — so every attempt fails with \"Operation not permitted\" before netdiag even starts" ;;
    failing)
      _nd_why="launchd reports that its last run exited ${WATCHER_LAST_EXIT}" ;;
    never)
      _nd_why="it has never completed a run, in the $(watchdog_fmt_age "$WATCHER_INSTALLED_AGE_S") since you installed it" ;;
    stale)
      _nd_why="its last completed run was $(watchdog_fmt_age "$WATCHER_HEARTBEAT_AGE_S") ago, and it is meant to run every $(watchdog_fmt_age "${WATCHER_PLIST_INTERVAL_S:-$THRESH_WATCHER_INTERVAL_S}")" ;;
  esac
  if [ -n "$_nd_why" ]; then
    add_diag warn ND-1 "netdiag's background watcher is installed but isn't running: ${_nd_why}. Nothing about your network is wrong — but nothing has been recorded in the meantime either, so the history this report compares against has a hole in it. Re-install it with: netdiag --uninstall-watcher && netdiag --install-watcher, which now refuses to install a watcher somewhere it could never run."
  fi

  # WAN-1 / WAN-1b / NAT-1 / UP-1 live in lib/wan.sh's diagnosis hook so
  # this file stays scoped to the older rules. The hook is a no-op stub
  # until the NAT/WAN section ships.
  if declare -f wan_diagnosis_run >/dev/null 2>&1; then
    wan_diagnosis_run
  fi

  # "What should work here" leads the Diagnosis section rather than
  # following it, and that ordering is why it is called from here —
  # after every add_diag call above, not before — rather than from
  # output_run() where the rest of lib/output.sh runs. suitability_run()
  # (lib/output.sh) reads back the very rules this function just decided
  # to fire, through the same build_json() the --json path emits, so it
  # needs DIAGNOSIS_LINES complete before it can say anything honest. The
  # "What we found" header used to open this function, before a single
  # rule had been evaluated; it moves down to here, immediately after
  # suitability_run(), so the two sections print in reading order and
  # nothing between them changes: every diagnosis in this function prints
  # below, exactly as before.
  #
  # Guarded exactly like wan_diagnosis_run above: the bats suite sources
  # lib/diagnosis.sh directly, without lib/output.sh, to exercise the rule
  # set on its own — a bare unguarded call would be "command not found"
  # there, and under bats' own set -e (unlike the if-wrapped
  # traffic_at_least call above, which set -e exempts) that kills the
  # whole test instead of just skipping a section this context never asked
  # to render.
  # Assemble DIAGNOSIS_LINES before suitability_run so build_suitability_json
  # can project the fired rules.
  DIAGNOSIS_LINES=""
  local s i
  for s in critical warn info; do
    for i in "${!DIAG[@]}"; do
      if [ "${DIAG_SEV[$i]}" = "$s" ]; then
        DIAGNOSIS_LINES+="${s}|${DIAG_RULE[$i]}|${DIAG[$i]}"$'\n'
      fi
    done
  done

  if declare -f suitability_run >/dev/null 2>&1; then
    suitability_run
  fi
  hdr "What we found"

  MOST_LIKELY_ROOT_CAUSE=""
  if [ "${#DIAG[@]}" -eq 0 ]; then
    ok "Nothing obviously wrong — your network looks healthy."
    return 0
  fi
  # Determine most_likely_root_cause: critical rules take precedence, followed
  # by active application/browser failures (BR-1) which completely break browsing,
  # ahead of passive or advisory environmental warnings (such as WS-1 channel crowding).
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

  # Sort by severity descending (critical → warn → info), preserving insertion
  # order within each severity.
  # Each diagnosis is rendered as a wrapped paragraph: first line gets the
  # status icon + 1 space, continuation lines align under the text (4-col
  # indent). Blank line between diagnoses for readability.
  local first=1
  for s in critical warn info; do
    for i in "${!DIAG[@]}"; do
      if [ "${DIAG_SEV[$i]}" = "$s" ]; then
        [ "$first" -eq 0 ] && say ""
        first=0
        _print_diagnosis_paragraph "$s" "${DIAG_RULE[$i]}" "${DIAG[$i]}"
      fi
    done
  done
}

# Render one diagnosis as a wrapped paragraph: status icon on the first
# line, subsequent lines indented to align under the text. Wrap at 76 cols
# so 80-col terminals stay clean.
_print_diagnosis_paragraph() {
  local sev="$1" rule="$2" text="$3"
  local icon
  case "$sev" in
    critical) icon="${C_RED}✗${C_RESET}" ;;
    warn)     icon="${C_YEL}⚠${C_RESET}" ;;
    info)     icon="${C_DIM}·${C_RESET}" ;;
    *)        icon="·" ;;
  esac
  # Expert mode names the rule so a reader can look up the threshold in
  # docs/DIAGNOSIS-RULES.md. Default output stays prose-only — a rule ID
  # means nothing to the person the plain-English rewrite was written for.
  if [ "$EXPERT" -eq 1 ] && [ -n "$rule" ]; then
    text="[${rule}] ${text}"
  fi
  # fmt -w 70 leaves 6 chars (2 indent + icon + 3 spaces of breathing room)
  # for the prefix on each line. NR==1 gets the icon prefix; later lines
  # get a 4-space indent to align under the icon's text column.
  printf '%s\n' "$text" | fmt -w 70 \
    | awk -v icon="  $icon " 'NR==1{print icon $0; next} {print "    " $0}' \
    | while IFS= read -r line; do say "$line"; done
}
