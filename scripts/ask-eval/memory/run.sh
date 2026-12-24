#!/bin/bash
# run.sh APP PROJECT RUNS pilot|rest [model]
# PROJECT: a clone of cairn, clean; it is switched from 7fce6c2 (the seeds: a limit of 15 rounds, for one)
# to cc3afea, the commit the answers in ../questions.json hold for. Stages never overlap: one sign-in.
# Answers already in RUNS are not asked again: "rest" after "pilot" makes 36 in all. The three of the
# pilot are asked with the memory of the pilot's three seeds only.
set -euo pipefail
app="$1"; project="$2"; runs="$3"; phase="$4"; model="${5:-gpt-6.2-sol}"
here="$(cd "$(dirname "$0")" && pwd)"; limit="${LIMIT:-5000000}"; width=3
[[ -z "$(git -C "$project" status --porcelain)" ]]
mkdir -p "$runs"
for stage in seed with without; do
    if [[ $stage == seed ]]; then at=7fce6c2; else at=cc3afea; fi
    git -C "$project" checkout -q --detach "$at"
    python3 -B "$here/jobs.py" "$runs" "$project" "$stage" "$runs/$stage-$phase.json" "$phase" "$model"
    "$app/Contents/MacOS/codeinsight-app" --ask-eval "$runs/$stage-$phase.json" "$width" "$(python3 -B "$here/../jobs.py" spent "$runs")" "$limit"
done
python3 -B "$here/bundle.py" "$runs"
python3 -B "$here/uses.py" "$runs"
