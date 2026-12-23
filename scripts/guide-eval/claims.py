#!/usr/bin/env python3
"""A blind check of what the guides say.

  claims.py sample <runs> <out>     writes out/claims.json (no version, model or run in it) and out/key.json
  claims.py score  <out>            needs out/verdicts.json: {"<id>": {"verdict": "right|partly|wrong", "why": "..."}}

Do not open key.json before every verdict is written.
"""
import collections, json, pathlib, random, re, sys
PER_GUIDE, SEED = 3, 931

def claims(draft):
    """Lines that state something and cite code, with the heading and block they are in."""
    heading = block = ""
    for line in draft.split("\n"):
        if line.startswith("## ") or line.startswith("### "): heading, block = line.strip("# "), ""; continue
        if line.startswith("```"): block = "" if block else line.strip("` "); continue
        if block.startswith("ask") or line.startswith("title:") or not re.search(r"`[^`]+`", line): continue
        yield dict(section=heading, block=block, text=line.strip())

if sys.argv[1] == "sample":
    runs, out = map(pathlib.Path, sys.argv[2:4]); out.mkdir(parents=True); rng = random.Random(SEED); picked = []
    for path in sorted(runs.glob("*/*/*/r*/result.json")):
        r = json.loads(path.read_text())
        if r["status"] != "ok": continue
        found = list(claims(r["draft"]))
        for c in rng.sample(found, min(PER_GUIDE, len(found))):
            picked.append((dict(project=pathlib.Path(r["project"]).name, file=r["file"], **c), "/".join(path.relative_to(runs).parts[:4])))
    rng.shuffle(picked); picked.sort(key=lambda p: (p[0]["project"], p[0]["file"]))   # stable: shuffled inside a file
    (out / "claims.json").write_text(json.dumps({f"c{i:03}": c for i, (c, _) in enumerate(picked)}, indent=1, ensure_ascii=False))
    (out / "key.json").write_text(json.dumps({f"c{i:03}": k for i, (_, k) in enumerate(picked)}, indent=1))
    print(len(picked), "claims")
else:
    out = pathlib.Path(sys.argv[2]); read = lambda n: json.loads((out / n).read_text())
    given, verdicts, key = read("claims.json"), read("verdicts.json"), read("key.json")
    assert set(given) == set(verdicts), "every claim needs a verdict"
    tally = collections.defaultdict(collections.Counter)
    for id, v in verdicts.items():
        assert v["verdict"] in ("right", "partly", "wrong"), id
        version, model = key[id].split("/")[:2]; tally[model, version][v["verdict"]] += 1
    for (model, version), c in sorted(tally.items()):
        n = sum(c.values()); print(f"{model} {version}: right {c['right']}/{n} ({c['right']/n:.0%}), partly {c['partly']}, wrong {c['wrong']}")
    for id, v in verdicts.items():
        if v["verdict"] != "right": print(id, key[id], v["verdict"], "|", given[id]["text"], "|", v["why"])
