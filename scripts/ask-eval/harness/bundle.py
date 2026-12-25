#!/usr/bin/env python3
"""bundle.py RUNS: one file of answers per question under shuffled names; apart from them numbers.json and key.json."""
import json, pathlib, random, sys
runs = pathlib.Path(sys.argv[1]); out = runs / "blind"; out.mkdir(exist_ok=True)
got = {(p.parts[-3], p.parts[-2]): json.loads(p.read_text()) for p in runs.glob("*/*/result.json")}
key = json.loads((runs / "key.json").read_text()) if (runs / "key.json").exists() else {}
for question in sorted({i for _, i in got}):
    tools = [t for t, i in got if i == question]
    if sorted(tools) == sorted(key.get(question, {}).values()): continue
    random.shuffle(tools)
    key[question] = dict(zip("ABCD", tools))
    (out / f"{question}.md").write_text("".join(
        f"## {name}\n\n{got[tool, question]['answer'] or '(no answer)'}\n\n" for name, tool in key[question].items()))
(runs / "key.json").write_text(json.dumps(key, indent=1))
rows = [dict(tool=t, id=i, status=r["status"], input=r["input"], cached=r["cached"], output=r["output"], rounds=len(r["rounds"]),
             calls=len(r["steps"]), seconds=round(r["seconds"]), words=len(r["answer"].split())) for (t, i), r in sorted(got.items())]
(runs / "numbers.json").write_text("\n".join(json.dumps(r) for r in rows))
for p in sorted(out.glob("*.md")): print(p.name, len(p.read_text()), "characters")
