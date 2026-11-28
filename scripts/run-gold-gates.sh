#!/usr/bin/env bash
# Run gold-set evaluations with pre-flight corpus validation.
#
# Usage:
#   bash scripts/run-gold-gates.sh                  # both corpora
#   bash scripts/run-gold-gates.sh --tokio-only      # tokio only
#   bash scripts/run-gold-gates.sh --ripgrep-only     # ripgrep only
#   bash scripts/run-gold-gates.sh --corpus-root DIR  # override root
#   bash scripts/run-gold-gates.sh --python-corpus DIR --python-revision SHA
#   bash scripts/run-gold-gates.sh --typescript-corpus DIR --typescript-revision SHA
#   bash scripts/run-gold-gates.sh --go-corpus DIR --go-revision SHA
#
# Reads corpus root from: --corpus-root, $CAIRN_CORPUS_ROOT, or ~/.cache/cairn-corpora
# Exits non-zero with a specific diagnostic when a corpus is missing or degraded.

set -euo pipefail

cd "$(dirname "$0")/.."

fixed_python_revision="f55831ee798cd4d7bafab4d50d6dba46e6fce387"
fixed_typescript_revision="f31fe4a9ce2d355c3a44203fcb6add9296cc9b61"
fixed_go_revision="adbc8813901bba65827259daa8e22ff94ec1f30e"
root="${CAIRN_CORPUS_ROOT:-$HOME/.cache/cairn-corpora}"
run_tokio=true
run_ripgrep=true
run_python=false
run_typescript=false
run_go=false
persist_flag=""
python_corpus=""
python_revision=""
typescript_corpus=""
typescript_revision=""
go_corpus=""
go_revision=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --corpus-root) root="$2"; shift 2 ;;
        --tokio-only)  run_ripgrep=false; shift ;;
        --ripgrep-only) run_tokio=false; shift ;;
        --python-corpus) python_corpus="$2"; run_python=true; shift 2 ;;
        --python-revision) python_revision="$2"; shift 2 ;;
        --typescript-corpus) typescript_corpus="$2"; run_typescript=true; shift 2 ;;
        --typescript-revision) typescript_revision="$2"; shift 2 ;;
        --go-corpus) go_corpus="$2"; run_go=true; shift 2 ;;
        --go-revision) go_revision="$2"; shift 2 ;;
        --persist)     persist_flag="--persist"; shift ;;
        --help|-h)
            head -14 "$0" | tail -13 | sed -E 's/^# ?//'
            exit 0 ;;
        *)
            echo "unknown option: $1" >&2
            exit 2 ;;
    esac
done

if ! $run_tokio && ! $run_ripgrep && ! $run_python && ! $run_typescript && ! $run_go; then
    echo "No corpus selected for the gold gates." >&2
    exit 2
fi

# ---------- pre-flight checks ----------

preflight_ok=true
python_snapshot_before=""
typescript_snapshot_before=""
go_snapshot_before=""

check_python_corpus_snapshot() {
    check_python_corpus_state | shasum -a 256 | awk '{ print $1 }'
}

check_python_corpus_state() {
    git -C "$python_corpus" rev-parse HEAD
    git -C "$python_corpus" status --porcelain
    git -C "$python_corpus" ls-files -s '*.py' pyproject.toml uv.lock
}

check_python_corpus() {
    if ! $run_python; then
        return 0
    fi

    if [[ "$python_corpus" != /* ]]; then
        echo "ERROR: --python-corpus must be an absolute path: $python_corpus" >&2
        preflight_ok=false
        return 1
    fi

    if [[ -z "$python_revision" ]]; then
        echo "ERROR: --python-corpus requires --python-revision" >&2
        preflight_ok=false
        return 1
    fi

    if [[ "$python_revision" != "$fixed_python_revision" ]]; then
        echo "ERROR: python corpus revision must be fixed $fixed_python_revision" >&2
        preflight_ok=false
        return 1
    fi

    if [[ ! -d "$python_corpus/.git" ]]; then
        echo "ERROR: python corpus has no .git directory: $python_corpus" >&2
        preflight_ok=false
        return 1
    fi

    local head status py_count
    head="$(git -C "$python_corpus" rev-parse HEAD 2>/dev/null || true)"
    if [[ "$head" != "$python_revision" ]]; then
        echo "ERROR: python corpus HEAD mismatch: want $python_revision got $head" >&2
        preflight_ok=false
        return 1
    fi

    status="$(git -C "$python_corpus" status --porcelain)"
    if [[ -n "$status" ]]; then
        echo "ERROR: python corpus is not clean:" >&2
        echo "$status" >&2
        preflight_ok=false
        return 1
    fi

    py_count="$(git -C "$python_corpus" ls-files '*.py' | wc -l | tr -d ' ')"
    if [[ "$py_count" -ne 204 ]]; then
        echo "ERROR: python corpus tracked .py count: want 204 got $py_count" >&2
        preflight_ok=false
        return 1
    fi

    if [[ ! -f "$python_corpus/pyproject.toml" || ! -f "$python_corpus/uv.lock" ]]; then
        echo "ERROR: python corpus missing pyproject.toml or uv.lock" >&2
        preflight_ok=false
        return 1
    fi

    python_snapshot_before="$(check_python_corpus_snapshot)"
    echo "  ok  python corpus frozen: $head"
}

assert_python_corpus_unchanged() {
    local after
    after="$(check_python_corpus_snapshot)"
    if [[ "$after" != "$python_snapshot_before" ]]; then
        echo "ERROR: python corpus changed during gold gate" >&2
        return 1
    fi
}

check_typescript_corpus_snapshot() {
    check_typescript_corpus_state | shasum -a 256 | awk '{ print $1 }'
}

check_typescript_corpus_state() {
    git -C "$typescript_corpus" rev-parse HEAD
    git -C "$typescript_corpus" status --porcelain=v1 --ignored=matching --untracked-files=all
    local path
    while IFS= read -r -d '' path; do
        printf '%s\0' "$path"
        shasum -a 256 "$typescript_corpus/$path"
    done < <(
        git -C "$typescript_corpus" ls-files -z -c -o --exclude-standard
        git -C "$typescript_corpus" ls-files -z -o -i --exclude='*'
    )
}

check_typescript_corpus() {
    if ! $run_typescript; then
        return 0
    fi

    if [[ "$typescript_corpus" != /* ]]; then
        echo "ERROR: --typescript-corpus must be an absolute path: $typescript_corpus" >&2
        preflight_ok=false
        return 1
    fi

    if [[ -z "$typescript_revision" ]]; then
        echo "ERROR: --typescript-corpus requires --typescript-revision" >&2
        preflight_ok=false
        return 1
    fi

    if [[ "$typescript_revision" != "$fixed_typescript_revision" ]]; then
        echo "ERROR: typescript corpus revision must be fixed $fixed_typescript_revision" >&2
        preflight_ok=false
        return 1
    fi

    if [[ ! -d "$typescript_corpus/.git" ]]; then
        echo "ERROR: typescript corpus has no .git directory: $typescript_corpus" >&2
        preflight_ok=false
        return 1
    fi

    local head status ts_count tsx_count
    head="$(git -C "$typescript_corpus" rev-parse HEAD 2>/dev/null || true)"
    if [[ "$head" != "$typescript_revision" ]]; then
        echo "ERROR: typescript corpus HEAD mismatch: want $typescript_revision got $head" >&2
        preflight_ok=false
        return 1
    fi

    status="$(git -C "$typescript_corpus" status --porcelain)"
    if [[ -n "$status" ]]; then
        echo "ERROR: typescript corpus is not clean:" >&2
        echo "$status" >&2
        preflight_ok=false
        return 1
    fi

    ts_count="$(git -C "$typescript_corpus" ls-files '*.ts' | \
        awk '!/\.d\.ts$/{n++} END{print n+0}')"
    if [[ "$ts_count" -ne 2 ]]; then
        echo "ERROR: typescript corpus tracked .ts count: want 2 got $ts_count" >&2
        preflight_ok=false
        return 1
    fi

    tsx_count="$(git -C "$typescript_corpus" ls-files '*.tsx' | wc -l | tr -d ' ')"
    if [[ "$tsx_count" -ne 51 ]]; then
        echo "ERROR: typescript corpus tracked .tsx count: want 51 got $tsx_count" >&2
        preflight_ok=false
        return 1
    fi

    if [[ ! -f "$typescript_corpus/tsconfig.json" \
          || ! -f "$typescript_corpus/package.json" \
          || ! -f "$typescript_corpus/bun.lockb" ]]; then
        echo "ERROR: typescript corpus missing tsconfig.json, package.json, or bun.lockb" >&2
        preflight_ok=false
        return 1
    fi

    typescript_snapshot_before="$(check_typescript_corpus_snapshot)"
    echo "  ok  typescript corpus frozen: $head"
}

assert_typescript_corpus_unchanged() {
    local after
    after="$(check_typescript_corpus_snapshot)"
    if [[ "$after" != "$typescript_snapshot_before" ]]; then
        echo "ERROR: typescript corpus changed during gold gate" >&2
        return 1
    fi
}

check_go_corpus_snapshot() {
    {
        git -C "$go_corpus" rev-parse HEAD
        git -C "$go_corpus" status --porcelain=v1 --untracked-files=all
        git -C "$go_corpus" ls-files -s
    } | shasum -a 256 | awk '{ print $1 }'
}

check_go_corpus() {
    if ! $run_go; then
        return 0
    fi
    if [[ "$go_corpus" != /* ]]; then
        echo "ERROR: --go-corpus must be an absolute path: $go_corpus" >&2
        preflight_ok=false
        return 1
    fi
    if [[ "$go_revision" != "$fixed_go_revision" ]]; then
        echo "ERROR: --go-corpus requires --go-revision $fixed_go_revision" >&2
        preflight_ok=false
        return 1
    fi
    if [[ ! -d "$go_corpus/.git" ]]; then
        echo "ERROR: go corpus has no .git directory: $go_corpus" >&2
        preflight_ok=false
        return 1
    fi
    local head status go_count
    head="$(git -C "$go_corpus" rev-parse HEAD 2>/dev/null || true)"
    if [[ "$head" != "$go_revision" ]]; then
        echo "ERROR: go corpus HEAD mismatch: want $go_revision got $head" >&2
        preflight_ok=false
        return 1
    fi
    status="$(git -C "$go_corpus" status --porcelain)"
    if [[ -n "$status" ]]; then
        echo "ERROR: go corpus is not clean:" >&2
        echo "$status" >&2
        preflight_ok=false
        return 1
    fi
    go_count="$(git -C "$go_corpus" ls-files '*.go' | wc -l | tr -d ' ')"
    if [[ "$go_count" -ne 36 ]]; then
        echo "ERROR: go corpus tracked .go count: want 36 got $go_count" >&2
        preflight_ok=false
        return 1
    fi
    if [[ ! -f "$go_corpus/go.mod" ]]; then
        echo "ERROR: go corpus missing go.mod" >&2
        preflight_ok=false
        return 1
    fi
    go_snapshot_before="$(check_go_corpus_snapshot)"
    echo "  ok  go corpus frozen: $head"
}

check_corpus() {
    local dir="$1" label="$2" tag="$3" status

    if [[ ! -d "$dir" ]]; then
        echo "ERROR: $label corpus directory does not exist: $dir" >&2
        echo "       Run: bash scripts/provision-corpora.sh" >&2
        preflight_ok=false
        return 1
    fi

    if [[ ! -d "$dir/.git" ]]; then
        echo "ERROR: $label corpus has no .git directory: $dir" >&2
        echo "       The directory exists but .git is missing — it may have been" >&2
        echo "       destroyed by the macOS temp-file cleaner or an incomplete clone." >&2
        echo "       Run: bash scripts/provision-corpora.sh" >&2
        preflight_ok=false
        return 1
    fi

    if ! git -C "$dir" describe --tags --exact-match --match "$tag" HEAD >/dev/null 2>&1 ||
       ! status="$(git -C "$dir" status --porcelain --untracked-files=normal)" || [[ -n "$status" ]]; then
        echo "ERROR: $label gold assertions require a clean checkout of $tag: $dir" >&2
        preflight_ok=false
        return 1
    fi

    local rs_count
    rs_count="$(find "$dir" -name '*.rs' -type f | wc -l | tr -d ' ')"
    if [[ "$rs_count" -eq 0 ]]; then
        echo "ERROR: $label corpus has 0 .rs files (destroyed?): $dir" >&2
        echo "       The .git directory exists but source files are gone." >&2
        echo "       Remove and re-provision:" >&2
        echo "         rm -rf '$dir'" >&2
        echo "         bash scripts/provision-corpora.sh" >&2
        preflight_ok=false
        return 1
    fi

    if ! cargo metadata --manifest-path "$dir/Cargo.toml" --offline \
         --format-version 1 --no-deps >/dev/null 2>&1; then
        echo "ERROR: $label corpus: cargo metadata --offline failed: $dir" >&2
        echo "       Dependencies may be missing from the local cargo cache." >&2
        echo "       Run: cargo fetch --manifest-path '$dir/Cargo.toml'" >&2
        preflight_ok=false
        return 1
    fi

    echo "  ok  $label: $(git -C "$dir" rev-parse --short HEAD), $rs_count .rs files"
}

echo "corpus root: $root"
$run_tokio   && check_corpus "$root/tokio-tokio-1.47.1" "tokio" "tokio-1.47.1" || true
$run_ripgrep && check_corpus "$root/ripgrep-14.1.1"     "ripgrep" "14.1.1" || true
$run_python  && check_python_corpus || true
$run_typescript && check_typescript_corpus || true
$run_go && check_go_corpus || true

if ! $preflight_ok; then
    echo "" >&2
    echo "Gold gates aborted: one or more corpora are not usable." >&2
    echo "Set CAIRN_CORPUS_ROOT or pass --corpus-root if corpora are elsewhere." >&2
    exit 1
fi

# ---------- build ----------

if reader_map_hits=$(rg -n 'ByteUTF16Map|byteUTF16Map' \
    Sources/CodeInsightReaderUI/ \
    --glob '!Sources/CodeInsightReaderUI/DisplayMap.swift' 2>&1); then
    echo "$reader_map_hits"
    echo "FAIL: 发现禁用 ByteUTF16Map 引用" >&2
    exit 1
else
    reader_map_rc=$?
    if [[ $reader_map_rc -eq 1 ]]; then
        echo "PASS: ReaderUI ByteUTF16Map 引用仅限 DisplayMap.swift"
    else
        echo "FAIL: rg 基础设施错误 rc=$reader_map_rc" >&2
        exit 1
    fi
fi

export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$PWD/.build/clang-module-cache}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-$PWD/.build/swift-module-cache}"

swift_options=()
if [[ -n "${CODEX_SANDBOX:-}" ]]; then
    swift_options=(
        --disable-sandbox
        --cache-path .build/cache
        --config-path .build/config
        --security-path .build/security
        --manifest-cache local
    )
fi

swift build ${swift_options[@]+"${swift_options[@]}"}
binary="$PWD/.build/debug/codeinsight"
"$PWD/.build/debug/codeinsight-app" --self-test-projector
"$PWD/.build/debug/codeinsight-app" --self-test-fold
# ---------- run gold gates ----------

failures=0

if unsupported_output="$(
    "$binary" goldset goldset/tokio.gold \
        --corpus /nonexistent \
        --language javascript \
        --json 2>&1
)"; then
    echo "FAIL  unsupported CLI language was accepted" >&2
    failures=$((failures + 1))
elif [[ "$unsupported_output" == *"unsupported language: javascript"* ]]; then
    echo "PASS  unsupported CLI language exits non-zero"
else
    echo "$unsupported_output" >&2
    echo "FAIL  unsupported CLI language returned the wrong diagnostic" >&2
    failures=$((failures + 1))
fi

run_gold() {
    local gold_file="$1" corpus="$2" label="$3" language="" output=""
    echo ""
    echo "--- $label ---"
    if [[ $# -gt 3 ]]; then language="$4"; fi
    if output="$(
        "$binary" goldset "$gold_file" --corpus "$corpus" $persist_flag \
            ${language:+--language "$language"} --json
    )"; then
        printf '%s\n' "$output"
        if ! jq -e '
            type == "object"
            and (.total | type == "number") and .total > 0
            and (.defTop1Passed >= 0 and .defTop1Passed <= .defTop1Total)
            and (.def5Top5Passed >= 0 and .def5Top5Passed <= .def5Top5Total)
            and (.unresolvedPassed >= 0 and .unresolvedPassed <= .unresolvedTotal)
            and (.knownFailures >= 0)
            and (.failures | type == "array" and length == 0)
        ' <<<"$output" >/dev/null; then
            echo "FAIL  $label emitted invalid JSON metrics" >&2
            failures=$((failures + 1))
            return
        fi
        echo "PASS  $label"
    else
        printf '%s\n' "$output"
        echo "FAIL  $label" >&2
        failures=$((failures + 1))
    fi
}

$run_tokio   && run_gold goldset/tokio.gold   "$root/tokio-tokio-1.47.1" "tokio gold"
$run_ripgrep && run_gold goldset/ripgrep.gold "$root/ripgrep-14.1.1"     "ripgrep gold"
if $run_python; then
    run_gold goldset/mcp-python-sdk.gold "$python_corpus" "mcp-python-sdk gold" "python"
    assert_python_corpus_unchanged || failures=$((failures + 1))
fi
if $run_typescript; then
    run_gold goldset/morphic-typescript.gold "$typescript_corpus" "morphic-typescript gold" "typescript"
    assert_typescript_corpus_unchanged || failures=$((failures + 1))
fi
if $run_go; then
    run_gold goldset/cobra-go.gold "$go_corpus" "cobra-go gold" "go"
    if [[ "$(check_go_corpus_snapshot)" != "$go_snapshot_before" ]]; then
        echo "ERROR: go corpus changed during gold gate" >&2
        failures=$((failures + 1))
    fi
fi

echo ""
if [[ $failures -ne 0 ]]; then
    echo "FAILED: $failures gold gate(s) failed." >&2
    exit 1
fi
echo "All gold gates passed."
