#!/usr/bin/env python3
"""Aggregate ~/net-diag/baseline.jsonl into a 'what happened in the last
WINDOW' report. Designed for the netdiag --summary mode.

Inputs:
  --history PATH    JSONL file of snapshots
  --window HOURS    look-back window in hours (24, 168, 720, ...)

Output: a human-readable report on stdout. The report covers:
  * run count + first/last timestamps
  * count of runs with any diagnoses (== incident count)
  * worst-case gateway RTT, gateway loss, bufferbloat grade
  * WiFi RSSI range, channel changes
  * ISP changes
  * speedtest down/up min/median/max (if recorded)
  * PMTU shifts
"""

from __future__ import annotations

import argparse
import json
import re
import statistics
import textwrap
from datetime import datetime, timezone, timedelta
from pathlib import Path
from typing import Any

# Same directory, so a plain import works when this is run as
# `python3 helpers/summary.py`. Verified side-effect-free at import.
#
# Deliberately history.py rather than lib/netid.sh's netid_group: those
# two disagree today (tests/test_history.bats:116, tracker NET.2), and
# importing the Python side means --summary inherits --history's answer
# rather than silently picking a winner.
from history import group_key, clean, is_redacted, metric_value, canonical

# The shared pair-table --history's judged block reads too — see
# helpers/judgement.py's module docstring for why there is exactly one of
# these rather than a second copy of the same six cutoffs living here.
from judgement import require_threshold, level, judged_value, JUDGED_METRICS

# Prose wrapping width. Not a threshold — nothing is judged against it and
# no diagnosis depends on it; it is the shape of a paragraph, which is why
# it lives here rather than in lib/thresholds.sh.
DIAGNOSIS_WRAP_COLS = 68


def load_jsonl(p: Path) -> list[dict]:
    if not p.exists():
        return []
    out: list[dict] = []
    with p.open(encoding="utf-8", errors="replace") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                rec = json.loads(line)
            except json.JSONDecodeError:
                continue
            # A line that parses to a list, a string or a number is not a
            # record; every caller does r.get(...) and would crash on it.
            if isinstance(rec, dict):
                out.append(rec)
    return out


def get_nested(d: dict | None, path: str) -> Any:
    cur: Any = d
    for k in path.split("."):
        if cur is None or not isinstance(cur, dict):
            return None
        cur = cur.get(k)
    return cur


_NUM_PATTERN = re.compile(r"\d+(?:\.\d+)?")


def parse_ts(s: str | None) -> datetime | None:
    if not s:
        return None
    try:
        if s.endswith("Z"):
            return datetime.fromisoformat(s[:-1] + "+00:00")
        ts = datetime.fromisoformat(s)
    except (ValueError, TypeError):
        return None
    # The window cutoff is timezone-aware, and comparing an aware datetime
    # with a naive one raises. bin/hopwatch always writes "Z", but the
    # store is a plain file a user can hand-edit or import into, and one
    # zoneless line must not take the whole summary down. The store is UTC
    # throughout, so a zoneless stamp is read as UTC.
    if ts.tzinfo is None:
        ts = ts.replace(tzinfo=timezone.utc)
    return ts


def fmt_val(v: Any) -> str:
    if v is None:
        return "-"
    if isinstance(v, float):
        return f"{v:.1f}"
    return str(v)


def _recurrence_key(diagnosis: dict) -> str:
    """What makes two diagnoses "the same problem seen twice".

    The rule id when the record carries one — it is exactly this concept,
    and it is stable across rewordings of the prose. Most of the store
    predates rule ids, though (2,058 of the records on this machine have
    none), so the fallback has to work on the sentence alone: blank every
    number out of it. The CLI interpolates its measurements into the text,
    so the digits are precisely the part that differs between two sightings
    of one fault, and everything else is the fault itself.
    """
    rule = diagnosis.get("rule")
    if isinstance(rule, str) and rule:
        return f"rule:{rule}"
    return "text:" + _NUM_PATTERN.sub("#", diagnosis.get("summary", ""))


def plural(n: int, noun: str) -> str:
    """'1 sample' / '2 samples'. The GUI's Trends counts were corrected
    for exactly this in 3e5ca0b; the CLI's were missed."""
    return f"{n} {noun}" if n == 1 else f"{n} {noun}s"


OK, WARN, CRIT = "✓", "⚠", "×"


def judge(value: float, warn: float, crit: float, higher_is_worse: bool = True,
          inclusive: bool = True) -> str:
    """One glyph for one number, against two cutoffs from thresholds.sh.

    The comparisons here are against named parameters, never literals —
    tests/test_thresholds.bats greps this file for a bare number beside a
    comparison operator and fails the build on one.
    """
    return {"critical": CRIT, "warn": WARN, "ok": OK}[
        level(value, warn, crit, higher_is_worse, inclusive)]


def stats(label: str, values: list[float | int], unit: str = "",
          warn: float | None = None, crit: float | None = None,
          higher_is_worse: bool = True, inclusive: bool = True,
          judged_values: list[tuple[float, float]] | None = None) -> str:
    if not values:
        # Absence of a measurement is not a verdict. Same rule the Report
        # card follows when it renders a grey minus.circle instead of a
        # green dot on a row that was never measured.
        return f"     {label:24s}  no data"
    lo, med, hi = min(values), statistics.median(values), max(values)
    body = (f"{fmt_val(lo)}{unit} / {fmt_val(med)}{unit} / {fmt_val(hi)}{unit}"
            f"   ({plural(len(values), 'sample')})")
    if warn is None or crit is None:
        return f"     {label:24s}  {body}"
    observations = ([(v, v) for v in values]
                    if judged_values is None else judged_values)
    if not observations:
        return f"     {label:24s}  {body}   not judged (ICMP filtered)"
    policy_values = [policy for _raw, policy in observations]
    policy_med = statistics.median(policy_values)
    select_extreme = max if higher_is_worse else min
    extreme_raw, extreme = select_extreme(observations, key=lambda pair: pair[1])

    # The glyph judges the median — the typical case, which is what a
    # distribution summary is for. A worse extreme is named rather than
    # promoted: "usually fine, once terrible" is the true sentence, and
    # letting the max own the glyph would make one bad minute in a month
    # read as a broken network.
    glyph = judge(policy_med, warn, crit, higher_is_worse, inclusive)
    worst = judge(extreme, warn, crit, higher_is_worse, inclusive)
    if worst != glyph:
        edge = "max" if higher_is_worse else "min"
        if higher_is_worse and extreme_raw != extreme:
            edge = "worst"
        body += f"   {worst} {edge} {fmt_val(extreme_raw)}{unit}"
    return f"  {glyph}  {label:24s}  {body}"


def _judged_kwargs(key: str) -> dict[str, float | bool]:
    """(warn, crit, higher_is_worse) for one JUDGED_METRICS row, read fresh
    on every call rather than cached — matching how every other threshold
    in this file is read.

    Reads warn/crit/direction out of judgement.JUDGED_METRICS instead of a
    second, locally hardcoded set of cutoffs, so this file's judged rows
    and --history's judged block are reading literally the same table.
    """
    warn_env, crit_env, higher_is_worse, _phrase = JUDGED_METRICS[key]
    return {
        "warn": require_threshold(warn_env),
        "crit": require_threshold(crit_env),
        "higher_is_worse": higher_is_worse,
        "inclusive": key != "mtu_effective",
    }


def _num_sort_key(v):
    if isinstance(v, (int, float)) and not isinstance(v, bool):
        return (0, float(v), "")
    try:
        return (0, float(str(v)), "")
    except ValueError:
        return (1, 0.0, str(v))


def report_network(label: str, records: list[dict]) -> None:
    """One network's block. Every figure here is scoped to `records`."""
    first_ts = parse_ts(records[0].get("timestamp"))
    last_ts = parse_ts(records[-1].get("timestamp"))

    print()
    print(f"── {label} — {plural(len(records), 'run')} ──")
    if first_ts and last_ts:
        print(f"  span: {first_ts.isoformat()} → {last_ts.isoformat()}")
    print()

    # Incident count = runs where the diagnosis array was non-empty.
    incidents = [r for r in records if r.get("diagnosis")]
    print(f"  incidents (any diagnosis):  {len(incidents)} / {len(records)} runs")
    if incidents:
        # Top recurring diagnoses, wrapped rather than cut. The CLI writes
        # the fix into the back half of each sentence — "…the box that…",
        # advice following — so an 80-character truncation reliably threw
        # away the only actionable part.
        #
        # Grouped on `_recurrence_key`, not on the sentence itself. The CLI
        # interpolates measurements into its prose, so one recurring problem
        # produces a different string every time it is seen: "40.0% to
        # 8.8.8.8" and "20.0% to 8.8.8.8" are the same fault twice. Counting
        # exact strings listed them separately, which the old truncation hid
        # and full wrapping made unmissable — one problem filling sixteen
        # lines and pushing the metrics off the screen.
        counts: dict[str, int] = {}
        newest: dict[str, str] = {}
        for r in incidents:
            diags = r.get("diagnosis")
            if not isinstance(diags, list):
                continue
            for d in diags:
                if not isinstance(d, dict):
                    continue
                summary = d.get("summary", "")
                if not isinstance(summary, str) or not summary:
                    continue
                key = _recurrence_key(d)
                counts[key] = counts.get(key, 0) + 1
                # The most recent phrasing wins: `records` is in
                # chronological order, so the figures quoted are the ones
                # from the latest time this fault was seen rather than the
                # first, which is what someone acting on it now wants.
                newest[key] = summary
        for key, n in sorted(counts.items(), key=lambda kv: -kv[1])[:5]:
            lines = textwrap.wrap(newest[key], width=DIAGNOSIS_WRAP_COLS) or [""]
            print(f"     × {n:3d}  {lines[0]}")
            for continuation in lines[1:]:
                print(f"            {continuation}")
    print()

    # Metric distributions
    def metric(path: str) -> list[float]:
        out = []
        for r in records:
            v = metric_value(r, path)
            if v is not None:
                out.append(float(v))
        return out

    def judged_metric(path: str, key: str) -> list[tuple[float, float]]:
        values = []
        for r in records:
            value = metric_value(r, path)
            if value is not None:
                policy_value = judged_value(key, value, r)
                if policy_value is not None:
                    values.append((float(value), policy_value))
        return values

    print("     metric                    min / med / max")
    print(stats("gateway RTT (ms)", metric("gateway.rtt_avg_ms")))
    print(stats("gateway loss (%)", metric("gateway.loss_pct"),
                judged_values=judged_metric("gateway.loss_pct", "gateway_loss_pct"),
                **_judged_kwargs("gateway_loss_pct")))
    print(stats("bufferbloat gw Δ (ms)", metric("bufferbloat.gw_delta_ms"),
                **_judged_kwargs("bufferbloat_gw_ms")))
    print(stats("bufferbloat inet Δ (ms)", metric("bufferbloat.inet_delta_ms"),
                **_judged_kwargs("bufferbloat_inet_ms")))
    # higher_is_worse=False, so judge() tests the critical cutoff first, and
    # a lower (more negative) dBm is worse. THRESH_WIFI_RSSI_WEAK_DBM (-75)
    # is worse than THRESH_WIFI_RSSI_G1_DBM (-70), so the weak cutoff is
    # crit and the G1 cutoff is warn. Swapping them would put every reading
    # at or below G1's cutoff into the critical band, leaving the warn band
    # unreachable: a signal a few dBm past G1 would read identically to one
    # deep past the weak floor. (Direction now lives in judgement.JUDGED_METRICS
    # alongside the two cutoffs, so this reasoning has one home too.)
    print(stats("WiFi RSSI (dBm)", metric("wifi.rssi"),
                **_judged_kwargs("wifi_rssi_dbm")))
    print(stats("path MTU", metric("mtu.effective"),
                judged_values=judged_metric("mtu.effective", "mtu_effective"),
                **_judged_kwargs("mtu_effective")))
    print(stats("NTP drift (s)", metric("ntp.drift_seconds"),
                judged_values=judged_metric("ntp.drift_seconds", "ntp_drift_s"),
                **_judged_kwargs("ntp_drift_s")))
    # Throughput has no absolute cutoff — "slow" is relative to what this
    # link has done before, which is BL-1's job in --show, not a number
    # that could live in thresholds.sh. Reported unjudged, deliberately.
    print(stats("speedtest down (Mbps)", metric("speedtest.down_mbps")))
    print(stats("speedtest up   (Mbps)", metric("speedtest.up_mbps")))
    print()

    # Categorical changes. Distinct ISPs is deliberately scoped to this one
    # network now: it answers "did this network's ISP change under me?"
    # instead of "how many places have I been?", which a blended view could
    # never tell apart from a single ISP migrating a whole city.
    isps = {get_nested(r, "public.isp") for r in records if get_nested(r, "public.isp")}
    channels = {get_nested(r, "wifi.channel") for r in records if get_nested(r, "wifi.channel")}
    pmtus = {get_nested(r, "mtu.effective") for r in records if get_nested(r, "mtu.effective")}

    print(f"  distinct ISPs seen:        {', '.join(sorted(map(str, isps))) or '-'}")
    print(f"  distinct WiFi channels:    {', '.join(sorted(map(str, channels), key=_num_sort_key)) or '-'}")
    print(f"  distinct path MTUs:        {', '.join(map(str, sorted(pmtus, key=_num_sort_key))) or '-'}")

    # WiFi disconnects: a maximum, never a sum.
    #
    # wifi_disconnects.count is a count of events in the past
    # WIFI_DISCONNECT_WINDOW_HOURS (1, lib/globals.sh:42), recomputed on
    # every run. Summing it across a 24h window adds twelve overlapping
    # one-hour views of the same events together — this printed "173" on a
    # laptop that had seen nothing like 173 disconnects. The worst single
    # window is a real quantity; the sum is not a quantity of anything.
    dc_counts = [c for r in records
                 if isinstance(c := get_nested(r, "wifi_disconnects.count"), int)]
    if dc_counts:
        worst = max(dc_counts)
        print(f"  WiFi disconnects:          busiest hour: "
              f"{plural(worst, 'disconnect')} "
              f"(worst of {plural(len(dc_counts), 'run')})")
    else:
        print("  WiFi disconnects:          no data")


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--history", required=True, type=Path)
    ap.add_argument("--window", type=int, default=24, help="hours")
    ap.add_argument("--archive", type=Path, default=None,
                    help="rolled-over older records; defaults to the "
                         "`-archive.jsonl` sibling of --history, skipped if "
                         "absent")
    args = ap.parse_args()

    # prune_history moves the head of the live file into the archive, so a
    # window longer than the live file's retention is only whole if the
    # archive is read too. --history reads both, through the same loader,
    # so the two commands count the same runs from one store.
    archive = args.archive
    if archive is None:
        stem = str(args.history)
        archive = Path(stem[:-6] + "-archive.jsonl" if stem.endswith(".jsonl")
                       else stem + "-archive.jsonl")
    #
    # Only a record present in *both* files is dropped. prune_history
    # appends the head to the archive before truncating the live file, so a
    # crash between the two leaves byte-identical copies in each. Identical
    # records within one file are kept: two runs that land in the same
    # second with the same readings are two measurements, and this view
    # counts runs.
    archived = load_jsonl(archive)
    seen = {canonical(r) for r in archived}
    records = archived + [r for r in load_jsonl(args.history)
                          if canonical(r) not in seen]
    if not records:
        print("(no history yet — netdiag --watch will populate it)")
        return

    cutoff = datetime.now(timezone.utc) - timedelta(hours=args.window)
    in_window: list[dict] = []
    for r in records:
        ts = parse_ts(r.get("timestamp"))
        # A malformed timestamp cannot be placed in a time window. Exclude
        # it rather than keeping ancient/corrupt records in every summary.
        if ts is not None and ts >= cutoff:
            in_window.append(r)
    if not in_window:
        print(f"No runs in the last {args.window}h.")
        return

    # A --redact run carries network.id "wifi:mac=[redacted]", shared with
    # every other redacted run on every machine, so it can never join a
    # real group. helpers/history.py drops these for the same reason; if
    # the two disagreed, --summary and --history would report different
    # numbers of networks from one file.
    in_window = [r for r in in_window if not is_redacted(r)]
    if not in_window:
        print(f"No runs in the last {args.window}h.")
        return

    # One bucket per network, insertion-ordered so the block order follows
    # first appearance in the file, which is chronological.
    buckets: dict[str, list[dict]] = {}
    labels: dict[str, str] = {}
    for r in in_window:
        key, _ = group_key(r)
        buckets.setdefault(key, []).append(r)
        # Prefer a real label over a placeholder, and the most recent real
        # one over an older one — an SSID that only became visible later
        # still names the whole group. Never let macOS's hidden-SSID caption
        # clobber a previously captured real SSID.
        label = clean(get_nested(r, "network.label"))
        if label and label != "WiFi (SSID hidden by macOS)":
            labels[key] = label
        elif label and key not in labels:
            labels[key] = label

    print(f"netdiag summary — last {args.window}h "
          f"({plural(len(in_window), 'run')} across "
          f"{plural(len(buckets), 'network')})")

    for key, records in buckets.items():
        report_network(labels.get(key, key), records)


if __name__ == "__main__":
    main()
