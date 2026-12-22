import CodeInsightCore
import CodeInsightGit
import CryptoKit
import Foundation

/// What a remote project's exact analysis needs from its ssh connection
/// (`SSHTransport`, which this module does not see).
public struct RemoteExactConnection: Sendable {
    public typealias RunScript = @Sendable (_ script: String, _ fields: [String]) throws -> (output: [UInt8], status: Int32)
    #if os(iOS)
    public typealias ScriptLaunch = @Sendable (_ script: String, _ fields: [String]) throws
        -> (read: FileHandle, write: FileHandle, errors: FileHandle?)
    #else
    public typealias ScriptLaunch = @Sendable (_ script: String, _ fields: [String])
        -> (executable: URL, arguments: [String], preamble: [UInt8])
    #endif

    /// The remote project directory.
    public let remoteRoot: String
    let runScript: RunScript
    let scriptLaunch: ScriptLaunch
    /// A file under `remoteRoot` by relative path; nil when it is gone.
    let readFile: @Sendable (String) throws -> [UInt8]?
    /// A file by absolute path, only under the given roots, and where links
    /// led; nil otherwise.
    let readAbsolute: @Sendable (String, [String]) throws -> (path: String, bytes: [UInt8])?

    public init(
        remoteRoot: String,
        runScript: @escaping RunScript,
        scriptLaunch: @escaping ScriptLaunch,
        readFile: @escaping @Sendable (String) throws -> [UInt8]?,
        readAbsolute: @escaping @Sendable (String, [String]) throws -> (path: String, bytes: [UInt8])?
    ) {
        self.remoteRoot = remoteRoot
        self.runScript = runScript
        self.scriptLaunch = scriptLaunch
        self.readFile = readFile
        self.readAbsolute = readAbsolute
    }

    /// The project's cache directory name under `<cache>/cairn/`.
    public var cacheDigest: String {
        #if os(iOS)
        let namespace = "cairn-ios/" + remoteRoot
        #else
        let namespace = remoteRoot
        #endif
        return SHA256.hash(data: Data(namespace.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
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
        case .javascript, .swift: []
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
        case .javascript, .swift: nil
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
        case .javascript, .swift:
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
            let rewrite = LSPURIRewrite(local: projectRoot, remote: connection.remoteRoot)
            let configuration: [String: Any] = pythonPath.map { ["python": ["pythonPath": $0]] } ?? [:]
            #if os(iOS)
            let handles = try connection.scriptLaunch(remoteExactScript, fields)
            return LSPClient(readHandle: handles.read, writeHandle: handles.write, errorReadHandle: handles.errors,
                             configuration: configuration, uriRewrite: rewrite)
            #else
            let launch = connection.scriptLaunch(remoteExactScript, fields)
            return try LSPClient(
                executableURL: launch.executable,
                arguments: launch.arguments,
                configuration: configuration,
                preamble: launch.preamble,
                uriRewrite: rewrite
            )
            #endif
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
            try connection.readAbsolute(url.standardizedFileURL.path, toolchain.dependencyRoots)?.bytes
        }
        guard let bytes else { throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: url.path]) }
        return bytes
    }

    /// For the AI tools: the probed dependency roots only, links followed on
    /// the host. What lies in the project (`node_modules`, `.venv`) is
    /// refused: project files are read without a check of where links lead.
    public var dependencyReader: DependencyReader {
        DependencyReader(isLocal: false) { [connection, projectRoot, roots = toolchain.dependencyRoots] path in
            guard !URL(fileURLWithPath: path).standardizedFileURL.pathComponents.starts(with: projectRoot.pathComponents) else {
                throw DependencyReader.Refused(description: "dependencies inside a remote project cannot be read yet")
            }
            guard let file = try connection.readAbsolute(path, roots) else { throw DependencyReader.Refused.notInstalled }
            return file
        }
    }
}

func remoteExactLastLine(_ output: [UInt8]) -> String? {
    String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline).last.map(String.init)
}
