#!/usr/bin/env python3
"""Are the questions the model offers after an answer worth asking?

  jobs.py ask PROJECT RUNS OUT           10 of the 12 questions about cairn; PROJECT is a clone at cc3afea
  jobs.py follow PROJECT RUNS OUT PICKS  the offers the reader would ask: [{"id": …, "question": …, "place": …}]
  jobs.py bundle RUNS                    RUNS/answers/*.md and RUNS/numbers.json
"""
import json, pathlib, sys
MODEL = "gpt-6.2-sol"
# Left out: the two lists that took longest to ask, both "sum up the whole project" questions, of which there were five.
LEFT_OUT = ("longest", "unused")

def write(out, jobs):
    pathlib.Path(out).write_text(json.dumps(jobs, indent=1, ensure_ascii=False)); print(len(jobs), "jobs")

if __name__ == "__main__":
    do, *a = sys.argv[1:]
    if do == "ask":
        project, runs, out = a
        questions = json.loads((pathlib.Path(__file__).parent.parent / "questions.json").read_text())
        write(out, [dict(project=str(pathlib.Path(project).resolve()), question=q["question"], model=MODEL,
                         output=str(pathlib.Path(runs).resolve() / "ask" / q["id"]))
                    for q in questions if q["id"] not in LEFT_OUT])
    elif do == "follow":
        project, runs, out, picks = a
        write(out, [dict(project=str(pathlib.Path(project).resolve()), question=f"{p['place']}\n{p['question']}", model=MODEL,
                         output=str(pathlib.Path(runs).resolve() / "follow" / p["id"]))
                    for p in json.loads(pathlib.Path(picks).read_text())])
    elif do == "bundle":
        runs = pathlib.Path(a[0]); (runs / "answers").mkdir(exist_ok=True); rows = []
        for p in sorted(runs.glob("*/*/result.json")):
            r = json.loads(p.read_text()); name = f"{p.parts[-3]}-{p.parts[-2]}"
            (runs / "answers" / f"{name}.md").write_text(f"# {r['question']}\n\n{r['answer'] or '(no answer)'}\n")
            rows.append(dict(id=name, status=r["status"], error=r["error"], input=r["input"], cached=r["cached"], output=r["output"],
                             rounds=len(r["rounds"]), calls=len(r["steps"]), seconds=round(r["seconds"])))
        (runs / "numbers.json").write_text("\n".join(json.dumps(r) for r in rows)); print(len(rows), "answers")
    else: sys.exit(__doc__)
