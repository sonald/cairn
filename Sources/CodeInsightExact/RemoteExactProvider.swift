import CodeInsightCore
import CodeInsightGit
import CryptoKit
import Foundation

/// What a remote project's exact analysis needs from its ssh connection
/// (`SSHTransport`, which this module does not see).
public struct RemoteExactConnection: Sendable {
    public typealias RunScript = @Sendable (_ script: String, _ fields: [String]) throws -> (output: [UInt8], status: Int32)
    public typealias ScriptLaunch = @Sendable (_ script: String, _ fields: [String])
        -> (executable: URL, arguments: [String], preamble: [UInt8])

    /// The remote project directory.
    public let remoteRoot: String
    let runScript: RunScript
    let scriptLaunch: ScriptLaunch
    /// A file under `remoteRoot` by relative path; nil when it is gone.
    let readFile: @Sendable (String) throws -> [UInt8]?
    /// A file by absolute path, only under the given roots; nil otherwise.
    let readAbsolute: @Sendable (String, [String]) throws -> [UInt8]?

    public init(
        remoteRoot: String,
        runScript: @escaping RunScript,
        scriptLaunch: @escaping ScriptLaunch,
        readFile: @escaping @Sendable (String) throws -> [UInt8]?,
        readAbsolute: @escaping @Sendable (String, [String]) throws -> [UInt8]?
    ) {
        self.remoteRoot = remoteRoot
        self.runScript = runScript
        self.scriptLaunch = scriptLaunch
        self.readFile = readFile
        self.readAbsolute = readAbsolute
    }

    /// The project's cache directory name under `<cache>/cairn/`.
    public var cacheDigest: String {
        SHA256.hash(data: Data(remoteRoot.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Stops the project's language servers on the remote host and deletes
    /// its cache directory there.
    public func removeCache() throws {
        let result = try runScript(remoteExactScript, ["clear", cacheDigest, remoteRoot, remoteRoot, "rust"])
        guard result.status == 0 else {
            throw RemoteExactUnavailable.probeFailed(remoteExactLastLine(result.output) ?? "exit \(result.status)")
        }
    }
}

/// Why a remote project gets no exact analysis.
public enum RemoteExactUnavailable: Error, Equatable, Sendable, LocalizedError {
    /// The host has no `bwrap`: servers would run without a sandbox.
    case sandboxMissing
    /// `bwrap` exists but cannot start one (unprivileged user namespaces
    /// are off); bwrap's own words.
    case sandboxDenied(String)
    /// The cache directory could not be created.
    case cacheUnwritable(String)
    /// Tools not found, or found only inside the project.
    case toolsMissing([String], usesMise: Bool)
    /// The only TypeScript is the project's own `node_modules/typescript`,
    /// which would run the project's code.
    case typescriptOnlyInProject(usesMise: Bool)
    case probeFailed(String)

    /// Commands to run on the remote host; nil when there is no one command.
    public var installCommand: String? {
        switch self {
        case let .toolsMissing(tools, mise):
            let commands = tools.compactMap { Self.install($0, mise: mise) }
            return commands.isEmpty ? nil : commands.joined(separator: " && ")
        case let .typescriptOnlyInProject(mise):
            return Self.install("tsserver", mise: mise)
        default:
            return nil
        }
    }

    public var errorDescription: String? {
        switch self {
        case .sandboxMissing: "bwrap is not installed on the remote host"
        case let .sandboxDenied(detail): "bwrap cannot create a sandbox: \(detail)"
        case let .cacheUnwritable(path): "cannot create \(path)"
        case let .toolsMissing(tools, _): "not found on the remote host: \(tools.joined(separator: ", "))"
        case .typescriptOnlyInProject: "TypeScript is installed only inside the project"
        case let .probeFailed(detail): "remote probe failed: \(detail)"
        }
    }

    private static func install(_ tool: String, mise: Bool) -> String? {
        switch tool {
        case "rust-analyzer": "rustup component add rust-analyzer"
        case "gopls": "go install golang.org/x/tools/gopls@latest"
        case "go": mise ? "mise use -g go" : nil
        case "node": mise ? "mise use -g node" : nil
        case "pyright-langserver": mise ? "mise use -g npm:pyright" : "npm i -g pyright"
        case "typescript-language-server":
            mise ? "mise use -g npm:typescript-language-server" : "npm i -g typescript-language-server"
        case "tsserver": mise ? "mise use -g npm:typescript" : "npm i -g typescript"
        default: nil
        }
    }
}

/// What the remote probe found for one analysis unit.
public struct RemoteToolchain: Equatable, Sendable {
    public var cacheDirectory = ""
    /// Tool name → the path to run it by (a rustup proxy stays a proxy).
    public var tools: [String: String] = [:]
    public var versions: [String] = []
    /// Where the server's dependency files may be read from, resolved.
    public var dependencyRoots: [String] = []
    public var tsserver: String?
    public var pythonPath: String?
    public var nodeModulesVisible = false

    static func parse(_ output: String) throws(RemoteExactUnavailable) -> RemoteToolchain {
        var toolchain = RemoteToolchain()
        var missing: [String] = []
        var usesMise = false
        var typescriptInProject = false
        var sandbox: String?
        var sandboxDetail = ""
        var complete = false
        for line in output.split(separator: "\n") {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<equals])
            let value = String(line[line.index(after: equals)...])
            switch key {
            case "cache": toolchain.cacheDirectory = value
            case "done": complete = true
            case "unwritable": throw .cacheUnwritable(value)
            case "bwrap": sandbox = value
            case "bwrapdetail": sandboxDetail = value
            case "mise": usesMise = true
            case "missing": missing.append(value)
            case "version": if !value.isEmpty { toolchain.versions.append(value) }
            case "dep": if !toolchain.dependencyRoots.contains(value) { toolchain.dependencyRoots.append(value) }
            case "tsserver": toolchain.tsserver = value
            case "tsserverinproject": typescriptInProject = true
            case "python": toolchain.pythonPath = value
            case "nodemodules": toolchain.nodeModulesVisible = true
            case _ where key.hasPrefix("tool."): toolchain.tools[String(key.dropFirst(5))] = value
            default: break
            }
        }
        switch sandbox {
        case "missing": throw .sandboxMissing
        case "denied": throw .sandboxDenied(sandboxDetail)
        default: break
        }
        if missing == ["tsserver"], typescriptInProject { throw .typescriptOnlyInProject(usesMise: usesMise) }
        if !missing.isEmpty { throw .toolsMissing(missing, usesMise: usesMise) }
        guard complete else { throw .probeFailed(output.split(separator: "\n").last.map(String.init) ?? "no answer") }
        return toolchain
    }
}

/// Exact analysis of a remote project: the language server runs on the
/// remote host in a `bwrap` sandbox (read-only root, only the project's cache
/// directory writable, no network) and talks over the window's ssh
/// connection. The session reads the local placeholder root; file URIs are
/// rewritten to the remote directory on the way out and back on the way in,
/// and dependency files are read over the connection, never from this Mac.
public final class RemoteExactProvider: ExactProvider, @unchecked Sendable {
    public let language: LanguageID
    public let capabilities: ExactCapabilities
    public let toolVersion: String
    public let toolchain: RemoteToolchain
    /// The remote project directory.
    public var remoteRoot: String { connection.remoteRoot }
    /// Directories under the project the server reads dependencies from
    /// (the virtual environment, `node_modules`), which the capture leaves
    /// out; set by `prepare`.
    public private(set) var projectDependencyDirectories: [URL] = []

    private let connection: RemoteExactConnection
    private let projectRoot: URL
    private let unitURL: URL
    private let unitPath: String
    private let requestTimeout: TimeInterval
    private let closeGrace: TimeInterval

    /// `projectRoot` is the placeholder; `unitPrefix` the analysis unit's
    /// project-relative directory ("" for the root). Probes the remote host,
    /// throwing `RemoteExactUnavailable` when it cannot run the server.
    public init(
        language: LanguageID,
        connection: RemoteExactConnection,
        projectRoot: URL,
        unitPrefix: String,
        requestTimeout: TimeInterval = 30,
        closeGrace: TimeInterval = 1
    ) throws {
        self.language = language
        self.connection = connection
        self.projectRoot = projectRoot.standardizedFileURL
        unitURL = unitPrefix.isEmpty ? self.projectRoot : self.projectRoot.appendingPathComponent(unitPrefix)
        unitPath = unitPrefix.isEmpty ? connection.remoteRoot : connection.remoteRoot + "/" + unitPrefix
        self.requestTimeout = requestTimeout
        self.closeGrace = closeGrace
        capabilities = switch language {
        case .rust: [.definition, .implementations, .callHierarchy, .references, .hover]
        case .go: GoplsProvider.supportedCapabilities
        case .python: PyrightProvider.supportedCapabilities
        case .typescript: TypeScriptLanguageServerProvider.supportedCapabilities
        case .javascript: []
        }
        guard let name = Self.languageName(language) else {
            throw ExactError.unavailable("no remote exact analysis for \(language)")
        }
        let result = try connection.runScript(
            remoteExactScript, ["probe", connection.cacheDigest, connection.remoteRoot, unitPath, name]
        )
        toolchain = try RemoteToolchain.parse(String(decoding: result.output, as: UTF8.self))
        toolVersion = (toolchain.versions + ["remote"]).joined(separator: " | ")
    }

    private static func languageName(_ language: LanguageID) -> String? {
        switch language {
        case .rust: "rust"
        case .go: "go"
        case .python: "python"
        case .typescript: "typescript"
        case .javascript: nil
        }
    }

    public func prepare(
        snapshot: any Snapshot,
        profile: ExactProfileKey,
        trustMode: TrustMode
    ) throws -> any ExactSession {
        guard profile.language == language else {
            throw ExactError.unavailable("provider language does not match the profile")
        }
        let tools = toolchain.tools
        func tool(_ name: String) throws -> String {
            guard let path = tools[name] else { throw RemoteExactUnavailable.toolsMissing([name], usesMise: false) }
            return path
        }
        func directory(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
        var spec: LSPLanguageSpec
        var argv: [String]
        var pathPrefix = ""
        var pythonPath: String?
        var limitations: Set<ExactAnalysisLimitation> = []
        switch language {
        case .rust:
            argv = [try tool("rust-analyzer")]
            spec = .rustAnalyzer(
                initializationOptions: RustAnalyzerProvider.initializationOptions(
                    trustMode: trustMode, featureSelection: profile.featureSelection
                ),
                diagnosticObserver: nil
            )
            if trustMode == .safe { limitations = [.buildScriptsDisabled, .procMacrosDisabled] }
        case .go:
            argv = [try tool("gopls"), "serve"]
            pathPrefix = directory(try tool("go"))
            spec = .gopls
            spec.keepsPublishedDiagnostic = { [weak self] uri, message in
                goplsMissingRequiredPackage(uri: uri, message: message) { url in
                    (try? self?.readDependency(url)).map { Data($0) }
                }
            }
        case .python:
            // npm bins find node on PATH.
            argv = [try tool("pyright-langserver"), "--stdio"]
            pathPrefix = directory(try tool("node"))
            spec = .pyright
            pythonPath = toolchain.pythonPath
            limitations = PyrightProvider.baseEnvironment(
                trustMode: trustMode, pythonPath: toolchain.pythonPath.map(URL.init(fileURLWithPath:))
            ).limitations
        case .typescript:
            guard let tsserver = toolchain.tsserver else {
                throw RemoteExactUnavailable.toolsMissing(["tsserver"], usesMise: false)
            }
            argv = [try tool("typescript-language-server"), "--stdio"]
            pathPrefix = directory(try tool("node"))
            spec = .typeScript(initializationOptions: TypeScriptLanguageServerProvider.initializationOptions(
                tsserverPath: URL(fileURLWithPath: tsserver)
            ))
            if !toolchain.nodeModulesVisible { limitations = [.dependenciesUnavailableOffline] }
        case .javascript:
            throw ExactError.unavailable("no remote exact analysis for JavaScript")
        }
        var inProject: [URL] = []
        if let python = pythonPath, python.hasPrefix(unitPath + "/") {
            inProject.append(unitURL.appendingPathComponent(String(python.dropFirst(unitPath.count + 1)))
                .deletingLastPathComponent().deletingLastPathComponent())
        }
        if language == .typescript {
            let packages = Set(snapshot.listFiles().compactMap { file -> String? in
                file.path == "package.json" ? ""
                    : file.path.hasSuffix("/package.json") ? String(file.path.dropLast("/package.json".count)) : nil
            })
            inProject += packages.map { unitURL.appendingPathComponent($0.isEmpty ? "node_modules" : $0 + "/node_modules") }
        }
        projectDependencyDirectories = inProject
        spec.dependencyFile = { [weak self] url in
            guard let self else { throw LSPError.connectionClosed }
            return (url, try self.readDependency(url))
        }
        let fields = ["launch", connection.cacheDigest, connection.remoteRoot, unitPath,
                      Self.languageName(language)!, pathPrefix, String(argv.count)] + argv
        let makeClient: @Sendable () throws -> LSPClient = { [connection, projectRoot, pythonPath] in
            let launch = connection.scriptLaunch(remoteExactScript, fields)
            return try LSPClient(
                executableURL: launch.executable,
                arguments: launch.arguments,
                configuration: pythonPath.map { ["python": ["pythonPath": $0]] } ?? [:],
                preamble: launch.preamble,
                uriRewrite: LSPURIRewrite(local: projectRoot, remote: connection.remoteRoot)
            )
        }
        let client = try makeClient()
        do {
            return try LSPLanguageSession.start(
                client: client,
                restartClient: makeClient,
                projectURL: unitURL,
                snapshot: snapshot,
                language: spec,
                requestTimeout: requestTimeout,
                closeGrace: closeGrace,
                attribution: ExactAttribution(
                    provider: spec.serverName == "typescript" ? "typescript-language-server" : spec.serverName,
                    toolVersion: toolVersion,
                    configFingerprint: profile.configFingerprint,
                    environmentFingerprint: profile.environmentFingerprint,
                    featureSelection: profile.featureSelection,
                    environment: ExactAnalysisEnvironment(trustMode: trustMode, limitations: limitations),
                    generatedAt: Date()
                )
            )
        } catch {
            client.close(grace: closeGrace)
            throw error
        }
    }

    /// A file a response names outside the snapshot: under the project
    /// (a `node_modules` or `.venv` the snapshot leaves out) by relative
    /// path, elsewhere only under the probed dependency roots.
    public func readDependency(_ url: URL) throws -> [UInt8] {
        let components = url.standardizedFileURL.pathComponents
        let root = projectRoot.pathComponents
        let bytes = if components.starts(with: root) {
            try connection.readFile(components.dropFirst(root.count).joined(separator: "/"))
        } else {
            try connection.readAbsolute(url.standardizedFileURL.path, toolchain.dependencyRoots)
        }
        guard let bytes else { throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: url.path]) }
        return bytes
    }
}

func remoteExactLastLine(_ output: [UInt8]) -> String? {
    String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline).last.map(String.init)
}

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
      (cd -- "$unit" && "$T" env GOMODCACHE GOROOT 2>/dev/null) | while IFS= read -r d; do [ -n "$d" ] && dep "$d"; done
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
