#!/usr/bin/env python3
"""Emit `netdiag --capabilities` as a single JSON object.

Called once from bin/netdiag's --capabilities mode with every value
already resolved in bash and passed in as NETDIAG_CAP_* environment
variables — the same pattern lib/monitor.sh uses to reach
helpers/monitor_sample.py, and lib/thresholds.sh uses to reach
helpers/history.py's --show. bash cannot escape a string into JSON
safely, so nothing here is hand-assembled into a JSON literal in the
shell; this helper is the only thing that writes braces and quotes.

This is a capabilities *handshake*, not a diagnosis: every value below is
a fact about this install (a version, a boolean, a schema number), never
a verdict. Nothing here reads lib/thresholds.sh.

`schemas` mirrors the schema number already embedded in five other
outputs, and declares two more that don't carry one yet:
  * monitor       — lib/monitor.sh's _mon_emit() sets
    NETDIAG_MON_SCHEMA, read by helpers/monitor_sample.py.
  * show          — helpers/history.py's build_detail(), literal
    "schema": 1.
  * history       — helpers/history.py's main() --history branch,
    literal "schema": 1.
  * rules_catalog — helpers/rules_catalog.py's own SCHEMA_RULES_CATALOG,
    literal "schema": SCHEMA_RULES_CATALOG.
  * signal_scale  — helpers/signal_scale.py's own SCHEMA_SIGNAL_SCALE,
    literal "schema": SCHEMA_SIGNAL_SCALE.
  * run           — helpers/emit_json.py (the --json output) embeds no
    schema field today; the number lives here alone so a consumer always
    has one. `1` was the document before the top-level `suitability`
    block; `2` is the document with it.
  * progress      — the --progress event stream (docs/JSON-SCHEMA.md)
    embeds no schema field either, for the same reason.
Bump the constant below the day either of the last two actually grows a
field, so this file never has to be discovered as the odd one out. The
other five are checked against their own source of truth by
tests/test_capabilities.bats; `run` has no embedded number to compare
against, so its test reads the run document's *shape* instead — it
invokes emit_json.py standalone and asserts that a build emitting
`suitability` cannot still answer 1.
"""

from __future__ import annotations

import json
import os
import sys

# This file's own schema: the shape of the --capabilities document.
SCHEMA_CAPABILITIES = 1

# Per-mode schema numbers — see the module docstring for where each one
# actually lives. Named constants so there is exactly one place to bump
# per source, not a literal buried in the dict below.
SCHEMA_RUN = 2            # no embedded field yet (see docstring)
SCHEMA_MONITOR = 2        # lib/monitor.sh: NETDIAG_MON_SCHEMA
SCHEMA_HISTORY = 2        # helpers/history.py main(): "schema"
SCHEMA_SHOW = 1           # helpers/history.py build_detail(): "schema"
SCHEMA_RULES_CATALOG = 6  # helpers/rules_catalog.py: SCHEMA_RULES_CATALOG
SCHEMA_SIGNAL_SCALE = 1   # helpers/signal_scale.py: SCHEMA_SIGNAL_SCALE
SCHEMA_PROGRESS = 1       # no embedded field yet (see docstring)

# Not closed — a follow-up task appends to this list as new CLI surface
# ships. Order is not meaningful.
FEATURES = [
    "capabilities",
    "version",
    "progress",
    "monitor",
    "history",
    "show",
    "redact",
    "speed-only",
    "dns-only",
    "bufferbloat-only",
    "ping-only",
    "watcher",
    # The event journal and the agent that records it. A consumer
    # checking for "events" is asking whether this build can answer
    # "what happened at 03:14", which older builds cannot at all.
    "events",
    "recorder",
    "rules-catalog",
    "signal-scale",
    # `--repair=ID`: the user-started "Fix it" tier (lib/repairs.sh). A
    # consumer checking for "repair" is asking whether a diagnosis's
    # `repairs` entries can actually be run on this build.
    "repair",
    # `--share[=ID|-]`: one run as redacted, pasteable text (or JSON with
    # --json). A consumer checking for "share" is asking whether the
    # "Copy redacted report" / "Save…" actions can run on this build.
    "share",
]


def _env(name: str) -> str | None:
    v = os.environ.get(f"NETDIAG_CAP_{name}")
    return v if v else None


def _bool(name: str) -> bool:
    return os.environ.get(f"NETDIAG_CAP_{name}") == "1"


def _num_env(env_key: str, *, as_int: bool = False) -> int | float | None:
    raw = os.environ.get(env_key)
    if raw is None or raw == "":
        return None
    try:
        return int(raw) if as_int else float(raw)
    except ValueError:
        return None


def _thresholds() -> dict[str, int | float]:
    """Read authoritative thresholds exported from lib/thresholds.sh.

    Never supplies fallback numeric defaults: lib/thresholds.sh is the single
    home for every cutoff.
    """
    specs = [
        ("loss_warn_pct", "LOSS_WARN_PCT", False),
        ("loss_crit_pct", "LOSS_CRIT_PCT", False),
        ("jitter_warn_ms", "THRESH_LATENCY_JITTER_WARN_MS", False),
        ("mtu_standard", "THRESH_MTU_STANDARD", True),
        ("snr_low_db", "THRESH_WIFI_SNR_LOW_DB", True),
        ("wifi_rssi_weak_dbm", "THRESH_WIFI_RSSI_WEAK_DBM", True),
        ("wifi_tx_collapse_mbps", "THRESH_WIFI_TX_COLLAPSE_MBPS", True),
        ("bufferbloat_b_ms", "THRESH_BUFFERBLOAT_B_MS", True),
        ("bufferbloat_c_ms", "THRESH_BUFFERBLOAT_C_MS", True),
    ]
    out: dict[str, int | float] = {}
    for key, env_key, as_int in specs:
        val = _num_env(env_key, as_int=as_int)
        if val is not None:
            out[key] = val
    return out


def main() -> None:
    doc: dict[str, object] = {
        "schema": SCHEMA_CAPABILITIES,
        "version": _env("VERSION"),
        "schemas": {
            "run": SCHEMA_RUN,
            "monitor": SCHEMA_MONITOR,
            "history": SCHEMA_HISTORY,
            "show": SCHEMA_SHOW,
            "rules_catalog": SCHEMA_RULES_CATALOG,
            "signal_scale": SCHEMA_SIGNAL_SCALE,
            "progress": SCHEMA_PROGRESS,
        },
        "features": FEATURES,
        "deps": {
            "bash": _env("BASH_VERSION"),
            "python3": _env("PYTHON3_VERSION"),
            "jq": _bool("JQ"),
            "speedtest": _env("SPEEDTEST"),
            "mtr": _bool("MTR"),
            "gping": _bool("GPING"),
        },
    }
    thresholds = _thresholds()
    if thresholds:
        doc["thresholds"] = thresholds
    json.dump(doc, sys.stdout, separators=(",", ":"))
    sys.stdout.write("\n")
    sys.stdout.flush()


if __name__ == "__main__":
    try:
        main()
    except BrokenPipeError:
        # One-shot writer, so unlike monitor_sample.py this isn't about a
        # long-lived stream — it only silences the traceback when a
        # consumer closes early (e.g. `netdiag --capabilities | head -c1`).
        try:
            sys.stdout.close()
        except BrokenPipeError:
            pass
        sys.exit(1)
