#!/usr/bin/env python3
"""12 questions x 3 versions: base (main before PR 24), direct (PR 24), python (PR 25).

  jobs.py spent RUNS                                    input tokens used so far, interrupted runs included
  jobs.py make  RUNS PROJECT VERSION OUT pilot|rest [--model MODEL]
"""
import argparse, json, pathlib
QUESTIONS = json.loads((pathlib.Path(__file__).parent / "questions.json").read_text())

def spent(runs):
    total = 0
    for log in pathlib.Path(runs).rglob("events-*.jsonl"):
        for line in log.read_text(errors="replace").splitlines():
            try: total += json.loads(line).get("input_tokens") or 0
            except ValueError: pass
    return total

if __name__ == "__main__":
    p = argparse.ArgumentParser(); s = p.add_subparsers(dest="do", required=True)
    a = s.add_parser("spent"); a.add_argument("runs")
    a = s.add_parser("make")
    for name in ("runs", "project", "version", "out"): a.add_argument(name)
    a.add_argument("phase", choices=["pilot", "rest"]); a.add_argument("--model", default="gpt-6.2-sol")
    o = p.parse_args()
    if o.do == "spent":
        print(spent(o.runs))
    else:
        assert o.version in ("base", "direct", "python")
        project, runs = pathlib.Path(o.project).resolve(), pathlib.Path(o.runs).resolve()
        jobs = [dict(project=str(project), question=q["question"], model=o.model, output=str(runs / o.version / q["id"]))
                for q in QUESTIONS if o.phase == "rest" or q.get("pilot")]
        pathlib.Path(o.out).write_text(json.dumps(jobs, indent=1, ensure_ascii=False))
        print(len(jobs), "jobs")
