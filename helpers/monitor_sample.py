#!/usr/bin/env python3
"""Emit one `netdiag --monitor` sample as a single compact JSON line.

Called once per cycle from lib/monitor.sh with the sample's state exported
as NETDIAG_MON_* environment variables — the same pattern as
helpers/emit_json.py, and for the same reason: bash cannot escape a string
into JSON safely. An SSID may legally contain a quote, a backslash or a
newline, and a printf-built stream that the GUI parses forever would
eventually meet one. Interpreter startup costs ~50 ms once per cadence;
a malformed line costs the whole session.

The shape is deliberately *smaller* than a full `--json` run and is
documented separately in docs/JSON-SCHEMA.md. It is not a subset by
accident — a monitor sample answers "what is true right now", a run
answers "what is wrong and why".

Conventions match the full schema:
  * null means the probe did not run this cycle (its tier wasn't due, or
    there is no link). It never means "ran and measured zero".
  * `status.rules` are IDs from docs/DIAGNOSIS-RULES.md, evaluated in
    lib/monitor.sh against lib/thresholds.sh. Consumers render them; they
    do not re-derive them.
"""

from __future__ import annotations

import contextlib
import fcntl
import json
import math
import os
import sys
import tempfile

# Lazily resolved rule ID -> catalog title ("G2" -> "Router dropping packets"),
# so a rule-fired/rule-cleared summary speaks the same plain-English name the
# GUI's report card and `--rules-catalog` already use, rather than the bare
# rule ID a user has never seen. Resolved lazily only when a rule transition
# actually occurs, avoiding the ~35 ms overhead of compiling rules_catalog.py
# (under PYTHONDONTWRITEBYTECODE=1) on the 99.9% of cycles where no rule changed.
_RULE_TITLES: dict[str, str] | None = None


def _get_rule_title(rid: str) -> str | None:
    global _RULE_TITLES
    if _RULE_TITLES is None:
        try:
            from rules_catalog import RULES
            _RULE_TITLES = {r["id"]: r["title"] for r in RULES}
        except Exception:
            _RULE_TITLES = {}
    return _RULE_TITLES.get(rid)


def _finite_float(v) -> float:
    """float(v), but a NaN or an infinity raises ValueError like garbage does.

    json.dump writes them as the bare tokens NaN / Infinity, which are not
    JSON: Foundation's decoder rejects the whole document, so one "nan"
    from a probe would blank the GUI's view of the run. Every caller already
    treats ValueError as "not a number" and yields null.
    """
    f = float(v)
    if not math.isfinite(f):
        raise ValueError(f"non-finite number: {v!r}")
    return f


def _env(name: str) -> str | None:
    v = os.environ.get(f"NETDIAG_MON_{name}")
    if not v:
        return None
    # Foundation's JSONDecoder drops the whole line on a surrogate escape
    # (e.g. from a non-UTF-8 SSID) — a mojibake character beats a dropped
    # sample.
    return v.encode("utf-8", "replace").decode("utf-8")


def _f(name: str) -> float | None:
    v = _env(name)
    if v is None:
        return None
    try:
        return _finite_float(v)
    except ValueError:
        return None


def _i(name: str) -> int | None:
    v = _env(name)
    if v is None:
        return None
    try:
        return int(v)
    except ValueError:
        return None


def _max_present(*values: float | None) -> float | None:
    """Return the highest non-None measurement, or None if none were measured."""
    present = [v for v in values if v is not None]
    return max(present) if present else None


def _effective_inet_loss(primary: float | None, alt: float | None) -> float | None:
    """Return corroborated internet loss when primary and alternate diverge sharply."""
    if primary is not None and alt is not None:
        crit_pct = _f("LOSS_CRIT_PCT")
        if crit_pct is None:
            crit_pct = 20.0
        # When one target is in critical loss (>= crit_pct) and the other is below it,
        # L1 refuses to escalate because single-resolver burst rate-limiting is common;
        # avoid broadcasting a single-target burst artifact (e.g. 94% vs 5%) as the headline loss.
        if (primary >= crit_pct > alt) or (alt >= crit_pct > primary):
            return min(primary, alt)
        return primary
    return primary if primary is not None else alt


def _tri(name: str) -> bool | None:
    """Three-valued: "1" true, "0" false, unset/empty None.

    _bool() would be wrong for every probe that can be skipped. Collapsing
    "not measured" to false is what turns a tier that hasn't run yet into
    "the internet is down" — the exact false-critical shape the packet-loss
    predicates in lib/common.sh exist to prevent.
    """
    v = os.environ.get(f"NETDIAG_MON_{name}", "")
    if v == "1":
        return True
    if v == "0":
        return False
    return None


def build_tcp() -> list[dict]:
    """NETDIAG_MON_TCP_LINES is one 'host|port|ok|elapsed_ms' per line."""
    raw = _env("TCP_LINES") or ""
    out: list[dict] = []
    for line in raw.splitlines():
        if not line.strip():
            continue
        parts = line.split("|")
        if len(parts) < 3:
            continue
        host, port, ok = parts[0], parts[1], parts[2]
        entry: dict = {
            "host": host,
            "port": int(port) if port.isdigit() else port,
            "ok": ok == "1",
            "elapsed_ms": None,
        }
        if len(parts) > 3 and parts[3]:
            try:
                entry["elapsed_ms"] = _finite_float(parts[3])
            except ValueError:
                pass
        out.append(entry)
    return out


def _hog_evidence(require_active: bool = True) -> dict | None:
    """The capture behind HOG-1, never current traffic substituted for history."""
    if not _env("HOG_OBSERVED_AT"):
        return None
    if require_active and "HOG-1" not in (_env("RULES") or "").split():
        return None
    return {
        "observed_at": _env("HOG_OBSERVED_AT"),
        "app_name": _env("HOG_APP_NAME"), "app_bundle": _env("HOG_APP_BUNDLE"),
        "process": _env("HOG_PROCESS"), "direction": _env("HOG_DIRECTION"),
        "rate_mbps": _f("HOG_RATE_MBPS"), "dominance_pct": _f("HOG_DOMINANCE_PCT"),
        "gateway_rtt_ms": _f("HOG_GATEWAY_RTT_MS"),
        "gateway_jitter_ms": _f("HOG_GATEWAY_JITTER_MS"),
        "internet_jitter_ms": _f("HOG_INTERNET_JITTER_MS"),
    }


def _rule_fired(rid: str) -> dict:
    """The change entry for a rule that is firing and was not before."""
    title = _get_rule_title(rid)
    entry = {"id": "rule-fired", "field": "status.rules",
            "from": None, "to": rid,
            "summary": title if title else f"Issue {rid} detected"}
    if rid == "HOG-1":
        evidence = _hog_evidence()
        if evidence is not None:
            entry["evidence"] = evidence
    return entry


def _rules_at_start() -> list[dict]:
    """Rules already firing in this process's first sample, for the journal.

    `_changes()` has nothing to diff the first sample against, so it
    reports nothing — and the stream must keep it that way: the app was
    already showing a fault it had before it restarted the monitor, and
    must not alert on it again. The journal has no such constraint and one
    the other way. Left unwritten, a fault that simply carried on through a
    restart went silent in the journal for as long as it lasted, and
    helpers/events.py could only end its episode at the restart.

    The entries look exactly like a `rule-fired` change, and a reader that
    knows nothing about this treats them as one. `already_firing` is what
    says the monitor did not see the rule start — it found it in progress —
    so a reader can join it to the episode the previous process had open,
    or, with none to join, call the start unobserved.
    """
    if _env("HAVE_PREV") == "1":
        return []
    out = []
    for rid in sorted(set((_env("RULES") or "").split())):
        entry = _rule_fired(rid)
        entry["already_firing"] = True
        out.append(entry)
    return out


def _rules_left_behind() -> list[dict]:
    """`rule-cleared` entries for the network the monitor just moved off, for
    the journal only.

    The monitor starts a new network with no rules carried over, so the diff
    in `_changes()` sees nothing to clear: the old network's rules simply stop
    appearing. In the stream that is right, and these are kept out of it. In
    the journal it left every fault that was firing when the Mac moved on with
    no end, and `helpers/events.py` held each open to the end of the file.

    Each entry is filed against the network that was left, not the one the
    sample is on: it carries that network's id and label, and
    `_journal_append` writes them in place of the sample's own.
    """
    rules = (_env("LEFT_RULES") or "").split()
    if not rules:
        return []
    network = _env("LEFT_NETWORK") or None
    label = _env("LEFT_LABEL") or None
    out = []
    for rid in sorted(set(rules)):
        title = _get_rule_title(rid)
        out.append({"id": "rule-cleared", "field": "status.rules",
                    "from": rid, "to": None,
                    "summary": (f"Resolved: {title}" if title
                                else f"Issue {rid} cleared"),
                    "left_network": True,
                    "network": network, "network_label": label})
    return out


def _changes() -> list[dict]:
    """Field-level diff against the previous sample (NETDIAG_MON_PREV_*).

    None on either side means "not measured" on that side, and an
    unmeasured→measured transition is not a change — same convention as
    the rest of the stream, where null is absence of measurement.
    A missing rule only means recovery when the current cycle measured
    that rule's inputs; an unmeasured cycle has no evidence of clearance. Summaries
    are user-facing prose; the GUI renders them verbatim (CLAUDE.md: no
    verdict strings in Swift).

    Invariant this relies on: a field whose null suppresses the diff
    must keep its last known value in the previous-sample snapshot
    (bash side) — otherwise a single link-down sample with empty
    values erases the comparison baseline and interface/SSID changes
    are never reported.
    """
    if _env("HAVE_PREV") != "1" or _env("PAUSED") == "1":
        return []
    out: list[dict] = []

    def diff(now_key, prev_key, cid, field, phrase):
        now, prev = _env(now_key), _env(prev_key)
        if now is None or prev is None or now == prev:
            return
        out.append({"id": cid, "field": field, "from": prev, "to": now,
                    "summary": phrase(prev, now)})

    vpn_now = _env("VPN_ACTIVE") == "1"
    vpn_prev_raw = _env("PREV_VPN_ACTIVE")
    vpn_prev = vpn_prev_raw == "1"
    if vpn_prev_raw is not None and vpn_now != vpn_prev:
        name = _env("VPN_NAME") or _env("PREV_VPN_NAME")
        suffix = f" ({name})" if name else ""
        out.append({
            "id": "vpn-connected" if vpn_now else "vpn-disconnected",
            "field": "vpn.active",
            "from": "1" if vpn_prev else "0",
            "to": "1" if vpn_now else "0",
            "summary": (f"VPN connected{suffix}" if vpn_now
                        else f"VPN disconnected{suffix}"),
        })
    elif vpn_now and _env("VPN_TYPE") != "utun-route":
        # lib/monitor.sh sets MON_VPN_NAME to the tunnel interface
        # (utun4, utun6, ...) for utun-route VPNs — that's not a name,
        # and it duplicates interface-changed below.
        diff("VPN_NAME", "PREV_VPN_NAME", "vpn-name-changed", "vpn.name",
             lambda a, b: f"VPN changed: {a} → {b}")

    def exit_phrase(a, b):
        if vpn_now and vpn_prev:
            return f"VPN exit moved: {a} → {b}"
        if vpn_now and not vpn_prev:
            # Just connected: "a" was the user's real location, not a
            # prior VPN exit, so don't imply the exit itself moved.
            return f"VPN exit is in {b}"
        return f"Location changed: {a} → {b}"

    diff("PUB_CC", "PREV_PUB_CC", "country-changed", "public.country",
         exit_phrase)

    pub_ip_now, pub_ip_prev = _env("PUB_IP"), _env("PREV_PUB_IP")
    if pub_ip_now is not None and pub_ip_prev is not None and pub_ip_now != pub_ip_prev:
        now_v6, prev_v6 = ":" in pub_ip_now, ":" in pub_ip_prev
        now_v4, prev_v4 = "." in pub_ip_now, "." in pub_ip_prev
        family_toggled = (now_v6 and prev_v4) or (now_v4 and prev_v6)

        same_net = (
            (_env("PUB_ISP") is None or _env("PREV_PUB_ISP") is None or _env("PUB_ISP") == _env("PREV_PUB_ISP"))
            and (_env("PUB_CC") is None or _env("PREV_PUB_CC") is None or _env("PUB_CC") == _env("PREV_PUB_CC"))
            and (_env("SSID") is None or _env("PREV_SSID") is None or _env("SSID") == _env("PREV_SSID"))
            and (_env("INTERFACE") is None or _env("PREV_INTERFACE") is None or _env("INTERFACE") == _env("PREV_INTERFACE"))
        )

        if family_toggled and same_net:
            prev_family_ip = _env("PREV_PUB_IPV6") if now_v6 else _env("PREV_PUB_IPV4")
            if prev_family_ip and prev_family_ip != pub_ip_now:
                out.append({
                    "id": "public-ip-changed",
                    "field": "public.ip",
                    "from": prev_family_ip,
                    "to": pub_ip_now,
                    "summary": "Public IP changed",
                })
        else:
            out.append({
                "id": "public-ip-changed",
                "field": "public.ip",
                "from": pub_ip_prev,
                "to": pub_ip_now,
                "summary": "Public IP changed",
            })

    diff("PUB_ISP", "PREV_PUB_ISP", "isp-changed", "public.isp",
         lambda a, b: f"Internet provider changed: {a} → {b}")
    diff("SSID", "PREV_SSID", "wifi-network-changed", "link.ssid",
         lambda a, b: f"Wi-Fi network changed: {a} → {b}")
    if _env("SSID") is not None and _env("SSID") == _env("PREV_SSID"):
        def _roam_summary(a, b):
            chan = _env("WIFI_CHAN")
            rssi = _env("WIFI_RSSI")
            detail = []
            if chan:
                detail.append(f"ch {chan}")
            if rssi:
                detail.append(f"{rssi} dBm")
            if detail:
                return f"Roamed to access point ({', '.join(detail)})"
            return "Roamed to a different Wi-Fi access point"
        diff("BSSID", "PREV_BSSID", "wifi-roamed", "link.bssid", _roam_summary)
    diff("INTERFACE", "PREV_INTERFACE", "interface-changed",
         "link.interface",
         lambda a, b: f"Network interface changed: {a} → {b}")

    rules_now = set((_env("RULES") or "").split())
    rules_prev = set((_env("PREV_RULES") or "").split())
    for rid in sorted(rules_now - rules_prev):
        out.append(_rule_fired(rid))
    if "HOG-1" in rules_now & rules_prev and _env("HOG_REFRESHED") == "1":
        entry = _rule_fired("HOG-1")
        if "evidence" in entry:
            entry["id"] = "rule-updated"
            entry["from"] = "HOG-1"
            out.append(entry)
    clearable_env = "NETDIAG_MON_CLEARABLE_RULES"
    if clearable_env in os.environ:
        clearable = set((_env("CLEARABLE_RULES") or "").split())
    else:
        # Compatibility for standalone callers of this helper.
        clearable = rules_prev if _env("MEASUREMENT_STATE") == "measured" else set()
    for rid in sorted((rules_prev - rules_now) & clearable):
        title = _get_rule_title(rid)
        entry = {"id": "rule-cleared", "field": "status.rules",
                    "from": rid, "to": None,
                    "summary": (f"Resolved: {title}" if title
                                else f"Issue {rid} cleared")}
        if rid == "HOG-1":
            evidence = _hog_evidence(require_active=False)
            if evidence is not None:
                entry["evidence"] = evidence
        out.append(entry)
    return out


def _sock_evidence() -> dict | None:
    """What the Mac was holding when SOCK-1 fired, for the event journal.

    A reboot is the only known cure for ephemeral-port exhaustion and it
    erases the culprit with it, so the one moment this can be recorded is
    the cycle in which the rule fires. The same fields ride in the stream's
    `dns` block; the journal copy exists because the stream is not stored.
    """
    if os.environ.get("NETDIAG_MON_DNS_LOCAL_FAIL") != "1":
        return None
    return _dns_local_block()


def _dns_local_block() -> dict:
    holders = []
    for line in (_env("DNS_UDP_HOLDERS") or "").splitlines():
        parts = line.rsplit("|", 2)
        if len(parts) != 3:
            continue
        name, pid, count = parts
        holders.append({
            "process": name,
            "pid": int(pid) if pid.isdigit() else None,
            "sockets": int(count) if count.isdigit() else None,
        })
    return {
        "udp_bind": _env("DNS_LOCAL_BIND"),
        "udp_sockets": _i("DNS_UDP_SOCKETS"),
        "top_holders": holders,
        "top_holder_share_pct": _i("DNS_UDP_TOP_SHARE_PCT"),
        "tcp_dns_ok": _tri("DNS_TCP_DNS_OK"),
    }


def _journal_append(sample: dict, changes: list[dict]) -> None:
    """Append this cycle's transitions to the event journal, if one is set.

    Why transitions and not samples: a sample every five seconds forever is
    a database problem, and the samples are not what anyone asks about.
    "Was the internet down at 03:14, and for how long" is answered by the
    moments something *changed* — and `_changes()` above already computes
    exactly that set, with a user-facing sentence for each, once per cycle.
    Until now it was rendered and discarded.

    Opt-in via NETDIAG_MON_JOURNAL, because `--monitor`'s documented
    contract is a process that writes nothing to disk (lib/monitor.sh's
    header, docs/JSON-SCHEMA.md). A consumer piping the stream into its own
    program still gets that; the flag is what the recorder passes.

    Four kinds of line are written:

      * one per entry in `changes` — the transition itself;
      * one `rule-fired` per rule already firing in the first sample, marked
        `already_firing` (see `_rules_at_start`) — the first sample has no
        `changes`, so these are what say the fault carried on across a
        restart;
      * a `gap` when the monitor was not looking (sleep, a stall), because
        a window that does not know how much of itself was observed will
        happily report an outage that was a closed lid, or an uptime that
        was nobody watching;
      * `monitor-started` on the first cycle of a process, so a reader can
        tell "no events because nothing happened" from "no events because
        nothing was running".

    Every line carries its own timestamp and network identity rather than
    inheriting them from a header, because this file is appended to by
    successive monitor processes across reboots and is read back by
    timestamp range. It is never rewritten in place.

    A failure here must never take down the stream: the monitor's job is to
    keep reporting, and a full disk or a read-only home directory is not a
    reason to stop watching the network. Errors are swallowed deliberately.
    """
    path = os.environ.get("NETDIAG_MON_JOURNAL")
    if not path:
        return

    base = {
        # The stream calls it `ts`; the journal calls it `t`. Deliberate:
        # a journal line is not a sample and should not look like one to a
        # reader that has both files open.
        "t": sample.get("ts"),
        "seq": sample.get("seq"),
        "network": (sample.get("network") or {}).get("id"),
        "network_label": (sample.get("network") or {}).get("label"),
    }
    lines = []

    if _env("SEQ") == "1":
        lines.append(dict(base, kind="monitor-started",
                          summary="Monitoring started"))

    gap = _i("GAP_S")
    if gap:
        lines.append(dict(base, kind="gap", gap_s=gap,
                          summary=f"Not observed for {gap}s"))

    for change in _rules_left_behind() + _rules_at_start() + changes:
        extra = ({"already_firing": True}
                 if change.get("already_firing") else {})
        line_base = base
        if change.get("left_network"):
            # The fault belonged to the network the monitor was on before
            # this sample, so the clear is filed there.
            line_base = dict(base, network=change.get("network"),
                             network_label=change.get("network_label"))
            extra["left_network"] = True
        if change.get("evidence") is not None:
            extra["evidence"] = change["evidence"]
        # SOCK-1's evidence goes on the line that records the fault, not in
        # a separate event: a journal reader pairing the episode should find
        # the culprit beside the start time without a second lookup.
        if change.get("id") == "rule-fired" and change.get("to") == "SOCK-1":
            evidence = _sock_evidence()
            if evidence is not None:
                extra["evidence"] = evidence
        lines.append(dict(line_base, kind=change.get("id"),
                          field=change.get("field"),
                          **{"from": change.get("from")},
                          to=change.get("to"),
                          summary=change.get("summary"),
                          **extra))

    if not lines:
        return

    try:
        with _journal_lock(path):
            _journal_append_locked(path, lines)
            # Trim once per process, not once per sample: a recorder that runs
            # for weeks would otherwise re-read the whole file every ten
            # seconds to answer a question that changes once a month.
            if _env("SEQ") == "1":
                _journal_prune_locked(path)
    except (OSError, ValueError):
        return


@contextlib.contextmanager
def _journal_lock(path: str):
    """Advisory flock on a sibling lockfile so appends and atomic prunes
    across monitor restarts and repair_emit.py never race or lose lines."""
    lock_path = path + ".lock"
    handle = None
    try:
        handle = open(lock_path, "a+", encoding="utf-8")
        fcntl.flock(handle.fileno(), fcntl.LOCK_EX)
        yield
    finally:
        if handle is not None:
            try:
                fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
            except OSError:
                pass
            try:
                handle.close()
            except OSError:
                pass


def _journal_append_locked(path: str, lines: list[dict]) -> None:
    with open(path, "a", encoding="utf-8") as handle:
        for line in lines:
            handle.write(json.dumps(line, separators=(",", ":"),
                                    default=str) + "\n")
        handle.flush()


def _journal_prune_locked(path: str) -> None:
    """Roll the oldest lines into `<journal>-archive.jsonl` past the cap.

    Rolls rather than deletes, and swaps the live file atomically via a
    same-directory temp file + os.replace() while holding the journal lock
    so a kill/crash or concurrent repair_emit append can never wipe lines.
    """
    try:
        keep = int(os.environ.get("NETDIAG_KEEP_EVENTS", "5000"))
    except ValueError:
        keep = 5000
    if keep <= 0:
        return
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            lines = handle.readlines()
    except (OSError, ValueError):
        return
    # Same hysteresis as prune_history: trimming the moment the cap is
    # crossed rewrites the file on almost every start for no benefit.
    if len(lines) <= keep + keep // 10:
        return
    head, tail = lines[:-keep], lines[-keep:]
    archive = (path[:-6] if path.endswith(".jsonl") else path) + "-archive.jsonl"
    parent = os.path.dirname(os.path.abspath(path)) or "."
    tmp_path = None
    try:
        with open(archive, "a", encoding="utf-8") as handle:
            handle.writelines(head)
            handle.flush()
            os.fsync(handle.fileno())
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=parent,
            prefix=".events-prune-",
            delete=False,
        ) as tmp:
            tmp_path = tmp.name
            tmp.writelines(tail)
            tmp.flush()
            os.fsync(tmp.fileno())
        os.replace(tmp_path, path)
        tmp_path = None
    except (OSError, ValueError):
        return
    finally:
        if tmp_path is not None:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


def _journal_prune(path: str) -> None:
    try:
        with _journal_lock(path):
            _journal_prune_locked(path)
    except (OSError, ValueError):
        return


# link.offline.precursor_summary: one sentence per precursor that has
# something worth saying. `internet-unreachable` is deliberately absent: the
# internet failing just before the link dropped explains nothing a user can
# act on, so it gets no copy and the field is null. The wording is the CLI's
# own; the app renders it verbatim and holds no copy of it.
#
# The sentence names the link that dropped, so it is worded for the link
# type: "Wi-Fi" only when the monitor knows it was Wi-Fi, "the wired
# connection" only when it knows it was wired. A monitor that restarted
# mid-outage (the app restarts it on every network event) no longer knows,
# and then the sentence says "your connection", which is true of either.
_PRECURSOR_SUMMARY = {
    "router-unreachable": (
        "Your router stopped responding right before {link} dropped, "
        "which usually means it restarted."
    ),
}

_LINK_NAME = {
    "wifi": "Wi-Fi",
    "wired": "the wired connection",
}
_LINK_NAME_UNKNOWN = "your connection"


def _precursor_summary(precursor: str | None, rules: list[str],
                       link_type: str | None = None) -> str | None:
    """The sentence for this outage's precursor, or None.

    Withheld when DH-3 fires. DH-3 (joined, but the router never handed out
    an address) is a more specific explanation of the same outage, and a
    router that "stopped responding" is not what a user should be told
    when the router never answered the DHCP request at all.
    """
    if not precursor or "DH-3" in rules:
        return None
    template = _PRECURSOR_SUMMARY.get(precursor)
    if template is None:
        return None
    return template.format(link=_LINK_NAME.get(link_type or "", _LINK_NAME_UNKNOWN))


# link.offline.reason_label: the short caption for each offline reason, for
# the places the app has room for a few words (the Mac node, the signal
# tile). A reason with no entry gets None and the app shows its neutral
# "no link" wording; it never maps a reason to text itself. The reasons are
# read from the Wi-Fi device (lib/monitor.sh _mon_probe_offline), so when the
# monitor knows the lost link was wired they say nothing about it and the
# label is None.
_REASON_LABEL = {
    "wifi-off": "Wi-Fi is off",
    "wifi-not-joined": "Not connected",
    "wifi-no-address": "Not connected",
}


def _reason_label(reason: str | None, link_type: str | None) -> str | None:
    if link_type == "wired":
        return None
    return _REASON_LABEL.get(reason or "")


def _auto_reconnect() -> dict | None:
    """status.auto_reconnect: the monitor's verdict that an automatic Wi-Fi
    reconnect is warranted on this very sample, or None. Passed through
    verbatim: the reason, the rule and the attempt counters are decided in
    lib/monitor.sh against lib/thresholds.sh and nothing here judges."""
    reason = _env("AUTO_RECONNECT_REASON")
    if not reason:
        return None
    return {
        "reason": reason,
        "rule": _env("AUTO_RECONNECT_RULE"),
        "attempt": _i("AUTO_RECONNECT_ATTEMPT"),
        "max_attempts": _i("AUTO_RECONNECT_MAX"),
    }


def main() -> None:
    is_wifi = _env("IFACE_TYPE") == "wifi"
    link_up = os.environ.get("NETDIAG_MON_LINK_UP") == "1"
    rules = (_env("RULES") or "").split()

    offline_block = None
    if not link_up:
        precursor = _env("OFFLINE_PRECURSOR")
        offline_block = {
            "reason": _env("OFFLINE_REASON"),
            "reason_label": _reason_label(_env("OFFLINE_REASON"), _env("IFACE_TYPE")),
            "down_since": _env("OFFLINE_DOWN_SINCE"),
            "down_duration_s": _i("OFFLINE_DOWN_DURATION_S"),
            "last_network": _env("OFFLINE_LAST_NETWORK"),
            "precursor": precursor,
            "precursor_summary": _precursor_summary(precursor, rules, _env("IFACE_TYPE")),
        }

    sample = {
        # Fallback exists only for standalone/test invocation; it must
        # track NETDIAG_MON_SCHEMA in lib/monitor.sh.
        "schema": _i("SCHEMA") or 2,
        "version": _env("VERSION"),
        "ts": _env("TS"),
        "seq": _i("SEQ") or 0,
        # Seconds lost between this sample and the previous one, when
        # that exceeded the scheduled cadence by THRESH_MON_GAP_FACTOR;
        # null on an ordinary cycle.
        #
        # This is what a laptop lid closing looks like from the stream:
        # two samples eight hours apart, both reporting a healthy link,
        # and nothing in between. Without this field a consumer cannot
        # tell that silence from a dead network — so an overnight sleep
        # reads as an overnight outage. The monitor deliberately stays
        # dumb about *why* (sleep, SIGSTOP, a stalled probe); it reports
        # only that it was not looking, and for how long.
        "gap_s": _i("GAP_S"),
        # Which tiers actually refreshed this cycle. Everything outside
        # this list is carried over from an earlier sample, which a
        # consumer plotting a series needs to know before it draws a point.
        "refreshed": (_env("REFRESHED") or "").split(),
        "link": {
            "up": link_up,
            "interface": _env("INTERFACE"),
            "type": _env("IFACE_TYPE"),
            "ip": _env("LOCAL_IP"),
            "gateway": _env("GATEWAY"),
            "gateway_mac": _env("GW_MAC"),
            "ssid": _env("SSID"),
            "bssid": _env("BSSID"),
            "offline": offline_block,
        },
        # Byte-identical to what a full run records, because lib/monitor.sh
        # calls lib/netid.sh rather than reimplementing precedence. This is
        # the join key between a live sample and the charted history.
        "network": {
            "id": _env("NETWORK_ID"),
            "label": _env("NETWORK_LABEL"),
            # The canonical history group key for the same network
            # (netid_run's NETWORK_GROUP — the key --history groups by),
            # so a consumer joins onto history without re-deriving
            # grouping rules. Nullable: an older CLI emits nothing here
            # and the consumer falls back to `id`.
            "group_id": _env("NETWORK_GROUP"),
        },
        "vpn": {
            "active": os.environ.get("NETDIAG_MON_VPN_ACTIVE") == "1",
            "type": _env("VPN_TYPE"),
            "name": _env("VPN_NAME"),
        },
        "gateway": {
            "loss_pct": _f("GW_LOSS"),
            "last_probe_loss_pct": _f("GW_LAST_LOSS"),
            "rtt_avg_ms": _f("GW_RTT"),
            "rtt_jitter_ms": _f("GW_JITTER"),
        },
        "internet": {
            "loss_pct": _effective_inet_loss(_f("INET_LOSS"), _f("INET_LOSS_ALT")),
            "loss_pct_alt": _f("INET_LOSS_ALT"),
            "last_probe_loss_pct": _effective_inet_loss(_f("INET_LAST_LOSS"), _f("INET_LAST_LOSS_ALT")),
            "rtt_avg_ms": _f("INET_RTT"),
            "rtt_jitter_ms": _f("INET_JITTER"),
        },
        "jitter_ms": _max_present(_f("INET_JITTER"), _f("GW_JITTER")),
        "wifi": ({
            "rssi": _i("WIFI_RSSI"),
            "noise": _i("WIFI_NOISE"),
            "snr": _i("WIFI_SNR"),
            "channel": _env("WIFI_CHAN"),
            "tx_rate": _i("WIFI_TX_RATE"),
        } if is_wifi else None),
        "dns": {
            "ok": _tri("DNS_OK"),
            "resolver": _env("DNS_RESOLVER"),
            "elapsed_ms": _f("DNS_MS"),
            # Could this Mac send the question at all (rule SOCK-1)? null =
            # the medium tier has not probed yet; false = it probed and a
            # UDP socket was available; true = the kernel refused one, in
            # which case `ok: false` says nothing about the resolver.
            "local_fail": _tri("DNS_LOCAL_FAIL"),
            # The fault-time evidence, or null when there is no fault.
            "local": (_dns_local_block()
                      if os.environ.get("NETDIAG_MON_DNS_LOCAL_FAIL") == "1"
                      else None),
        },
        "tcp": {
            "any_ok": _tri("TCP_OK"),
            "targets": build_tcp(),
        },
        "public": {
            "ok": _tri("PUBLIC_OK"),
            "ip": _env("PUB_IP"),
            "isp": _env("PUB_ISP"),
            "asn": _env("PUB_ASN"),
            "city": _env("PUB_CITY"),
            "country": _env("PUB_CC"),
            "country_iso": _env("PUB_CC_ISO"),
            "captive_portal": _tri("CAPTIVE"),
            "captive_portal_url": _env("CAPTIVE_URL"),
        },
        "status": {
            "severity": _env("SEVERITY") or "ok",
            "rules": rules,
            # Health severity and measurement availability are separate. A
            # sample can have no diagnosis rule while its router/internet
            # probes failed to produce a reading; consumers must not render
            # that as an all-clear.
            "measurement": _env("MEASUREMENT_STATE") or "unknown",
            # TCP-1 holding is the global suppressor for every loss alert.
            # Surfaced as its own boolean so a consumer doesn't have to
            # string-match the rules array to find it.
            "icmp_filtered": os.environ.get("NETDIAG_MON_ICMP_FILTERED") == "1",
            "degraded": os.environ.get("NETDIAG_MON_DEGRADED") == "1",
            # Paused by SIGUSR1 — probing is suspended, so every
            # measurement in this sample is stale by definition. A
            # consumer must not plot it or alert on it.
            "paused": os.environ.get("NETDIAG_MON_PAUSED") == "1",
            "cadence_s": _i("CADENCE_S"),
            # null on every sample that warrants nothing. Present only on
            # the sample where lib/monitor.sh has decided an automatic
            # Wi-Fi reconnect is warranted now (and for which rule); the
            # app runs it if the user enabled the setting. The decision,
            # its counters and every cutoff are the monitor's — see
            # docs/JSON-SCHEMA.md.
            "auto_reconnect": _auto_reconnect(),
            # Opaque to every consumer: the monitor's own record of what a
            # restarted process needs to carry on (lib/monitor.sh,
            # _mon_carry_build). A consumer keeps the latest one and hands it
            # back, unread, in HOPWATCH_MONITOR_CARRY when it starts the next
            # process. Passed through verbatim; nothing here interprets it.
            "carry": _env("CARRY"),
            # The name the monitor would want back with that record, if it
            # is restarted: the network the link was last up on, or null
            # (never a placeholder). Opaque to a consumer like `carry`: keep
            # the latest verbatim and hand it to the next process in
            # HOPWATCH_MONITOR_LAST_NETWORK, an environment variable, never
            # an argument. The monitor adopts it only if it matches the
            # fingerprint inside `carry`.
            "carry_network": _env("CARRY_NETWORK"),
        },
    }

    changes = _changes()
    if changes:
        sample["changes"] = changes

    _journal_append(sample, changes)

    json.dump(sample, sys.stdout, separators=(",", ":"), default=str)
    sys.stdout.write("\n")
    # Flush per sample: this is a stream, and a consumer that has to wait
    # for a 4 KB pipe buffer to fill sees a status indicator that lags
    # reality by minutes.
    sys.stdout.flush()


if __name__ == "__main__":
    try:
        main()
    except BrokenPipeError:
        # The reader went away (the app quit, or `| head -5` closed the
        # pipe). Exit non-zero without a traceback so monitor_run's loop
        # sees it and stops cleanly instead of spinning against a dead fd.
        try:
            sys.stdout.close()
        except BrokenPipeError:
            pass
        sys.exit(1)
