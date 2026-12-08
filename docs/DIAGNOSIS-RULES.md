# Diagnosis rules

> Every rule the diagnosis engine emits is documented here with: what it
> triggers on, what evidence it cites, what severity it carries, and the
> rationale. Rules are ranked by severity × confidence; the highest-ranked
> rule is surfaced as `most_likely_root_cause` in the JSON output.
>
> **As of v0.4.0** the canonical user-facing string for each rule lives
> in the bash module that emits it (`lib/diagnosis.sh`, `lib/wan.sh`,
> `lib/output.sh`). The strings are written in plain English (symptom →
> cause → action, with technical terms parenthetical for power users).
> This file documents the trigger/evidence/rationale for rule
> maintainers; grep the bash sources for the literal `add_diag` calls
> if you need the exact user text.

## Rule IDs

Every rule has an ID (`W1`, `NAT-1`, `BL-1`, …) matching a heading below.
`add_diag` records it, `--expert` prefixes each diagnosis with `[ID]`, and
the JSON carries it as `diagnosis[].rule`. Filter on the ID rather than on
the prose — the wording is deliberately rewritten for readability and will
keep changing; the ID won't.

## Severity

- `critical` — the network is unusable or about to be.
- `warn` — performance is degraded or a known foot-gun is active.
- `info` — surfaced for context, not actionable on its own.

## What a rule breaks, and what to do about it

Severity says how bad a fault is. It does not say what it stops you
*doing*, and for a non-expert that is the only form of the answer they can
use. So every rule additionally declares two things, both held in
`helpers/rules_catalog.py` and emitted by `hopwatch --rules-catalog`:

**`impacts`** — which of five activities the rule breaks or merely
degrades: video calls, streaming, gaming, VPN & remote access, ordinary
browsing. `broken` means "this will not work"; `degraded` means "this will
be unpleasant". Deliberately not a third middle grade: magnitude is
`diagnosis[].severity`'s job, decided against `lib/thresholds.sh`, and must
not be re-decided here.

`helpers/suitability.py` projects the rules that fired through this table
to produce the `suitability` block and the report's "What should work here"
section. It reads no metrics and contains no numeric comparison, so it
cannot become a fifth judge that disagrees with this engine — see
`docs/JSON-SCHEMA.md`.

A rule with no activity consequence omits `impacts` entirely. But **every
rule graded `critical` must have one**: a fault severe enough to call the
connection unusable, while claiming every activity is fine, is a
contradiction. `tests/test_rules_catalog.bats` enforces exactly that, and
it is what caught `ETH-2` — ethernet stuck on half duplex, `critical`, and
originally classified as having no consequence at all.

**`fix` / `fix_away` / `fix_target`** — the remediation, lifted out of the
`add_diag` prose so it can be shown, ranked and swapped rather than living
as a substring of a paragraph. `fix_target` names who can actually act:
`you`, `your_router`, `your_isp`, `network_operator`, or `nobody`.

`fix_away` exists for the traveller. "Reboot your router" is sound at home
and useless in a hotel where the router is behind the front desk, so the
two targets where the advice genuinely changes carry both sentences and the
consumer picks. An imperative the reader cannot carry out is worse than
silence, so `fix_away` may never open with one.

`nobody` is a real answer. A VPN that is carrying traffic, an IPv6-only
network that works, ping blocked while the connection is fine — these have
no action behind them, and inventing one to fill the field would be worse
than saying there is nothing to do.

## Rules in the v0.1.0 starter

The original script emits the rules below. Replacing them with the ranked
engine is a future step; for now they're listed verbatim for traceability.

### N1 — No network at all

**Fires when:** `GATEWAY` is empty **and** `LINK_UP` is 0 — no default
route, and no active interface holding an address.

**Severity:** critical.

Every other rule keys off a measurement that only exists once there is a
link — gateway loss, public reachability, DNS answers. Before this rule
existed, a Mac with WiFi switched off produced *zero* diagnoses and
exited 0 with "Nothing obviously wrong — your network looks healthy",
because each rule's guard (`[ -n "$GW_LOSS" ]` and friends) short-circuited
on the missing data. N1 is the floor: it fires first, states the obvious,
and makes the exit code 2.

**The `LINK_UP` condition is load-bearing and was added after the fact.**
N1 originally fired on the missing route alone and told the user their Mac
"isn't joined to a WiFi network and has no working ethernet link" — a
claim nothing in the run had checked, and one the same report contradicted
three lines higher by printing the SSID and the signal strength. See N1c.

A second, narrower branch covers focused runs: `--mtu-only` skips the
gateway section, so `PUBLIC_OK=0` with an empty `GW_LOSS` can't reach P1
or P2. That branch — N1b, documented in full further down — points the
user at a full run rather than guessing.

### N1c — Joined with no route out

**Fires when:** `GATEWAY` is empty **and** `LINK_UP` is 1 — an active
interface holding an address, with no default route.

**Severity:** critical. The network is unusable, which is what critical
means; the fact that the fix may be thirty seconds in a browser doesn't
make the current state any less broken.

**Evidence:** the SSID (or "ethernet"), and `LINK_DHCP_ROUTER` when the
DHCP server offered one.

**Recommendation:** open a browser and pass the network's sign-in page,
starting at `http://<LINK_DHCP_ROUTER>`.

**Rationale.** "Address but no route" is a real and distinct network
state, and the overwhelmingly most common cause of it is a captive portal
that hasn't been passed. N1c leads with that rather than enumerating
causes evenly, because it is also the only cause the user can act on
without finding the network's owner.

**N1c never claims a portal was detected.** It cannot: with no default
route the canary at `captive.apple.com` is unreachable, so there is
nothing to detect. It says what was observed — joined, addressed, no
route — and then says what to try. CP-1 is the rule that gets to assert a
portal, and only when the probe confirms one.

**Why the DHCP router is quoted rather than the (absent) gateway.**
`ipconfig getpacket` carries the router option whether or not the kernel
installed a route to it, so on exactly the networks where N1c fires there
is still a concrete address to point a browser at. `lib/linkstate.sh`
parses it; `lib/netid.sh` also uses it as a last-resort identity so these
runs stop filing under the synthetic "unknown" network.

### W1 — Weak WiFi signal

- Trigger: `wifi.rssi < -75`
- Severity: `warn`
- Recommendation: move closer to the AP, or switch bands/AP.

### W2 — Low WiFi SNR

- Trigger: `wifi.snr < 20 dB`
- Severity: `warn`
- Recommendation: change channel — interference on the current one.

### W3 — Associated with distant access point (sticky AP)

- Trigger: `wifi.rssi <= -75 AND wifi.candidate_rssi >= -60 AND (candidate_rssi - rssi) >= 15`
- Severity: `info`
- Recommendation: toggle Wi-Fi off and back on to associate with the closer access point.

### W6 — Connected to slow 2.4 GHz band when 5 GHz is available

- Trigger: `is_wifi AND channel in [1..14] AND wifi.candidate_5ghz_rssi >= -65 AND (rssi - candidate_5ghz_rssi) <= 12`
- Severity: `info` (or `warn` if `wifi.tx_rate <= 54 Mbps`)
- Recommendation: toggle Wi-Fi off and back on to prompt macOS to connect to the faster 5 GHz band.
- Rationale: Routers broadcasting a unified SSID often trap devices on the 2.4 GHz band after waking from sleep or moving from far away. Because macOS considers the existing 2.4 GHz association "good enough", it does not roam to 5 GHz. The connection remains bottlenecked by 2.4 GHz channel congestion and lower modulation rates despite a strong 5 GHz or 6 GHz signal being available right beside the user.

### W4 — Wi-Fi transmit rate collapsed

- Trigger: `is_wifi AND wifi.rssi >= -65 AND wifi.tx_rate < 54 Mbps`
- Severity: `warn`
- Recommendation: move closer to the router or switch to 5 GHz / 6 GHz band to restore throughput.
- Rationale: High RSSI confirms beacon reception from a high-power router, but multipath reflections or local RF noise have forced the 802.11 rate control algorithm down to legacy rates.

### W5 — Asymmetric Wi-Fi link (return path loss)

> **RETIRED — W5 can no longer fire. It is now `G2`.** This section stays
> because stored runs recorded `W5` and `--rules-catalog` still has to
> title and explain them; it is not a rule you will see raised on a new run.

- Former trigger: `is_wifi AND wifi.rssi >= -65 AND gateway.loss_pct >= 20%` (the critical gateway-loss floor; the `5%` once listed here was never reachable — W5 only ever existed inside G2's critical branch).
- Former severity: `warn`.
- What replaced it: [`G2`](#g2--gateway-loss-with-healthy-wifi), severity `critical`, with W5's cause folded into G2's wording: the signal the Mac hears is strong, so the likely cause is the router struggling to hear the Mac back — move closer, and reboot the router if it persists.
- Why it was retired: W5 lowered severity on the strength of a guess about the cause. `lib/monitor.sh` kept saying `G2` critical for the same link, so the app showed a red dot over an amber report, and an alert waiting for a G-rule sentence never got one. Loss at or above `THRESH_GW_LOSS_CRIT_PCT` is a measurement, not a hypothesis, and stays critical in both engines whatever the cause; the cause only changes G2's cause sentence. `tests/test_monitor.bats` now holds both engines to this for a strong-signal link.
- Rationale it carried (still true, now in G2's text): wall-powered access points transmit at 200–500 mW, but battery-powered laptops transmit at only 30–50 mW. The Mac receives a strong signal, but return packets are dropped through walls or interference.
- What an old stored run shows: the rule ID `W5`, titled "Asymmetric Wi-Fi link (retired — now G2)", at its original `warn` severity, with the original sentence the run recorded. Nothing is rewritten in history.

### AWDL-1 — Apple Wireless Direct Link channel hopping

- Trigger: `is_wifi AND wifi.awdl_active AND gateway.loss_pct < 10% AND gateway.rtt_avg <= 35ms AND (gateway.rtt_max >= 200ms OR gateway.jitter >= 40ms)`
- Severity: `warn`
- Recommendation: set AirDrop receiving to "Off" in Control Center, or disconnect Sidecar and AirPlay while on video calls or gaming.
- Rationale: Apple Wireless Direct Link (AWDL) is used by macOS for peer-to-peer Apple ecosystem features (AirDrop, AirPlay, Sidecar, Universal Control). To discover peers, the Mac's single Wi-Fi radio periodically leaves the current access point channel to scan social channels (channels 44 and 149). While off-channel, traffic stalls in network buffers, causing periodic 200–500 ms latency spikes and micro-stutter in Zoom, Google Meet, Microsoft Teams, and real-time gaming even though overall packet loss is 0% and base ping is low.

> **G1, G2 and G3 all fire only when `TCP-1` does not** (and so did W5, before it was retired into G2). A gateway that
> drops pings while still carrying TCP is filtering, not failing; see the
> precedence note under TCP-1 below. The trigger lines here read as
> `... AND NOT TCP-1`.

### G1 — Gateway loss + weak WiFi

- Trigger: `gateway.loss_pct >= 20 AND wifi.rssi < -70`
- Severity: `critical`
- Recommendation: WiFi link is the problem, not the router or ISP.
- Wording: the printed text calls the router "the box that gives you
  internet in your home" and says explicitly that the loss is "not out on
  the wider internet" — see the rationale under G3, which explains why
  G1/G2/G3 all spell this out in plain words rather than assuming the
  reader knows a router isn't the internet.
- Catalog: `"category": "router"`, `"also": "wifi"` — the only rule with a
  secondary category. G1 measures exactly what G2 measures (packets lost
  between the Mac and the gateway) and differs only in having a weak
  signal available to explain it, so it must tint the same row G2 does.
  It was catalogued under `wifi` alone until v0.13.0, on the reasoning
  that the radio is the cause — which left the Router row showing a green
  all-clear dot beside the words "35% loss" while the red mark went to a
  Wi-Fi row that, on an unprivileged run, had no number in it at all. A
  category names the measurement a rule judges, not the cause it blames;
  `also` is how a rule that genuinely judges two says so. See
  `docs/JSON-SCHEMA.md`'s `--rules-catalog` section.

### G2 — Gateway loss with healthy WiFi

- Trigger: `gateway.loss_pct >= 20 AND NOT W1` (no weak signal to blame, so G1 does not fire)
- Severity: `critical` — always, whatever the suspected cause.
- Recommendation: branches on what was measured, like G3:
  * wired ethernet, or Wi-Fi with a middling signal — the router itself is misbehaving; reboot it (on ethernet, check the cable);
  * half-duplex ethernet (`ETH-2` fired) — fix the negotiation first, not the router;
  * Wi-Fi with a **strong** signal (`wifi.rssi >= THRESH_WIFI_ASYMMETRIC_MIN_RSSI`) — the Mac hears the router well, so the likely cause is the router struggling to hear the Mac back through walls or interference (a router transmits far louder than a laptop); move closer, and reboot the router if it persists. This is the case the retired rule `W5` used to claim as a `warn`.
- Rationale: the strong-signal case lives inside G2 rather than beside it because `lib/monitor.sh` and `lib/diagnosis.sh` must name the same rule at the same severity for the same link. A cause hypothesis picks the sentence; it never lowers the severity of measured critical loss.

### G3 — Gateway loss below the critical floor

- Trigger: `LOSS_WARN_PCT <= gateway.loss_pct < 20` (i.e. 10–19%)
- Severity: `warn`
- Evidence: gateway loss%.
- Recommendation: branches on what was actually measured, the same shape
  G1/G2 use above it:
  * WiFi with `wifi.rssi <= THRESH_WIFI_RSSI_WEAK_DBM`, or a measured
    `wifi.snr < THRESH_WIFI_SNR_LOW_DB` — blame the weak signal; move
    closer to the router or switch to a less crowded band/channel.
  * WiFi with a good signal — Wi-Fi interference (microwaves,
    neighbouring networks, distance) is still the most common cause at
    this level; a router restart helps if it persists.
  * Ethernet — the cable or the switch port.
- Rationale: G1/G2 start at 20%, and until v0.6.0 nothing covered the band
  beneath them. The Report card coloured its Router row yellow from 1%
  upward, but colour is not a diagnosis: `ok()`/`warn()`/`bad()` are pure
  printers and only `add_diag` moves `MAX_SEVERITY`. So 15% loss to the
  user's own router printed a yellow row directly above "Nothing obviously
  wrong — your network looks healthy" and exited 0. At that rate every
  page load stalls on a retransmit and calls break up.
- Wording amendment: a non-technical reader does not reliably know that
  "your router" and "your internet" are different things, so a message
  that names only the router still gets read as "my internet is broken" —
  and from there, as the ISP's fault. G1/G2/G3 now say in plain words that
  the loss is on the connection *inside the home*, not with the internet
  provider, and G3 additionally says the internet service itself looks
  fine from here. Each also names the likely cause instead of stopping at
  the verdict: Wi-Fi signal/interference, or on ethernet, the cable/port.

### P1 — DNS down, public unreachable

- Trigger: `public.ok == false AND gateway.loss_pct < 20 AND dns.ok == false`
- Severity: `critical`
- Recommendation: DNS or upstream ISP outage.

### P2 — Public unreachable, DNS up

- Trigger: `public.ok == false AND gateway.loss_pct < 20 AND dns.ok == true`
- Severity: `critical`
- Recommendation: ISP-side outage.

> **Threshold amendment (v0.6.0).** Both guards were `gateway.loss_pct == 0`
> exactly. Adding G3 exposed the hole that created: an outage measured
> alongside, say, 8% gateway loss matched neither P1/P2 (loss was not zero)
> nor G1/G2 (loss was under 20), so a total loss of internet produced no
> diagnosis at all. The guard now means "the router is not the problem",
> not "the router is flawless". It is `loss_below`, not `! loss_at_least`,
> so a gateway that was never measured does not read as clean.

### L1 — Severe internet-side packet loss

- Trigger: `inet.loss_pct >= 20 AND inet.loss_pct_alt >= 20 AND
  gateway.loss_pct < 10 AND NOT ICMP-1`
- Severity: `critical`
- Evidence: loss% to both public targets, gateway loss% for contrast.
- Recommendation: the fault is past the user's own router — the line, the
  modem, or the ISP. Reboot the modem once, then report the loss figures.
- Rationale: this is the gap that motivated the whole v0.6.0 rule set.
  `INET_LOSS` had been measured, written to JSON, and used to colour a
  Report-card row since v0.4.0, but **no rule ever read it**. P1/P2 could
  not cover the case because they require `public.ok == false`, and under
  heavy-but-partial loss curl still succeeds — TCP simply retransmits its
  way through. The result: 40% loss upstream of a clean router printed a
  red "Latency" row immediately above "Nothing obviously wrong" and exited
  0. That is precisely the state a user describes as "the internet is
  down" — everything technically works, nothing finishes.
- Why two targets: 1.1.1.1 and 8.8.8.8 are probed independently and both
  must exceed the threshold. One lossy target and one clean one is far
  more likely to be that anycast operator rate-limiting ICMP than a fault
  on the user's line, and caps out at L2.

### L2 — Moderate internet-side packet loss

- Trigger: `(inet.loss_pct >= 10 OR inet.loss_pct_alt >= 10) AND
  gateway.loss_pct < 10 AND NOT L1 AND NOT ICMP-1`
- Severity: `warn`
- Evidence: loss% to both public targets.
- Recommendation: re-run when it feels worst; report if it persists. Often
  time-of-day congestion on the ISP's local segment.

### ICMP-1 — Ping filtered upstream, real traffic fine

- Trigger: `inet.loss_pct == 100 AND inet.loss_pct_alt == 100 AND
  public.ok == true AND tcp_reach.any_ok == true`
- Severity: `info`
- Evidence: both targets at 100%, contrasted with working curl and TCP.
- Recommendation: none — the connection is fine, the latency numbers just
  can't be measured.
- Rationale: total loss to both public targets *while curl fetched a page
  and TCP/443 connected* is not an outage; real 100% loss would have taken
  both of those with it. It is an ISP or middlebox dropping ICMP wholesale,
  which is common. Without this guard L1 would announce an ISP fault on a
  perfectly good link — the same false-critical shape as the ping6 bug
  fixed in v0.5.2. ICMP-1 is checked first and suppresses L1 and L2.
  TCP-1 covers the analogous case one hop earlier, at the gateway.

### Loss thresholds and how the probe is measured

`LOSS_WARN_PCT` (10) and `LOSS_CRIT_PCT` (20) are defined in
`lib/globals.sh` and shared by every rule above *and* by the Report card,
so a coloured row always has a matching diagnosis beneath it.

Each probe sends 20 packets at 0.2 s spacing, which puts the reportable
quantum at 5%. Both thresholds land on a whole number of dropped packets —
warn at two, critical at four — and a bats test enforces that, because the
original 8-packet probe made every threshold below 12.5% unexpressible.

Warn sits at two drops rather than one as a **judgement call**: a clean
link reports 0.0% on both targets in every trial, so a 5% floor would not
misfire here, but a single transient drop in twenty is an ordinary event
on real links and warning on it across the user base would be noise.

#### ping's `-t` flag corrupted every loss measurement

Worth recording, because it invalidated an earlier version of this very
section. On macOS, `ping -t` is a deadline for the **whole run** — not a
per-packet TTL, which is what `-c 8 -t 2` looks like it means. Measured:

| Command | Result |
|---|---|
| `ping -c 20 -i 0.2 -t 2` | **10** packets transmitted — half the probe silently discarded |
| `ping -c 20 -i 0.1 -t 2` | 20 sent, 19 received, **"5.0% loss"** — the last reply lands after the deadline |
| `ping -c 20 -i 0.1` | 20/20, **0.0%**, every trial, both targets |
| `ping -c 20 -i 0.2` | 20/20, **0.0%**, every trial, both targets |

So a healthy link reported a permanent 5% loss floor, and a probe asked
for 20 packets sent 10. An earlier draft of this document explained that
5% as ICMP rate-limiting by the anycast operators and set the warn floor
above it on that basis — the explanation was wrong, and the evidence for
it was the bug. `-t` is now absent from both loss probes; `with_timeout`
supplies the outer bound instead, since it cannot corrupt the measurement.
A regression test greps for the flag's return.

#### The probe runs serially

`internet_ping_run` was moved out of the parallel batch in v0.6.0.
Measuring loss while DNS, TCP, NTP, the WiFi scan and two WAN checks
compete for the same interface measures the tool, not the network. The
first full run with the probe in the batch reported 30% loss on a link an
isolated probe showed to be clean; most of that was the `-t` truncation
above, but the methodology is wrong regardless, and this number now
decides a critical diagnosis. It costs ~4 s.

### D1 — Partial DNS, internet reachable

- Trigger: `dns.ok == false AND public.ok == true`, and neither `SOCK-1` nor `CONN-1` is firing.
- Severity: `warn`
- In the monitor, D1 fires only after the lookup has failed for `THRESH_MON_CONN_CONFIRM_CYCLES` consecutive medium-tier samples. One `dig +tries=1` is one sample of something that can fail without the resolver being at fault. The scan has no streak: it already asks three resolvers two questions each.
- Recommendation: restart the router to refresh its DNS cache, or toggle Wi-Fi off and on. For secure lookups without breaking local networks or captive portals, consider Encrypted DNS (DoH) in your browser. Do not hardcode static DNS in macOS network adapter settings.
- When `D6` also fires, the recommendation is dropped from the summary and `D6` carries the only remedy.
- **Void under `SOCK-1`.** D1's evidence is an empty `dig`. If this Mac could not open a UDP socket, an empty `dig` says nothing about the resolver, and "restart your router" cannot help. See `SOCK-1`.
- **Void under `CONN-1`.** When other new connections fail alongside the lookups (see `CONN-1`), "your DNS server is flaky" names a cause nobody measured and sends the reader to the wrong box.

### D2 — No name lookups working at all

- **Trigger:** `DNS_LINES` non-empty (the check ran), `dns.ok == false`,
  and `public.ok == false`.
- **Severity:** warn. The connection failure it accompanies is already
  critical; a second critical would double-count one fault.
- **Recommendation:** fix the connection first; if lookups still fail once it is back, restart the router to refresh its DNS resolver.

**Precedence: D1 and D2 are mutually exclusive**, split on `public.ok`.
D1 is the partial case and says "everything else works, so it's your
resolver" — a sentence that is only true when everything else does work.
D2 is the total case and deliberately declines to blame the resolver.

**Why D2 exists.** D1's `public.ok == true` guard meant a network with no
internet fired *no* `dns`-category rule at all, however badly DNS was
failing. `RunReportView` colors the "Name lookups (DNS)" row from the
categories of the rules the CLI hands it, so the report card showed a
green dot beside the words "0 of 6 resolvers OK" — visible in the
screenshots that prompted this work. The row was right and the dot was
wrong, and the missing piece was a rule, not a renderer: per CLAUDE.md the
GUI holds no diagnostic logic, so a threshold or verdict added to Swift to
paper over this would have been the wrong fix in the wrong file.

### D3 — Slow DNS resolver latency

- Trigger: `dns.resolver_ms > 250 AND dns.ok == true`
- Severity: `warn`
- Evidence: query response time in ms from primary system resolver.
- Recommendation: restart the router to clear slow DNS proxying, or enable Encrypted DNS in your browser for snappier browsing without breaking captive portals. Dropped from the summary when `D6` fires, which carries the remedy instead.
- Rationale: High DNS latency stalls initial TCP/TLS connections for every new domain or hyperlink clicked.

### D4 — DNS hijacking and search redirection

- Trigger: non-existent domain query returns an IP address instead of NXDOMAIN
- Severity: `warn`
- Evidence: redirected IP returned by system resolver.
- Recommendation: turn on Encrypted DNS (DoH) in your browser or configure standard resolvers on the router to prevent ISP tracking.
- Rationale: ISPs intercept failed queries to show search ads or track user activity.

### D5 — Unresponsive primary DNS resolver (silent fallback)

- Trigger: `primary_dns_fail AND secondary_dns_ok`
- Severity: `warn`
- Evidence: primary resolver failing all queries while secondary resolver responds.
- Recommendation: remove the unresponsive DNS server from System Settings or restart the router. Dropped from the summary when `D6` fires, which carries the remedy instead.
- Void under `SOCK-1` and `CONN-1`, for the reasons given under `D1`.
- Rationale: macOS queries resolvers in the order configured. When the primary resolver fails or drops packets, the OS resolver must wait for a 2-to-5 second timeout before retransmitting the query to the secondary resolver. Web browsing and apps suffer constant hesitations and stalls even though lookups eventually succeed.

### D6 — Guided switch to a better DNS

- **Trigger:** all of
  - the check ran (`DNS_LINES` non-empty) and the router-supplied resolver `SYS_RES` is known;
  - a public resolver (1.1.1.1 or 8.8.8.8) answered in the same scan;
  - that resolver is **failing** (`DNS_PRIMARY_FAIL`, every probe of it came back empty) **or slow** (`SYS_RES_MS` above `THRESH_DNS_LATENCY_WARN_MS`, the same cutoff `D3` uses — no second one);
  - it is not already the user's choice: `dns_is_manual_override` is false, `SYS_RES` is not itself a well-known public resolver, and no encrypted DNS profile is active (`EDNS-1`);
  - `SOCK-1` is not firing — in that incident switching resolver would not have helped;
  - `CONN-1` is not firing — every resolver dropped the same questions, so the router's is not the odd one out.
- **Severity:** `info`. It is advice, so it never moves the exit code.
- **Scope:** scan only. The monitor probes one resolver and has no public one to compare against.
- **Evidence:** the resolver's address and, when slow, its latency.
- **What it says:** one plain sentence on what DNS is, then one fix: restart the router, and if it keeps happening add plain public DNS (1.1.1.1 / 8.8.8.8 in System Settings → Wi-Fi → Details → DNS). It lists the downsides the audience will not know: names that exist only on the local network (printers, a work intranet, `router.lan`) stop working; some networks block outside DNS entirely; a hotel or café sign-in page may not appear on some networks; on macOS the manual setting applies to **every** Wi-Fi network; a router's parental or content filter is bypassed. It then says how to undo it, states that this DNS is **not** encrypted, and mentions the browser's Secure DNS as an optional extra that does not fix the fault by itself. Encrypted DNS is not the lead recommendation: a system-wide profile blocks sign-in pages more often than plain DNS does, and a browser setting leaves the rest of the Mac on the failing resolver.
- **Guidance only.** Changing DNS needs admin rights and writes system network state, and the project is sudo-free and read-only by contract. Hopwatch says so in the summary.
- **Relationship to `D1`, `D3` and `D5`.** They describe the same fault and used to end in a different remedy (restart the router / update your DNS settings). Two paragraphs telling the user different things is worse than one, and suppressing them would lose a rule ID that history, alerts and the app's attribution key on. So all three still fire, with their rule, severity and observation unchanged, but when `D6` fires they stop at the observation and `D6` carries the only remedy (router restart first, then the switch). When `D6` does not fire, their text is unchanged.

### D7 — macOS DNS lookup service stuck or stale cache

- **Trigger (scan):** `DNS_SYS_FAIL == 1` — the configured primary DNS server (`SYS_RES`) resolved a probed hostname via direct `dig`, while macOS's own lookup service (`mDNSResponder`, queried via `dscacheutil -q host -a name`) returned no address for that same hostname — and neither `SOCK-1` nor `CP-1` is firing. When `TARGET` is a bare apex domain (e.g. `amazon.com`), `www.<TARGET>` is also checked whenever `SYS_RES` resolves it, catching stale negative cache entries on the `www.` redirect target.
- **Trigger (monitor):** on a medium-tier cycle where `dig` resolved `cloudflare.com` via the system resolver (`MON_DNS_OK == 1`), `dscacheutil` failed to resolve `cloudflare.com` twice in a row (`MON_DNS_SYS_FAIL == 1`), and neither `SOCK-1` nor `CP-1` is firing.
- **Severity:** `warn`.
- **Repair offered:** `restart-lookups` (flushes the macOS DNS cache and sends `SIGHUP` to `mDNSResponder`, asking for an administrator password).
- **Why it exists.** `dig @<server>` bypasses `mDNSResponder`, whereas browsers, `curl`, and every macOS app resolve through `mDNSResponder`. After sleep/wake or network transitions, `mDNSResponder` can cache a long-lived `No Such Record` entry (or wedge entirely) while direct `dig` probes stay green — leaving websites broken in Chrome while Hopwatch reported everything healthy.
- **Impact:** browsing, calls, and streaming `degraded`.

### SOCK-1 — This Mac cannot open new network connections

- **Trigger:** `DNS_LOCAL_FAIL == 1` (scan) / `MON_DNS_LOCAL_FAIL == 1` (monitor). It is set only after a DNS probe came back empty, by either of two independent signals: `helpers/sockcheck.py` could not bind a UDP socket to port 0 (it prints the errno name, e.g. `EADDRNOTAVAIL`), or `dig`'s own stderr said `socket_bind` / `address not available`. A healthy run, in which every lookup is answered, never runs the check.
- **Severity:** `critical`. Name lookups cannot work at all; new connections of any kind may fail.
- **Repair offered:** `quit-app` when the top holder of the UDP sockets holds at least `THRESH_SOCK_HOLDER_SHARE_PCT` of them and resolves to an app the user can quit (`lsappinfo`, walking up the parent chain because helper processes such as Chrome's do not resolve on their own); otherwise `restart-mac`. The summary's "Quit <app>" clause and the button always name the same app.
- **Suppresses `D1`, `D2`, `D5`, `V6-2` and `D6`** for that run: their evidence is an empty `dig`, which is void when the question never left the machine. In the monitor it suppresses `D1`.
- **Why it exists.** On 2026-10-07 the Mac could not open a UDP socket (`dig: isc_socket_bind: address not available`, system-wide, cured only by a reboot; TCP DNS and ping still worked). `D1` told the user their DNS was flaky and to restart the router for over an hour. The likely cause is ephemeral-port exhaustion from a process leaking sockets; this is not proven, because the reboot erased the evidence.
- **Evidence, captured at the moment of the fault because a reboot erases it:** the UDP socket count (`netstat -an -p udp`); the top holders by process (`lsof -nP -iUDP`, sudo-free, so only the user's own processes are visible); and whether DNS over TCP (`dig +tcp`) still answers. In `--json` these are the `dns_local` object; in the monitor they ride in `dns.local_fail` / `dns.local`, and the `--journal` line that records the fault carries them as `evidence`.
- **The "quit <app>" clause is conditional.** The summary names the top holder only when it holds at least `THRESH_SOCK_HOLDER_SHARE_PCT` of all UDP sockets. Below that it is just a busy app, and a holder that is a system process is invisible without root. In both cases the summary drops the clause and says to restart the Mac. The rule itself fires on a failed bind, not on a count, so it needs no cutoff.
- **Recommendation:** quit the named app, or restart this Mac. Restarting the router will not help, and the summary says so.
- **Impact:** every activity `broken`.

### CONN-1 — New connections are being refused or dropped

- **Trigger (scan):** all of
  - the DNS check ran and was *partly* answered: at least one lookup failed and at least one succeeded (a run in which nothing answered belongs to `D1`/`D2`/`D5`);
  - **either** one name went unanswered by `THRESH_CONN_RESOLVERS_TOGETHER` or more different resolvers (unrelated operators dropping the same question), **or** a direct TCP/443 connect to a bare IPv4 address in the TCP-reach panel failed too (hostnames are ignored: connecting to one resolves it first, so a lookup failure would count twice);
  - ping is clean: gateway loss is measured and below `LOSS_WARN_PCT`, and neither internet leg is at or above it (an unmeasured internet leg does not count against the rule, so `--quick` can reach it);
  - real traffic is getting through (the same test `P1`/`P2` use), there is no captive portal (`CP-1`), and `SOCK-1` is not firing.
- **Trigger (monitor):** the same observation, built from the medium tier: the first resolver's lookup failed, with a second unrelated resolver (1.1.1.1, or 8.8.8.8 when the first is 1.1.1.1) asked only after that failure, and/or a TCP/443 probe failed. It fires after `THRESH_MON_CONN_CONFIRM_CYCLES` consecutive samples with a failure in which either both resolvers failed on the same sample, or a lookup failed in one sample and a connect in another. While a first failure waits for confirmation the monitor re-probes at its fast cadence rather than waiting out the 60 s medium tier. Once confirmed the rule is held until the same number of consecutive clean samples, so an intermittent fault does not flash on and off.
- **Severity:** `warn`.
- **Why it exists.** On 2026-10-08 this Mac's own torrent client (Stremio's bundled `node` server, 210 UDP sockets and 67 connections stuck in `SYN_SENT`) flooded the router with new flows. UDP DNS to 1.1.1.1 and 8.8.8.8 timed out about 10% of the time and TCP/443 connects were "refused" in 10-40 ms about 60% of the time, while ping to the router and to the internet showed 0% loss throughout. Hopwatch said "your DNS server is flaky" one moment and "port 443 is blocked" the next: two verdicts on two probes of one fault, each naming a cause nobody had measured. Quitting the app took every failure to 0 of 120. See `docs/investigations/2026-10-08-flaky-dns-vs-web-blocked.md`.
- **What it says:** what was observed (new connections refused or dropped while pings are fine, and how many lookups and connects failed) and that this check did not find the cause. It never claims a firewall, a resolver or a router fault.
- **Evidence for the app, gathered only once the rule is about to fire:** per process, the UDP sockets (`lsof -nP -iUDP`) and connections in `SYN_SENT` (`lsof -nP -iTCP -sTCP:SYN_SENT`), against the system-wide counts from `netstat`. User-level `lsof` only; a holder that belongs to the system is invisible, and then no app is named.
- **Repair offered:** `quit-app`, when the top holder holds at least `THRESH_SOCK_HOLDER_SHARE_PCT` of all those flows **and** at least `THRESH_CONN_HOLDER_MIN_FLOWS` of them, and resolves to a regular GUI app (`dns_resolve_gui_app`: parent chain first, then the `.app` bundle the executable sits in, which is how Stremio's `node` is found). The floor exists because "most of the flows" is true of any browser on a quiet Mac; a flood is hundreds. Without a named app the summary suggests restarting the router and offers no button.
- **Suppresses `D1`, `D5` and `D6`** (and their remedy text) in the scan; `D1` in the monitor. Does not fire under `SOCK-1`, `CP-1`, `P1`/`P2` (nothing gets through), `G*`/`L*`/`TCP-1`/`ICMP-1` (ping is not clean).
- **Known false positive:** a network that drops outbound DNS to public resolvers *and* refuses direct 443 connections to their addresses, while the router's own resolver works, reads as `CONN-1`. The sentence is still true to what was observed; it does not claim a cause.
- **Impact:** calls, streaming and browsing `degraded`.

### HOG-1 — One app is using up the connection

- **Trigger (scan):** all of
  - the latency gate: gateway RTT at or above `THRESH_HOG_GW_RTT_MS` (the `BL-1` gateway floor), or ping jitter at or above `THRESH_HOG_JITTER_MS` on the router leg or the internet leg;
  - ping is clean: the same test `CONN-1` uses (gateway loss measured and below `LOSS_WARN_PCT`, neither internet leg at or above it);
  - real traffic is getting through, there is no captive portal (`CP-1`), and `SOCK-1` is not firing;
  - when the full check took its `TR-1` traffic sample (`--quick` does not), that sample saw the link busy (`THRESH_HOG_MIN_MBPS` in either direction) and, after the capture below, in the same direction as the app. Latency measured in one minute is not explained by traffic from another;
  - then one `nettop` capture of `THRESH_HOG_SNAPSHOTS` snapshots `THRESH_HOG_SAMPLE_S` seconds apart finds a top app group, folded by resolved app bundle, in one direction that
    - holds at least `THRESH_HOG_DOMINANCE_PCT` of everything that is not Hopwatch's, in that direction ("one app");
    - is sustained, on **every** interval of the capture, not on average;
    - is big enough. **Capacity known** (a full check measured a speed in that direction): the app's rate is at least `THRESH_HOG_MIN_MBPS` and at least `THRESH_HOG_LINK_SHARE_PCT` of `rate + measured speed`, because a speed test run beside a hog measures what is left over (`TR-1`). **Capacity unknown** (`--quick`, the monitor): the slowest interval is at least `THRESH_HOG_UNKNOWN_CAPACITY_MBPS`.
- **Trigger (monitor):** the same gate, evaluated every fast cycle, held for `THRESH_MON_HOG_CONFIRM_CYCLES` consecutive cycles before the monitor spends a capture; at most one capture per `THRESH_MON_HOG_RECHECK_S` while the gate stays open. A capture that finds an app turns `HOG-1` on; a capture that does not turns it off; so does the gate staying shut for the confirmation count. The monitor never has a speed figure, so it always judges as capacity-unknown, and a later full check, which does, may decline a finding the monitor raised. The monitor persists the measured app/process, direction, rate, dominance and observation time with HOG-1 activity events. A new capture while the rule remains active emits `rule-updated`, updating evidence without creating a new occurrence. The quick scan diagnosis still carries the Quit button.
- **Severity:** `warn`.
- **Hopwatch's own traffic is never the answer.** A full check saturates the link on purpose (`bufferbloat_run`, the speed test), so while one runs its `curl`s and `speedtest` are the biggest talkers on the Mac, and the monitor is a different process from the check. `helpers/hog.py` reads one `ps` table and counts as Hopwatch's: this process and its descendants; any process with a `hopwatch` or `hopwatch` command line (run directly or as a shell's script) among its ancestors, which is how a check run by the app, a terminal or the launchd watcher is recognised from outside; and the probe tools only Hopwatch runs here (`speedtest`, `mtr`, `ping`, `traceroute`, `dig`, `sntp`, `gping`, `nettop`). A pid that `nettop` reported and `ps` no longer lists cannot be shown to be anyone's and is treated the same way. Hopwatch's own or unverifiable traffic of `THRESH_HOG_MIN_MBPS` or more in a direction **voids that direction**: the latency has an explanation that is not the candidate, and naming a bystander would be a guess.
- **Naming and the button.** The app is resolved with `dns_resolve_gui_app`, as in `SOCK-1` and `CONN-1`. A process that does not resolve to a quittable regular GUI app (a system daemon such as `bird` or `nsurlsessiond`, a root process, a command-line tool, a VPN daemon, Hopwatch itself, Finder) gives the finding without a name and without a button; the process name appears only in the technical clause. Rates, not lifetime counters, decide, so a daemon with a large counter and no current traffic (`mDNSResponder`) is never a candidate.
- **Repair offered:** `quit-app`, only when an app was named.
- **What it says:** what was measured (the app's rate, that it is most of what the Mac is sending or receiving, what the pings are doing) and that quitting it is a quick way to find out whether it is the cause. It never claims a cause it did not measure, and says it could not tell which app when it could not.
- **Cost.** Nothing on a healthy cycle. When the gate passes, one capture: ~5 s of wall clock and ~2 s of CPU. The scan pays it once; the monitor at most once a minute, and only while latency is already bad.
- **Relationship to `TR-1`.** `TR-1` says the Mac was using the link while a full check measured it and names the busiest process, so every figure can be read with that in mind; it has no pid, so it cannot offer a button. `HOG-1` is the finding with a name and a button, gated on the latency actually suffering. Both can appear on the same report and say compatible things.
- **Known limits.** A VPN carries the same bytes as the apps inside it, so the daemon and the app each show roughly half the total and neither reaches `THRESH_HOG_DOMINANCE_PCT`: the rule stays silent. An app that talks only through a system daemon (an `nsurlsessiond` upload) is unnamed. `nettop` cuts names at 15 characters; the app name shown comes from the bundle, not from `nettop`.
- **Impact:** calls, gaming and VPN `degraded`.

### B1 — Bufferbloat at gateway hop

- Trigger: `bufferbloat.gw_grade ∈ {C, D, F}`
- Severity: `warn` (C, or D/F when bandwidth ≥ 150 Mbps) / `critical` (D, F on constrained or unmeasured links)
- Evidence: idle gw RTT, loaded gw RTT, delta in ms, grade.
- Recommendation: pause heavy downloads during calls or games, or enable Smart Queue Management (SQM)
  or QoS in router admin settings.
- Rationale: the latency spike happens before traffic ever leaves the LAN,
  so the queue depth lives in your router's WAN egress buffer. On fast connections (≥ 150 Mbps),
  ordinary tasks rarely saturate the link so severity is downgraded to warning.

### B2 — Bufferbloat at ISP hop only

- Trigger: `bufferbloat.inet_grade ∈ {C, D, F}`
- Severity: `warn` (C, or D/F when bandwidth ≥ 150 Mbps) / `critical` (D, F on constrained or unmeasured links)
- Evidence: idle internet RTT, loaded internet RTT, delta, grade.
- Recommendation: your ISP's CPE/uplink is the bottleneck. Call the ISP;
  if you control the modem, try a firmware update. On fast connections (≥ 150 Mbps),
  severity is downgraded to warning.

## Rules added for the 14 enhancements

All of the below are implemented and can fire.

### M1 — Path MTU below 1500

- Trigger: on direct links, `mtu.effective < 1500`. On active VPN or split tunnels, suppressed for standard tunnel MTUs (1280–1499 bytes), only fires if `mtu.effective < 1280`.
- Severity: on direct links: `warn` (1400–1499) / `critical` (< 1400). On active VPN/split tunnel: `warn` (< 1280).
- Evidence: largest DF-set payload that got through and the inferred MTU.
- Recommendation: classic symptom of PPPoE / VPN / tunnelled link. Add MSS
  clamping at the router or shrink the WAN MTU. On VPNs, tunnel overhead naturally reduces MTU.
- Rationale: TLS ClientHello + cert chain push frames to the path-MTU
  ceiling; if DF is set and the router doesn't return ICMP frag-needed, the
  handshake hangs while smaller-frame sites still work. Standard tunnel MTUs (1380–1420 bytes)
  are expected and normal on VPNs, so warnings are suppressed unless MTU drops below the IPv6
  minimum of 1280 bytes.

### MT1 — First lossy hop identified

- Trigger: a hop in the mtr report (`-c 60 -i 0.2` as root, `-c 20 -i 1`
  otherwise; see `THRESH_MTR_*`) (or the per-hop
  fallback) shows > 2% loss while the immediately previous hop had ≤ 2%.
- Severity: `warn`.
- Evidence: hop number and IP, the loss% on that hop and the previous one.
- Recommendation: blame this hop (and the router/ISP that owns it). Loss
  on later hops is usually inherited, not new.
- Rationale: each ICMP TTL-exceeded reply comes from a different router;
  routers further along the path may rate-limit ICMP, faking "loss" that
  doesn't affect real traffic. The first hop where loss appears is the
  one actually dropping packets.
### V6-1 — IPv6 broken while IPv4 works

- Trigger: `ipv6.available == true AND public.ok == true AND
  (ipv6.ping_loss >= 20% OR ipv6.aaaa_ok == false OR ipv6.tcp_v6_ok == false)`.
- Severity: `warn` (Happy Eyeballs will hide it for most traffic).
- Evidence: ping6 loss, AAAA OK?, TCP/443 to ipv6.google.com OK?
- Recommendation: router or ISP IPv6 misconfig. Reboot the router; if it
  persists, ask the ISP whether they've actually provisioned a v6 prefix.
- Rationale: macOS Happy Eyeballs races v4 and v6, picking the first
  responder. A degraded v6 path slows down loads of v6-preferred sites
  (large-CDN, Google, Cloudflare) by exactly the timeout window before
  v4 wins, ~250 ms — enough to feel like "the internet is laggy" without
  any v4-side culprit.
### V6-2 — Unresponsive IPv6 DNS resolver

- Trigger: an IPv6 nameserver is configured in system settings but fails to respond while IPv4 DNS works.
- Severity: `warn`
- Evidence: unresponsive IPv6 nameserver address from `scutil --dns`.
- Recommendation: restart the router to refresh its IPv6 prefix lease and DNS advertisement, or check its IPv6 DNS configuration in the router admin page. Do not disable IPv6 on the Mac.
- Rationale: macOS queries IPv6 DNS first, waiting 2–3 seconds for a timeout before falling back to IPv4.
### VPN-1 — VPN is carrying the default route

- Trigger: `vpn.active == true` (any of: scutil --nc shows Connected,
  tailscale status BackendState==Running, default route via utun*/wg*).
- Severity: `info` (it's a heads-up, not a fault).
- Evidence: VPN type and name.
- Recommendation: the "gateway" line is the VPN endpoint, not your LAN
  router. RTT, loss, and traceroute reflect the tunnel — for a true
  picture of the local link, disconnect the VPN and run hopwatch again.
- Trigger: `vpn.active == true`. Severity: `info`, so it never changes the
  exit code — an intentional VPN is not a fault.
- Emitted since v0.6.0. Between v0.1.0 and v0.5.2 this file and the README
  both promised the rule while `lib/vpn.sh` only printed a section line and
  no `add_diag` call existed anywhere, so an active VPN never reached the
  Diagnosis section at all.
- Rationale: users blame the router when the VPN is the actual
  bottleneck. Surfacing this up-front saves the support volley.
### TCP-1 — TCP works, ICMP is filtered

- Trigger: `tcp_reach.any_ok == true AND gateway.loss_pct >= 50 AND` the
  internet-side loss does **not** corroborate the gateway loss (below).
- Severity: `info` (the network is fine; ICMP is misleading).
- Evidence: which TCP probes succeeded, gateway loss%.
- Recommendation: ignore the ping-based failures — connectivity is up.
  ISPs / corporate gateways / hotel WiFi often block ICMP echo while
  letting TCP through.
- Rationale: ping-based diagnostics conflate "ICMP works" with "network
  works." A green TCP panel + red ICMP panel is the textbook tell.
- **Precedence: TCP-1 suppresses G1, G2 and G3.** It is evaluated before
  them, in both `lib/diagnosis.sh` and `lib/monitor.sh`, and when it fires
  the gateway-loss rules do not. Until this was so, both fired together and
  the report carried "reboot the router (unplug it for 30 seconds)"
  immediately above "the network is up; don't worry about the ping numbers
  above" — with the critical one owning the headline and the exit code, so
  every hotel and corporate network scored a `2`. TCP reaching 1.1.1.1:443
  means packets *are* crossing the gateway, so the gateway is forwarding and
  merely declining to answer pings itself; `THRESH_ICMP_FILTERED_LOSS_PCT`
  is deliberately set well above `LOSS_CRIT_PCT` so that inference is safe.
  No figure is lost — TCP-1's own text quotes the gateway loss percentage.
  If TCP is *not* reaching anything, there is no evidence the gateway
  forwards at all, TCP-1 does not fire, and G1/G2/G3 call the loss what it
  is.
- **Corroboration: TCP-1 does not fire when the internet-side pings are
  lossy too.** TCP "succeeds" through 60% loss because it retransmits, so a
  connect that lands does not show the path is healthy — and a gateway that
  only rate-limits its *own* replies does not also drop 60% of the pings it
  forwards to 1.1.1.1. The predicate is `loss_corroborates_gateway` in
  `lib/common.sh`, called by both engines: every measured internet leg
  (`internet.loss_pct`, `internet.loss_pct_alt`) is `>= LOSS_WARN_PCT`, at
  least one leg was measured, and the two are not both at
  `THRESH_ICMP_TOTAL_LOSS_PCT` (that is ICMP blocked wholesale, which is
  ICMP-1's job and still yields TCP-1). In that case TCP-1 stays silent,
  `status.icmp_filtered` is false, and G1/G2/G3 evaluate normally. Where
  TCP-1 still holds: gateway loss high with clean internet loss (the
  gateway forwards, only its own replies are missing), gateway and both
  internet targets at 100% (ICMP-1 territory), and internet loss not
  measured (`--quick`, or a monitor cycle with no ping summary), which
  leaves the inference exactly as it was. If only one internet leg was
  measured, that leg decides; a lone leg at total loss does not corroborate.
  The observed failure: gateway 58%, internet 61%/60%, TCP ok was reported
  as healthy (`TCP-1`, severity `info`) and the app showed "Gaming: Smooth"
  over a link losing more than half its packets.

### WS-1 — WiFi channel is congested

- Trigger: `wifi_scan.current_channel_neighbors > 3`.
- Severity: `warn`.
- Evidence: current channel, count of neighbour APs on it.
- Recommendation: switch to a less crowded channel — for 5GHz, try the
  upper UNII-3 block (149/153/157/161) which most consumer routers don't
  pick by default.
- Limitation: macOS Tahoe doesn't expose neighbour RSSI via
  `system_profiler`, so we can only count APs, not weight by signal
  strength. A neighbour with -90 dBm is "noise floor only" and doesn't
  really compete, but we count it the same as a -50 dBm AP next door.
### WD-1 — WiFi link is flapping

- Trigger: `wifi_disconnects.count > 3` over a 1-hour window.
- Severity: `warn`.
- Evidence: count + last 5 events from `log show`.
- Recommendation: roaming between APs, marginal signal at the desk, or
  a router firmware bug. If sticky/asymmetric roaming is suspected,
  disable the lower band's "auto" or split SSIDs by band.

### WF-1 — Wi-Fi is turned off

- Trigger: link down and Wi-Fi radio power reported off by `networksetup -getairportpower <dev>`.
- Severity: `critical`.
- Scope: live monitor (`--monitor`).
- Evidence: Wi-Fi radio power off with no default route.
- Recommendation: Turn Wi-Fi on in Control Center or System Settings.

### WJ-1 — Wi-Fi dropped and has not rejoined

- Trigger: link down with Wi-Fi radio power on, unassociated for longer than `THRESH_WIFI_REJOIN_GRACE_S` (45 s).
- Severity: `critical`.
- Scope: live monitor (`--monitor`).
- Evidence: Wi-Fi radio on but unassociated beyond grace period.
- Recommendation: Reconnect Wi-Fi by toggling the radio off and on to prompt macOS to rejoin known networks, or select your network in Wi-Fi settings.
- Repair: `reconnect-wifi` — a button on the finding, and, for a user who
  enabled "Automatically reconnect Wi-Fi", an automatic reconnect under the
  conservative conditions in
  [Automatic Wi-Fi reconnect](#automatic-wi-fi-reconnect).

- **ST-1** — Speed regression vs baseline.
### NT-1 — System clock drift > 30 s

- Trigger: `|ntp.drift_seconds| > 30`.
- Severity: `warn` or `critical`, by magnitude — the same call site
  grades smaller drifts down (the catalog says `varies`).
- Evidence: drift in seconds from `sntp -t 3 time.apple.com`.
- Recommendation: re-enable network time (System Settings → General →
  Date & Time → Set automatically).
- Rationale: TLS validates cert NotBefore/NotAfter against the system
  clock. > 30 s drift starts breaking handshakes on certs near their
  rotation window; days of drift breaks everything. Users see this as
  "nothing loads" without any network-level fault to blame.
- **BL-1** — Metric regression vs 30-day median (gateway RTT, RSSI, PMTU, etc.).
### DI-1 — Router unreachable at the hardware (ARP) layer

- Trigger: the gateway IP is marked `(incomplete)` in `arp -an`.
- Severity: `critical`.
- Evidence: the `(IP) at (incomplete)` line for the gateway.
- Recommendation: L2 to the router is broken — check the ethernet cable,
  the WiFi connection, or that the right router is actually set as the
  default gateway.
- Rationale: nothing above this in the stack matters if ARP can't
  resolve the router at all. Surface it early. Split from DI-2 (below)
  so "the router is unreachable at layer 2" and "two devices share an
  address" don't share a message — they have different causes and
  different fixes.

### DH-1 — DHCP lease expires soon

- Trigger: `dhcp.time_remaining_s < 600` and `> 0`.
- Severity: `warn`.
- Evidence: lease expiration time + computed minutes remaining.
- Recommendation: if a renewal fails (router rebooting, unreachable, or DHCP scope
  exhausted), the link will drop without warning. Watch for it.
- Rationale: DHCP clients renew at 50% (T1). A lease with less than 10 minutes remaining
  indicates that earlier renewal attempts failed or the router is unresponsive.

### DH-2 — DHCP-handed DNS differs from system resolver

- Trigger: `dhcp.dns_servers` does not contain `system.resolver`.
- Severity: `info`.
- Evidence: both addresses side-by-side.
- Recommendation: fine if intentional; surprising otherwise. Common
  cause: user manually set 1.1.1.1 or 8.8.8.8 in System Settings.

### V6-3 — The network is IPv6-only, by design

- Trigger: `IPV6_AVAILABLE`, `IPV6_AAAA_OK` and `IPV6_TCP_OK` all set,
  **and** the IPv4 `GATEWAY` is empty (`ipv6_is_v6_only`).
- Severity: `info`.
- Evidence: whether macOS set up a CLAT translator (`IPV6_CLAT`, an
  address in `192.0.0.0/29` per RFC 7335).
- Recommendation: none. Nothing is wrong.

**It heads the `N1` chain, and that placement is the whole rule.**
hopwatch's `GATEWAY` comes from `route -n get default`, which is IPv4 —
so a network that is IPv6-only leaves it empty and the run falls into
`N1c` ("joined with no route out") or `N1` ("no network connection at
all"). Both are critical, both exit 2, and both are false on a network
working exactly as intended and carrying the user's traffic perfectly
well. IPv6-only networks are normal on some mobile carriers,
universities and newer corporate deployments, and growing.

`V6-1` is the mirror of this and has existed for versions: broken IPv6
alongside working IPv4. This direction had no rule at all.

**The guard demands IPv6 be proven, not merely present.** A global
address is not enough — `V6-1` exists precisely because a
half-configured IPv6 stack is common. A real TCP connection over IPv6
plus a working AAAA lookup is the evidence that this network carries
traffic. Without both, an absent IPv4 gateway is a genuine outage and
`N1`/`N1c` go on saying so.

**Not verified against a real IPv6-only network.** The author had none
to hand: this machine is IPv4-only (`scutil --nwi` reports "No IPv6
states found"). The predicates are pure and fixture-tested, and the
CLAT range is RFC 7335's, but the end-to-end behaviour on an actual
NAT64 network is unconfirmed.

## What else is in the path

`VPN-2`, `PX-1` and `FW-1` all exist for one reason: **hopwatch equates
"carries my traffic" with "holds the default route"**, and macOS stopped
honouring that equation years ago. Split tunnels, PAC proxies,
NetworkExtension content filters, per-app proxies and DoH resolvers each
sit in the datapath *without* taking the default route — so every
measurement in the report still reads as a clean description of "the
network" while a different subset of it quietly stops describing what
the user's traffic actually does.

They were designed as one check (`lib/path.sh`) rather than five
features, because they are one bug wearing five disguises. The module
does not diagnose faults; it enumerates actors and says which
measurements each one undermines.

**All three are `info`, and worded as "here is something else in the
path" rather than as an accusation.** A split tunnel, a corporate proxy
and a content filter are usually working exactly as their owner
intended, and a network tool crying wolf about corporate security
software is worse than silence. What they add is the one sentence that
stops a user trusting a clean report while their work applications are
broken.

### EDNS-1 — Encrypted DNS profile active

- Trigger: a configuration profile installed on macOS (`profiles show -type configuration`) contains a `com.apple.dnsSettings.managed` payload.
- Severity: `info`.
- Evidence: the configured encrypted DNS server URL or address.

An encrypted DNS profile sends DNS queries over an encrypted channel (DoH/DoT) rather than using standard unencrypted lookups. Standard DNS tests in hopwatch are measured against local and public unencrypted resolvers for diagnostic baseline comparison, and may not reflect the resolver user applications actually query.

### PR-1 — iCloud Private Relay active

- Trigger: `PrivacyProxyServiceStatus` in `com.apple.networkserviceproxy` is non-zero.
- Severity: `info`.
- Evidence: Private Relay status active for Safari and Mail.

iCloud Private Relay encrypts and routes Safari and Mail web requests through Apple dual-hop proxy relays. Diagnostic measurements run directly via curl and ping to measure the physical network, so user web browsing takes a different path than what is measured in the report.

### VPN-2 — A split tunnel carries part of your traffic

- Trigger: `netstat -rn -f inet` shows a **non-default** route via a
  `utun*` / `ipsec*` / `wg*` / `ppp*` interface.
- Severity: `info`.
- Evidence: the tunnel interfaces carrying routes.

`VPN-1` fires on the *default route*. A corporate split-tunnel VPN
deliberately does not take it — it installs routes for the company's
prefixes only — so hopwatch reported a perfectly healthy network while
every work application was broken, and said nothing about the one
component that was failing.

**Interfaces are not evidence; routes are.** The machine this was
written on has `utun0` through `utun5` all UP and carrying no routes
whatsoever. macOS creates them as a matter of course, which is why
`lib/vpn.sh` already warns that "existence alone is meaningless" — and
why this rule keys on the routing table instead.

### PX-1 — A proxy or PAC file is configured

- Trigger: `networksetup -getwebproxy` or `-getautoproxyurl` reports
  `Enabled: Yes` for the service carrying the link.
- Severity: `info`.
- Evidence: `host:port`, or the PAC URL.

On a managed Mac a PAC file decides which destinations go direct and
which go through a proxy, so `tcp_reach`'s direct connections test a
path real traffic never uses. Nothing in hopwatch read these settings
before. Checked only for `LINK_SERVICE` — proxy settings are per-service
and only the service carrying this run's traffic is relevant.

### FW-1 — Network filtering software is in the path

- Trigger: `systemextensionsctl list` reports one or more extensions
  under `com.apple.system_extension.network_extension`.
- Severity: `info`.
- Evidence: the bundle IDs.

Zscaler, Netskope, Cloudflare WARP, Little Snitch and LuLu install
NetworkExtension content filters that sit in the datapath. When one
misbehaves it *is* the fault, and hopwatch would otherwise attribute its
symptoms to the router or the ISP.

Only the `network_extension` group counts. This machine has a camera
extension and a driver extension installed; neither is in the datapath,
and reporting them would be a false alarm on a very common setup.

### BR-1 — Browser may not work correctly after background update

- Trigger: A running Chromium-based browser (Google Chrome, Brave, Arc, Edge, Chromium) has an active framework version whose directory on disk has been deleted (usually after a background silent auto-update).
- Severity: `warn`.
- Evidence: Browser application name, running memory version, and current version on disk.
- Recommendation: Quit and relaunch the browser to finish the update and restore normal browsing.

When a browser updates in the background on macOS, the updater installs the new version into the app bundle and removes the previous version directory from `Versions/` to conserve disk space. While existing tabs and helper processes continue to execute in memory, any new tab or cross-site navigation requires spawning a new helper process from disk. Because the running browser attempts to execute the helper from its original version directory which is now missing, process spawning fails and the tab crashes with an unhappy face ("Aw, Snap!"). Hopwatch detects this condition and warns the user that their browser may not be working correctly, advising a quick relaunch.

### DQ-1 — The run measured two networks

- Trigger: `netid_fingerprint_live` taken once after `dhcp_run` and again
  before `diagnosis_run` differ (`netid_fingerprint_changed`).
- Severity: `info`.
- Evidence: none quoted — the fingerprint carries the SSID and BSSID,
  and naming them would put a second network's identity in a report
  filed under the first.
- Recommendation: settle on a connection and re-run.

**The defect it closes.** A full check takes ~60 s. Walk out of Wi-Fi
range onto ethernet at second 30 and the run blends two networks: a
latency figure from one link, a speed figure from another, and a single
`network.id` stamped on both. It then goes into that network's history,
where `BL-1` judges every future run against a baseline describing a
transition. Roaming between two mesh APs does the same to `W1`/`W2` —
one averaged RSSI describing neither radio.

**It also changes what is stored, which is the larger half.**
`lib/output.sh` forces `NO_BASELINE=1` and `HISTORY_APPEND=0` on this
flag. Comparing a blend against either network's history manufactures
`BL-1` regressions out of the switch itself; *storing* it poisons the
baseline every future run on that network is measured against. Silently
filing it under one of the two was what happened before this rule.

**Why a fingerprint rather than a second `netid_run`.** Re-deriving
`NETWORK_ID` means re-running `iface`, `wifi` and `arp` — tens of
seconds to answer a question that four fast reads settle. The
fingerprint (interface, gateway, SSID, BSSID) costs ~15 ms and is not
the network's identity; it is a tripwire for the identity changing.

**An unreadable fingerprint is never a change.** If either reading comes
back empty — or as `|||`, every field blank, which an unprivileged
routeless run produces — the rule stays silent. A warning that fires on
every run is a warning nobody reads, and absence of a reading is not
evidence of a change.

### WI-1 — macOS is withholding the network's name

- Trigger: on Wi-Fi, `WIFI_NAME_HIDDEN == 1` — `lib/wifi.sh` saw the
  SSID come back `<redacted>` or empty *and* no caller supplied
  `NETDIAG_SSID_HINT`.
- Severity: `info`.
- Evidence: none needed; the absence is the finding.
- Recommendation: grant Location Services to whichever process runs
  hopwatch — which is not necessarily a terminal.
- Two texts, chosen on whether `GW_MAC` is known. See below.

**A data-completeness fact, not a network fault**, and the reason it is
a diagnosis rather than the log line it used to be is that the *stored*
consequence is what matters. Every run on a nameless network is filed
under `WiFi (SSID hidden by macOS)`, so a list of networks reads as a
column of identical placeholders and nobody can tell the café from the
office.

This project has three real Wi-Fi flapping episodes in its own recorded
history — 112, 241 and 173 disassociations inside an hour — and cannot
confirm they were even on the same network, for exactly this reason.
The two `info` lines in `lib/wifi.sh` were suppressed in a default run,
so nobody saw the problem until the data was already unusable.

**Two things this rule used to claim, both wrong, both corrected.**

*"History for this network gets mixed in with every other unnamed
network."* False whenever a gateway MAC is known. `lib/netid.sh` writes
the MAC into `network.id` and `helpers/history.py`'s `group_key` prefers
`mac:` over `ssid:`, so the grouping is correct and only the *label* is
generic. The claim is true only when there is no MAC to fall back on, so
the rule now emits one of two texts depending on `GW_MAC`. The version
that fires in the common case says checks are grouped by the router's
hardware address and nothing is mis-filed.

*"Grant Location Services to your terminal."* Wrong when the caller is
`Hopwatch.app` or the launchd watcher, and it sends people to a settings
pane that will not fix anything. The rule now names no particular app.

**A caller that can see the name can just hand it over.** TCC attributes
`ipconfig getsummary` and `wdutil` to `/usr/sbin/ipconfig` and
`/usr/bin/wdutil`, not to the process that spawned them — so
`Hopwatch.app`, which reads the real SSID over CoreWLAN and displays it at
the top of its own window, was launching a CLI that then reported macOS
would not tell it the name. Setting `NETDIAG_SSID_HINT` in the child's
environment fixes that: `lib/wifi.sh` uses it only after both of its own
scrapes have come back empty or `<redacted>`, records the provenance in
`wifi.ssid_source` (`"system"` vs `"caller"`), and `WIFI_NAME_HIDDEN` is
never set, so this rule does not fire at all. `lib/monitor.sh`
deliberately does *not* consult the hint — see the comment there: a
value captured once at spawn time is fresh for a scan and stale for a
process that outlives the network it was told about.

**Related instrumentation.** Two other gaps from the same investigation
are closed alongside this rule, neither of them a rule:

- `wifi.privileged` records whether the sudo-only scrape ran. Without
  it, `rssi`, `noise`, `snr`, `channel`, `phy` and `tx_rate` being
  `null` is ambiguous between "measured and quiet" and "never
  measured". Every radio field in those three stored spikes is null,
  and nothing said which — so there is no way to tell a weak-signal
  drop from an interference drop from an AP-side problem.
- `wifi_disconnects.events` stores the condensed event lines behind the
  count, capped at `THRESH_WIFI_EVENTS_STORED` (50) and newest last.
  The report still shows five, because the 2 KB-per-line `airportd`
  dumps would drown everything else; the record keeps more. macOS's log
  retention rolls over long before anyone investigates, so a line not
  captured at run time is gone.

### MET-1 — Metered connection

- Trigger: `LINK_METERED == 1`, set by `linkstate_run` when either the
  macOS service name carrying the link is a tethered one
  (`linkstate_is_tethered_service`) or the address falls in a phone
  hotspot's documented default range (`linkstate_is_hotspot_subnet`).
- Severity: `info`.
- Evidence: the service name where macOS gives one.
- Recommendation: none — it reframes the rest of the report.

**This one is about trust, not diagnosis.** The speed test runs *by
default* and moves hundreds of megabytes. On a phone's hotspot that is
the user's cellular allowance, spent by a tool they ran to ask a
question, without being asked. So `MET-1` comes with a **behaviour
change**: `speedtest_run` skips on a metered link unless `--speed` was
passed explicitly, and says so rather than skipping silently.

The GUI makes the stakes sharper: its one automatic full check fires on
joining a new network, and joining a phone's hotspot is exactly that
event. The guard lives in the CLI, which the app shells out to, so it
covers that path too.

`MET-1` itself fires whether or not the speed test was skipped, because
every *other* recommendation in the report changes on a tethered link.
"Reboot your router" and "check the cable" are nonsense when the router
is a phone in someone's pocket.

**Detection, and what it cannot see.** USB and Bluetooth tethering
announce themselves in the service name and are exact — this developer's
own service order lists `iPhone USB`. A phone's *Wi-Fi* hotspot is an
ordinary Wi-Fi network as far as every command-line tool hopwatch can
reach: nothing in `scutil --nwi`, `ipconfig getsummary` or
`system_profiler SPAirPortDataType` reports it as expensive. (The
`expensive` and `constrained` flags do exist in `NWPathMonitor`, but are
not exposed to any CLI.) So that case falls back to the documented
default subnets — `172.20.10.0/28` for iOS, `192.168.43.0/24` for
Android — which is a heuristic and knowingly so: it misses a
reconfigured hotspot, and a home network using `192.168.43.0/24` would
match.

That asymmetry is deliberate for the *skip*. A false positive there
costs an unrequested test that is announced and overridable; a false
negative costs real money.

It is **not** acceptable for the *claim*, which is why `MET-1` has two
wordings and `LINK_METERED_CERTAIN` chooses between them. On the service
name it states the fact: "You're online through \"iPhone USB\"". On the
subnet inference it says what it saw and why it acted, and offers the
way out — because telling someone on a home LAN that happens to use
`192.168.43.0/24` that they are "online through a phone" would be a
confidently wrong claim about their own network, which is the exact
failure this whole family of work exists to remove.

### SP-1 — The wireless link is the speed cap

- Trigger: on Wi-Fi, `SPEEDTEST_DOWN_MBPS >= WIFI_TX ×
  THRESH_WIFI_GOODPUT_CEILING_PCT / 100`, via `pct_at_least`.
- Severity: `info`.
- Evidence: the measured download and the negotiated PHY rate.
- Recommendation: use ethernet, or move closer and prefer 5/6 GHz.

**The wrong conclusion it prevents.** "hopwatch says 75 Mb/s, I pay for
500, my ISP is cheating me" — when the Wi-Fi link negotiated 130 Mb/s,
75 is the *most* that link can carry and no plan could deliver more
through it. Both numbers were already collected and nothing joined
them.

**Why a percentage rather than a margin.** Real TCP goodput over 802.11
is roughly half to two-thirds of the negotiated PHY rate and always well
under it — preamble, inter-frame spacing, ACKs and contention take the
rest. "Download ≈ PHY rate" never happens on a healthy link, so waiting
for it would mean the rule never fires.

`THRESH_WIFI_GOODPUT_CEILING_PCT` is 45, deliberately *below* that
50–65% band rather than inside it, because the expensive mistake is a
false positive: telling a user their Wi-Fi is the bottleneck when their
ISP is genuinely slow sends them to buy a router they do not need. A
50 Mb/s plan over a 130 Mb/s link is 38% and stays quiet; a gigabit plan
over the same link measures ~75 Mb/s, or 58%, and fires.

**Needs sudo.** `WIFI_TX` is one of the privileged Wi-Fi fields, so on
an unprivileged run this rule cannot fire at all. That is deliberate —
an explanation offered on a guess is worse than no explanation.

### ETH-1 — Ethernet negotiated below the port's capability

- Trigger: `LINK_MEDIA_MBPS < LINK_MEDIA_MAX_MBPS`, both parsed from
  `ifconfig -m <dev>` by `lib/linkstate.sh`.
- Severity: `warn`.
- Evidence: the negotiated rate and the port's advertised maximum.
- Recommendation: swap the cable; bypass any dock or hub.

No threshold. This compares two measured values, so on a genuinely
100 Mb/s-only adapter — where the negotiated rate *is* the maximum — it
stays quiet, because there the number is simply the truth.

**Why it matters.** A damaged pair in a cable, or a cheap dock, drops a
1000BASE-T link to 100BASE-TX. It is a 10× cap invisible everywhere in
hopwatch except this one line of `ifconfig`, and the speed test then
reports ~94 Mb/s — so the user calls their ISP about a gigabit plan that
is being delivered correctly.

### ETH-2 — Ethernet stuck on half duplex

- Trigger: `LINK_DUPLEX == "half"` **and** the port's `supported media:`
  block advertises a full-duplex mode
  (`linkstate_media_has_full_duplex`).
- Severity: `critical`.
- Evidence: the negotiated media string.
- Recommendation: set both ends back to automatic rather than a pinned
  speed; swap the cable if that does not take.

The full-duplex-capability check is what makes this a fault rather than
an observation: a link running half duplex on a port that can do full
duplex is a *failed negotiation*, while a port that only ever does half
duplex is simply old and saying so would be noise.

**It also corrects `G2` and `G3`.** Collisions on a half-duplex link
produce heavy gateway packet loss, which `G2` otherwise reports with the
headline advice "reboot the router" — sending the user to power-cycle a
box that is working perfectly. When `ETH-2` has fired, `G2` and `G3`
state the loss and point at the negotiation instead of offering a
second, contradictory fix.

### DH-3 — Self-assigned address, DHCP never answered

- Trigger, scan: no default route, `LINK_SELF_ASSIGNED == 1` — the active
  device's only IPv4 address is in `169.254.0.0/16`. Set by
  `lib/linkstate.sh::linkstate_run` via `linkstate_is_link_local`.
- Trigger, live monitor (`--monitor`): no default route and the Wi-Fi
  interface is associated but holds either a `169.254.0.0/16` address
  (offline reason `self-assigned`) or no IPv4 address at all (`wifi-no-address`),
  continuously for at least `THRESH_DHCP_ADDRESS_GRACE_S` (30 s). The grace
  matters: associated-but-addressless is the normal state for the first
  seconds of every join, wake and roam, and the rule must not fire on it.
- Severity: `critical`.
- Scope: both.
- Evidence: the interface, the SSID where there is one, and the
  self-assigned address itself where there is one.
- Recommendation: rejoin the network (or replug the cable) so the Mac
  asks again; restart the router if that does not take.
- Repair: `reconnect-wifi` (Wi-Fi only) — a button on the finding, and,
  for a user who enabled "Automatically reconnect Wi-Fi", an automatic
  retry every `THRESH_AUTORECONNECT_RETRY_S` (30 s), at most
  `THRESH_AUTORECONNECT_MAX_RETRIES` (4) times per outage. See
  [Automatic Wi-Fi reconnect](#automatic-wi-fi-reconnect).

**Why this is its own rule.** macOS assigns a `169.254` address when it
asks a network for one and nothing answers. It is the OS reporting the
*absence* of a lease — but it arrives on the same `ifconfig` `inet` line
as a real one, so `linkstate_parse_ifconfig_ip` returned it and
`linkstate_run` set `LINK_UP=1` and stopped searching. A total DHCP
failure was therefore recorded as a healthy, configured link.

It sits between the two rules it used to be confused with, and is a
third thing from both:

| | link | address | route |
|---|---|---|---|
| `N1` | none | — | — |
| **`DH-3`** | **yes** | **self-assigned** | **none** |
| `N1c` | yes | real lease | none |

Before this rule existed the case fell through to `N1`, which told a
user sitting on Wi-Fi at full signal that their Mac "has no network
connection at all — nothing is joined". The cause and the fix are both
entirely different from `N1`'s, so the wrong rule sent them to check a
cable that was fine.

`linkstate_run` also stopped preferring the *last* active device over
the first when nothing is configured; with self-assigned addresses now
reaching that path, the service order's ranking is what decides, since
it is macOS's own statement of which link the user thinks they are on.

### Automatic Wi-Fi reconnect

Not a rule: a decision the monitor makes about three of them, published as
`status.auto_reconnect` (see `docs/JSON-SCHEMA.md`). It is the one repair
that may start without a button press, and only for a user who turned on
"Automatically reconnect Wi-Fi" (off by default). Whether one is warranted,
and every number behind it, is decided in `lib/monitor.sh` against
`lib/thresholds.sh`; the app checks its setting and that no repair is
already running, then runs `--repair=reconnect-wifi`.

| Situation | Reason | Warranted when | Attempts |
|---|---|---|---|
| `WJ-1` | `wifi-dropped` | Wi-Fi on but unjoined for `THRESH_WIFI_REJOIN_GRACE_S`, the router stopped answering within `THRESH_MON_PRECURSOR_S` before the drop (`router-unreachable` only), and the radio was not switched off during the outage | 1 per outage |
| `DH-3` | `no-address` | the rule is firing (past `THRESH_DHCP_ADDRESS_GRACE_S`) and the radio was not switched off during the outage | every `THRESH_AUTORECONNECT_RETRY_S`, max `THRESH_AUTORECONNECT_MAX_RETRIES` |
| `G2` | `wedged-gateway` | Wi-Fi link up, real RSSI >= `THRESH_AUTORECONNECT_WEDGED_RSSI_MIN_DBM`, gateway loss >= `THRESH_AUTORECONNECT_WEDGED_LOSS_PCT`, `G2` firing (so not ICMP filtering), for `THRESH_AUTORECONNECT_WEDGED_SAMPLES` consecutive samples | 1 per episode, re-armed when gateway loss falls below `THRESH_AUTORECONNECT_WEDGED_RECOVER_PCT` |

Counters reset when the link returns, the network changes, or the monitor
saw a gap (sleep, pause).

**Restarts.** The app restarts the monitor on every network event, and a
Wi-Fi drop is one, so the process that sees an outage is normally a new one.
Everything above is therefore published in `status.carry` on every sample
(opaque; see `docs/JSON-SCHEMA.md`) and handed to the next process by the
app, which never reads it: when the router last stopped answering, the
precursor of a drop already in progress, when the Mac stopped being joined,
whether the radio was switched off during the outage, and the attempt
counters. The new process validates it strictly and refuses anything
malformed, from the future, older than `THRESH_MON_CARRY_S`, or about a
different network, which leaves a clean slate; a clean slate has no
precursor and so warrants nothing for WJ-1. Carried times stay the original
ones: the precursor window is still `THRESH_MON_PRECURSOR_S` from the real
loss and the rejoin grace still runs from the real start of the outage, so a
restart never makes old evidence look fresh, and the radio-off guard and
"once per outage" survive it. Nothing is written to disk.

The offline card's "last on Y" has one more hand-over, because the record
holds no names: the app also keeps `status.carry_network` and returns it in
`HOPWATCH_MONITOR_LAST_NETWORK`. The new process adopts it only when a record
was adopted, the link is down, the name's fingerprint is the one inside the
record, and the name has the shape of a name (not blank, not a placeholder,
bounded in length, no control characters). Otherwise there is no "last on"
clause: a name is never shown for a network other than the one that was lost.
The sentence under the headline ("Your router stopped responding right before
Wi-Fi dropped, which usually means it restarted.") is the CLI's, in
`link.offline.precursor_summary`, and is withheld while `DH-3` fires, since a
router that never answered the DHCP request is a better explanation than one
that "stopped responding". It names the link that dropped ("Wi-Fi", "the wired
connection", or "your connection" when a restarted monitor no longer knows),
and the short captions under the Mac node and the signal tile come from
`link.offline.reason_label`, so the app maps no reason to text.

Known limit: a user who picks "Disconnect" in the
Wi-Fi menu right after the router misbehaved is indistinguishable, to an
unprivileged process, from the router dropping them.

## Rules added in v0.3.0 — NAT / WAN topology

### WAN-1 — Outbound traffic load-balanced across multiple ISPs

- Trigger: 3 parallel probes to `ifconfig.co/json` return more than one
  distinct `asn_org`. Emitted by `lib/wan.sh::wan_load_balancing_run`.
- Severity: `warn`.
- Evidence: list of distinct ASNs and IPs observed.
- Recommendation: often intentional (multi-WAN router, mwan3, etc.) —
  it just explains the IP-rebinding TLS warnings and asymmetric-routing
  surprises that some apps complain about.
- Rationale: outgoing connections from the same Mac to the same
  destination can land on different egress paths, breaking sticky
  session assumptions in some services.

### WAN-1b — Same ISP, multiple public IPs (CGNAT round-robin)

- Trigger: 3 probes return one ASN but more than one IP.
- Severity: `info`.
- Evidence: ASN and the distinct IPs.
- Recommendation: usually carrier-grade NAT round-robin; nothing the
  user can fix locally. Worth flagging if a service complains about
  "your IP keeps changing."

### NAT-1 — Double-NAT detected

> **RETIRED — NAT-1 is no longer emitted as a diagnosis or alert.** This section
> stays because historical stored runs recorded `NAT-1` and `--rules-catalog`
> still titles and explains them; new runs will not emit `NAT-1`.

- Former trigger: traceroute path had > 1 consecutive home-side RFC1918 hops
  before the first CGNAT (`100.64/10`) or public address, detected by
  `lib/wan.sh::wan_double_nat_run` (pure parse over `TRACE_LINES`).
- Former severity: `warn`.
- Current behavior: chained home-side routers are routine on mesh Wi-Fi, ISP
  modem+router combos, apartments, and hotels, and do not break everyday
  browsing, calls, streaming, gaming, or outbound VPNs. Double NAT continues to
  be reported passively in `wan.double_nat` telemetry (JSON, the GUI Technical
  Detail panel, and the neutral NAT topology report-card row) without raising
  a warning, alert, or VPN degradation.

### UP-1 — UPnP / NAT-PMP is enabled

- Trigger: probe to the gateway via `upnpc -s` (Homebrew `miniupnpc`),
  raw SSDP M-SEARCH on `239.255.255.250:1900`, or NAT-PMP on
  `gateway:5351` returned a response.
- Severity: `info`.
- Evidence: which probe succeeded (`miniupnpc` / `ssdp` / `nat-pmp`)
  and the IGD URL when known.
- Recommendation: disabled-UPnP is the safer default; enabled means
  apps can open ports without asking. If you don't run games / Plex /
  Steam / consoles that need it, you can disable it in the router UI.
- Rationale: defensive call-out, not a fault — most home networks have
  UPnP on by default and the user may not realise.
- **Not emitted as a diagnosis.** UPnP state already has its own row on
  the Report card, and `wan_diagnosis_run` deliberately skips re-stating
  it so the same fact isn't reported in two places. The ID is reserved
  and documented; nothing calls `add_diag` with it.

### NAT-1b — ISP-side private transit (not your double-NAT)

- Trigger: `wan.double_nat.isp_transit_count > 1` while home-side
  double-NAT was *not* detected.
- Severity: `info`.
- Evidence: the `10/8` transit chain from the traceroute.
- Recommendation: none — this is the carrier's normal internal routing.
- Rationale: carrier-grade NAT puts RFC1918 hops in a traceroute that
  look identical to a home double-NAT. Splitting them (see
  `_wan_split_nat_chain`) stops hopwatch telling users to bridge a router
  they don't own. Only the home-side chain produces the actionable NAT-1.

## Rules added in v0.4.x–v0.5.x

### N1b — Router present, nothing public responds

- Trigger: `PUBLIC_CHECKED == 1` and `public.ok == 0` and gateway loss was
  never measured (a focused run such as `--mtu-only`).
- Severity: `critical`.
- Evidence: names the focus flag actually in use.
- Recommendation: re-run plain `hopwatch` for a full picture.
- Rationale: focused runs skip the gateway section, so P1/P2 can't
  evaluate and a real outage would otherwise produce no diagnosis at all.
  `PUBLIC_CHECKED` is what keeps it honest — `--wifi-only` never runs
  `public_run`, and before v0.5.1 the untouched `PUBLIC_OK=0` default made
  this critical fire, and exit 2, on networks whose internet was fine.

### DI-2 — Duplicate IP on the LAN

- Trigger: an IP in `arp -an` resolving to more than one MAC.
- Severity: `critical`.
- Evidence: the colliding IP list.
- Recommendation: two devices are fighting over one address and will
  randomly steal each other's traffic. Usually a static IP colliding with
  the DHCP pool, or a second DHCP server. Find and renumber one of them.
- Rationale: split from DI-1 so "the router is unreachable at layer 2"
  and "two devices share an address" don't share a message. They have
  different causes and different fixes.

### LAN-1 — High active device count on local network

- Trigger: active devices in `arp -an` reaches or exceeds `THRESH_LAN_ACTIVE_DEVICES`.
- Severity: `info`.
- Evidence: the count of active unicast devices detected on the subnet.
- Recommendation: check for high-bandwidth local devices or consider moving heavy devices to wired ethernet or separate frequency bands.
- Rationale: local LAN congestion and Wi-Fi airtime contention can cause sudden bufferbloat and throughput drops even when the ISP and gateway are operating normally.

### BL-1 — A metric regressed against this network's own history

- Trigger: `baseline.regressions` is non-empty, which needs ≥ 3 prior runs
  recorded on the same `network.id`.
- Severity: `warn`.
- Evidence: metric name, current value, and the median it's compared to.
- Recommendation: depends on the metric; the text names what moved.
- Rationale: the point of the rolling baseline. An absolute threshold
  can't catch "your gateway RTT is 4× what it normally is" when the
  absolute number still looks fine. Scoped per-network since v0.5.0 —
  before that, a laptop moving between home and a café reported a
  regression on every move.
- Absolute floor: a ratio alone also flags the opposite mistake — a
  difference that's arithmetically real and practically invisible. A
  bufferbloat delta moving from 0.1 ms to 0.7 ms is a ×7 "spike" that
  never leaves grade A, and a gateway RTT moving from 3 ms to 11 ms is
  ordinary WiFi jitter, not a fault. `gateway.rtt_avg_ms`,
  `gateway.loss_pct`, `bufferbloat.gw_delta_ms` and
  `bufferbloat.inet_delta_ms` therefore also require the *current* value
  to clear an absolute floor before the ratio test can fire:
  `THRESH_BASELINE_GW_RTT_FLOOR_MS` (25 ms — see `lib/thresholds.sh` for
  how that number was verified against real gateway-RTT history),
  `LOSS_WARN_PCT` (10%, the same floor every other loss rule in this
  project already uses) and `THRESH_BUFFERBLOAT_A_MS` (5 ms — below grade
  A there is nothing to report). `mtu.effective` (a `change` metric) and
  `speedtest.*` / `public.isp` are untouched: a changed MTU or ISP is
  significant at any value, and speed already has the confirmation rule
  below instead.
- Speedtest confirmation: a speed test result depends on who else is using
  the link at that exact moment as much as on the network's own health, so
  `speedtest.down_mbps` / `speedtest.up_mbps` need more than one bad
  reading before they raise BL-1. A drop is only reported once the current
  run **and** the `THRESH_SPEED_CONFIRM_RUNS - 1` measured runs immediately
  before it (1 run, with the default of 2) are all below
  `THRESH_SPEED_DROP_FACTOR` (0.5) × the median — both in
  `lib/thresholds.sh`, read by `helpers/baseline.py` through the
  environment the same way `helpers/history.py` reads `THRESH_COMPARE_*`.
  One slow run while someone else streams is not a regression; two in a row
  is. Every other metric in `helpers/baseline.py`'s table (gateway RTT,
  bufferbloat delta, path MTU, ISP) keeps firing on a single measured run —
  only the speed metrics need confirmation.

## Rules emitted only by `--monitor`

`--monitor` evaluates a deliberately partial mirror of the rules above —
see the comment at the top of `lib/monitor.sh::_mon_rules` — on whichever
inputs a between-scans sample actually has.

### CP-1 — Captive portal blocking real access

- **Repair offered:** `open-sign-in`, which opens the same page the probe fetches, so the network's sign-in page appears. It is not re-checked straight away: the user still has to sign in.

- **Trigger:** the probe to `http://captive.apple.com/hotspot-detect.html`
  comes back intercepted rather than answered — a redirect (3xx), a 511
  Network Authentication Required, or a 200 whose body is not Apple's
  literal success page. Classified by `captive_portal_classify` in
  `lib/common.sh`, shared by `lib/public.sh::public_run` (scan) and
  `lib/monitor.sh::_mon_probe_public` (monitor).
- **Severity:** critical when `public.ok` is false — nothing is getting
  through and the network is unusable until the portal is accepted. Warn
  when traffic is still flowing and the portal is merely waiting to cut
  it off.
- **Evidence:** the observed HTTP status.
- **Recommendation:** open a browser and complete the portal's login or
  terms page.
- **Precedence: CP-1 suppresses P1 and P2**, in the scanner and in the
  monitor alike. Both are guarded on `CAPTIVE_PORTAL` / `MON_CAPTIVE`.

**Correcting the record.** This section previously argued that CP-1 was
monitor-only by design, because "a full scan runs the exact same probe
but doesn't need a rule for it: a detected portal already surfaces as
`public.captive_portal` in the JSON and a warn line in the Public
reachability section, and when the portal is actually blocking traffic
the `ifconfig.co` fetch fails too, so P1/P2 fire anyway."

That was wrong on both counts, and the stored run
`2026-08-26T22:53:05Z` shows how:

- A field in the JSON and a line in a section are not a diagnosis.
  `status.rules[]` is what feeds `status.severity`, the exit code, the
  GUI's "What we found" panel and the menu-bar dot. A portal reached none
  of them.
- "P1/P2 fire anyway" is the defect, not the mitigation. P1 says *"almost
  certainly an outage on your ISP's side — check their status page or
  call support."* On a hotel network that is not merely unhelpful, it
  sends the user to phone a company whose service is working, and buries
  the one action that would have fixed it in thirty seconds.

The probe was also weaker than this section implied: it classified on the
HTTP status alone with `curl -o /dev/null`, so a portal answering 200 with
its own login page — the common case — was reported as "No captive
portal." See `captive_portal_classify`.

## Rules about how the network has behaved over time

Two rules, one category (`availability`). They are the only rules in this
document whose evidence comes from outside the run that reports them: both
read `~/net-diag/events.jsonl`, the journal `--monitor --journal` appends
transitions to and `--install-recorder` keeps filling.

Why that is worth the exception: a scan is a snapshot, and a snapshot taken
at a good moment on a connection that dropped six times last night reports
a healthy network — truthfully, and uselessly. Nothing else hopwatch
measures can see last night at all.

Both fire only when a journal exists. **Its absence is never evidence of
uptime**: without a recorder there is no record, and a rule that fired on
silence would be reporting "nothing was watching" as "nothing went wrong",
which is the failure `ND-1` exists to catch one level down.

Both are scoped to the current `NETWORK_ID`. A laptop that spent yesterday
on a café's broken WiFi must not have that counted against the office
connection it is on now — the reason `lib/netid.sh` exists at all.

### AV-1 — this connection keeps dropping

- Trigger: episodes of `THRESH_AV_OUTAGE_RULES` on this network within
  `THRESH_AV_WINDOW_HOURS`, when either the count reaches
  `THRESH_AV_OUTAGE_COUNT` **or** the total reaches `THRESH_AV_DOWNTIME_S`.
- Severity: `warn`.
- Evidence: how many drops, the total duration, and the longest single one.
- Recommendation: raise it with whoever runs the line, and use
  `hopwatch --events=24` for the exact times to give them.

**Count or total, not both.** They catch different faults. Six ten-second
drops is a flapping link; one twelve-minute drop is an outage. A rule that
required both would report neither.

**What counts as an outage is a policy, and it lives in
`lib/thresholds.sh`** beside the numbers, as `THRESH_AV_OUTAGE_RULES`:
`N1`, `N1b`, `N1c`, `P1`, `P2` — nothing joined, joined with no route, or
the public internet not answering. Deliberately **not** `L1`/`L2` (packet
loss) or `D1` (DNS): those are a connection working badly, and counting
them would turn every bad afternoon into downtime.

### AV-2 — the connection is flapping

- Trigger: at least `THRESH_AV_FLAP_COUNT` of those episodes were shorter
  than `THRESH_AV_FLAP_MAX_S`.
- Severity: `info`.
- Evidence: how many of the drops were that short.

**Independent of AV-1, not an else-branch.** A link can flap often enough
to be unusable while no single drop is long enough to reach the downtime
cutoff — and that is exactly the case no individual scan can ever see,
because a check run before one of these drops and after it finds nothing
wrong both times. Short drops break calls, uploads and remote sessions
while leaving every ordinary test clean, which is why they go unreported
for months.

### Both say when the window was not watched

The recorder pauses for sleep, so a Mac shut for eighteen hours has a
24-hour window that is mostly guesswork. Above
`THRESH_AV_UNOBSERVED_NOTE_PCT`, both rules append the fraction that went
unobserved and say the count is what was *seen*.

Deliberately a note and not a suppression: an outage that was observed did
happen, and staying silent about it because the Mac also slept would be
the worse error. The reverse — reporting "no outages in 24 hours" off six
hours of watching — is the claim the note exists to prevent.
## Rules about the traffic on the link

One rule, one category (`traffic`). It is not a fault and never accuses
the network of anything: it names what *this Mac* was doing while the
network was being measured, because every other number in the report
assumes the link was otherwise quiet.

### TR-1 — your own Mac was using the connection

- Trigger: `traffic_at_least "$THRESH_TRAFFIC_BUSY_MBPS"` — either
  direction of the `nettop` sample in `lib/traffic.sh` carried at least
  the floor, hopwatch's own probes excluded.
- Severity: `varies`. `info` alone; `warn` when `B1`, `B2`, `SP-1` or
  `BL-1` also fired.
- Evidence: the busier direction in Mb/s, and the busiest process by name.
- Recommendation: on the `warn` path, pause the transfer and re-run
  before concluding anything about the router or the ISP.

**The defect it closes.** hopwatch measured the path and never the traffic
on it, so a bufferbloat grade of D with a backup uploading at 40 Mb/s was
indistinguishable from a grade of D on an idle link. The report blamed
the router's queue in both cases. One of those users needs a better
router; the other needs to wait ten minutes, and they were being given
the same advice. The same applies to a speed result measured alongside a
sync — it reports the leftovers and reads as a slow ISP.

**Why `info` on its own and `warn` only in company.** Traffic is a fact,
not a fault: a Mac downloading something is a Mac working correctly, and
a warning on every large download would be noise of exactly the kind
`ND-1`'s `pending` state exists to avoid. It escalates only when it has
become a *competing explanation* — when a verdict it undermines has
actually fired and the user is about to act on it.

**Why its own category and not `load`.** A category names the row whose
number a rule judges. `load` is the Under-load row, and TR-1 passes no
judgement on the router's queueing — it is the reason to distrust that
row's number, which is a different statement. Tagging it `load` would
tint the bufferbloat row amber every time a backup ran.

**Why it runs inside the parallel batch.** `nettop` is a passive
observer: it reads other processes' counters and generates no traffic, so
unlike `internet_ping` and `bufferbloat` it does not need a quiet link and
does not need its own slot in the run. The cost of that choice is
hopwatch's own batch traffic landing inside the sample window, which
`helpers/traffic.py` excludes by process name — without it, hopwatch would
report itself as the busiest thing on the link on every run.

**Why `--quick` skips it.** `nettop` needs about three seconds of startup
before its first snapshot, so even a short window costs four or five
seconds of a budget that is eight seconds in total.

## Rules about hopwatch itself

One rule, one category (`hopwatch`), and the only entry in this document
that judges the tool rather than the network. It earns its own category
rather than borrowing `baseline` because a category names the row whose
number a rule is judging, and tinting the Speed row red because a
launchd agent is broken is the same mistake as `G1`'s green dot beside
"35% loss", pointed the other way.

### ND-1 — the background watcher is installed and not running

- Trigger: `WATCHER_STATE` (set by `watchdog_run`, `lib/watchdog.sh`) is
  `blocked`, `failing`, `never` or `stale`.
- Severity: `warn`.
- Evidence: the program path for `blocked`, launchd's exit status for
  `failing`, the age of the last completed run for `stale`, and the age
  of the plist for `never`.
- Recommendation: `hopwatch --uninstall-watcher && hopwatch
  --install-watcher`, which now refuses to install a watcher somewhere
  it could never run.

**The defect it closes, measured on this project's own machine.**
`com.hopwatch.watcher` failed on every one of 1,386 invocations between
11 and 28 August 2026 — once every fifteen minutes for seventeen days —
and nothing said so. `launchctl list` reported exit status 126 the
entire time. `watcher.stderr.log` grew to 124 KB of a single repeated
line: `Operation not permitted`. And `watcher.stdout.log`, the file the
install message tells you to `tail -f`, sat at **0 bytes** — which is
exactly what a healthy watcher with nothing to report looks like.

**The cause is TCC, and it is not developer-specific.** The plist runs
whatever `hopwatch` on `PATH` resolves to; `install.sh` run from inside a
clone deliberately points that symlink at the clone; and a launchd agent
has no consent grant for `~/Documents`, `~/Desktop` or `~/Downloads`.
Clone hopwatch into any of the three, install from it, and the watcher
can never execute. There is also no grant to ask for: the TCC prompt
would be attributed to the *executable*, which is Homebrew's bash, and
"give bash Full Disk Access" is worse advice than shipping no watcher.
So `install_watcher_run` now refuses those paths outright and says what
to do instead, and this rule catches the watchers installed before it
did.

**The four broken states, and the two that are not.** `pending` (a
watcher installed more recently than
`THRESH_WATCHER_INTERVAL_S × THRESH_WATCHER_STALE_FACTOR`) does not
fire: it has not had time to run, and accusing it then teaches the user
to ignore the rule. `ok` obviously does not fire. The tolerance itself
is the same judgement `THRESH_MON_GAP_FACTOR` makes — a launchd agent
legitimately slips a cycle around sleep, and warning on one late run
would be noise.

**Why a heartbeat and not just launchd's exit status.** Exit status
answers "did the process start and what did it return", which a crash
loop and a healthy run can share; it says nothing about whether the run
reached the end. `bin/hopwatch` writes `~/net-diag/watcher.heartbeat` on
its normal exit path, and only when `NETDIAG_WATCHER=1` — a variable set
by nothing but the plist, so an interactive run can never make a dead
watcher look alive. Deliberately not written from the `EXIT` trap: a run
that aborted did not complete, and distinguishing those two is the whole
point.

**warn, not critical.** Nothing about the network is wrong, and a run
exiting 2 over a background job would be crying wolf. Not `info`
either — the user asked for continuous history, has been getting none,
and every baseline comparison they have seen since is thinner than they
think. The Report card row is capped at the same severity for the same
reason: `bad` rows sort above the network itself, and this belongs
below anything actually wrong with the connection.

## Rules under active development

The internet-side loss family (`G3`, `L1`, `L2`, `ICMP-1`) is being
implemented separately; see `tests/test_loss.bats` and the
`LOSS_WARN_PCT` / `LOSS_CRIT_PCT` thresholds in `lib/globals.sh`. This
file will be updated when that work lands.
