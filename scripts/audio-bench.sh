#!/bin/bash
# Audio benchmark runner (workstream C). Builds the audio_bench example in
# release with the DEFAULT cargo target dir (never sets CARGO_TARGET_DIR) and
# writes small JSON reports + a text summary to
# build/reports/audio-bench/<timestamp>/ (build/ is gitignored). No WAVs are
# kept unless --keep-wav is passed.
#
# usage:
#   scripts/audio-bench.sh bench [--seconds N] [--rate HZ] [--keep-wav]
#   scripts/audio-bench.sh files <report-name> <input> [input...] [--seconds N] [--keep-wav]
#   scripts/audio-bench.sh compare <a.wav> <b.wav> [--seconds N]
#   scripts/audio-bench.sh soak [input...] [--minutes N]
#   scripts/audio-bench.sh diff <old.json> <new.json>
#
# diff compares two result JSONs with pass/fail thresholds (see
# scripts/audio_bench_compare.py) and exits non-zero on any failure, so it can
# gate a branch against a recorded baseline.
#
# Note: macOS ships bash 3.2 — no mapfile, and empty-array expansion needs the
# ${arr[@]+...} guard under `set -u`.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CORE="$ROOT/native-core"
REPORTS="$ROOT/build/reports/audio-bench"
BIN="$CORE/target/release/examples/audio_bench"

cmd="${1:-bench}"
if [ $# -gt 0 ]; then shift; fi

case "$cmd" in
  diff)
    exec python3 "$ROOT/scripts/audio_bench_compare.py" "$@"
    ;;
  bench|files|compare|soak)
    ;;
  *)
    echo "unknown command: $cmd (expected bench|files|compare|soak|diff)" >&2
    exit 2
    ;;
esac

mkdir -p "$REPORTS"
ts="$(date +%Y%m%d-%H%M%S)"
out_dir="$REPORTS/$ts"
mkdir -p "$out_dir"

echo "building audio_bench (release, default target dir)..."
(cd "$CORE" && cargo build --release --example audio_bench)

# Forward args to the example; --keep-wav is a flag here and maps to a
# directory inside the report folder. Sets the global FORWARDED array.
FORWARDED=()
forward() {
  FORWARDED=()
  for a in "$@"; do
    if [ "$a" = "--keep-wav" ]; then
      FORWARDED+=("--keep-wav" "$out_dir/wav")
    else
      FORWARDED+=("$a")
    fi
  done
}

case "$cmd" in
  bench)
    out="$out_dir/bench.json"
    forward "$@"
    args=(${FORWARDED[@]+"${FORWARDED[@]}"})
    args+=("--out" "$out")
    ;;
  files)
    if [ $# -lt 2 ]; then
      echo "usage: scripts/audio-bench.sh files <report-name> <input> [input...] [--seconds N] [--keep-wav]" >&2
      exit 2
    fi
    name="$1"; shift
    out="$out_dir/$name.json"
    forward "$@"
    args=("$out" ${FORWARDED[@]+"${FORWARDED[@]}"})
    ;;
  soak)
    out="$out_dir/soak.json"
    args=("$out" "$@")
    ;;
  compare)
    if [ $# -lt 2 ]; then
      echo "usage: scripts/audio-bench.sh compare <a.wav> <b.wav> [--seconds N]" >&2
      exit 2
    fi
    out="$out_dir/compare.json"
    a_wav="$1"; b_wav="$2"; shift 2
    forward "$@"
    args=("$a_wav" "$b_wav" "$out" ${FORWARDED[@]+"${FORWARDED[@]}"})
    ;;
esac

echo "running: audio_bench $cmd ${args[*]}"
"$BIN" "$cmd" "${args[@]}" 2>&1 | tee "$out_dir/summary.txt"
echo
echo "report: $out"
echo "summary: $out_dir/summary.txt"
