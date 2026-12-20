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
gold="$PWD/goldset/journey"
default_runs="$q/runs"
case "$phase" in
    v15-original|v15-original-judge|v15-original-report)
        arms=D,H,I
        default_runs="$q/runs-v15-original"
        ;;
    v15-special|v15-special-judge|v15-special-report)
        arms=D,H,I
        gold="$PWD/goldset/journey-semantic"
        default_runs="$q/runs-v15-special"
        ;;
    v14|v14-judge|v14-report)
        arms=D,F,H
        default_runs="$q/runs-v14"
        ;;
    v13|v13-judge|v13-report)
        arms=A,D,F,G
        default_runs="$q/runs-v13"
        ;;
    v12|v12-judge|v12-report)
        arms=A,D,E
        default_runs="$q/runs-v12"
        ;;
esac
runs="${JOURNEY_RUNS:-$default_runs}"
mkdir -p "$runs"
common=(--gold "$gold" --projects "$q/projects" --runs "$runs")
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
    v12|v13|v14|v15-original|v15-special)
        for group in A B C D E F G H I; do
            if [[ -d "$runs/$group" && "$arms" != *"$group"* ]]; then
                echo "Choose a fresh JOURNEY_RUNS directory for $phase" >&2
                exit 64
            fi
        done
        prepare_jobs "$arms" "${arms//,/}"
        dispatch generate "${arms//,/}"
        ;;
    judge|v12-judge|v13-judge|v14-judge|v15-original-judge|v15-special-judge)
        python3 -B scripts/journey_judge.py prepare "${common[@]}" --arms "$arms" --out "$runs/blind.json"
        dispatch judge blind
        python3 -B scripts/journey_judge.py collect "${common[@]}" --arms "$arms" --out "$runs/retry.json"
        if [[ "$(cat "$runs/retry.json")" != "[]" ]]; then
            dispatch judge retry
            python3 -B scripts/journey_judge.py collect "${common[@]}" --arms "$arms" --out "$runs/remaining.json"
        fi
        ;;
    report|v12-report|v13-report|v14-report|v15-original-report|v15-special-report) ;;
    *) echo "Usage: $0 baseline|compare|judge|report|v12|v12-judge|v12-report|v13|v13-judge|v13-report|v14|v14-judge|v14-report|v15-{original,special}[-judge|-report] (reports are offline)" >&2; exit 64 ;;
esac
if [[ "$phase" != baseline ]]; then
    python3 -B scripts/journey_score.py "${common[@]}" --arms "$arms"
fi
