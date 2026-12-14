#!/bin/bash
# FulinShot benchmark. Builds a bench variant (-D FULINSHOT_BENCH) into build-bench/ and runs it.
#
#   scripts/bench/run.sh [label] [runs]    # default label=bench, runs=12
#
# Quits the installed /Applications copy while it runs (single-instance check) and relaunches it after.
# Output: /private/tmp/fulinshot-bench/<label>.log, plus a median summary on stdout.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
LABEL="${1:-bench}"; RUNS="${2:-12}"; COLD="${COLD:-6}"
OUTDIR=/private/tmp/fulinshot-bench
APP="$ROOT/build-bench/FulinShot.app"
mkdir -p "$OUTDIR"

if [[ -z "${SKIP_BUILD:-}" ]]; then
  OUT="$ROOT/build-bench" ENTITLEMENTS="$ROOT/scripts/bench/bench.entitlements" \
    SWIFT_FLAGS="-Xswiftc -DFULINSHOT_BENCH" "$ROOT/scripts/build.sh" >/dev/null
fi

WAS_RUNNING=0
if pgrep -x FulinShot >/dev/null; then WAS_RUNNING=1; osascript -e 'quit app "FulinShot"' || true; sleep 2; pkill -x FulinShot || true; sleep 1; fi
restore() { pkill -x FulinShot 2>/dev/null || true; sleep 1; [[ $WAS_RUNNING == 1 ]] && open /Applications/FulinShot.app || true; }
trap restore EXIT

LOG="$OUTDIR/bench.log"; rm -f "$LOG"
# Cold launches: process start -> idle, one fresh process each.
for i in $(seq 1 "$COLD"); do
  open -n -a "$APP"; sleep 4; pkill -x FulinShot || true; sleep 1
done
# Warm run: N captures in one process (run1 = first capture after launch = cold capture).
open -n -a "$APP"; sleep 3
open -a "$APP" "fulinshot://bench?runs=$RUNS&quit=1${BENCH_QUERY:+&$BENCH_QUERY}"
for _ in $(seq 1 240); do grep -q "bench.done" "$LOG" 2>/dev/null && break; sleep 1; done
cp "$LOG" "$OUTDIR/$LABEL.log"
python3 "$ROOT/scripts/bench/summarize.py" "$OUTDIR/$LABEL.log"
