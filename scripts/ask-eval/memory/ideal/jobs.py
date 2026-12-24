#!/usr/bin/env python3
"""jobs.py RUNS PROJECT OUT [MODEL]

same            the 12 questions of ../../questions.json, with a memory that holds the right answer to each
follow-with     the 6 of followups.json, with the same memory
follow-without  the same 6 with none
In turn, so that a slow spell of the service meets all of them."""
import json, pathlib, sys
runs, project, out = (pathlib.Path(a).resolve() for a in sys.argv[1:4]); model = sys.argv[4] if len(sys.argv) > 4 else "gpt-6.2-sol"
here = pathlib.Path(__file__).resolve().parent
same = json.loads((here.parent.parent / "questions.json").read_text()); follow = json.loads((here / "followups.json").read_text())
def job(stage, q, memory):
    output = runs / stage / q["id"]
    return dict(project=str(project), model=model, output=str(output), question=q["question"]) | (dict(memory=str(output / "memory")) if memory else {})
jobs = []
for i, q in enumerate(follow):
    jobs += [job("follow-with", q, True), job("same", same[2 * i], True), job("follow-without", q, False), job("same", same[2 * i + 1], True)]
assert len(jobs) == 24
out.write_text(json.dumps(jobs, indent=1, ensure_ascii=False)); print(len(jobs), "jobs")
