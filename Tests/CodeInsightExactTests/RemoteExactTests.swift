import CodeInsightCore
import Foundation
import Testing

@testable import CodeInsightExact

@Test
func uriRewriteMapsOnlyTheProjectAndLeavesDataAlone() throws {
    let rewrite = LSPURIRewrite(
        local: URL(fileURLWithPath: "/Users/me/remotes/ab cd", isDirectory: true),
        remote: "/home/me/proj"
    )
    let message: [String: Any] = [
        "rootUri": "file:///Users/me/remotes/ab%20cd/",
        "params": [
            "textDocument": ["uri": "file:///Users/me/remotes/ab%20cd/src/a%40b.rs"],
            "other": "file:///Users/me/remotes/ab%20cdx/src/a.rs",
            "data": ["uri": "file:///Users/me/remotes/ab%20cd/kept.rs"],
            "text": "file:///Users/me/remotes/ab%20cd is prose",
        ],
    ]
    let out = rewrite.outgoing(message)
    #expect(out["rootUri"] as? String == "file:///home/me/proj/")
    let params = try #require(out["params"] as? [String: Any])
    #expect((params["textDocument"] as? [String: Any])?["uri"] as? String == "file:///home/me/proj/src/a@b.rs")
    #expect(params["other"] as? String == "file:///Users/me/remotes/ab%20cdx/src/a.rs")
    #expect((params["data"] as? [String: Any])?["uri"] as? String == "file:///Users/me/remotes/ab%20cd/kept.rs")

    let reply: [String: Any] = ["result": [
        ["uri": "file:///home/me/proj/src/a%40b.rs"],
        ["uri": "file:///home/me/proj2/x.rs"],
        ["uri": "file:///home/me/.cargo/registry/src/x.rs"],
    ]]
    let back = try #require(rewrite.incoming(reply)["result"] as? [[String: Any]])
    #expect(back.map { $0["uri"] as? String } == [
        "file:///Users/me/remotes/ab%20cd/src/a@b.rs",
        "file:///home/me/proj2/x.rs",
        "file:///home/me/.cargo/registry/src/x.rs",
    ])
}

@Test
func remoteToolchainParsesTheProbe() throws {
    let found = try RemoteToolchain.parse("""
    cache=/home/me/.cache/cairn/0123456789abcdef
    tool.rust-analyzer=/home/me/.cargo/bin/rust-analyzer
    version=rust-analyzer 1.99.1
    dep=/home/me/.cargo/registry/src
    dep=/home/me/.cargo/registry/src
    done=1
    """)
    #expect(found.tools == ["rust-analyzer": "/home/me/.cargo/bin/rust-analyzer"])
    #expect(found.dependencyRoots == ["/home/me/.cargo/registry/src"])
    #expect(found.cacheDirectory == "/home/me/.cache/cairn/0123456789abcdef")

    #expect(throws: RemoteExactUnavailable.sandboxMissing) { try RemoteToolchain.parse("cache=/c\nbwrap=missing\n") }
    #expect(throws: RemoteExactUnavailable.sandboxDenied("no userns")) {
        try RemoteToolchain.parse("bwrap=denied\nbwrapdetail=no userns\n")
    }
    #expect(throws: RemoteExactUnavailable.cacheUnwritable("/c")) { try RemoteToolchain.parse("unwritable=/c\n") }
    #expect(throws: RemoteExactUnavailable.typescriptOnlyInProject(usesMise: true)) {
        try RemoteToolchain.parse("mise=1\nmissing=tsserver\ntsserverinproject=1\ndone=1\n")
    }
    #expect(throws: RemoteExactUnavailable.toolsMissing(["node", "tsserver"], usesMise: false)) {
        try RemoteToolchain.parse("missing=node\nmissing=tsserver\ntsserverinproject=1\ndone=1\n")
    }
    // A probe cut short is a failure, not an empty toolchain.
    #expect(throws: RemoteExactUnavailable.probeFailed("tool.gopls=/x")) { try RemoteToolchain.parse("tool.gopls=/x\n") }

    #expect(RemoteExactUnavailable.typescriptOnlyInProject(usesMise: true).installCommand == "mise use -g npm:typescript")
    #expect(RemoteExactUnavailable.toolsMissing(["go", "gopls"], usesMise: false).installCommand
        == "go install golang.org/x/tools/gopls@latest")
}

@Test
func remoteDependencySetupIsACommandToCopy() throws {
    let unit = URL(fileURLWithPath: "/placeholder/app", isDirectory: true)
    let present: Set<String> = ["/placeholder/Cargo.lock", "/placeholder/app/requirements.txt"]
    let exists: (URL, Bool) -> Bool = { url, directory in !directory && present.contains(url.path) }
    let rust = try #require(DependencySetup.suggestion(language: .rust, unitRoot: unit, exists: exists))
    #expect(rust.command == "cargo fetch --locked")
    let remote = rust.onRemote(host: "bots", directory: "/home/me/it's")
    // sh splits it back into ssh's arguments, then the remote shell's.
    #expect(remote.command.hasPrefix("ssh -t "))
    let words = try shellWords(String(remote.command.dropFirst("ssh -t ".count)))
    #expect(words.count == 2 && words.first == "bots")
    let inner = words.last ?? ""
    #expect(inner.hasPrefix("cd ") && inner.hasSuffix(" && cargo fetch --locked"))
    #expect(try shellWords(String(inner.dropFirst(3).dropLast(" && cargo fetch --locked".count)))
        == ["/home/me/it's"])
    #expect(!remote.runsInApp)
    #expect(remote.directory.path == "/home/me/it's")
    let python = try #require(DependencySetup.suggestion(language: .python, unitRoot: unit, exists: exists))
    #expect(python.command.hasSuffix("pip install -r requirements.txt"))
}

private func shellWords(_ text: String) throws -> [String] {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", #"eval "set -- $1"; printf '%s\0' "$@""#, "sh", text]
    process.standardOutput = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
}

/// A server behind a fake connection: it sees remote URIs only, its first
/// input line is the launch preamble, and a dependency it names is read
/// through the connection, never from this Mac.
@Test
func remoteSessionRewritesURIsAndReadsDependenciesOverTheConnection() throws {
    let local = FileManager.default.temporaryDirectory
        .appendingPathComponent("remote-exact-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: local) }
    try Data("x = lib()\n".utf8).write(to: local.appendingPathComponent("main.py"))
    let log = local.appendingPathComponent("server.log")
    let server = local.appendingPathComponent("server.py")
    try Data(#"""
    import json, sys
    log = open(sys.argv[1], "w")
    log.write("preamble=" + sys.stdin.buffer.readline().decode().strip() + "\n"); log.flush()
    def send(obj):
        body = json.dumps(obj).encode()
        sys.stdout.buffer.write(b"Content-Length: %d\r\n\r\n" % len(body) + body); sys.stdout.buffer.flush()
    while True:
        length = None
        while True:
            line = sys.stdin.buffer.readline()
            if not line: sys.exit(0)
            if not line.strip(): break
            if line.lower().startswith(b"content-length:"): length = int(line.split(b":")[1])
        m = json.loads(sys.stdin.buffer.read(length))
        p = m.get("params") or {}
        log.write("%s %s\n" % (m.get("method"), p.get("rootUri") or (p.get("textDocument") or {}).get("uri", ""))); log.flush()
        if m.get("method") == "initialize":
            send({"jsonrpc": "2.0", "id": m["id"], "result": {"capabilities": {"definitionProvider": True}}})
        elif m.get("method") == "textDocument/definition":
            r = {"start": {"line": 0, "character": 4}, "end": {"line": 0, "character": 7}}
            send({"jsonrpc": "2.0", "id": m["id"], "result": [
                {"uri": "file:///remote/proj/main.py", "range": r},
                {"uri": "file:///deps/lib.pyi", "range": r}]})
        elif m.get("method") == "shutdown":
            send({"jsonrpc": "2.0", "id": m["id"], "result": None})
        elif m.get("method") == "exit":
            sys.exit(0)
        elif "id" in m:
            send({"jsonrpc": "2.0", "id": m["id"], "result": None})
    """#.utf8).write(to: server)

    let connection = RemoteExactConnection(
        remoteRoot: "/remote/proj",
        runScript: { _, fields in
            #expect(fields.prefix(5) == ["probe", fields[1], "/remote/proj", "/remote/proj", "python"])
            return (Array("tool.node=/r/bin/node\ntool.pyright-langserver=/r/bin/pls\ndep=/deps\ndone=1\n".utf8), 0)
        },
        scriptLaunch: { _, fields in
            #expect(fields == ["launch", fields[1], "/remote/proj", "/remote/proj", "python", "/r/bin", "2",
                               "/r/bin/pls", "--stdio"])
            return (URL(fileURLWithPath: "/usr/bin/python3"), [server.path, log.path], Array("PRE\n".utf8))
        },
        readFile: { _ in nil },
        readAbsolute: { path, roots in
            path == "/deps/lib.pyi" && roots == ["/deps"] ? ("/deps/real.pyi", Array("def lib(): ...\n".utf8)) : nil
        }
    )
    let provider = try RemoteExactProvider(language: .python, connection: connection, projectRoot: local, unitPrefix: "")
    // The AI tools judge a file by the name its links lead to.
    #expect(try provider.dependencyReader.read("/deps/lib.pyi").path == "/deps/real.pyi")
    #expect(throws: DependencyReader.Refused.self) { try provider.dependencyReader.read("/etc/passwd") }
    #expect(throws: DependencyReader.Refused.self) {
        try provider.dependencyReader.read(local.appendingPathComponent("node_modules/a.pyi").path)
    }
    let snapshot = try DirectorySnapshot(root: local, files: ["main.py"])
    let session = try provider.prepare(
        snapshot: snapshot,
        profile: ExactProfileKey(snapshot: snapshot, language: .python),
        trustMode: .safe
    )
    defer { session.close() }
    guard case let .completed(targets) = try session.definition(file: "main.py", byteOffset: 4) else {
        Issue.record("definition did not complete")
        return
    }
    #expect(targets.map(\.location.file) == ["main.py", "/deps/lib.pyi"])
    #expect(targets.map(\.location.byteOffset) == [4, 4])
    let seen = try String(contentsOf: log, encoding: .utf8)
    #expect(seen.hasPrefix("preamble=PRE\ninitialize file:///remote/proj"))
    #expect(seen.contains("textDocument/didOpen file:///remote/proj/main.py"))
    #expect(!seen.contains(local.path))
}
