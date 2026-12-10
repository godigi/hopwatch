#!/usr/bin/env python3
"""Parallel BATS runner with per-file isolated temp directories.

Runs tests/*.bats files concurrently using Python's stdlib ThreadPoolExecutor
(no GNU parallel dependency required), giving each BATS file its own fresh
TMPDIR so parallel runs never collide on temporary files.

Usage:
    python3 scripts/run_bats.py                # all tests/*.bats in parallel
    python3 scripts/run_bats.py --fast         # core contract & unit subset (~10-15s)
    python3 scripts/run_bats.py --jobs 4       # explicit worker count
    python3 scripts/run_bats.py tests/a.bats   # specific test files
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent
TESTS_DIR = ROOT / "tests"

FAST_FILES = [
    "test_capabilities.bats",
    "test_thresholds.bats",
    "test_rules_catalog.bats",
    "test_suitability.bats",
    "test_signal_scale.bats",
    "test_parse.bats",
    "test_json.bats",
    "test_diagnosis_accuracy.bats",
    "test_repairs.bats",
    "test_regressions.bats",
]

# Timing-sensitive files are scheduled first so slow/bounded-wait tests run
# early rather than straggling at the tail of the pool.
PRIORITY_FILES = {
    "test_probe_bounds.bats",
    "test_monitor.bats",
    "test_monitor_lifecycle.bats",
    "test_history.bats",
    "test_rules_catalog.bats",
}

TAP_COUNT_RE = re.compile(r"^1\.\.(\d+)\s*$", re.MULTILINE)


def run_one(path: Path) -> tuple[Path, int, int, float, str, str]:
    start = time.monotonic()
    with tempfile.TemporaryDirectory(prefix=f"hopwatch-bats-{path.stem}-") as tmp:
        env = os.environ.copy()
        env["TMPDIR"] = tmp
        proc = subprocess.run(
            ["bats", "--formatter", "tap", str(path)],
            cwd=ROOT,
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
    elapsed = time.monotonic() - start
    m = TAP_COUNT_RE.search(proc.stdout)
    count = int(m.group(1)) if m else 0
    return path, proc.returncode, count, elapsed, proc.stdout, proc.stderr


def default_jobs() -> int:
    env_val = os.environ.get("BATS_JOBS")
    if env_val and env_val.isdigit() and int(env_val) > 0:
        return int(env_val)
    cpus = os.cpu_count() or 4
    return max(1, min(cpus, 6))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fast", action="store_true", help="Run fast core contract & unit subset")
    parser.add_argument("--jobs", "-j", type=int, default=default_jobs(), help="Parallel BATS file workers")
    parser.add_argument("files", nargs="*", help="Optional specific .bats files to run")
    args = parser.parse_args()

    if args.files:
        targets = [Path(f).resolve() for f in args.files]
    elif args.fast:
        targets = [TESTS_DIR / name for name in FAST_FILES if (TESTS_DIR / name).exists()]
    else:
        targets = sorted(TESTS_DIR.glob("*.bats"))

    if not targets:
        print("No BATS test files found.", file=sys.stderr)
        return 1

    # Schedule heavier/timing-sensitive files first to keep wall time tight.
    targets.sort(key=lambda p: (0 if p.name in PRIORITY_FILES else 1, p.name))

    jobs = max(1, min(args.jobs, len(targets)))
    mode = "fast" if args.fast else "full"
    print(f"Running {len(targets)} BATS files ({mode}, {jobs} parallel workers)...")

    t0 = time.monotonic()
    total_tests = 0
    failures: list[tuple[Path, int, str, str]] = []

    with ThreadPoolExecutor(max_workers=jobs) as pool:
        future_map = {pool.submit(run_one, p): p for p in targets}
        for fut in as_completed(future_map):
            path, rc, count, elapsed, out, err = fut.result()
            total_tests += count
            rel = path.relative_to(ROOT) if path.is_relative_to(ROOT) else path
            if rc == 0:
                print(f"  [PASS] {rel} ({count} tests, {elapsed:.1f}s)")
            else:
                print(f"  [FAIL] {rel} (rc={rc}, {elapsed:.1f}s)", file=sys.stderr)
                failures.append((rel, rc, out, err))

    wall = time.monotonic() - t0
    if failures:
        print("\n=== Failed BATS Files ===", file=sys.stderr)
        for rel, rc, out, err in failures:
            print(f"\n--- {rel} (exit {rc}) ---", file=sys.stderr)
            if out.strip():
                print(out.rstrip(), file=sys.stderr)
            if err.strip():
                print(err.rstrip(), file=sys.stderr)
        print(
            f"\nBATS {mode} run FAILED: {len(failures)}/{len(targets)} files failed "
            f"({total_tests} tests in {wall:.1f}s).",
            file=sys.stderr,
        )
        return 1

    print(f"\nBATS {mode} run PASSED: {total_tests} tests across {len(targets)} files in {wall:.1f}s.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
