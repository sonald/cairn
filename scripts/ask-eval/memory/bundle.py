#!/usr/bin/env python3
"""bundle.py RUNS: for the stages with and without, the answers per question under shuffled names, and apart from them numbers.json and key.json."""
import json, pathlib, random, sys
here = pathlib.Path(__file__).parent; runs = pathlib.Path(sys.argv[1])
got = {(p.parts[-3], p.parts[-2]): json.loads(p.read_text()) for p in runs.glob("with*/*/result.json")}
names = [f"A{i:02}" for i in range(1, len(got) + 1)]; random.shuffle(names)
key = dict(zip(names, (list(k) for k in sorted(got))))
(runs / "key.json").write_text(json.dumps(key))
text = ""
for q in json.loads((here.parent / "questions.json").read_text()):
    text += f"# {q['id']}\n\n"
    for name in sorted(n for n, k in key.items() if k[1] == q["id"]):
        r = got[tuple(key[name])]
        text += f"## {name}\n\n{r['answer'] or '(' + r['status'] + ' ' + r['error'] + ')'}\n\n"
(runs / "answers.md").write_text(text)
rows = [dict(version=v, id=i, status=r["status"], input=r["input"], cached=r["cached"], output=r["output"], rounds=len(r["rounds"]),
             seconds=round(r["seconds"]), steps=" ".join(s["kind"] for s in r["steps"])) for (v, i), r in sorted(got.items())]
(runs / "numbers.json").write_text("\n".join(json.dumps(r) for r in rows))
print((runs / "numbers.json").read_text()); print("answers.md", len(text), "characters")
