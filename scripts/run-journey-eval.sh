#!/usr/bin/env bash
# Run the next explicitly selected phase. Re-running a completed generation
# queue does not replace saved outcomes, including timeout/error outcomes.
set -euo pipefail
cd "$(dirname "$0")/.."
q="$PWD/.build/journey-eval"
app="$q/Cairn.app/Contents/MacOS/codeinsight-app"
width="${JOURNEY_CONCURRENCY:-10}"
phase="${1:-help}"
arms=A,B,C
default_runs="$q/runs"
case "$phase" in
    v12|v12-judge|v12-report)
        arms=A,D,E
        default_runs="$q/runs-v12"
        ;;
esac
runs="${JOURNEY_RUNS:-$default_runs}"
mkdir -p "$runs"
common=(--projects "$q/projects" --runs "$runs")
prepare_jobs() {
    python3 -B scripts/journey_jobs.py "${common[@]}" --arms "$1" --out "$runs/$2.json"
}
dispatch() {
    "$app" --journey-eval "$1" "$runs/$2.json" "$width"
}
case "$phase" in
    baseline)
        prepare_jobs A A
        dispatch generate A
        python3 -B scripts/journey_score.py "${common[@]}" --arms A --output "$runs/baseline"
        ;;
    compare)
        prepare_jobs B,C BC
        dispatch generate BC
        ;;
    v12)
        if [[ -d "$runs/B" || -d "$runs/C" ]]; then
            echo "Choose a fresh JOURNEY_RUNS directory for V1.2" >&2
            exit 64
        fi
        prepare_jobs "$arms" ADE
        dispatch generate ADE
        ;;
    judge|v12-judge)
        python3 -B scripts/journey_judge.py prepare "${common[@]}" --arms "$arms" --out "$runs/blind.json"
        dispatch judge blind
        python3 -B scripts/journey_judge.py collect "${common[@]}" --arms "$arms" --out "$runs/retry.json"
        if [[ "$(cat "$runs/retry.json")" != "[]" ]]; then
            dispatch judge retry
            python3 -B scripts/journey_judge.py collect "${common[@]}" --arms "$arms" --out "$runs/remaining.json"
        fi
        ;;
    report|v12-report) ;;
    *) echo "Usage: $0 baseline|compare|judge|report|v12|v12-judge|v12-report (reports are offline)" >&2; exit 64 ;;
esac
if [[ "$phase" != baseline ]]; then
    python3 -B scripts/journey_score.py "${common[@]}" --arms "$arms"
fi
