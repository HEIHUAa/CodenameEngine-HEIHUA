# Parse gc_census.log (with the ownership-attribution sections emitted by the
# patched hxcpp census) and print:
#   1. a per-dump summary (heap / caches / class table)
#   2. per-dump first-touch owners for the heaviest classes
#   3. growth attribution between the first and last dump: which owners gained
#      the most instances of each fast-growing class
#
# Usage:  python tools/census_owners.py [path/to/gc_census.log]
import re, sys, math

path = sys.argv[1] if len(sys.argv) > 1 else 'export/gc/windows/bin/gc_census.log'

ROOT = '(root)'

def parse(path):
    dumps = []
    cur = None
    cls_table = None   # rows of (cls, count, bytes) for current dump
    own = None         # ownership state for current dump
    for line in open(path, encoding='utf-8', errors='replace'):
        m = re.match(r'=== census time=(\S+) (\S+) tag=(\S+)', line)
        if m:
            cur = {'time': m.group(1), 'tag': m.group(3),
                   'bitmaps': [], 'classes': [], 'owners': {}}
            dumps.append(cur)
            cls_table = None
            own = None
            continue
        if cur is None:
            continue
        mm = re.match(r'heap used=(\d+) large=(\d+) reserved=(\d+)', line)
        if mm:
            cur['used'] = int(mm.group(1)); cur['large'] = int(mm.group(2))
            cur['reserved'] = int(mm.group(3)); continue
        mm = re.match(r'procmem workingSet=(\d+)MB wsPeak=(\d+)MB commit=(\d+)MB', line)
        if mm:
            cur['ws'] = int(mm.group(1)); cur['wsPeak'] = int(mm.group(2))
            cur['commit'] = int(mm.group(3)); continue
        mm = re.match(r'bitmapcache\[_cache\] graphics=(\d+) uniqueBitmaps=(\d+) pixelBytes=(\d+)MB', line)
        if mm:
            cur['bmpN'] = int(mm.group(1)); cur['bmpMB'] = int(mm.group(3)); continue
        mm = re.match(r'  bitmap "([^"]+)" ~(\d+)', line)
        if mm:
            cur['bitmaps'].append((mm.group(1), int(mm.group(2)))); continue
        mm = re.match(r'census classes=(\d+) objects=(\d+) approxBytes=(\d+).*overflow=(\d+)', line)
        if mm:
            cur['classesN'] = int(mm.group(1)); cur['objs'] = int(mm.group(2))
            cur['objBytes'] = int(mm.group(3)); cur['censusOverflow'] = int(mm.group(4))
            cls_table = cur['classes']; continue
        if cls_table is not None:
            mm = re.match(r'  (\S+)\s+objects=(\d+)\s+bytes=(\d+)', line)
            if mm:
                cls_table.append((mm.group(1), int(mm.group(2)), int(mm.group(3)))); continue
        mm = re.match(r'ownership first-touch owners \(overflow=(\d+)\)', line)
        if mm:
            own = {'overflow': int(mm.group(1))}; cur['owners'] = own
            cur['pairOverflow'] = own['overflow']; own['targets'] = {}; continue
        if own is not None:
            mm = re.match(r'  owners\[(.+?)\] objects=(\d+) bytes=(\d+)', line)
            if mm:
                tgt = {'cls': mm.group(1), 'objects': int(mm.group(2)),
                       'bytes': int(mm.group(3)), 'rows': [], 'owners': []}
                own['targets'][mm.group(1)] = tgt
                own['current'] = tgt
                continue
            mm = re.match(r'    size-rows: 1=(\d+) 2=(\d+) 3=(\d+) 4=(\d+) 5=(\d+) 6=(\d+) 7=(\d+) 8\+=(\d+)', line)
            if mm and own.get('current'):
                own['current']['rows'] = [int(x) for x in mm.groups()]; continue
            mm = re.match(r'    <- (.+?)\s+n=(\d+)', line)
            if mm and own.get('current'):
                own['current']['owners'].append((mm.group(1).strip(), int(mm.group(2)))); continue
    for d in dumps:
        d['clsmap'] = {c: (n, b) for c, n, b in d['classes']}
    return dumps

def fmt_mb(x): return f"{x/1048576:7.1f}MB"

dumps = parse(path)
if not dumps:
    print("no census sections found in", path); sys.exit(1)

print(f"{len(dumps)} census dumps in {path}\n")
print(f"{'#':>2} {'tag':32} {'usedMB':>7} {'objMB':>7} {'objects':>9} {'wsMB':>6} {'bmpMB':>6}")
for i, d in enumerate(dumps):
    print(f"{i:>2} {d['tag'][:32]:32} {d.get('used',0)/1048576:7.1f} {d.get('objBytes',0)/1048576:7.1f} "
          f"{d.get('objs',0):9} {d.get('ws',0)/1048576:6.0f} {d.get('bmpMB',0):6}")

def show_owners(d, idx):
    own = d.get('owners') or {}
    tgts = own.get('targets', {})
    if not tgts:
        print(f"  (dump {idx}: no ownership section - old runtime build)"); return
    print(f"\n--- dump {idx} [{d['tag']}] first-touch owners ---")
    for cls, t in list(tgts.items())[:12]:
        rows = t.get('rows') or []
        small = sum(rows[:4])   # 1-4 rows = 128-512B objects
        total = sum(rows) or 1
        owners = '  '.join(f"{n}={c}" for n, c in t['owners'][:6])
        print(f"\n  {cls}  n={t['objects']} bytes={fmt_mb(t['bytes'])}  (small-objs<=512B: {small*100//total}%)")
        print(f"    <- {owners}")

first, last = dumps[0], dumps[-1]
print("\n=== growth attribution: first dump -> last dump ===")
print(f"{'class':44} {'count0':>8} {'count1':>8} {'delta':>8} {'bytes0':>10} {'bytes1':>10} {'dMB':>7}")
rows = []
for c, n, b in last['classes']:
    n0, b0 = first['clsmap'].get(c, (0, 0))
    rows.append((c, n0, n, n - n0, b0, b, (b - b0) / 1048576.0))
for c, n0, n1, dn, b0, b1, dmb in sorted(rows, key=lambda r: -abs(r[3])):
    if dn == 0 and abs(dmb) < 0.1: continue
    print(f"{c:44} {n0:8} {n1:8} {dn:+8} {b0:10} {b1:10} {dmb:+7.1f}")

# owner-side deltas for the classes that grew the most
own_f = (first.get('owners') or {}).get('targets', {})
own_l = (last.get('owners') or {}).get('targets', {})
grown = [r for r in rows if r[3] > 500][:8]
print("\n=== who added the growth (owner deltas per class) ===")
for c, n0, n1, dn, b0, b1, dmb in grown:
    print(f"\n  {c}: +{dn}")
    f_map = {n: cnt for n, cnt in (own_f.get(c, {}).get('owners') or [])}
    l_map = {n: cnt for n, cnt in (own_l.get(c, {}).get('owners') or [])}
    all_owners = set(f_map) | set(l_map)
    deltas = [(o, l_map.get(o, 0) - f_map.get(o, 0)) for o in all_owners]
    for o, dd in sorted(deltas, key=lambda x: -x[1])[:6]:
        if dd == 0: continue
        print(f"    {o:44} {dd:+8}")

show_owners(last, len(dumps) - 1)
