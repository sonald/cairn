#!/usr/bin/env python3
"""searches.py RUNS...: what Cairn's kept runs searched for, and what the listing left out.

One line per search the model called directly: run, question, step, query, path, matches, files, files not listed.
A search inside a script is only counted; its result went to the script, not to the model.
With --find TEXT, also whether TEXT is in the arguments or the result of each call, in order.
"""
import json, pathlib, re, sys

def lines(path):
    for line in path.read_text(errors="replace").splitlines():
        try: yield json.loads(line)
        except ValueError: pass

args = sys.argv[1:]
find = args.pop(args.index("--find") + 1) if "--find" in args else None
args = [a for a in args if a != "--find"]
total = dict(runs=0, direct=0, no_path=0, too_many=0, files_hidden=0, hidden_no_path=0, scripts=0, in_scripts=0)
for runs in args:
    for log in sorted(pathlib.Path(runs).glob("*/*/tool-results.jsonl")):
        results = {r["call_id"]: r["content"] for e in lines(log) for r in e.get("results", [])}
        calls = [c for p in sorted(log.parent.glob("events-*.jsonl")) for e in lines(p)
                 if e.get("type") == "tool_calls" for c in e["calls"]]
        if not calls: continue
        total["runs"] += 1
        name = f"{pathlib.Path(runs).name}/{log.parent.parent.name}/{log.parent.name}"
        for step, call in enumerate(calls, 1):
            a, text = call["arguments"] or {}, results.get(call["call_id"], "")
            if find:
                asked, seen = find in json.dumps(a, ensure_ascii=False), text.count(find)
                if asked or seen or step <= 3:
                    print(f"{name} {step}/{len(calls)} {call['name']} {json.dumps(a, ensure_ascii=False)[:160]} asked={asked} seen={seen}")
            code = next((v for v in a.values() if isinstance(v, str) and "search(" in v), None)
            if call["name"] != "search":
                if code:
                    total["scripts"] += 1
                    total["in_scripts"] += code.count("search(")
                continue
            total["direct"] += 1
            path = a.get("path") or ""
            total["no_path"] += not path
            head = re.match(r"([\d,]+) matches in ([\d,]+) files", text)
            if not head or "too many to list" not in text.split("\n", 1)[0]: continue
            total["too_many"] += 1
            more = re.search(r"… (\d+) more files", text)
            hidden = int(more[1]) if more else 0
            total["files_hidden"] += hidden > 0
            total["hidden_no_path"] += hidden > 0 and not path
            print(f"{name} {step}/{len(calls)} {a.get('query')!r} path={path or '-'} matches={head[1]} files={head[2]} hidden={hidden}")
print(json.dumps(total))
