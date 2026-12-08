#!/usr/bin/env python3
"""Render one stored netdiag run as pasteable, redacted plain text.

Why this exists instead of a flag on --redact
──────────────────────────────────────────────
The app's only copy affordance (gui/.../Views/ExpertPanel.swift:246) copies
a run's raw JSON, unredacted: the machine's public IPv4 and IPv6
addresses, SSID, BSSID, gateway MAC and city all ride along in it. The
obvious fix — reuse --redact against a stored run — does not work, because
of two deliberate design decisions elsewhere in this codebase:

  1. lib/output.sh:160-163 saves REDACT, forces it to 0 to build the
     record appended to history, then restores it. The log and the
     history store always hold full detail; only stdout and --json are
     ever masked, and only for the run currently in progress.
  2. helpers/history.py:355 (is_redacted, :281) drops any record that
     *was* written under --redact from the store entirely, because a
     masked record's network.id is the literal string
     "wifi:mac=[redacted]" — shared with every other redacted run on
     every other network — and grouping on it would invent a network
     that never existed.

So there is no redacted stored copy to read, and there never will be:
redaction of a stored run has to happen at read time, against whatever
JSON `netdiag --show` hands back. That is what this file does.

The redactor below mirrors emit_json.py's _REDACT_ENV / _scrub / redact
(see helpers/emit_json.py:258-305) field for field, but pulls its secrets
out of the record itself rather than out of the process environment —
there is no live run here to source NETDIAG_* vars from, only a JSON
object read from stdin or a file.
"""

from __future__ import annotations

import argparse
import ipaddress
import json
import re
import sys
import textwrap

REDACTED = "[redacted]"

# Mirrors emit_json.py's _REDACT_ENV exactly, one record path per name.
# ASN/ISP and country/country_iso are deliberately absent: ISP and ASN
# name a provider, which is what a reader needs to act on the report, and
# a 2-letter country code is too short to substring-replace safely (see
# the minimum-length guard in secrets_in below). RFC1918 addresses are
# also deliberately absent: a 192.168.x.y identifies nobody, and blanking
# it would gut the router/NAT rows. network.id and network.label are
# deliberately absent too — they are composites of values already listed
# here ("wifi:ssid=Home,mac=aa:bb:…"), so the parts that identify anything
# are masked anyway when the substring scrub runs, leaving the readable
# structure ("wifi:ssid=[redacted],mac=[redacted]") intact.
_REDACT_PATHS = (
    "public.ip",
    "interface.ip",
    "wifi.ssid",
    "wifi.bssid",
    "ipv6.global_addr",
    # A fe80:: address is EUI-64-derived from the router's MAC, so leaving
    # it in would republish interface.gateway_mac sitting next to it.
    "ipv6.gateway",
    "interface.gateway_mac",
    "public.city",
    # An absolute path under $HOME: the account name rides in it, and the
    # ND-1 prose quotes it verbatim. The field itself is dropped below
    # (_drop_under_redact); the string is listed here so the copy inside
    # a diagnosis summary is masked too.
    "watcher.program",
)


def get_nested(d, path: str):
    """Walk a dotted path through nested dicts; None on any missing hop."""
    cur = d
    for k in path.split("."):
        if not isinstance(cur, dict):
            return None
        cur = cur.get(k)
    return cur


# Strings that occupy an identity field without being an identity. Taken
# from helpers/history.py's own PLACEHOLDERS, plus the label netid.sh
# writes when macOS withholds the SSID. Masking one of these would turn a
# generic word into a secret and blank it wherever it appeared.
_LABEL_PLACEHOLDERS = frozenset({
    "<redacted>", "[redacted]", "unknown", "unknown network", "",
    "WiFi (SSID hidden by macOS)",
})


def _ssid_from_network_id(record: dict) -> str | None:
    """The `ssid=` component of `network.id`, if it carries one.

    `network.id` is a readable composite like
    `wifi:ssid=Home,mac=aa:bb:...`. The SSID inside it is the same secret
    as `wifi.ssid` — and on a run where `wifi.ssid` went missing but the
    id was written earlier, it is the *only* copy the record still holds.
    """
    nid = get_nested(record, "network.id")
    if not isinstance(nid, str) or "ssid=" not in nid:
        return None
    ssid = nid.split("ssid=", 1)[1].split(",", 1)[0]
    return ssid or None


def secrets_in(record: dict) -> list[str]:
    """The identifying substrings to scrub out of `record`, longest first.

    Longest-first matters the same way it does in emit_json.py: an SSID
    has to be masked before a shorter value that happens to sit inside it
    (e.g. an SSID that contains a street number that also appears alone
    elsewhere), or the shorter replacement would run first and leave a
    fragment of the longer secret exposed.

    Values shorter than 3 characters are dropped rather than scrubbed —
    replacing a 1- or 2-character string would corrupt unrelated text
    (English prose is full of 2-letter words) rather than protect anything.

    Beyond `_REDACT_PATHS`, two further sources, because read-time
    redaction can only mask what the record actually carries and the
    network's name is written in more than one place: `network.label`
    (which *is* the SSID when one is known) and the `ssid=` component of
    `network.id`. A run whose `wifi.ssid` came back null or `<redacted>`
    can still carry the real name in either of those, and the CLI
    interpolates the name into diagnosis prose — so without these, a
    record could name the network in a sentence with nothing in
    `wifi.ssid` to scrub it by.
    """
    found: set[str] = set()
    for path in _REDACT_PATHS:
        v = get_nested(record, path)
        if isinstance(v, str) and len(v) >= 3:
            found.add(v)

    label = get_nested(record, "network.label")
    if isinstance(label, str) and label not in _LABEL_PLACEHOLDERS and len(label) >= 3:
        found.add(label)

    ssid = _ssid_from_network_id(record)
    if ssid and ssid not in _LABEL_PLACEHOLDERS and len(ssid) >= 3:
        found.add(ssid)

    distinct_ips = get_nested(record, "wan.load_balancing.distinct_ips")
    if isinstance(distinct_ips, list):
        for ip in distinct_ips:
            if isinstance(ip, str) and len(ip) >= 3:
                found.add(ip)

    return sorted(found, key=len, reverse=True)


def scrub(node, secrets: list[str]):
    """Replace every secret substring anywhere in `node`, recursively.

    Field-by-field nulling is not enough on its own: diagnosis summaries
    interpolate these values into prose ("Your WiFi channel is crowded on
    MyHouse at 203.0.113.77."), so the same string has to be caught
    wherever it landed, not just in the field it was copied out of.
    """
    if isinstance(node, dict):
        return {k: scrub(v, secrets) for k, v in node.items()}
    if isinstance(node, list):
        return [scrub(v, secrets) for v in node]
    if isinstance(node, str):
        for s in secrets:
            node = node.replace(s, REDACTED)
        return node
    return node


# Fields emit_json.py drops outright under --redact rather than masking:
# raw log / hosts-file text can carry a neighbour's BSSID, a MAC, an SSID
# or a private hostname this record holds no secret to match against, and
# the account name rides in the watcher's program path. (path, empty value)
_DROP_UNDER_REDACT = (
    (("run_id",), None),
    (("wifi_disconnects", "events"), []),
    (("watcher", "program"), None),
    (("hosts_file", "suspicious_redirects"), []),
    (("wan", "load_balancing", "distinct_ips"), []),
)


def _drop_under_redact(record: dict) -> None:
    """Blank the fields emit_json.py drops under --redact, in place."""
    for path, empty in _DROP_UNDER_REDACT:
        cur = record
        for k in path[:-1]:
            cur = cur.get(k) if isinstance(cur, dict) else None
        if isinstance(cur, dict) and path[-1] in cur:
            cur[path[-1]] = empty


# Name suffixes that only resolve on someone's own network. A TARGET under
# one of these ("nas.smith-family.local") names a household's device, which
# is as identifying as the SSID. A public name such as github.com is not:
# anyone reading the report can already see it, and masking it would
# delete the one clue about which leg was measured.
_PRIVATE_SUFFIXES = (
    ".local", ".lan", ".home", ".home.arpa", ".internal",
    ".localdomain", ".corp", ".intranet",
)


def _private_target(value) -> str | None:
    """The positional TARGET if it names something private, else None.

    A single-label name ("nas", "printer") only ever resolves through the
    local search domain, so it is private by construction. An IP literal is
    left alone here: a public one is masked by the address sweep and an
    RFC1918 one is kept on purpose, the same rule as every other address.
    """
    if not isinstance(value, str):
        return None
    name = value.strip().rstrip(".")
    if len(name) < 3:
        return None
    try:
        ipaddress.ip_address(name.strip("[]"))
        return None
    except ValueError:
        pass
    lowered = name.lower()
    if "." not in lowered or lowered.endswith(_PRIVATE_SUFFIXES):
        return name
    return None


def private_targets_in(record: dict) -> list[str]:
    """Private hostnames the user asked netdiag to probe, longest first."""
    found: set[str] = set()
    for path in ("netdiag_extras.target", "netdiag_extras.target_traceroute.target"):
        t = _private_target(get_nested(record, path))
        if t:
            found.add(t)
    return sorted(found, key=len, reverse=True)


def scrub_hostnames(node, names: list[str]):
    """Mask a hostname wherever it stands as a whole name, case-insensitively.

    Not the substring replace `scrub` uses. A single-label target such as
    "nas" is a perfectly ordinary three letters, and replacing it inside
    "Nasdaq" or "national" would corrupt prose rather than protect anyone.
    The name has to be bounded by something that cannot continue a hostname.
    A longer name that merely *begins* with the target ("nas.example.com"
    for the target "nas") is masked too: over-masking is the safe side.
    """
    if not names:
        return node
    pattern = re.compile(
        r"(?<![A-Za-z0-9_-])(?:" + "|".join(re.escape(n) for n in names) +
        r")(?![A-Za-z0-9_-])", re.IGNORECASE)

    def walk(n):
        if isinstance(n, dict):
            return {k: walk(v) for k, v in n.items()}
        if isinstance(n, list):
            return [walk(v) for v in n]
        if isinstance(n, str):
            return pattern.sub(REDACTED, n)
        return n
    return walk(node)


def redact(record: dict) -> dict:
    # Secrets are read before the drops: the watcher's program path has to
    # be known to be scrubbed out of prose even though its own field goes.
    out = scrub(record, secrets_in(record))
    out = scrub_hostnames(out, private_targets_in(record))
    _drop_under_redact(out)
    return out


# The addresses netdiag deliberately probes. They are targets, not
# identity — every netdiag run on earth contacts them, so masking them
# would delete the reader's only clue about which leg was measured while
# protecting nobody. Sourced from lib/globals.sh's INET_TARGET and
# INET_TARGET_ALT.
_PROBE_TARGETS = frozenset({"1.1.1.1", "8.8.8.8"})

# The address blocks worth keeping, named explicitly rather than derived
# from `ipaddress`'s own predicates — because this has to fail *closed*.
#
# The obvious rule, "mask it unless `is_global`", fails open on a range
# nobody thinks about: Python reports 203.0.113.0/24 (TEST-NET-3) as
# `is_private=True`, so a documentation address sails straight through,
# and so do several reserved blocks. A redactor that keeps anything it
# does not recognise is the wrong shape. This list is what is *safe and
# useful* to show; everything else goes.
#
# Each block earns its place: RFC1918 and CGNAT because they identify
# nobody and the router/double-NAT rows are built on them, loopback and
# link-local because they are the machine talking to itself.
_KEEP_NETWORKS = tuple(ipaddress.ip_network(n) for n in (
    "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",  # RFC1918
    "100.64.0.0/10",                                   # CGNAT — double-NAT rows need it
    "127.0.0.0/8", "169.254.0.0/16",                   # loopback, link-local
    "::1/128", "fe80::/10", "fc00::/7",                # IPv6 equivalents
))

_LINK_LOCAL_V6 = ipaddress.ip_network("fe80::/10")


def _is_eui64_link_local(addr) -> bool:
    """True for fe80::/10 addresses whose IID embeds a MAC via EUI-64 (ff:fe).

    Generic router link-local addresses like `fe80::1` identify nobody and
    are kept; EUI-64 addresses like `fe80::aabb:ccff:fedd:eeff` encode the
    router's hardware MAC and must be redacted.
    """
    return (
        addr.version == 6
        and addr in _LINK_LOCAL_V6
        and addr.packed[11] == 0xFF
        and addr.packed[12] == 0xFE
    )


# IPv4, or a maximal run of hex digits and colons that is *candidate* IPv6.
# The IPv6 arm is deliberately loose and anchored by lookarounds rather than
# `\b`: an address or prefix ending in "::" (2804:d4b:a9e0:7f00::/64, a bare
# "2001:db8::") has no word boundary after its last colon, so a `\b` anchor
# silently backtracked to a shorter, invalid fragment and left the real
# address standing. `ip_address` decides whether the run is one; see
# `_ipv6_candidate`.
_IP_RE = re.compile(
    r"\b\d{1,3}(?:\.\d{1,3}){3}\b"          # IPv4
    r"|(?<![0-9A-Za-z])(?=[0-9A-Fa-f:]*:[0-9A-Fa-f:]*:)[0-9A-Fa-f:]{3,}"
    r"(?![0-9A-Za-z]|\.[0-9A-Za-z])"        # IPv6-ish run, 2+ colons
)


def _ipv6_candidate(raw: str):
    """Return (address, leading, trailing) for a colon run, or None.

    A run lifted out of prose can carry one stray colon from the sentence
    around it ("gateway:2001:db8::1:" ...), which makes the whole run an
    invalid address; peel a single leading/trailing colon (never half of a
    "::") and retry before giving up.
    """
    for lead, trail in ((0, 0), (0, 1), (1, 0), (1, 1)):
        body = raw[lead:len(raw) - trail]
        if lead and (raw[:2] == "::" or not raw.startswith(":")):
            continue
        if trail and (raw[-2:] == "::" or not raw.endswith(":")):
            continue
        try:
            return ipaddress.ip_address(body), raw[:lead], raw[len(raw) - trail:]
        except ValueError:
            continue
    return None


def sweep_public_addresses(text: str) -> str:
    """Mask any globally-routable address still standing in the output.

    Defence in depth, deliberately after the field-sourced scrub rather
    than instead of it. The scrub can only mask values the record happens
    to store in a path this file knows about, and the record stores the
    public IP in more than one place — `wan.load_balancing.distinct_ips`
    carries its own copy, and traceroute hops carry the ISP's segment.
    Today those are caught only because `public.ip` holds an identical
    string; a record where it did not would leak, and the renderer
    growing one new row is all it would take.

    Keeps only what `_KEEP_NETWORKS` names plus the probe targets, and
    masks everything else — see that list for why the rule is an
    allow-list rather than `if addr.is_global`.
    """
    def mask(match: re.Match) -> str:
        raw = match.group(0)
        if raw in _PROBE_TARGETS:
            return raw
        lead = trail = ""
        if ":" in raw:
            found = _ipv6_candidate(raw)
            if found is None:
                # Not an address after all — a duration, a colon-separated
                # fragment caught by a deliberately loose regex. Leave it
                # exactly as it was; `ip_address` is what decides, not the
                # pattern.
                return raw
            addr, lead, trail = found
            if raw[len(lead):len(raw) - len(trail)] in _PROBE_TARGETS:
                return raw
        else:
            try:
                addr = ipaddress.ip_address(raw)
            except ValueError:
                return raw
        if (not _is_eui64_link_local(addr)
                and any(addr in net for net in _KEEP_NETWORKS
                        if net.version == addr.version)):
            return raw
        return lead + REDACTED + trail

    return _IP_RE.sub(mask, text)


# A MAC in any common spelling (aa:bb:..., aa-bb-..., and the unpadded
# form macOS prints, e.g. 0:1a:2b:3c:4d:5e). Every one of them names a
# device, and a neighbour's BSSID is as identifying as our own, so unlike
# IPs there is no keep-list.
# The trailing `:hex` guard stops it carving six short groups out of the
# front of a longer colon chain (an IPv6 such as 1:2:3:4:5:6:7:8) and
# leaving the tail behind; a chain it cannot take whole is left for the IP
# sweep, which masks it as an address. Over-masking beats mangling.
_MAC_RE = re.compile(r"(?<![0-9A-Za-z])(?:[0-9A-Fa-f]{1,2}([:-]))(?:[0-9A-Fa-f]{1,2}\1){4}[0-9A-Fa-f]{1,2}(?![0-9A-Za-z]|:[0-9A-Fa-f])")


def sweep_macs(text: str) -> str:
    """Mask every MAC address still standing in the output."""
    return _MAC_RE.sub(REDACTED, text)


def sweep(text: str) -> str:
    """The last-resort pass: MACs first (an IPv6-ish pattern would
    otherwise half-match them), then globally-routable IPs."""
    return sweep_public_addresses(sweep_macs(text))


_NOT_MEASURED = "not measured"

# × for critical, ⚠ for warn. Anything else (currently only "info") gets a
# plain dash — this file renders whatever severities diagnosis.sh emits, it
# doesn't decide which severities exist.
_SEVERITY_MARKS = {"critical": "×", "warn": "⚠"}

_WRAP_WIDTH = 78


def _fmt_ms(v) -> str:
    if not isinstance(v, (int, float)):
        return _NOT_MEASURED
    return f"{v:g} ms"


def _latency_line(record: dict, prefix: str) -> str:
    """rtt_avg_ms for `prefix` (e.g. "gateway", "internet_latency"), with
    loss_pct appended only when it is present *and* non-zero — a healthy
    link's 0% loss is not information a reader needs restated on every
    line, and an absent measurement must read as "not measured", never as
    silently-zero loss."""
    rtt = get_nested(record, f"{prefix}.rtt_avg_ms")
    loss = get_nested(record, f"{prefix}.loss_pct")
    line = _fmt_ms(rtt)
    if isinstance(loss, (int, float)) and loss != 0:
        line += f", {loss:g}% loss"
    return line


def _router_row(record: dict) -> str:
    # The gateway's own IP rides along here. It is RFC1918 and identifies
    # nobody, so it is one of the values the scrub deliberately leaves in
    # place (see _REDACT_PATHS above) — a reader troubleshooting "is it my
    # router or my ISP" needs to see which address the router row is about.
    ip = get_nested(record, "gateway.ip")
    latency = _latency_line(record, "gateway")
    return f"{ip} — {latency}" if ip else latency


def _provider_row(record: dict):
    """None when both fields are absent, so the caller can omit the row
    entirely rather than print a line of nothing but "not measured" —
    unlike every other row, there is no fallback text for a provider."""
    isp = get_nested(record, "public.isp")
    country = get_nested(record, "public.country")
    bits = [b for b in (isp, country) if isinstance(b, str) and b]
    return " — ".join(bits) if bits else None


def _dns_row(record: dict) -> str:
    dns = record.get("dns")
    if not isinstance(dns, list) or not dns:
        return _NOT_MEASURED
    ok = sum(1 for d in dns if isinstance(d, dict) and d.get("ok"))
    return f"{ok}/{len(dns)} resolvers OK"


def _bufferbloat_row(record: dict) -> str:
    grade = get_nested(record, "bufferbloat.gw_grade")
    delta = get_nested(record, "bufferbloat.gw_delta_ms")
    if not grade and not isinstance(delta, (int, float)):
        return _NOT_MEASURED
    bits = [f"grade {grade}"] if grade else []
    if isinstance(delta, (int, float)):
        bits.append(f"{delta:+g} ms under load")
    return ", ".join(bits)


def _speed_row(record: dict) -> str:
    down = get_nested(record, "speedtest.down_mbps")
    up = get_nested(record, "speedtest.up_mbps")
    if not isinstance(down, (int, float)) and not isinstance(up, (int, float)):
        return _NOT_MEASURED
    d = f"{down:g}" if isinstance(down, (int, float)) else "?"
    u = f"{up:g}" if isinstance(up, (int, float)) else "?"
    return f"{d} Mbps down / {u} Mbps up"


def _clock_row(record: dict) -> str:
    drift = get_nested(record, "ntp.drift_seconds")
    if not isinstance(drift, (int, float)):
        return _NOT_MEASURED
    return f"{drift:+.2f} s off"


def _report_card(record: dict) -> list[str]:
    lines: list[str] = []

    def row(label: str, value: str) -> None:
        lines.append(f"  {label:<13}{value}")

    iface_name = get_nested(record, "interface.name")
    iface_type = get_nested(record, "interface.type")
    if iface_name or iface_type:
        row("Network", f"{iface_name or _NOT_MEASURED} ({iface_type or _NOT_MEASURED})")
    else:
        row("Network", _NOT_MEASURED)

    row("Router", _router_row(record))
    row("Internet", _latency_line(record, "internet_latency"))

    provider = _provider_row(record)
    if provider is not None:
        row("Provider", provider)

    row("Name lookups", _dns_row(record))

    if isinstance(record.get("wifi"), dict):
        rssi = get_nested(record, "wifi.rssi")
        row("Wi-Fi signal",
            f"{rssi} dBm" if isinstance(rssi, (int, float)) else _NOT_MEASURED)

    row("Under load", _bufferbloat_row(record))
    mtu = get_nested(record, "mtu.effective")
    row("Packet size", f"{mtu} bytes" if isinstance(mtu, (int, float)) else _NOT_MEASURED)
    row("Speed", _speed_row(record))
    row("Clock", _clock_row(record))

    return lines


def _findings(record: dict) -> list[str]:
    """Every diagnosis[].summary, verbatim. The CLI already writes these
    for a non-technical reader (see docs/DIAGNOSIS-RULES.md); rewording
    them here would be a second opinion from a file with no business
    having one."""
    diagnosis = record.get("diagnosis")
    if not isinstance(diagnosis, list) or not diagnosis:
        return ["Nothing obviously wrong — the network looked healthy."]

    lines: list[str] = []
    for d in diagnosis:
        if not isinstance(d, dict):
            continue
        mark = _SEVERITY_MARKS.get(d.get("severity"), "-")
        summary = d.get("summary") or ""
        rule = d.get("rule")
        suffix = f" [{rule}]" if rule else ""
        lines.append(textwrap.fill(f"{mark} {summary}{suffix}",
                                    width=_WRAP_WIDTH,
                                    subsequent_indent="  "))
    return lines or ["Nothing obviously wrong — the network looked healthy."]


def render(record: dict) -> str:
    """The compact Report card plus the CLI's own prose, and nothing else.

    No expert sections (traceroute, mtr, per-hop, tcp_reach, wan, ...) —
    that mirrors the rule bin/netdiag:483-488 already enforces for
    --redact: partially-redacted expert detail is worse than none, because
    it *looks* safe. Since redact() has already run by the time this is
    called, everything printed here is already scrubbed; this function
    only chooses which already-safe fields are worth a reader's time.

    No ANSI: the whole point is that this pastes cleanly into a support
    chat, a forum post, or an email.
    """
    ts = record.get("timestamp") or "unknown time"
    lines = [f"netdiag Report — {ts}", ""]
    lines.extend(_report_card(record))
    lines.append("")
    lines.append("── What we found ──")
    lines.extend(_findings(record))
    lines.append("")
    lines.append(
        "Identifying details (public IP, SSID, BSSID, gateway MAC, IPv6 "
        "address, city) have been masked. Generated by netdiag --share."
    )
    return "\n".join(lines)


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--file", type=str, default=None,
                     help="Read the run's JSON from PATH instead of stdin.")
    ap.add_argument("--json", action="store_true",
                     help="Output redacted JSON instead of formatted plain text.")
    args = ap.parse_args()

    if args.file:
        try:
            with open(args.file, "r", encoding="utf-8") as f:
                raw = f.read()
        except OSError as e:
            print(f"netdiag-share: cannot read {args.file}: {e}", file=sys.stderr)
            sys.exit(1)
    else:
        raw = sys.stdin.read()

    try:
        record = json.loads(raw)
    except json.JSONDecodeError as e:
        print(f"netdiag-share: input is not valid JSON: {e}", file=sys.stderr)
        sys.exit(1)

    if not isinstance(record, dict):
        print("netdiag-share: input is not valid JSON: expected an object",
              file=sys.stderr)
        sys.exit(1)

    # Two passes, deliberately: the field-sourced scrub first, then a
    # sweep for any globally-routable address it could not have known
    # about. See sweep_public_addresses for why belt and braces.
    redacted = redact(record)
    if args.json:
        dumped = json.dumps(redacted, indent=2)
        print(sweep(dumped))
    else:
        print(sweep(render(redacted)))


if __name__ == "__main__":
    main()
