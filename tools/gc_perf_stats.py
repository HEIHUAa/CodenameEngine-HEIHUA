#!/usr/bin/env python3
"""Analyze gc_perf.log (hx/gc/Immix.cpp GCPerfLog output).

Usage:
    python tools/gc_perf_stats.py [path/to/gc_perf.log]

Default input: export/release/windows/bin/gc_perf.log

Answers, per run:
  - how often GC fires and how big each pause is (percentiles)
  - how much of the live heap is large blobs (bytes/bitmaps) vs small objects
  - when the live set jumps (the sections worth hunting in the engine code)

Old log lines without t=/largeBytes= still parse; the affected columns
become "n/a".
"""
import re, sys, os, statistics

def pct(vals, p):
    vals = sorted(vals)
    if not vals:
        return 0.0
    k = min(len(vals) - 1, max(0, int(round((len(vals) - 1) * p))))
    return vals[k]

def col(name, vals, unit="ms"):
    if not vals:
        print(f"  {name:<22} n/a")
        return
    print(f"  {name:<22} n={len(vals):<4} avg={statistics.mean(vals):7.2f} "
          f"p50={pct(vals,0.5):7.2f} p90={pct(vals,0.9):7.2f} max={max(vals):7.2f} {unit}")

def main():
    path = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
        "export", "release", "windows", "bin", "gc_perf.log")
    if not os.path.exists(path):
        sys.exit(f"not found: {path}")

    marks, collects = [], []
    for line in open(path, encoding="utf-8", errors="replace"):
        d = dict(re.findall(r"(\w+)=([\d.]+)", line))
        if "marksplit" in line:
            marks.append(d)
        elif "collect" in line and "total" in d:
            collects.append(d)

    if not collects:
        sys.exit("no collect lines found")

    # GC frequency from absolute timestamps (t= seconds)
    ts = [float(c["t"]) for c in collects if "t" in c]
    if len(ts) > 1:
        gaps = [(b - a) * 1000 for a, b in zip(ts, ts[1:])]
        col("collect interval", gaps)
    else:
        print("  collect interval       n/a (old format, no t= field)")

    print()
    col("pause total", [float(c["total"]) for c in collects])
    col("  mark", [float(c["mark"]) for c in collects])
    col("  reclaim", [float(c["reclaim"]) for c in collects])
    col("  weakfin spikes", [float(m.get("weakfin", 0)) for m in marks])
    if marks:
        col("  drain (graph walk)", [float(m["drain"]) for m in marks])

    used = [int(c["used"]) for c in collects]
    large = [int(c["largeBytes"]) for c in collects if "largeBytes" in c]
    blocks = [int(c["blocks"]) for c in collects]

    print()
    print(f"  used heap   : first {used[0]/1e6:7.1f} MB  last {used[-1]/1e6:7.1f} MB  peak {max(used)/1e6:7.1f} MB")
    if blocks:
        print(f"  small blocks: first {blocks[0]:7d}     last {blocks[-1]:7d}     peak {max(blocks):7d}")
    if large:
        lfirst, llast, lmax = large[0]/1e6, large[-1]/1e6, max(large)/1e6
        print(f"  large blobs : first {lfirst:7.1f} MB  last {llast:7.1f} MB  peak {lmax:7.1f} MB")
        share = 100.0 * max(large) / max(used)
        print(f"  -> large share of peak used: {share:.0f}%")
        if share > 50:
            print("     (mostly bytes/bitmaps: hunt caches & buffer lifetimes, not object graphs)")
        else:
            print("     (mostly small objects: drain cost tracks these; diet the live graph)")

    # biggest live-set jumps, using timestamp when available
    print()
    print("  largest used-heap jumps between consecutive collects:")
    seq = [(float(c["t"]) if "t" in c else i, int(c["used"]), i) for i, c in enumerate(collects)]
    jumps = sorted(
        ((u2 - u1, t1, i1, i2) for (t1, u1, i1), (_, u2, i2) in zip(seq, seq[1:])),
        reverse=True)[:5]
    for jump, t, i1, i2 in jumps:
        stamp = f"t={t:9.2f}s" if not isinstance(t, int) else f"collect #{i1}"
        print(f"    +{jump/1e6:7.1f} MB  @ {stamp}  (collect #{i1} -> #{i2})")

    print()
    print("  10 worst pauses:")
    worst = sorted(collects, key=lambda c: -float(c["total"]))[:10]
    for c in worst:
        t = c.get("t")
        stamp = f"t={float(t):9.2f}s" if t else ""
        print(f"    {float(c['total']):6.2f} ms  {stamp}  used={int(c['used'])/1e6:.0f}MB")

if __name__ == "__main__":
    main()
