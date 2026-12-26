#!/usr/bin/env python3
"""found.py RUNS: for the runs of `jobs.py hint`, whether each one found packages/tree-select, and at what cost.

found: the answer cites packages/tree-select/src/index.ts. The other package, state-utils, only looks right.
read5: one of the first five calls read that file. first: the step of the first call whose result names the package.
"""
import json, pathlib, sys
TARGET = "packages/tree-select/src/index.ts"

def lines(path): return [json.loads(l) for l in path.read_text(errors="replace").splitlines() if l.startswith("{") and l.endswith("}")]

sums = {}
for path in sorted(pathlib.Path(sys.argv[1]).glob("*-*/7ba999/result.json")):
    run, r = path.parts[-3], json.loads(path.read_text())
    log = max(path.parent.glob("events-*.jsonl"))
    calls = [c for e in lines(log) if e.get("type") == "tool_calls" for c in e["calls"]]
    results = {x["call_id"]: x["content"] for e in lines(path.parent / "tool-results.jsonl") for x in e.get("results", [])}
    reads = [i for i, c in enumerate(calls, 1) if TARGET in json.dumps(c["arguments"]) and c["name"] != "search"]
    first = next((i for i, c in enumerate(calls, 1) if "tree-select" in results.get(c["call_id"], "")), None)
    row = dict(found=TARGET in r["answer"], read5=bool(reads) and reads[0] <= 5, first=first, calls=len(calls), rounds=len(r["rounds"]),
               input=r["input"], output=r["output"], seconds=round(r["seconds"]), status=r["status"],
               cites=[r["answer"].count("tree-select/"), r["answer"].count("state-utils/")])
    print(run, json.dumps(row))
    print("   ", " | ".join(f"{c['name']} {c['arguments'].get('query') or c['arguments'].get('path') or '...'} @{c['arguments'].get('path') or '-'}"[:90]
                         for c in calls[:6]))
    s = sums.setdefault(run.split("-")[0], dict(runs=0, found=0, read5=0, input=0, seconds=0))
    s["runs"] += 1
    for k in ("found", "read5", "input", "seconds"): s[k] += row[k]
for arm, s in sums.items(): print(arm, json.dumps(s))
