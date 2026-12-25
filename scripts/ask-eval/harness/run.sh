#!/bin/bash
# run.sh CAIRN_APP REPOS RUNS pilot|rest [TOOLS]
# All tools at once: each has its own sign-in. LIMIT is for all of them together.
set -uo pipefail
app="$1"; repos="$2"; runs="$3"; phase="$4"; tools="${5:-cairn pi omp devin}"; limit="${LIMIT:-20000000}"
here="$(cd "$(dirname "$0")" && pwd)"; mkdir -p "$runs"
for tool in $tools; do
    if [[ "$tool" == cairn ]]; then
        python3 -B "$here/jobs.py" cairn "$repos" "$runs" "$runs/cairn-$phase.json" "$phase" &&
            "$app/Contents/MacOS/codeinsight-app" --ask-eval "$runs/cairn-$phase.json" 2 "$(python3 -B "$here/jobs.py" spent "$runs")" "$limit" &
    else
        python3 -B "$here/external.py" "$tool" "$repos" "$runs" "$phase" "$limit" &
    fi
done
wait
for repo in "$repos"/*/; do
    [[ -z "$(git -C "$repo" status --porcelain)" ]] || echo "CHANGED: $repo"
done
python3 -B "$here/bundle.py" "$runs"
