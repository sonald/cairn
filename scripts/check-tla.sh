#!/usr/bin/env bash
# Checks specs/tla with TLC. Every *_Fixed.cfg must pass, and turning off any one of its
# Fix* switches must break a property: a switch that breaks nothing checks nothing.
# usage: bash scripts/check-tla.sh <tla2tools.jar> [spec ...]   (default: every spec)
set -euo pipefail

# One TLC run. SWITCH is the Fix* constant to turn off, or "-" for the config as it is.
if [[ "${1:-}" == --one ]]; then
    jar="$2" work="$3" spec="$4" switch="$5"
    run="$work/$spec.$switch"
    # TLC unpacks its standard modules into java.io.tmpdir; parallel runs must not share it.
    mkdir -p "$run/tmp"
    sed -E "s/^( *$switch *= *)TRUE/\1FALSE/" "specs/tla/${spec}_Fixed.cfg" > "$run/model.cfg"
    # Only the full configs are large enough to use every core.
    workers=1
    if [[ "$switch" == - ]]; then workers=auto; fi
    status=0
    java -XX:+UseParallelGC -Djava.io.tmpdir="$run/tmp" -cp "$jar" tlc2.TLC -workers "$workers" -deadlock \
        -metadir "$run/states" -config "$run/model.cfg" "specs/tla/$spec.tla" > "$run/out" 2>&1 || status=$?
    if [[ "$switch" == - ]]; then
        if [[ $status -eq 0 ]]; then
            echo "PASS: TLA+ $spec ($(grep 'states generated' "$run/out" | tail -n 1))"
            exit 0
        fi
        cat "$run/out" >&2
        echo "FAIL: TLA+ $spec" >&2
        exit 1
    fi
    case $status in
        # TLC's exit codes for a violated safety (12) or liveness (13) property.
        12|13) echo "PASS: TLA+ $spec without $switch breaks a property" ;;
        0)
            echo "FAIL: TLA+ $spec still passes without $switch; add a property that needs it, or drop the switch" >&2
            exit 1
            ;;
        *)
            cat "$run/out" >&2
            echo "FAIL: TLA+ $spec without $switch: TLC stopped with status $status" >&2
            exit 1
            ;;
    esac
    exit 0
fi

jar="${1:?usage: bash scripts/check-tla.sh <tla2tools.jar> [spec ...]}"
shift
if [[ $# -eq 0 ]]; then
    for cfg in specs/tla/*_Fixed.cfg; do set -- "$@" "$(basename "$cfg" _Fixed.cfg)"; done
fi
work="$(mktemp -d "${TMPDIR:-/private/tmp}/codeinsight-tlc.XXXXXX")"
trap 'rm -rf "$work"' EXIT
for spec in "$@"; do
    bash "$0" --one "$jar" "$work" "$spec" -
    sed -nE "s/^ *(Fix[A-Za-z0-9]+) *= *TRUE.*/$spec \1/p" "specs/tla/${spec}_Fixed.cfg" >> "$work/switches"
done
if ! xargs -P "$(getconf _NPROCESSORS_ONLN)" -L 1 bash "$0" --one "$jar" "$work" < "$work/switches"; then
    echo "FAIL: a Fix* switch in specs/tla protects nothing, or TLC could not run" >&2
    exit 1
fi
echo "PASS: TLA+ switches ($(wc -l < "$work/switches" | tr -d ' ') checked)"
