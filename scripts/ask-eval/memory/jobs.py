#!/usr/bin/env python3
"""jobs.py RUNS PROJECT STAGE OUT pilot|rest [MODEL]

seed     related questions at an older commit, sharing one memory
with     the 12 questions of ../questions.json at the newer commit, each with its own copy of that memory
without  the same 12 with none"""
import json, pathlib, shutil, sys
runs, project, stage, out, phase = sys.argv[1:6]; model = sys.argv[6] if len(sys.argv) > 6 else "gpt-6.2-sol"
here = pathlib.Path(__file__).resolve().parent; runs = pathlib.Path(runs).resolve(); project = pathlib.Path(project).resolve()
seeds = json.loads((here / "seeds.json").read_text()); jobs = []
for q in json.loads((here.parent / "questions.json").read_text()):
    if phase == "pilot" and not q.get("pilot"): continue
    output = runs / stage / q["id"]; job = dict(project=str(project), model=model, output=str(output), question=q["question"])
    if stage == "seed": job |= dict(question=seeds[q["id"]], memory=str(runs / "memory"))
    elif stage == "with":
        # What the seeds left, not what another question here added.
        if not (output / "memory").exists(): shutil.copytree(runs / "memory", output / "memory")
        job["memory"] = str(output / "memory")
    else: assert stage == "without"
    jobs.append(job)
pathlib.Path(out).write_text(json.dumps(jobs, indent=1, ensure_ascii=False)); print(stage, len(jobs), "jobs")
