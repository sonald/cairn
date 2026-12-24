#!/bin/bash
# run.sh APP PROJECT RUNS IDEAL.json [model]
# PROJECT: a clone of cairn, clean. Answers already in RUNS are not asked again.
set -euo pipefail
app="$1"; project="$2"; runs="$3"; ideal="$4"; model="${5:-gpt-6.2-sol}"
here="$(cd "$(dirname "$0")" && pwd)"; limit="${LIMIT:-2000000}"
[[ -z "$(git -C "$project" status --porcelain)" ]]
mkdir -p "$runs"
git -C "$project" checkout -q --detach cc3afea
python3 -B "$here/jobs.py" "$runs" "$project" "$runs/jobs.json" "$model"
"$app/Contents/MacOS/codeinsight-app" --ask-eval "$runs/jobs.json" 3 "$(python3 -B "$here/../../jobs.py" spent "$runs")" "$limit" "$ideal" "$runs/memory"
python3 -B "$here/bundle.py" "$runs"
