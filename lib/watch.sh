# shellcheck shell=bash
# lib/watch.sh — --watch mode: re-run netdiag --quick on a fixed interval
# until Ctrl-C. Each iteration is just the Diagnosis section (--quiet) plus
# a short header. SIGINT prints a summary line so users see how many runs
# they captured.
#
# Reads:  WATCH_INTERVAL_S, LOG_DIR, SCRIPT_PATH
# Entry:  watch_run (exits when interrupted; never returns)

watch_run() {
  printf 'netdiag --watch: every %ds, Ctrl-C to stop.\n' "$WATCH_INTERVAL_S"
  printf 'history appended to %s/baseline.jsonl\n\n' "$LOG_DIR"
  WATCH_ITER=0
  WATCH_SLEEP_PID=""
  # Invoked via the `trap` below — an indirect dispatch that static
  # analysis can't follow, so the body reads as both uncalled (SC2329)
  # and unreachable (SC2317). It is neither.
  # shellcheck disable=SC2329,SC2317
  watch_stop() {
    if [ -n "${WATCH_SLEEP_PID:-}" ]; then
      kill "$WATCH_SLEEP_PID" 2>/dev/null || true
    fi
    printf '\nnetdiag --watch stopped after %d iteration(s).\n' "$WATCH_ITER"
    printf 'See %s/baseline.jsonl or run: netdiag --summary\n' "$LOG_DIR"
    exit 0
  }
  trap watch_stop INT TERM
  while true; do
    WATCH_ITER=$((WATCH_ITER + 1))
    printf -- '----- iter %d  %s -----\n' "$WATCH_ITER" "$(date '+%Y-%m-%d %H:%M:%S')"
    # --watch-child suppresses the trailing "Report saved to" line so each
    # iteration is just header + Diagnosis.
    #
    # Exit 1 (warnings only) and 2 (a critical diagnosis) are *results*, not
    # failures: the child ran to the end and said something is wrong, which
    # is the whole point of watching. Only 124 (with_timeout's deadline) and
    # 3+ (a script error, or a signal) mean the iteration did not complete.
    local rc=0
    with_timeout 60 "$SCRIPT_PATH" --quick --no-gping --no-bufferbloat --quiet --watch-child || rc=$?
    case "$rc" in
      0|1|2) ;;
      124)
        # A child can outlive a network command if a future module forgets
        # its own bound. Keep --watch from hanging forever and make the
        # skipped iteration visible before trying again.
        printf 'netdiag --watch: iteration timed out; retrying.\n' ;;
      *)
        printf 'netdiag --watch: iteration failed (exit %d); retrying.\n' "$rc" ;;
    esac
    sleep "$WATCH_INTERVAL_S" &
    WATCH_SLEEP_PID=$!
    wait "$WATCH_SLEEP_PID" 2>/dev/null || true
    WATCH_SLEEP_PID=""
  done
}
