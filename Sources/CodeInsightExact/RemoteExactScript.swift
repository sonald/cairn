/// The remote side of exact analysis, run by bash with its values on
/// standard input: mode, cache digest, project root, unit directory,
/// language, then for `launch` the PATH prefix, the argument count and the
/// arguments. Everything it writes stays in
/// `${XDG_CACHE_HOME:-~/.cache}/cairn/<digest>`:
///
/// - `probe` reports `key=value` lines: whether `bwrap` works, each tool's
///   path (fixed directories, then `mise which` in the unit and in `$HOME`,
///   then system directories, then the login shell's PATH; never inside the
///   project), versions, dependency roots. Tools run only in the sandbox.
/// - `launch` stops the server an earlier connection left (its pid file,
///   checked against the environment the server got), then execs it in the
///   sandbox; the rest of standard input is the server's.
/// - `clear` stops the project's servers and deletes its cache directory.
let remoteExactScript = #"""
export LC_ALL=C
IFS= read -r -d '' mode || exit 2
IFS= read -r -d '' digest || exit 2
IFS= read -r -d '' root || exit 2
IFS= read -r -d '' unit || exit 2
IFS= read -r -d '' language || exit 2
case $digest in ''|*[!0-9a-f]*) exit 2 ;; esac
case $language in rust|go|python|typescript) ;; *) exit 2 ;; esac
base=${XDG_CACHE_HOME:-}
case $base in /*) ;; *) base=$HOME/.cache ;; esac
C=$base/cairn/$digest
stop() {
  local old n=0
  old=$(cat -- "$1" 2>/dev/null) || return 0
  case $old in ''|*[!0-9]*) return 0 ;; esac
  tr '\0' '\n' < "/proc/$old/environ" 2>/dev/null | grep -qxF "CAIRN_LSP_LEASE=$1" || return 0
  kill -KILL -- "-$old" 2>/dev/null || kill -KILL -- "$old" 2>/dev/null
  while [ -e "/proc/$old" ] && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
}
if [ "$mode" = clear ]; then
  for f in "$C"/run/*.pid; do [ -f "$f" ] && stop "$f"; done
  rm -rf -- "$C"
  exit 0
fi
# In launch mode standard output is the server's: nothing else may go there.
if [ "$mode" = probe ]; then
  printf 'cache=%s\n' "$C"
  # Nothing is written on a host that cannot sandbox.
  if ! command -v bwrap >/dev/null 2>&1; then printf 'bwrap=missing\n'; exit 0; fi
  if ! out=$(bwrap --ro-bind / / --dev /dev --proc /proc --unshare-net true 2>&1); then
    printf 'bwrap=denied\nbwrapdetail=%s\n' "$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-300)"
    exit 0
  fi
fi
mkdir -p -- "$C/tmp" "$C/xdg" "$C/xdg-config" "$C/xdg-state" "$C/run" 2>/dev/null || {
  [ "$mode" = probe ] && printf 'unwritable=%s\n' "$C"
  printf 'cannot create %s\n' "$C" >&2
  exit 4
}
sandbox=(bwrap --ro-bind / / --dev /dev --proc /proc --tmpfs /tmp --bind "$C" "$C"
  --unshare-net --die-with-parent --chdir "$unit" --
  env -u GOFLAGS -u NODE_OPTIONS -u NODE_PATH -u PYTHONPATH -u PYTHONHOME -u VIRTUAL_ENV
  TMPDIR="$C/tmp" XDG_CACHE_HOME="$C/xdg" XDG_CONFIG_HOME="$C/xdg-config" XDG_STATE_HOME="$C/xdg-state"
  GOENV="${GOENV:-$HOME/.config/go/env}" MISE_CONFIG_DIR="${MISE_CONFIG_DIR:-$HOME/.config/mise}"
  CARGO_TARGET_DIR="$C/target" CARGO_NET_OFFLINE=true RUSTUP_AUTO_INSTALL=0
  GOCACHE="$C/go-build" GOPLSCACHE="$C/gopls" GOTOOLCHAIN=local GOPROXY=off
  PYTHONDONTWRITEBYTECODE=1 PYTHONNOUSERSITE=1 PYTHONSAFEPATH=1)
if [ "$mode" = launch ]; then
  IFS= read -r -d '' prefix || exit 2
  IFS= read -r -d '' n || exit 2
  case $n in ''|*[!0-9]*) exit 2 ;; esac
  argv=()
  while [ "$n" -gt 0 ]; do IFS= read -r -d '' a || exit 2; argv+=("$a"); n=$((n - 1)); done
  lease=$C/run/$language.pid
  [ -f "$lease" ] && stop "$lease"
  printf '%s\n' "$$" > "$lease"
  export CAIRN_LSP_LEASE="$lease"
  [ -n "$prefix" ] && export PATH="$prefix:$PATH"
  exec "${sandbox[@]}" "${argv[@]}"
fi
[ "$mode" = probe ] || exit 2
probe() {
  local given=$1 unit=$2 language=$3 rootreal mise= p T node= ls d c ts py
  real() { realpath -e -- "$1" 2>/dev/null || readlink -f -- "$1" 2>/dev/null || printf '%s' "$1"; }
  rootreal=$(real "$given")
  inside() { case $1/ in "$rootreal"/*) return 0 ;; esac; return 1; }
  for p in "$HOME/.local/bin/mise" "$(command -v mise 2>/dev/null)"; do
    [ -n "$p" ] && [ -x "$p" ] && { mise=$p; break; }
  done
  [ -n "$mise" ] && printf 'mise=1\n'
  tool() {
    local d p
    for d in "$HOME/.cargo/bin" ${GOBIN:+"$GOBIN"} ${GOPATH:+"${GOPATH%%:*}/bin"} "$HOME/go/bin" "$HOME/.local/bin"; do
      [ -f "$d/$1" ] && [ -x "$d/$1" ] && { printf '%s\n' "$d/$1"; return 0; }
    done
    if [ -n "$mise" ]; then
      for d in "$unit" "$HOME"; do
        p=$(cd -- "$d" && "$mise" which "$1" 2>/dev/null </dev/null) && [ -f "$p" ] && [ -x "$p" ] \
          && { printf '%s\n' "$p"; return 0; }
      done
    fi
    for d in /usr/local/go/bin /usr/local/bin /usr/bin /bin; do
      [ -f "$d/$1" ] && [ -x "$d/$1" ] && { printf '%s\n' "$d/$1"; return 0; }
    done
    p=$("${SHELL:-/bin/sh}" -lc 'command -v "$0"' "$1" </dev/null 2>/dev/null) || return 1
    case $p in /*) [ -f "$p" ] && [ -x "$p" ] && { printf '%s\n' "$p"; return 0; } ;; esac
    return 1
  }
  want() {
    T=
    local p
    p=$(tool "$1") || { printf 'missing=%s\n' "$1"; return 1; }
    if inside "$(real "$p")"; then printf 'missing=%s\n' "$1"; return 1; fi
    T=$p
    printf 'tool.%s=%s\n' "$1" "$p"
  }
  # A root at / or at the home directory or above it (a .pth file can name
  # one) would open every file the account can read: it is left out.
  dep() {
    local r
    [ -d "$1" ] || return 0
    r=$(real "$1")
    case $r in /) return 0 ;; esac
    case $(real "$HOME")/ in "$r"/*) return 0 ;; esac
    printf 'dep=%s\n' "$r"
  }
  # An npm bin is a link to the package's script or a shim naming it.
  script() {
    local t
    if [ -L "$1" ]; then real "$1"; return; fi
    t=$(sed -n 's/^# aube-bin-shim v[0-9]* target=//p' "$1" 2>/dev/null | head -n 1)
    case $t in '') printf '%s\n' "$1" ;; /*) real "$t" ;; *) real "${1%/*}/$t" ;; esac
  }
  ver() { printf 'version=%s\n' "$("$@" 2>&1 </dev/null | head -n 1 | tr -d '\r')"; }
  pkgver() { [ -f "$1" ] && printf 'version=%s %s\n' "$2" "$(sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' "$1" | head -n 1)"; }
  case $language in
  rust)
    want rust-analyzer && ver "$T" --version
    dep "${CARGO_HOME:-$HOME/.cargo}/registry/src"
    dep "${CARGO_HOME:-$HOME/.cargo}/git/checkouts"
    dep "${RUSTUP_HOME:-$HOME/.rustup}/toolchains" ;;
  go)
    want gopls && ver "$T" version
    if want go; then
      ver "$T" version
      (cd -- "$unit" && "$T" env GOMODCACHE GOROOT 2>/dev/null) | {
        IFS= read -r modules && [ -n "$modules" ] && dep "$modules"
        # Debian installs GOROOT/src as a link into /usr/share. Both the
        # lexical and resolved paths must be inside an allowed root.
        if IFS= read -r goroot && [ -n "$goroot" ]; then
          dep "$goroot"
          [ -L "$goroot/src" ] && dep "$goroot/src"
        fi
      }
    fi ;;
  python|typescript)
    want node && { node=$T; ver "$node" --version; }
    if [ "$language" = python ]; then
      if want pyright-langserver; then
        ls=$(script "$T"); dep "${ls%/*}"; pkgver "${ls%/*}/package.json" pyright
      fi
      py=
      for d in .venv venv; do [ -x "$unit/$d/bin/python" ] && { py=$unit/$d/bin/python; printf 'python=%s\n' "$py"; break; }; done
      # pyright resolves the standard library and site packages through
      # this interpreter's search path (a venv's base install included),
      # running it as this sandbox does. A .pth file can widen these roots.
      [ -n "$py" ] || py=$(command -v python3 2>/dev/null)
      [ -n "$py" ] && "$py" -I -c 'import sys; print("\n".join(sys.path))' </dev/null 2>/dev/null \
        | while IFS= read -r d; do case $d in /*) inside "$(real "$d")" || dep "$d" ;; esac; done
    else
      c=()
      if want typescript-language-server; then
        ls=$(script "$T"); pkgver "${ls%/lib/*}/package.json" typescript-language-server
        c+=("${ls%/typescript-language-server/*}/typescript/lib/tsserver.js")
      fi
      p=$(tool tsserver) && c+=("$(dirname -- "$(script "$p")")/../lib/tsserver.js")
      [ -n "$node" ] && c+=("${node%/bin/*}/lib/node_modules/typescript/lib/tsserver.js")
      c+=(/usr/local/lib/node_modules/typescript/lib/tsserver.js /usr/lib/node_modules/typescript/lib/tsserver.js)
      ts=
      for p in "${c[@]}"; do [ -f "$p" ] || continue; p=$(real "$p"); inside "$p" && continue; ts=$p; break; done
      if [ -n "$ts" ]; then
        printf 'tsserver=%s\n' "$ts"; dep "${ts%/lib/tsserver.js}"; pkgver "${ts%/lib/tsserver.js}/package.json" typescript
      else
        printf 'missing=tsserver\n'
      fi
      d=$unit
      while :; do
        [ -f "$d/node_modules/typescript/lib/tsserver.js" ] && printf 'tsserverinproject=1\n'
        [ -d "$d/node_modules" ] && printf 'nodemodules=1\n'
        { [ "$d" = "$given" ] || [ "$d" = / ] || [ -z "$d" ]; } && break
        d=${d%/*}
      done
    fi ;;
  esac
}
"${sandbox[@]}" bash -c "$(declare -f probe); probe \"\$@\"; printf 'done=1\\n'" cairn-probe "$root" "$unit" "$language"
exit 0
"""#
