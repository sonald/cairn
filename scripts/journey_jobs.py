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
parser.add_argument("--arms", choices=["A", "B,C", "A,B,C", "D,E", "A,D,E", "A,D,F,G", "D,F,H", "D,H,I"], required=True)
parser.add_argument("--repeats", type=int, default=3)
args = parser.parse_args()
tasks = load_gold(args.gold, args.projects)
rng = random.Random(931)
jobs = []
if args.repeats < 1:
    parser.error("repeats must be positive")
if args.arms in ("A,D,E", "A,D,F,G", "D,F,H", "D,H,I"):
    # Rotate each question to give each arm three distinct launch positions.
    ids = sorted(tasks)
    rng.shuffle(ids)
    orders = list(permutations(args.arms.split(",")))
    if args.arms == "D,H,I":
        # Each three launch orders give every arm each position once,
        # including for small suites with an incomplete block of six.
        orders = list(map(tuple, ("DHI", "HID", "IDH", "DIH", "IHD", "HDI")))
    if args.arms == "A,D,F,G":
        # 24 permutations + one representative of each cyclic class. In
        # each 30-question round every position sees each arm 7 or 8 times.
        orders.extend(map(tuple, ("ADFG", "ADGF", "DGAF", "FGDA", "FAGD", "GFDA")))
    initial = {uid: orders[i % len(orders)] for i, uid in enumerate(ids)}
for n in range(1, args.repeats + 1):
    order = sorted(tasks)
    rng.shuffle(order)
    for i, uid in enumerate(order):
        if not uid.isalnum():
            parser.error("unsafe id")
        arms = args.arms.split(",")
        if args.arms in ("A,D,E", "A,D,F,G", "D,F,H", "D,H,I"):
            offset = (n - 1) % len(arms)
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
