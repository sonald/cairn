#!/usr/bin/env python3
"""bundle.py RUNS: answers.md with all answers under shuffled names; key.json and numbers.txt apart from it."""
import json, pathlib, random, sys
runs = pathlib.Path(sys.argv[1])
got = {(p.parts[-3], p.parts[-2]): json.loads(p.read_text()) for p in runs.glob("*/*/result.json")}
names = [f"B{i:02}" for i in range(1, len(got) + 1)]; random.shuffle(names)
key = dict(zip(names, (list(k) for k in sorted(got))))
(runs / "key.json").write_text(json.dumps(key))
text = ""
for name in sorted(names, key=lambda n: (key[n][1], n)):
    r = got[tuple(key[name])]; text += f"## {key[name][1]} {name}\n\n{r['answer'] or '(' + r['status'] + ' ' + r['error'] + ')'}\n\n"
(runs / "answers.md").write_text(text)
rows = []
for (stage, i), r in sorted(got.items()):
    steps = "; ".join(f"{s['kind']} {s['subject'][:60]!r} {s['count']}" for s in r["steps"])
    rows.append(f"{stage}\t{i}\t{r['status']}\tinput {r['input']}\tcached {r['cached']}\toutput {r['output']}\t{r['seconds']:.0f} s\tper round {[x['input'] for x in r['rounds']]}\t{steps}")
for stage in sorted({k[0] for k in got}):
    rs = [r for k, r in got.items() if k[0] == stage]
    rows.append(f"sum {stage}: {len(rs)} asked, input {sum(r['input'] for r in rs)}, seconds {sum(r['seconds'] for r in rs):.0f}")
(runs / "numbers.txt").write_text("\n".join(rows)); print("answers.md", len(text), "characters; numbers.txt and key.json are for after the grading")
