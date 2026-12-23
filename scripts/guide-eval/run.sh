#!/bin/bash
# run.sh <old app> <new app> <projects> <runs> pilot|rest [small model]
# Both versions never run at once: they would refresh the same sign-in.
set -euo pipefail
old="$1"; new="$2"; projects="$3"; runs="$4"; phase="$5"; small="${6:-gpt-6-luna}"
here="$(cd "$(dirname "$0")" && pwd)"; limit=15000000; width=4
mkdir -p "$runs"
block() { # version rep [--pilot]
    local app="$old"; [[ "$1" == new ]] && app="$new"
    python3 -B "$here/jobs.py" make "$runs" "$projects" "$1" "$2" "$runs/$1-$2.json" --small "$small" "${@:3}"
    "$app/Contents/MacOS/codeinsight-app" --guide-eval "$runs/$1-$2.json" "$width" "$(python3 -B "$here/jobs.py" spent "$runs")" "$limit"
}
case "$phase" in
    pilot) block old 1 --pilot; block new 1 --pilot ;;
    rest) block old 1; block new 1; block new 2; block old 2 ;;
    *) exit 64 ;;
esac
python3 -B "$here/report.py" "$runs"
