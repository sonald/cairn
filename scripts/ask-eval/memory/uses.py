#!/usr/bin/env python3
"""uses.py RUNS: who looked in the memory or added to it, and every note the seeds left."""
import json, pathlib, sys
runs = pathlib.Path(sys.argv[1])
for stage in ("seed", "with", "without"):
    rs = {p.parent.name: json.loads(p.read_text()) for p in sorted((runs / stage).glob("*/result.json"))}
    if not rs: continue
    uses = lambda kind: [i for i, r in rs.items() if any(s["kind"] == kind for s in r["steps"])]
    print(f"{stage}: {len(rs)} asked, input {sum(r['input'] for r in rs.values())}, seconds {sum(r['seconds'] for r in rs.values()):.0f}")
    for kind in ("recall", "remember"): print(f"  {kind}: {len(uses(kind))}  {' '.join(uses(kind))}")
    for i, r in rs.items():
        for s in r["steps"]:
            if s["kind"] in ("recall", "remember"): print(f"    {i}: {s['kind']} {s['subject'][:100]!r} {s['count']}")
        if r.get("memory_error"): print("    not kept:", i, r["memory_error"])
for file in sorted((runs / "memory").rglob("*.jsonl")):
    for line in file.read_text().splitlines():
        r = json.loads(line)
        if r["type"] == "note": print("\nnote", r["id"], r["title"], "|", r["text"], "|", [f"{c['path']}:{c['line']}-{c['end_line']}" for c in r["cites"]])
