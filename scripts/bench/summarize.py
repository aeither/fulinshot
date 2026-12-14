#!/usr/bin/env python3
"""Median/min/max per metric from a bench log. run1 (first capture in a fresh process) is reported separately."""
import sys, statistics, collections
rows = collections.defaultdict(lambda: collections.defaultdict(list))
for line in open(sys.argv[1]):
    p = line.split()
    if len(p) < 3 or p[1] == "mark": continue
    try: v = float(p[2])
    except ValueError: continue
    rows[p[1]][p[0]].append(v)
print(f"{'metric':46} {'run1(cold)':>10} {'median(2..N)':>12} {'min':>8} {'max':>8} {'n':>3}")
for k, runs in rows.items():
    if k == "bench.done": continue
    if k.startswith("launch."):
        vals = [v for r in runs.values() for v in r]
        print(f"{k:46} {'':>10} {statistics.median(vals):12.1f} {min(vals):8.1f} {max(vals):8.1f} {len(vals):3}")
        continue
    first = runs.get("run1", [None])[0]
    rest = [v for r, vs in runs.items() if r != "run1" for v in vs]
    if not rest: continue
    f = f"{first:10.1f}" if first is not None else " " * 10
    print(f"{k:46} {f} {statistics.median(rest):12.1f} {min(rest):8.1f} {max(rest):8.1f} {len(rest):3}")
