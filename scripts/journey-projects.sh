#!/usr/bin/env bash
# Export immutable benchmark inputs without history, gold labels or local edits.
set -euo pipefail
cd "$(dirname "$0")/.."
target="${1:-.build/journey-eval/projects}"
corpora="${CAIRN_CORPUS_ROOT:-$HOME/.cache/cairn-corpora}"
mkdir -p "$(dirname "$target")"
mkdir "$target"
export_project() {
    local name="$1" repo="$2" commit="$3"
    git -C "$repo" cat-file -e "$commit^{commit}"
    mkdir "$target/$name"
    git -C "$repo" archive "$commit" | tar -x -C "$target/$name"
}
export_project Cairn . ac1227aa59ebf6b7c61a5854e974e0d06543c208
export_project swift-argument-parser .build/checkouts/swift-argument-parser 6a52f3251125d74daf04fcbd5e6f08a75d074382
export_project cobra "$corpora/cobra" adbc8813901bba65827259daa8e22ff94ec1f30e
export_project mcp-python-sdk "$corpora/mcp-python-sdk" f55831ee798cd4d7bafab4d50d6dba46e6fce387
export_project ripgrep-14.1.1 "$corpora/ripgrep-14.1.1" 4649aa9700619f94cf9c66876e9549d83420e16c
python3 -B scripts/journey_score.py --projects "$target" --check-only
