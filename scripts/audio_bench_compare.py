#!/usr/bin/env python3
"""Diff two audio_bench result JSONs with pass/fail thresholds.

usage: audio_bench_compare.py <old.json> <new.json>

For bench/files reports, runs are matched by (name, mode) and every metric is
compared against its threshold. For compare-mode reports (two recording
captures), the A/B/B-matched metrics and the per-octave-band difference are
compared. Exits 0 when everything passes, 1 on any failure, 2 on usage or
parse errors — so it can gate a branch against a recorded baseline:

    scripts/audio-bench.sh bench --seconds 60           # on main
    scripts/audio-bench.sh bench --seconds 60           # on the branch
    scripts/audio-bench.sh diff build/reports/audio-bench/<old>/bench.json \
                                    build/reports/audio-bench/<new>/bench.json
"""

import json
import sys

# metric -> (abs-delta threshold, "lower-is-better" flag)
# Lower-is-better metrics fail when the new value exceeds the old one at all
# (clipping and inter-sample overs must never increase); rtf_cpu gets a 10%
# regression tolerance plus a small absolute slack.
THRESHOLDS = {
    "integrated_lufs": (0.5, False),
    "short_term_max_lufs": (1.0, False),
    "true_peak_dbtp": (0.3, False),
    "plr_db": (0.5, False),
    "crest_db": (1.0, False),
    "lra_lu": (1.0, False),
    "dc_offset": (0.001, False),
    "clipped_samples": (0, True),
    "intersample_overs": (0, True),
}
RTF_CPU_TOLERANCE = 0.10
RTF_CPU_SLACK = 0.005
BAND_DEVIATION_THRESHOLD_DB = 1.0


def load(path):
    with open(path) as f:
        return json.load(f)


def check_metric(results, label, metric, old, new):
    if old is None or new is None:
        return
    threshold, lower_is_better = THRESHOLDS[metric]
    delta = new - old
    if lower_is_better:
        ok = new <= old + threshold
        limit = f"<= {old + threshold:g}"
    else:
        ok = abs(delta) <= threshold
        limit = f"+/-{threshold:g}"
    results.append((label, metric, old, new, delta, limit, ok))


def check_run(results, name, mode, old_run, new_run):
    label = f"{name}/{mode}"
    old_m = old_run.get("output") or {}
    new_m = new_run.get("output") or {}
    for metric in THRESHOLDS:
        check_metric(results, label, metric, old_m.get(metric), new_m.get(metric))
    old_cpu = old_run.get("rtf_cpu")
    new_cpu = new_run.get("rtf_cpu")
    if old_cpu is not None and new_cpu is not None:
        limit = old_cpu * (1 + RTF_CPU_TOLERANCE) + RTF_CPU_SLACK
        ok = new_cpu <= limit
        results.append((label, "rtf_cpu", old_cpu, new_cpu, new_cpu - old_cpu,
                        f"<= {limit:.4f}", ok))
    old_dev = old_run.get("octave_band_deviation_db")
    new_dev = new_run.get("octave_band_deviation_db")
    if old_dev and new_dev:
        for i, (a, b) in enumerate(zip(old_dev, new_dev)):
            if a is None or b is None:
                continue
            delta = b - a
            ok = abs(delta) <= BAND_DEVIATION_THRESHOLD_DB
            results.append((label, f"band[{i}]_deviation_db", a, b, delta,
                            f"+/-{BAND_DEVIATION_THRESHOLD_DB:g}", ok))


def diff_runs_reports(old, new, results):
    old_runs = {(r["name"], r["mode"]): r for r in old.get("runs", [])}
    new_runs = {(r["name"], r["mode"]): r for r in new.get("runs", [])}
    for key in sorted(old_runs):
        if key not in new_runs:
            results.append((f"{key[0]}/{key[1]}", "presence", "present", "MISSING",
                            None, "must exist", False))
            continue
        check_run(results, key[0], key[1], old_runs[key], new_runs[key])
    for key in sorted(new_runs):
        if key not in old_runs:
            results.append((f"{key[0]}/{key[1]}", "presence", "MISSING", "present",
                            None, "must exist", False))


def diff_compare_reports(old, new, results):
    for side in ("a", "b", "b_matched"):
        old_m = (old.get(side) or {}).get("metrics") or {}
        new_m = (new.get(side) or {}).get("metrics") or {}
        for metric in THRESHOLDS:
            check_metric(results, side, metric, old_m.get(metric), new_m.get(metric))
    old_bands = old.get("band_difference_db") or []
    new_bands = new.get("band_difference_db") or []
    for i, (a, b) in enumerate(zip(old_bands, new_bands)):
        if a is None or b is None:
            continue
        delta = b - a
        ok = abs(delta) <= BAND_DEVIATION_THRESHOLD_DB
        results.append(("compare", f"band_difference[{i}]_db", a, b, delta,
                        f"+/-{BAND_DEVIATION_THRESHOLD_DB:g}", ok))


def main():
    if len(sys.argv) != 3:
        print(__doc__)
        return 2
    old = load(sys.argv[1])
    new = load(sys.argv[2])
    results = []
    if "runs" in old and "runs" in new:
        diff_runs_reports(old, new, results)
    elif "a" in old and "a" in new:
        diff_compare_reports(old, new, results)
    else:
        print("unrecognized report shape (expected runs[] or compare a/b)")
        return 2

    width = max((len(r[0]) + len(r[1]) + 1 for r in results), default=10)
    print(f"{'run/metric':<{width}} {'old':>12} {'new':>12} {'delta':>10} {'limit':>12}  result")
    failures = 0
    for label, metric, old_v, new_v, delta, limit, ok in results:
        failures += 0 if ok else 1
        def fmt(v):
            return f"{v:12.4f}" if isinstance(v, float) else f"{str(v):>12}"
        d = f"{delta:+10.4f}" if isinstance(delta, float) else f"{str(delta):>10}"
        print(f"{label + '/' + metric:<{width}} {fmt(old_v)} {fmt(new_v)} {d} {limit:>12}  "
              f"{'PASS' if ok else 'FAIL'}")
    total = len(results)
    print(f"\n{total - failures}/{total} checks passed")
    if failures:
        print(f"{failures} FAILURES")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
