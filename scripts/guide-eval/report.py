#!/usr/bin/env python3
"""report.py <runs>: old against new, per model. Every planned run counts; failures are failures."""
import collections, json, pathlib, sys
from statistics import median
runs = pathlib.Path(sys.argv[1]); got = collections.defaultdict(dict)
for path in runs.glob("*/*/*/r*/result.json"):
    version, model, name, rep = path.relative_to(runs).parts[:4]
    got[model][version, name, rep] = json.loads(path.read_text())
def row(rs):
    ok = [r for r in rs if r["status"] == "ok"]
    m = lambda f, xs=rs: round(median(map(f, xs))) if xs else "-"
    first = sum(r["status"] == "ok" and r["drafts"] == 1 for r in rs)
    return (f"{len(ok)}/{len(rs)} | {first}/{len(rs)} | {m(lambda r: r['input'])} | {m(lambda r: r['input'] - r['cached'])} | "
            f"{m(lambda r: r['output'])} | {m(lambda r: len(r['rounds']))} | {m(lambda r: len(r['steps']))} | {m(lambda r: r['seconds'])}")
print("model | version | handed in | first draft passed | input | input not cached | output | rounds | lookups | seconds (medians)")
for model, all in sorted(got.items()):
    for v in ("old", "new"):
        rs = [r for k, r in all.items() if k[0] == v]
        if rs: print(f"{model} | {v} | {row(rs)}")
    pairs = [(r, all["new", *k[1:]]) for k, r in all.items() if k[0] == "old" and ("new", *k[1:]) in all]
    if pairs:
        for f in ("input", "output", "seconds"):
            ratios = [b[f] / a[f] for a, b in pairs if a[f]]
            if ratios: print(f"  {f}: new/old per pair, median {median(ratios):.2f}, range {min(ratios):.2f}-{max(ratios):.2f}, {len(ratios)} pairs")
    print("  per file (input old -> new, rounds old -> new)")
    for name in sorted({k[1] for k in all}):
        side = lambda v, f: [f(r) for k, r in sorted(all.items()) if k[0] == v and k[1] == name]
        print(f"    {name}: {side('old', lambda r: r['input'])} -> {side('new', lambda r: r['input'])}, "
              f"{side('old', lambda r: len(r['rounds']))} -> {side('new', lambda r: len(r['rounds']))}")
    for k, r in sorted(all.items()):
        if r["status"] != "ok": print("  FAILED", *k, r["status"], r["error"])
        if any((x["input"] or 0) == 0 for x in r["rounds"]): print("  no usage reported in", *k)
rs = [r for a in got.values() for r in a.values()]
print("total input", sum(r["input"] for r in rs), "output", sum(r["output"] for r in rs), "runs", len(rs))
