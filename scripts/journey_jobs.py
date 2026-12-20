"""Build balanced, reproducible generation jobs without disclosing labels."""
import argparse
import json
from pathlib import Path
import random
from journey_score import ROOT, load_gold

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--projects", required=True, type=Path)
parser.add_argument("--gold", type=Path, default=ROOT / "goldset/journey")
parser.add_argument("--runs", required=True, type=Path)
parser.add_argument("--out", required=True, type=Path)
parser.add_argument("--arms", choices=["A", "B,C", "A,B,C"], required=True)
parser.add_argument("--repeats", type=int, default=3)
args = parser.parse_args()
tasks = load_gold(args.gold, args.projects)
rng = random.Random(931)
jobs = []
for n in range(1, args.repeats + 1):
    order = sorted(tasks)
    rng.shuffle(order)
    for i, uid in enumerate(order):
        if not uid.isalnum():
            parser.error("unsafe id")
        arms = args.arms.split(",")
        if (n+i) % 2: arms.reverse()
        for arm in arms:
            job = tasks[uid]
            jobs.append(dict(project=str((args.projects/job["project"]).resolve()),
                             arm=arm, question=job["question"],
                             output=str((args.runs/arm/uid/str(n)).resolve())))
args.out.write_text(json.dumps(jobs, ensure_ascii=False, indent=2)+"\n")
print(f"{len(jobs)} jobs")
