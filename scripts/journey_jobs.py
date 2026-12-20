"""Build balanced, reproducible generation jobs without disclosing labels."""
import argparse
import json
from itertools import permutations
from pathlib import Path
import random
from journey_score import ROOT, load_gold

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--projects", required=True, type=Path)
parser.add_argument("--gold", type=Path, default=ROOT / "goldset/journey")
parser.add_argument("--runs", required=True, type=Path)
parser.add_argument("--out", required=True, type=Path)
parser.add_argument("--arms", choices=["A", "B,C", "A,B,C", "D,E", "A,D,E"], required=True)
parser.add_argument("--repeats", type=int, default=3)
args = parser.parse_args()
tasks = load_gold(args.gold, args.projects)
rng = random.Random(931)
jobs = []
if args.repeats < 1:
    parser.error("repeats must be positive")
if args.arms == "A,D,E":
    # Balance all six launch orders in each repeat, rotating each question
    # so that every arm runs first once over its three repetitions.
    ids = sorted(tasks)
    rng.shuffle(ids)
    orders = list(permutations(args.arms.split(",")))
    initial = {uid: orders[i % len(orders)] for i, uid in enumerate(ids)}
for n in range(1, args.repeats + 1):
    order = sorted(tasks)
    rng.shuffle(order)
    for i, uid in enumerate(order):
        if not uid.isalnum():
            parser.error("unsafe id")
        arms = args.arms.split(",")
        if args.arms == "A,D,E":
            offset = (n - 1) % 3
            arms = initial[uid][offset:] + initial[uid][:offset]
        elif (n+i) % 2:
            arms.reverse()
        for arm in arms:
            job = tasks[uid]
            jobs.append(dict(project=str((args.projects/job["project"]).resolve()),
                             arm=arm, question=job["question"],
                             output=str((args.runs/arm/uid/str(n)).resolve())))
args.out.write_text(json.dumps(jobs, ensure_ascii=False, indent=2)+"\n")
print(f"{len(jobs)} jobs")
