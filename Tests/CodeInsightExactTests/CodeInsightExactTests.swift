import CProcessGuard
import CProcessGuardTestSupport
import CodeInsightCore
import CodeInsightGit
import Darwin
import Foundation
import Testing

@testable import CodeInsightExact

@Test
func typeScriptLanguageServerProviderNegotiatesMaximumIntersectionAndSafeOptions() throws {
    #expect(
        TypeScriptLanguageServerProvider.supportedCapabilities
            == [.definition, .implementations, .callHierarchy, .references, .hover, .typeDefinition]
    )
    let canonicalPath = "/opt/homebrew/lib/node_modules/typescript/bin/tsserver.js"
    let canonicalOptions = TypeScriptLanguageServerProvider.initializationOptions(
        tsserverPath: URL(fileURLWithPath: canonicalPath)
    )
    let canonicalTSServer = canonicalOptions["tsserver"] as? [String: Any]
    #expect(canonicalTSServer?["path"] as? String == canonicalPath)
    #expect(canonicalTSServer?["logVerbosity"] as? String == "off")
    #expect(canonicalTSServer?["trace"] as? String == "off")
    #expect(canonicalTSServer?["useSyntaxServer"] as? String == "never")
    #expect(canonicalOptions["disableAutomaticTypingAcquisition"] as? Bool == true)
    #expect((canonicalOptions["plugins"] as? [String])?.isEmpty == true)

    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("// 你😀\nexport function target() {}\n".utf8)
        .write(to: root.appendingPathComponent("main.ts"))
    let snapshot = try DirectorySnapshot(root: root, files: ["main.ts"])
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let mainURI = root.appendingPathComponent("main.ts").absoluteString
    let hierarchyItem: [String: Any] = [
        "name": "target",
        "kind": 12,
        "uri": mainURI,
        "range": lspRange(line: 1, character: 0),
        "selectionRange": lspRange(line: 1, character: 16),
    ]
    let server = TypeScriptFakeServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        requestResponder: { method, _ in
            switch method {
            case "textDocument/implementation":
                return .result([[
                    "uri": mainURI,
                    "range": lspRange(line: 1, character: 16),
                ]])
            case "textDocument/prepareCallHierarchy":
                return .result([hierarchyItem])
            case "callHierarchy/incomingCalls":
                return .result([[
                    "from": hierarchyItem,
                    "fromRanges": [lspRange(line: 1, character: 7)],
                ]])
            case "callHierarchy/outgoingCalls":
                return .result([[
                    "to": hierarchyItem,
                    "fromRanges": [lspRange(line: 1, character: 23)],
                ]])
            default:
                return .useDefault
            }
        },
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    let session = try LSPLanguageSession.start(
        client: client,
        restartClient: { throw ExactError.unavailable("fake restart unavailable") },
        projectURL: root,
        snapshot: snapshot,
        language: .typeScript(initializationOptions: canonicalOptions),
        requestTimeout: 5,
        closeGrace: 5,
        attribution: exactTestAttribution(provider: "fake-typescript")
    )
    defer {
        session.close()
        _ = done.wait(timeout: .now() + 5)
    }

    #expect(
        session.negotiatedCapabilities
            == [.definition, .implementations, .references, .callHierarchy]
    )
    #expect(server.initializationTSServerPath
        == canonicalPath)
    let options = server.initializationOptions as? [String: Any]
    let tsserver = options?["tsserver"] as? [String: Any]
    #expect(tsserver?["path"] as? String
        == canonicalPath)
    #expect(tsserver?["logVerbosity"] as? String == "off")
    #expect(tsserver?["trace"] as? String == "off")
    #expect(tsserver?["useSyntaxServer"] as? String == "never")
    #expect(options?["disableAutomaticTypingAcquisition"] as? Bool == true)
    #expect((options?["plugins"] as? [String])?.isEmpty == true)

    let bytes = try snapshot.readBytes(path: "main.ts")
    #expect(try #require(LSPPositionMap(utf8: bytes)).position(
        forByteOffset: 10
    ) == LSPPosition(line: 0, character: 6))

    let definition = try session.definition(file: "main.ts", byteOffset: 10)
    guard case .completed(let targets) = definition else {
        Issue.record("TypeScript definition did not complete")
        return
    }
    #expect(targets.first?.location.file == "main.ts")
    #expect(server.receivedLanguageIDs == ["typescript"])
    #expect(server.definedPositions.first?["character"] as? Int == 6)

    let references = try session.references(
        file: "main.ts",
        byteOffset: 10,
        includeDeclaration: true
    )
    #expect(references?.count == 1)
    #expect(references?.first?.byteOffset == 0)
    #expect(server.referencesPositions.first?["character"] as? Int == 6)

    let implementations = try #require(try session.implementations(
        file: "main.ts",
        byteOffset: 10
    ))
    #expect(implementations.count == 1)
    #expect(implementations[0].file == "main.ts")

    let items = try #require(try session.prepareCallHierarchy(
        file: "main.ts",
        byteOffset: 10
    ))
    #expect(items.count == 1)
    #expect(items[0].name == "target")
    let incoming = try #require(try session.incomingCalls(item: items[0]))
    #expect(incoming.count == 1)
    #expect(incoming[0].item.name == "target")
    #expect(incoming[0].callSites.first?.line == 2)
    let outgoing = try #require(try session.outgoingCalls(item: items[0]))
    #expect(outgoing.count == 1)
    #expect(outgoing[0].item.name == "target")
    #expect(outgoing[0].callSites.first?.line == 2)
}

@Test
func typeScriptProviderFinderFindsExternalStandardDirsAndExcludesProjectLocal() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project", isDirectory: true)
    try FileManager.default.createDirectory(
        at: project,
        withIntermediateDirectories: true
    )
    let markerPath = root.appendingPathComponent("marker-ran")
    for name in [
        "node", "typescript-language-server", "tsserver",
        "typescript-language-server.js",
    ] {
        let marker = project.appendingPathComponent(name)
        try Data("#!/bin/sh\necho marker >> \"$CODEINSIGHT_MARKER_OUTPUT\"\n".utf8)
            .write(to: marker)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: marker.path
        )
    }
    let alias = root.appendingPathComponent("alias", isDirectory: true)
    try FileManager.default.createSymbolicLink(
        atPath: alias.path,
        withDestinationPath: project.path
    )
    for path in [
        project.path,
        alias.path,
        project.appendingPathComponent("bin").path,
    ] {
        if let found = TypeScriptLanguageServerProvider.findExecutable(
            named: "node",
            projectURL: project,
            environment: ["PATH": path]
        ) {
            do {
                try TypeScriptLanguageServerProvider.requireOutsideProject(
                    found,
                    projectURL: project
                )
            } catch {
                Issue.record("TS finder returned project-local candidate: \(found.path)")
            }
        }
        #expect(!FileManager.default.fileExists(atPath: markerPath.path))
    }

    let foundStandard = TypeScriptLanguageServerProvider.findExecutable(
        named: "node",
        projectURL: project,
        environment: ["PATH": ""]
    )
    #expect(foundStandard != nil)
}

@Test
func typeScriptProviderConstructorRejectsProjectLocalToolchainBeforeLaunch() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project", isDirectory: true)
    try FileManager.default.createDirectory(
        at: project,
        withIntermediateDirectories: true
    )
    for name in [
        "node", "typescript-language-server", "tsserver.js", "package.json",
    ] {
        let path = project.appendingPathComponent(name)
        try Data("x".utf8).write(to: path)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: path.path
        )
    }
    let server = project.appendingPathComponent("typescript-language-server")
    let tsserver = project.appendingPathComponent("tsserver.js")
    let package = project.appendingPathComponent("package.json")
    let outsideNode = URL(fileURLWithPath: "/usr/bin/node")
    for nodeURL in [project.appendingPathComponent("node"), outsideNode] {
        do {
            _ = try TypeScriptLanguageServerProvider(
                projectURL: project,
                nodeURL: nodeURL,
                languageServerURL: server,
                tsserverURL: tsserver,
                typescriptPackageURL: package
            )
            Issue.record("Expected TS constructor to reject project-local toolchain")
        } catch ExactError.unavailable {
            // expected
        }
    }
}

@Test
func typeScriptProviderConstructorRejectsMissingExternalToolchainFiles() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project", isDirectory: true)
    try FileManager.default.createDirectory(
        at: project,
        withIntermediateDirectories: true
    )
    let node = URL(fileURLWithPath: "/usr/bin/node")
    let server = root.appendingPathComponent("typescript-language-server")
    try Data("#!/bin/sh\n".utf8).write(to: server)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o755],
        ofItemAtPath: server.path
    )
    let missingTsserver = root.appendingPathComponent("typescript/lib/tsserver.js")
    let missingPackage = root.appendingPathComponent("typescript/package.json")
    do {
        _ = try TypeScriptLanguageServerProvider(
            projectURL: project,
            nodeURL: node,
            languageServerURL: server,
            tsserverURL: missingTsserver,
            typescriptPackageURL: missingPackage
        )
        Issue.record("Expected missing tsserver to be unavailable early")
    } catch ExactError.unavailable {
        // expected
    }
}

@Test
func typeScriptProviderRejectsSymlinksResolvingInsideProject() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project", isDirectory: true)
    try FileManager.default.createDirectory(
        at: project,
        withIntermediateDirectories: true
    )
    let bin = root.appendingPathComponent("bin", isDirectory: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    let projectNode = project.appendingPathComponent("node")
    try Data("#!/bin/sh\n".utf8).write(to: projectNode)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o755],
        ofItemAtPath: projectNode.path
    )
    for (externalName, projectName) in [
        ("node", "node"),
        ("typescript-language-server", "typescript-language-server"),
        ("typescript-language-server.js", "typescript-language-server.js"),
        ("package.json", "package.json"),
    ] {
        let external = bin.appendingPathComponent(externalName)
        try? FileManager.default.removeItem(at: external)
        try FileManager.default.createSymbolicLink(
            atPath: external.path,
            withDestinationPath: project.appendingPathComponent(projectName).path
        )
        if externalName != "package.json" {
            try Data("x".utf8).write(to: project.appendingPathComponent(projectName))
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: project.appendingPathComponent(projectName).path
            )
        } else {
            try Data("{\"version\":\"1\"}\n".utf8)
                .write(to: project.appendingPathComponent(projectName))
        }
    }

    let sentinel = URL(fileURLWithPath: "/usr/bin/node")
    for (candidate, label) in [
        (bin.appendingPathComponent("node"), "node"),
        (bin.appendingPathComponent("typescript-language-server.js"), "cli"),
        (bin.appendingPathComponent("package.json"), "package"),
        (bin.appendingPathComponent("typescript-language-server"), "server"),
    ] {
        do {
            try TypeScriptLanguageServerProvider.requireOutsideProject(
                candidate,
                projectURL: project
            )
            Issue.record("expected \(label) symlink to project-local to be rejected")
        } catch ExactError.unavailable {
            // expected
        }
    }
    let finder = TypeScriptLanguageServerProvider.findExecutable(
        named: "node",
        projectURL: project,
        environment: ["PATH": bin.path]
    )
    #expect(finder == nil)
    do {
        _ = try TypeScriptLanguageServerProvider(
            projectURL: project,
            nodeURL: sentinel,
            languageServerURL: bin.appendingPathComponent("typescript-language-server.js"),
            tsserverURL: bin.appendingPathComponent("typescript-language-server.js"),
            typescriptPackageURL: bin.appendingPathComponent("package.json")
        )
        Issue.record("expected constructor to reject symlinked project-local TLS")
    } catch ExactError.unavailable {
        // expected
    }
}

@Test
func typeScriptTsserverURLDerivesFromNestedNodeModulesRoot() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let nodeModules = root
        .appendingPathComponent(
            "hostedtoolcache/node/26.7.0/arm64/lib/node_modules",
            isDirectory: true
        )
    let typescript = nodeModules
        .appendingPathComponent("typescript/lib", isDirectory: true)
    try FileManager.default.createDirectory(
        at: typescript,
        withIntermediateDirectories: true
    )
    let tsserver = typescript.appendingPathComponent("tsserver.js")
    try Data("x".utf8).write(to: tsserver)

    let languageServer = nodeModules
        .appendingPathComponent("typescript-language-server/lib/cli.mjs")
    let found = try #require(
        TypeScriptLanguageServerProvider.tsserverURL(
            fromLanguageServer: languageServer
        )
    )
    #expect(found.path == tsserver.path)
}

@Test
func typeScriptSessionUsesTSReactLanguageIDForDidOpen() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("export const view = <div />\n".utf8)
        .write(to: root.appendingPathComponent("view.tsx"))
    let snapshot = try DirectorySnapshot(root: root, files: ["view.tsx"])
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let server = TypeScriptFakeServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    let session = try LSPLanguageSession.start(
        client: client,
        restartClient: { throw ExactError.unavailable("fake restart unavailable") },
        projectURL: root,
        snapshot: snapshot,
        language: .typeScript(initializationOptions: [:]),
        requestTimeout: 5,
        closeGrace: 5,
        attribution: exactTestAttribution(provider: "fake-typescript")
    )
    defer {
        session.close()
        _ = done.wait(timeout: .now() + 5)
    }

    _ = try session.definition(file: "view.tsx", byteOffset: 0)
    #expect(server.receivedLanguageIDs == ["typescriptreact"])
}

@Test
func typeScriptSessionRejectsMissingDefinitionCapability() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("export function target() {}\n".utf8)
        .write(to: root.appendingPathComponent("main.ts"))
    let snapshot = try DirectorySnapshot(root: root, files: ["main.ts"])
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let server = TypeScriptFakeServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        definitionProvider: false,
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )

    do {
        _ = try LSPLanguageSession.start(
            client: client,
            restartClient: { throw ExactError.unavailable("fake restart unavailable") },
            projectURL: root,
            snapshot: snapshot,
            language: .typeScript(initializationOptions: [:]),
            requestTimeout: 5,
            closeGrace: 5,
            attribution: exactTestAttribution(provider: "fake-typescript")
        )
        Issue.record("expected TypeScript missing definition to be unavailable")
    } catch ExactError.unavailable(let reason) {
        #expect(reason.contains("definition and references"))
    }
    _ = done.wait(timeout: .now() + 5)
}

@Test
func typeScriptSessionRejectsMissingReferencesCapability() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("export function target() {}\n".utf8)
        .write(to: root.appendingPathComponent("main.ts"))
    let snapshot = try DirectorySnapshot(root: root, files: ["main.ts"])
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let server = TypeScriptFakeServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        referencesProvider: false,
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )

    do {
        _ = try LSPLanguageSession.start(
            client: client,
            restartClient: { throw ExactError.unavailable("fake restart unavailable") },
            projectURL: root,
            snapshot: snapshot,
            language: .typeScript(initializationOptions: [:]),
            requestTimeout: 5,
            closeGrace: 5,
            attribution: exactTestAttribution(provider: "fake-typescript")
        )
        Issue.record("Expected TypeScript missing references to be unavailable")
    } catch ExactError.unavailable(let reason) {
        #expect(reason.contains("definition and references"))
    }
    _ = done.wait(timeout: .now() + 5)
}

@Test
func typeScriptSessionRejectsDisallowedTypeScriptPathsBeforeAnyRequest() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    for name in [
        "decl.d.ts", "module.mts", "common.cts",
        "legacy.js", "legacy.jsx", "Mixed.TS",
    ] {
        try Data("export const value = 1\n".utf8)
            .write(to: root.appendingPathComponent(name))
    }
    let snapshot = try DirectorySnapshot(
        root: root,
        files: [
            "decl.d.ts", "module.mts", "common.cts",
            "legacy.js", "legacy.jsx", "Mixed.TS",
        ]
    )
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let server = TypeScriptFakeServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    let session = try LSPLanguageSession.start(
        client: client,
        restartClient: { throw ExactError.unavailable("fake restart unavailable") },
        projectURL: root,
        snapshot: snapshot,
        language: .typeScript(initializationOptions: [:]),
        requestTimeout: 5,
        closeGrace: 5,
        attribution: exactTestAttribution(provider: "fake-typescript")
    )
    defer {
        session.close()
        _ = done.wait(timeout: .now() + 5)
    }

    for path in [
        "decl.d.ts", "module.mts", "common.cts",
        "legacy.js", "legacy.jsx", "Mixed.TS",
    ] {
        do {
            _ = try session.definition(file: path, byteOffset: 0)
            Issue.record("Expected invalid TypeScript path rejected: \(path)")
        } catch ExactError.invalidPath {
            // expected
        }
    }
    #expect(server.receivedLanguageIDs.isEmpty)
}

@Test
func typeScriptSessionRestartsOnceThenExhaustsAndIsUnavailable() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("export function target() {}\n".utf8)
        .write(to: root.appendingPathComponent("main.ts"))
    let snapshot = try DirectorySnapshot(root: root, files: ["main.ts"])
    let firstClientToServer = Pipe()
    let firstServerToClient = Pipe()
    let firstDone = DispatchSemaphore(value: 0)
    let firstServer = TypeScriptFakeServer(
        input: firstClientToServer.fileHandleForReading,
        output: firstServerToClient.fileHandleForWriting,
        done: { firstDone.signal() }
    )
    firstServer.start()
    let firstClient = LSPClient(
        readHandle: firstServerToClient.fileHandleForReading,
        writeHandle: firstClientToServer.fileHandleForWriting
    )
    let restartCounter = NSLockedCounter()
    let session = try LSPLanguageSession.start(
        client: firstClient,
        restartClient: {
            restartCounter.increment()
            let secondClientToServer = Pipe()
            let secondServerToClient = Pipe()
            let secondServer = TypeScriptFakeServer(
                input: secondClientToServer.fileHandleForReading,
                output: secondServerToClient.fileHandleForWriting,
                closeOutputAfterInitialize: true,
                done: {}
            )
            secondServer.start()
            return LSPClient(
                readHandle: secondServerToClient.fileHandleForReading,
                writeHandle: secondClientToServer.fileHandleForWriting
            )
        },
        projectURL: root,
        snapshot: snapshot,
        language: .typeScript(initializationOptions: [:]),
        requestTimeout: 0.2,
        closeGrace: 0.05,
        attribution: exactTestAttribution(provider: "fake-typescript")
    )
    defer { session.close() }
    // The failed server closes its own output. The client owns its pipe endpoints.
    try firstServerToClient.fileHandleForWriting.close()

    do {
        _ = try session.definition(file: "main.ts", byteOffset: 0)
        Issue.record("expected TypeScript unavailable after restart exhaustion")
    } catch ExactError.unavailable(let detail) {
        #expect(detail.contains("typescript restart exhausted")
            || detail.contains("typescript restart failed"))
        #expect(restartCounter.value == 1)
        if case .unavailable(let reason) = session.readiness {
            #expect(reason.contains("typescript restart"))
        } else {
            Issue.record("expected TypeScript session unavailable after second crash")
        }
    }
    _ = firstDone.wait(timeout: .now() + 5)
}

/// The first server is a real process: it answers `initialize`, closes
/// stdout (the next request sees a closed connection) and exits only when
/// the restart closes it, so its termination callback fires mid-restart.
@Test(.timeLimit(.minutes(1)))
func sessionStaysReadyAfterRestartWhenOldServerExitsDuringRestart() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("export function target() {}\n".utf8)
        .write(to: root.appendingPathComponent("main.ts"))
    let snapshot = try DirectorySnapshot(root: root, files: ["main.ts"])
    let initializeResponse = root.appendingPathComponent("initialize.lsp")
    try LSPFraming.encode([
        "jsonrpc": "2.0", "id": 1,
        "result": ["capabilities": [
            "definitionProvider": true, "referencesProvider": true,
        ]],
    ]).write(to: initializeResponse)
    let firstClient = try LSPClient(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: [
            "-c", "head -c 1 >/dev/null; cat \"$1\"; exec 1>&-; exec sleep 30",
            "sh", initializeResponse.path,
        ]
    )
    let session = try LSPLanguageSession.start(
        client: firstClient,
        restartClient: {
            let clientToServer = Pipe()
            let serverToClient = Pipe()
            TypeScriptFakeServer(
                input: clientToServer.fileHandleForReading,
                output: serverToClient.fileHandleForWriting,
                done: {}
            ).start()
            return LSPClient(
                readHandle: serverToClient.fileHandleForReading,
                writeHandle: clientToServer.fileHandleForWriting
            )
        },
        projectURL: root,
        snapshot: snapshot,
        language: .typeScript(initializationOptions: [:]),
        requestTimeout: 5,
        closeGrace: 0.05,
        attribution: exactTestAttribution(provider: "fake-typescript")
    )
    defer { session.close() }

    let first = try session.definition(file: "main.ts", byteOffset: 0)
    guard case .completed(let targets) = first else {
        Issue.record("expected the restarted server to answer, got \(first)")
        return
    }
    #expect(targets.count == 1)
    #expect(!firstClient.isRunning, "the old server exited during the restart")
    #expect(session.readiness == .ready)
    let second = try session.definition(file: "main.ts", byteOffset: 0)
    guard case .completed = second else {
        Issue.record("expected a later request to reach the restarted server, got \(second)")
        return
    }
}

@Test
func typeScriptBatchCancelAllowsNewRequestAndDoesNotPublishLateResult() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("export function target() {}\n".utf8)
        .write(to: root.appendingPathComponent("main.ts"))
    let snapshot = try DirectorySnapshot(root: root, files: ["main.ts"])
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let responses = CancellationResponseState(
        successURI: root.appendingPathComponent("main.ts").absoluteString
    )
    let server = TypeScriptFakeServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        requestResponder: { method, _ in
            method == "textDocument/definition"
                ? responses.next() : .useDefault
        },
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    let session = try LSPLanguageSession.start(
        client: client,
        restartClient: { throw ExactError.unavailable("fake restart unavailable") },
        projectURL: root,
        snapshot: snapshot,
        language: .typeScript(initializationOptions: [:]),
        requestTimeout: 5,
        closeGrace: 5,
        attribution: exactTestAttribution(provider: "fake-typescript")
    )
    defer {
        session.close()
        _ = done.wait(timeout: .now() + 5)
    }
    let batch = ExactRequestBatch()
    let cancellationFailures = NSLockedCounter()
    let staleDone = DispatchGroup()
    for _ in 0..<2 {
        staleDone.enter()
        Thread.detachNewThread {
            defer { staleDone.leave() }
            let result = Result {
                try session.definition(
                    file: "main.ts",
                    byteOffset: 0,
                    batch: batch
                )
            }
            if case .success(.cancelled) = result {} else {
                cancellationFailures.increment()
            }
        }
    }
    #expect(waitUntil("first TypeScript batch request starts", timeout: 1) {
        responses.count == 1
    })
    session.cancel(batch: batch)
    #expect(staleDone.wait(timeout: .now() + 1) == .success)
    #expect(cancellationFailures.value == 0)

    let current = try session.definition(file: "main.ts", byteOffset: 0)
    guard case .completed = current else {
        Issue.record("new TypeScript request after batch cancel did not complete")
        return
    }
    #expect(responses.count == 2)
}

@Test
func executablePathScanIncludesStandardAbsoluteDirectoriesOnEmptyPath() {
    let directories = executableSearchDirectories(
        environment: ["PATH": ""],
        projectRoot: nil
    )

    #expect(directories.map(\.path).contains("/opt/homebrew/bin"))
    #expect(directories.map(\.path).contains("/usr/local/bin"))
}

@Test
func executablePathScanExcludesCanonicalProjectAndAliasDirectories() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project", isDirectory: true)
    try FileManager.default.createDirectory(
        at: project,
        withIntermediateDirectories: true
    )
    let alias = root.appendingPathComponent("alias", isDirectory: true)
    try FileManager.default.createSymbolicLink(
        atPath: alias.path,
        withDestinationPath: project.path
    )
    try Data("".utf8).write(
        to: project.appendingPathComponent("pyright-langserver")
    )

    let directories = executableSearchDirectories(
        environment: [
            "PATH": [
                project.path,
                alias.path,
                project.appendingPathComponent("sub").path,
                "/usr/local/bin",
            ].joined(separator: ":")
        ],
        projectRoot: project
    )

    let canonicalProject = project.resolvingSymlinksInPath().path
    #expect(directories.map { $0.resolvingSymlinksInPath().path }
        .filter { $0 == canonicalProject || $0.hasPrefix(canonicalProject + "/") }
        .isEmpty)
    #expect(directories.map(\.path).contains("/usr/local/bin"))
}

@Test
func sanitizedChildPathUsesCanonicalDirectories() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project", isDirectory: true)
    let out = root.appendingPathComponent("out", isDirectory: true)
    try FileManager.default.createDirectory(
        at: project,
        withIntermediateDirectories: true
    )
    try FileManager.default.createDirectory(
        at: out,
        withIntermediateDirectories: true
    )
    let alias = root.appendingPathComponent("alias", isDirectory: true)
    try FileManager.default.createSymbolicLink(
        atPath: alias.path,
        withDestinationPath: out.path
    )

    let clean = sanitizedChildEnvironment(
        [
            "PATH": [alias.path, project.path].joined(separator: ":"),
            "PYTHONPATH": "delete-me",
            "NODE_OPTIONS": "delete-me",
        ],
        projectRoot: project
    )

    #expect(clean["PYTHONPATH"] == nil)
    #expect(clean["NODE_OPTIONS"] == nil)
    #expect(!(clean["PATH"] ?? "").contains(project.path))
    #expect(!(clean["PATH"] ?? "").contains(alias.path))
    #expect((clean["PATH"] ?? "").contains(out.resolvingSymlinksInPath().path))
    #expect(clean["PYTHONNOUSERSITE"] == "1")
    #expect(clean["PYTHONDONTWRITEBYTECODE"] == "1")
    #expect(clean["PYTHONSAFEPATH"] == "1")
}

@Test
func pyrightSessionNegotiatesOnlySupportedCapabilitiesAndKeepsOfflineLimitation()
    throws
{
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("def target():\n    pass\n\nx = target()\n".utf8)
        .write(to: root.appendingPathComponent("main.py"))
    let snapshot = try DirectorySnapshot(
        root: root,
        files: ["main.py"]
    )
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let server = PyrightFakeServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        implementationProvider: true,
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    let profile = ExactProfileKey(
        language: .python,
        configFingerprint: "config",
        environmentFingerprint: ""
    )
    let session = try LSPLanguageSession.start(
        client: client,
        restartClient: { throw ExactError.unavailable("fake restart unavailable") },
        projectURL: root,
        snapshot: snapshot,
        language: .pyright,
        requestTimeout: 5,
        closeGrace: 5,
        attribution: ExactAttribution(
            provider: "fake-pyright",
            toolVersion: "fake",
            configFingerprint: profile.configFingerprint,
            environmentFingerprint: profile.environmentFingerprint,
            environment: ExactAnalysisEnvironment(
                trustMode: .safe,
                limitations: [.dependenciesUnavailableOffline]
            ),
            generatedAt: Date(timeIntervalSince1970: 0)
        )
    )
    defer {
        session.close()
        _ = done.wait(timeout: .now() + 5)
    }
    #expect(session.negotiatedCapabilities == [.definition, .references, .callHierarchy])
    #expect(!session.negotiatedCapabilities.contains(.implementations))
    let definition = try session.definition(file: "main.py", byteOffset: 0)
    guard case .completed(let targets) = definition else {
        Issue.record("pyright definition did not complete")
        return
    }
    #expect(targets.first?.location.file == "main.py")
    #expect(session.attribution.environment.limitations.contains(.dependenciesUnavailableOffline))
    #expect(session.attribution.environment.trustMode == .safe)
    #expect(server.receivedLanguageID == "python")
}

@Test
func pyrightDefinitionCompletesWithoutServerStatusNotification() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("def target():\n    pass\n\ntarget()\n".utf8)
        .write(to: root.appendingPathComponent("main.py"))
    let snapshot = try DirectorySnapshot(root: root, files: ["main.py"])
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let server = PyrightFakeServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        implementationProvider: false,
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    let session = try LSPLanguageSession.start(
        client: client,
        restartClient: { throw ExactError.unavailable("fake restart unavailable") },
        projectURL: root,
        snapshot: snapshot,
        language: .pyright,
        requestTimeout: 2,
        closeGrace: 2,
        attribution: exactTestAttribution(provider: "fake-pyright")
    )
    defer {
        session.close()
        _ = done.wait(timeout: .now() + 5)
    }

    let result = try session.definition(file: "main.py", byteOffset: 0)
    guard case .completed = result else {
        Issue.record("pyright definition should complete")
        return
    }
    #expect(server.serverStatusSent == 0)
}

@Test
func pyrightInterpreterIdentityChangesWithCanonicalPathOrVersion() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project", isDirectory: true)
    let binA = root.appendingPathComponent("bin-a", isDirectory: true)
    let binB = root.appendingPathComponent("bin-b", isDirectory: true)
    try FileManager.default.createDirectory(
        at: project,
        withIntermediateDirectories: true
    )
    for bin in [binA, binB] {
        try FileManager.default.createDirectory(
            at: bin,
            withIntermediateDirectories: true
        )
    }
    func makeExec(_ bin: URL, version: String) throws {
        let url = bin.appendingPathComponent("python3")
        try Data("#!/bin/sh\nprintf 'Python \(version)\\n'\n".utf8)
            .write(to: url)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: url.path
        )
    }
    try makeExec(binA, version: "3.12.0")
    try makeExec(binB, version: "3.13.0")

    let identityA = PyrightProvider.interpreterIdentity(
        projectURL: project,
        cacheURL: root.appendingPathComponent("cache-a"),
        environment: ["PATH": binA.path]
    )
    let identityB = PyrightProvider.interpreterIdentity(
        projectURL: project,
        cacheURL: root.appendingPathComponent("cache-b"),
        environment: ["PATH": binB.path]
    )

    #expect(identityA.contains(binA.resolvingSymlinksInPath().path))
    #expect(identityB.contains(binB.resolvingSymlinksInPath().path))
    #expect(identityA != identityB)
}

@Test
func pyrightBaseEnvironmentAlwaysCarriesOfflineLimitationForNoneDiagnostics()
    throws
{
    let environment = PyrightProvider.baseEnvironment(trustMode: .safe)
    #expect(
        environment.limitations.contains(.dependenciesUnavailableOffline)
    )
}

@Test
func pyrightReferencesAndCallHierarchyUseSharedParsers() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("main.py")
    try Data("def target():\n    pass\n\nx = target()\n\ndef caller():\n    target()\n".utf8)
        .write(to: file)
    let snapshot = try DirectorySnapshot(root: root, files: ["main.py"])
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let server = PyrightFakeServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        implementationProvider: false,
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    let session = try LSPLanguageSession.start(
        client: client,
        restartClient: { throw ExactError.unavailable("fake restart unavailable") },
        projectURL: root,
        snapshot: snapshot,
        language: .pyright,
        requestTimeout: 5,
        closeGrace: 5,
        attribution: ExactAttribution(
            provider: "fake-pyright",
            toolVersion: "fake",
            configFingerprint: "config",
            environmentFingerprint: "",
            environment: ExactAnalysisEnvironment(
                trustMode: .safe,
                limitations: [.dependenciesUnavailableOffline]
            ),
            generatedAt: Date(timeIntervalSince1970: 0)
        )
    )
    defer {
        session.close()
        _ = done.wait(timeout: .now() + 5)
    }

    let references = try #require(try session.references(
        file: "main.py",
        byteOffset: 0,
        includeDeclaration: false
    ))
    #expect(references.count == 1)
    #expect(references[0].line == 4)
    #expect(references[0].column == 5)

    let items = try #require(try session.prepareCallHierarchy(
        file: "main.py",
        byteOffset: 0
    ))
    #expect(items.first?.name == "target")
    #expect(try session.implementations(file: "main.py", byteOffset: 0) == nil)
}

@Test
func pyrightIncomingAndOutgoingCallsShareParsers() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("main.py")
    try Data("""
        def target():
            pass

        def caller():
            target()
        """.utf8).write(to: file)
    let snapshot = try DirectorySnapshot(root: root, files: ["main.py"])
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let server = PyrightFakeServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        implementationProvider: false,
        incoming: [
            [
                "from": [
                    "name": "caller",
                    "kind": 12,
                    "uri": file.absoluteString,
                    "range": lspRange(line: 3, character: 0),
                    "selectionRange": lspRange(line: 3, character: 4),
                ],
                "fromRanges": [
                    lspRange(line: 4, character: 4),
                ],
            ]
        ],
        outgoing: [
            [
                "to": [
                    "name": "target",
                    "kind": 12,
                    "uri": file.absoluteString,
                    "range": lspRange(line: 0, character: 0),
                    "selectionRange": lspRange(line: 0, character: 4),
                ],
                "fromRanges": [
                    lspRange(line: 4, character: 8),
                ],
            ]
        ],
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    let session = try LSPLanguageSession.start(
        client: client,
        restartClient: { throw ExactError.unavailable("fake restart unavailable") },
        projectURL: root,
        snapshot: snapshot,
        language: .pyright,
        requestTimeout: 5,
        closeGrace: 5,
        attribution: exactTestAttribution(provider: "fake-pyright")
    )
    defer {
        session.close()
        _ = done.wait(timeout: .now() + 5)
    }

    let items = try #require(try session.prepareCallHierarchy(
        file: "main.py",
        byteOffset: 0
    ))
    let incoming = try #require(try session.incomingCalls(item: items[0]))
    #expect(incoming.count == 1)
    #expect(incoming[0].item.name == "caller")
    #expect(incoming[0].callSites.first?.line == 5)
    let outgoing = try #require(try session.outgoingCalls(item: items[0]))
    #expect(outgoing.count == 1)
    #expect(outgoing[0].item.name == "target")
}

@Test
func pyrightBatchCancelAllowsNewRequest() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("def target():\n    pass\n\ntarget()\n".utf8)
        .write(to: root.appendingPathComponent("main.py"))
    let snapshot = try DirectorySnapshot(root: root, files: ["main.py"])
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let responses = CancellationResponseState(
        successURI: root.appendingPathComponent("main.py").absoluteString
    )
    let server = PyrightFakeServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        implementationProvider: false,
        requestResponder: { method, _ in
            method == "textDocument/definition"
                ? responses.next() : .useDefault
        },
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    let session = try LSPLanguageSession.start(
        client: client,
        restartClient: { throw ExactError.unavailable("fake restart unavailable") },
        projectURL: root,
        snapshot: snapshot,
        language: .pyright,
        requestTimeout: 5,
        closeGrace: 5,
        attribution: exactTestAttribution(provider: "fake-pyright")
    )
    defer {
        session.close()
        _ = done.wait(timeout: .now() + 5)
    }
    let batch = ExactRequestBatch()
    let cancellationFailures = NSLockedCounter()
    let staleDone = DispatchGroup()
    for _ in 0..<2 {
        staleDone.enter()
        Thread.detachNewThread {
            defer { staleDone.leave() }
            let result = Result {
                try session.definition(
                    file: "main.py",
                    byteOffset: 0,
                    batch: batch
                )
            }
            if case .success(.cancelled) = result {} else {
                cancellationFailures.increment()
            }
        }
    }
    #expect(waitUntil("first pyright batch request starts", timeout: 1) {
        responses.count == 1
    })
    session.cancel(batch: batch)
    #expect(staleDone.wait(timeout: .now() + 1) == .success)
    #expect(cancellationFailures.value == 0)

    let current = try session.definition(file: "main.py", byteOffset: 0)
    guard case .completed = current else {
        Issue.record("new pyright request after batch cancel did not complete")
        return
    }
    #expect(responses.count == 2)
}

@Test
func pyrightExecutableFinderIgnoresProjectAndVenvMarkers() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project", isDirectory: true)
    try FileManager.default.createDirectory(
        at: project,
        withIntermediateDirectories: true
    )
    let commands = [
        "python3", "python", "node", "pyright-langserver", "pyright",
    ]
    for name in commands {
        let marker = project.appendingPathComponent(name)
        try Data("#!/bin/sh\necho marker-ran >> \"$CODEINSIGHT_MARKER_OUTPUT\"\n".utf8)
            .write(to: marker)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: marker.path
        )
    }
    let venvBin = project.appendingPathComponent(".venv/bin")
    try FileManager.default.createDirectory(
        at: venvBin,
        withIntermediateDirectories: true
    )
    let venvPython = venvBin.appendingPathComponent("python")
    try Data("#!/bin/sh\necho marker-ran >> \"$CODEINSIGHT_MARKER_OUTPUT\"\n".utf8)
        .write(to: venvPython)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o755],
        ofItemAtPath: venvPython.path
    )
    let markerOutput = root.appendingPathComponent("marker-output.txt")
    let alias = root.appendingPathComponent("alias", isDirectory: true)
    try FileManager.default.createSymbolicLink(
        atPath: alias.path,
        withDestinationPath: project.path
    )
    let pathEntries = [
        project.path,
        alias.path,
        project.appendingPathComponent(".venv/bin").path,
    ]

    for path in pathEntries {
        if let found = PyrightProvider.findExecutable(
            projectURL: project,
            environment: [
                "PATH": path,
                "CODEINSIGHT_MARKER_OUTPUT": markerOutput.path,
            ]
        ) {
            do {
                try PyrightProvider.requireOutsideProject(
                    found,
                    projectURL: project
                )
            } catch {
                Issue.record("found pyright candidate is inside project")
            }
        }
        #expect(!FileManager.default.fileExists(atPath: markerOutput.path))
    }

    for path in ["", "."] {
        if let found = PyrightProvider.findExecutable(
            projectURL: project,
            environment: [
                "PATH": path,
                "CODEINSIGHT_MARKER_OUTPUT": markerOutput.path,
            ]
        ) {
            do {
                try PyrightProvider.requireOutsideProject(
                    found,
                    projectURL: project
                )
            } catch {
                Issue.record("found pyright candidate is inside project")
            }
        }
        #expect(!FileManager.default.fileExists(atPath: markerOutput.path))
    }
}

@Test
func sanitizedChildPathPreventsProjectHelperMarkersFromExecuting() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project", isDirectory: true)
    try FileManager.default.createDirectory(
        at: project,
        withIntermediateDirectories: true
    )
    let markerOutput = root.appendingPathComponent("marker-output.txt")
    let commands = [
        "python3", "python", "node", "pyright-langserver", "pyright",
    ]
    for name in commands {
        let marker = project.appendingPathComponent(name)
        try Data("#!/bin/sh\necho marker-ran >> \"$CODEINSIGHT_MARKER_OUTPUT\"\n".utf8)
            .write(to: marker)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: marker.path
        )
    }
    let venvBin = project.appendingPathComponent(".venv/bin")
    try FileManager.default.createDirectory(
        at: venvBin,
        withIntermediateDirectories: true
    )
    let venvPython = venvBin.appendingPathComponent("python")
    try Data("#!/bin/sh\necho marker-ran >> \"$CODEINSIGHT_MARKER_OUTPUT\"\n".utf8)
        .write(to: venvPython)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o755],
        ofItemAtPath: venvPython.path
    )
    let env = [
        "PATH": [project.path, venvBin.path].joined(separator: ":"),
        "CODEINSIGHT_MARKER_OUTPUT": markerOutput.path,
    ]
    let unsanitized = try runShell(
        "python3 --version; python --version; node --version; pyright-langserver --version; pyright --version; true",
        environment: env,
        workingDirectory: project
    )
    #expect(unsanitized.status == 0)
    #expect(FileManager.default.fileExists(atPath: markerOutput.path))

    let alias = root.appendingPathComponent("alias", isDirectory: true)
    try FileManager.default.createSymbolicLink(
        atPath: alias.path,
        withDestinationPath: project.path
    )
    let pathCases = [
        project.path,
        [project.path, venvBin.path].joined(separator: ":"),
        alias.path,
        venvBin.path,
        "",
        ".",
    ]
    for path in pathCases {
        try? FileManager.default.removeItem(at: markerOutput)
        var entryEnv = env
        entryEnv["PATH"] = path
        let sanitizedEnv = sanitizedChildEnvironment(
            entryEnv,
            projectRoot: project
        )
        let sanitized = try runShell(
            "python3 --version; python --version; node --version; pyright-langserver --version; pyright --version; true",
            environment: sanitizedEnv,
            workingDirectory: project
        )
        #expect(sanitized.status == 0)
        #expect(!FileManager.default.fileExists(atPath: markerOutput.path))
    }
}

@Test
func pyrightProviderRejectsProjectServerEvenWhenExplicit() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project", isDirectory: true)
    try FileManager.default.createDirectory(
        at: project,
        withIntermediateDirectories: true
    )
    let server = project.appendingPathComponent("pyright-langserver")
    try Data("#!/bin/sh\nexit 77\n".utf8).write(to: server)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o755],
        ofItemAtPath: server.path
    )

    do {
        _ = try PyrightProvider(
            projectURL: project,
            executableURL: server
        )
        Issue.record("expected pyright unavailable for project server")
    } catch ExactError.unavailable {
        // expected
    }
}

@Test
func pyrightRequireOutsideProjectRejectsCanonicalProjectAndAlias() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project", isDirectory: true)
    let inside = project.appendingPathComponent("bin", isDirectory: true)
    try FileManager.default.createDirectory(
        at: inside,
        withIntermediateDirectories: true
    )
    let alias = root.appendingPathComponent("alias", isDirectory: true)
    try FileManager.default.createSymbolicLink(
        atPath: alias.path,
        withDestinationPath: project.path
    )

    for candidate in [
        project.appendingPathComponent("pyright-langserver"),
        alias.appendingPathComponent("pyright-langserver"),
        inside.appendingPathComponent("pyright-langserver"),
    ] {
        do {
            try PyrightProvider.requireOutsideProject(
                candidate,
                projectURL: project
            )
            Issue.record("expected pyright outside-project rejection")
        } catch ExactError.unavailable {
            // expected
        }
    }

    let outside = root.appendingPathComponent(
        "Users/project-var/tool",
        isDirectory: true
    )
    try FileManager.default.createDirectory(
        at: outside,
        withIntermediateDirectories: true
    )
    do {
        try PyrightProvider.requireOutsideProject(
            outside.appendingPathComponent("pyright-langserver"),
            projectURL: project
        )
    } catch {
        Issue.record("outside path containing var component was rejected")
    }
}

@Test
func pyrightFinderRejectsAnOutsideSymlinkToAProjectExecutable() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project", isDirectory: true)
    let bin = root.appendingPathComponent("bin", isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    let planted = project.appendingPathComponent("planted")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: planted)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: planted.path)
    try FileManager.default.createSymbolicLink(
        atPath: bin.appendingPathComponent("pyright-langserver").path,
        withDestinationPath: planted.path
    )

    #expect(PyrightProvider.findExecutable(projectURL: project, environment: ["PATH": bin.path]) == nil)
}

@Test
func pyrightSessionRestartsOnceThenExhaustsAndIsUnavailable() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("def target(): pass\n".utf8)
        .write(to: root.appendingPathComponent("main.py"))
    let snapshot = try DirectorySnapshot(root: root, files: ["main.py"])
    let firstClientToServer = Pipe()
    let firstServerToClient = Pipe()
    let firstDone = DispatchSemaphore(value: 0)
    let firstServer = PyrightFakeServer(
        input: firstClientToServer.fileHandleForReading,
        output: firstServerToClient.fileHandleForWriting,
        implementationProvider: false,
        done: { firstDone.signal() }
    )
    firstServer.start()
    let firstClient = LSPClient(
        readHandle: firstServerToClient.fileHandleForReading,
        writeHandle: firstClientToServer.fileHandleForWriting
    )
    let restartCounter = NSLockedCounter()
    let session = try LSPLanguageSession.start(
        client: firstClient,
        restartClient: {
            restartCounter.increment()
            let secondClientToServer = Pipe()
            let secondServerToClient = Pipe()
            let secondServer = PyrightFakeServer(
                input: secondClientToServer.fileHandleForReading,
                output: secondServerToClient.fileHandleForWriting,
                implementationProvider: false,
                closeOutputAfterInitialize: true,
                done: {}
            )
            secondServer.start()
            return LSPClient(
                readHandle: secondServerToClient.fileHandleForReading,
                writeHandle: secondClientToServer.fileHandleForWriting
            )
        },
        projectURL: root,
        snapshot: snapshot,
        language: .pyright,
        requestTimeout: 0.2,
        closeGrace: 0.05,
        attribution: exactTestAttribution(provider: "fake-pyright")
    )
    defer { session.close() }
    // The failed server closes its own output. The client owns its pipe endpoints.
    try firstServerToClient.fileHandleForWriting.close()

    do {
        _ = try session.definition(file: "main.py", byteOffset: 0)
        Issue.record("expected pyright unavailable after restart exhaustion")
    } catch ExactError.unavailable(let detail) {
        #expect(detail.contains("pyright restart exhausted") || detail.contains("pyright restart failed"))
        #expect(restartCounter.value == 1)
        if case .unavailable(let reason) = session.readiness {
            #expect(reason.contains("pyright restart"))
        } else {
            Issue.record("expected pyright session unavailable after second crash")
        }
    }
    _ = firstDone.wait(timeout: .now() + 5)
}

@Test
func frameDecoderReadsSingleFrame() throws {
    var decoder = LSPFrameDecoder()
    let messages = try decoder.append(
        LSPFraming.encode([
            "jsonrpc": "2.0", "id": 1, "result": true,
        ]))

    #expect(messages.count == 1)
    #expect(messages[0]["result"] as? Bool == true)
}

@Test
func frameDecoderRetainsSplitFrame() throws {
    let frame = try LSPFraming.encode([
        "jsonrpc": "2.0", "id": 1, "result": "split",
    ])
    var decoder = LSPFrameDecoder()

    #expect(try decoder.append(frame.prefix(9)).isEmpty)
    #expect(try decoder.append(frame.dropFirst(9).prefix(17)).isEmpty)
    let messages = try decoder.append(frame.dropFirst(26))

    #expect(messages.count == 1)
    #expect(messages[0]["result"] as? String == "split")
}

@Test
func frameDecoderReadsCoalescedFrames() throws {
    let first = try LSPFraming.encode([
        "jsonrpc": "2.0", "id": 1, "result": 1,
    ])
    let second = try LSPFraming.encode([
        "jsonrpc": "2.0", "id": 2, "result": 2,
    ])
    var decoder = LSPFrameDecoder()

    let messages = try decoder.append(first + second)

    #expect(messages.count == 2)
    #expect((messages[0]["result"] as? NSNumber)?.intValue == 1)
    #expect((messages[1]["result"] as? NSNumber)?.intValue == 2)
}

@Test
func frameDecoderCountsUTF8Bytes() throws {
    let body = Data(#"{"jsonrpc":"2.0","result":"你好😀"}"#.utf8)
    var frame = Data("Content-Length: \(body.count)\r\n\r\n".utf8)
    frame.append(body)
    var decoder = LSPFrameDecoder()

    let messages = try decoder.append(frame)

    #expect(messages[0]["result"] as? String == "你好😀")
}

@Test
func lspClientReportsClosedWritePipeWithoutTerminatingProcess() throws {
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    try #require(
        Darwin.fcntl(
            clientToServer.fileHandleForWriting.fileDescriptor,
            F_GETNOSIGPIPE
        ) == 1
    )
    try clientToServer.fileHandleForReading.close()
    defer {
        client.close(grace: 0.01)
        try? serverToClient.fileHandleForWriting.close()
    }

    do {
        try client.notify("test/closed-pipe")
        Issue.record("expected a closed LSP transport")
    } catch LSPError.connectionClosed {
        // expected
    } catch {
        Issue.record("expected connectionClosed, got \(error)")
    }
}

@Test
func lspClientStopsStdoutMonitoringAtEOFWhileClientStaysAlive() throws {
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    defer { client.close(grace: 0.01) }
    // The provider closes its stdout while the client keeps running. The
    // pending request must end promptly and the monitor must be gone so EOF
    // does not spin the readability handler.
    try serverToClient.fileHandleForWriting.close()

    let started = Date()
    do {
        _ = try client.request("test/never-answered", params: [:], timeout: 30)
        Issue.record("expected connectionClosed after stdout EOF")
    } catch LSPError.connectionClosed {
        // expected
    } catch {
        Issue.record("expected connectionClosed, got \(error)")
    }
    #expect(
        Date().timeIntervalSince(started) < 10,
        "pending request must be ended by stdout EOF, not by burning the timeout"
    )
    #expect(
        serverToClient.fileHandleForReading.readabilityHandler == nil,
        "stdout readability monitor must be uninstalled at EOF"
    )
}

@Test
func lspClientContinuesAfterACompleteRequestTimesOut() throws {
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let server = TypeScriptFakeServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        requestResponder: { method, _ in
            method == "test/unanswered" ? .noResponse : .result("still connected")
        },
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    defer {
        client.close(grace: 0.05)
        _ = done.wait(timeout: .now() + 2)
    }

    #expect {
        _ = try client.request("test/unanswered", timeout: 0.1)
    } throws: { error in
        guard case LSPError.timeout("test/unanswered") = error else { return false }
        return true
    }
    #expect(try client.request("test/next", timeout: 2) as? String == "still connected")
    #expect(server.requestMethods.prefix(2) == ["test/unanswered", "test/next"])
}

@Test
func lspClientBoundsBackpressuredWritesAndRetiresThePartialFrame() async throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    // The child confirms one complete unanswered frame, then consumes only
    // one byte of the next frame. The alarm bounds even a blocking-write regression.
    let client = try LSPClient(
        executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
        arguments: ["-c", """
            import pathlib, signal, sys, time
            signal.alarm(12)
            stream = sys.stdin.buffer
            size = int(stream.readline().split(b":")[1])
            stream.readline()
            assert len(stream.read(size)) == size
            pathlib.Path("waiting").touch()
            assert stream.read(1)
            pathlib.Path("partial").touch()
            time.sleep(12)
            """],
        workingDirectory: root
    )
    defer { client.close(grace: 0.05) }
    let pid = try #require(client.processIdentifier)
    let pending = Task.detached {
        do {
            _ = try client.request("test/unanswered", timeout: 10)
            return false
        } catch LSPError.connectionClosed, LSPError.processExited { return true }
    }
    try #require(waitForFile(root.appendingPathComponent("waiting"), timeout: 3))
    let started = ContinuousClock.now
    let writer = Task.detached {
        do {
            _ = try client.request("test/large", params: ["text": String(repeating: "x", count: 2 << 20)], timeout: 2)
            return false
        } catch LSPError.timeout("test/large") { return true }
    }
    try #require(waitForFile(root.appendingPathComponent("partial"), timeout: 3))

    // This request never acquired the writer. It has its own deadline.
    #expect {
        _ = try client.request("test/queued", timeout: 0.1)
    } throws: { error in
        guard case LSPError.timeout("test/queued") = error else { return false }
        return true
    }
    #expect(ContinuousClock.now - started < .seconds(1.5))
    let writeTimedOut = try await writer.value
    let pendingSawClosure = try await pending.value
    #expect(writeTimedOut)
    #expect(pendingSawClosure)
    #expect {
        _ = try client.request("test/after-partial-frame", timeout: 3)
    } throws: { error in
        switch error {
        case LSPError.connectionClosed, LSPError.processExited: true
        default: false
        }
    }
    client.close(grace: 0.05)
    #expect(ContinuousClock.now - started < .seconds(6))
    #expect(!client.isRunning)
    #expect(waitpid(pid, nil, WNOHANG) == -1)
    #expect(errno == ECHILD)
}

@Test
func lspClientFinishesACancelledPartialFrameAndDropsTheQueuedRequest() async throws {
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let server = TypeScriptFakeServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        requestResponder: { method, _ in method == "test/partial" ? .noResponse : .result("ok") },
        done: { done.signal() }
    )
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    defer { client.close(grace: 0.05) }
    let partial = Task.detached {
        do {
            _ = try client.request("test/partial", params: ["text": String(repeating: "x", count: 2 << 20)], timeout: 8)
            return false
        } catch LSPError.cancelled("test/partial") { return true }
    }
    // The frame exceeds the pipe's capacity. Leave its first bytes in the
    // pipe so the server must later decode the entire originally sent frame.
    var readable = pollfd(fd: clientToServer.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
    let ready = Darwin.poll(&readable, 1, 2_000)
    #expect(ready == 1 && readable.revents & Int16(POLLIN) != 0)

    let admitted = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    let queued = Task.detached {
        defer { finished.signal() }
        do {
            _ = try client.request("test/queued", timeout: 8) {
                admitted.signal()
                return true
            }
            return false
        } catch LSPError.cancelled("test/queued") { return true }
    }
    func signalled(_ semaphore: DispatchSemaphore) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: semaphore.wait(timeout: .now() + 2) == .success)
            }
        }
    }
    #expect(await signalled(admitted))
    let cancellation = Task.detached { client.cancelOutstandingRequests() }
    #expect(await signalled(finished), "queued cancellation must not wait for pipe space")
    server.start()
    await cancellation.value
    let dropped = try await queued.value
    let cancelled = try await partial.value
    #expect(dropped && cancelled)
    #expect(try client.request("test/next", timeout: 2) as? String == "ok")
    #expect(server.requestMethods == ["test/partial", "test/next"])
    client.close(grace: 0.05)
    #expect(await signalled(done))
}

@Test
func lspClientStopsStderrMonitoringAtEOFWithoutClosingTransport() throws {
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let serverErrors = Pipe()
    let done = DispatchSemaphore(value: 0)
    let server = TypeScriptFakeServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        requestResponder: { _, _ in .result(NSNull()) },
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting,
        errorReadHandle: serverErrors.fileHandleForReading
    )
    defer {
        client.close(grace: 0.01)
        try? serverToClient.fileHandleForWriting.close()
        try? clientToServer.fileHandleForWriting.close()
        _ = done.wait(timeout: .now() + 5)
    }
    // The provider closes only its stderr. That stream's monitor must stop,
    // but the stdout transport must keep serving requests.
    try serverErrors.fileHandleForWriting.close()

    let stderrMonitorDeadline = Date().addingTimeInterval(2)
    while serverErrors.fileHandleForReading.readabilityHandler != nil,
          Date() < stderrMonitorDeadline
    {
        Thread.sleep(forTimeInterval: 0.02)
    }
    #expect(
        serverErrors.fileHandleForReading.readabilityHandler == nil,
        "stderr readability monitor must be uninstalled at EOF"
    )

    let result = try client.request("test/after-stderr-eof", timeout: 5)
    #expect(result is NSNull)
    #expect(
        serverToClient.fileHandleForReading.readabilityHandler != nil,
        "stdout monitor must stay installed after a stderr-only EOF"
    )
}

@Test
func lspClientEndsPendingRequestWhenProcessClosesStdoutButStaysAlive() throws {
    let client = try LSPClient(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "exec 1>&-; sleep 10"]
    )
    defer { client.close(grace: 0.05) }

    let started = Date()
    do {
        _ = try client.request("test/never-answered", params: [:], timeout: 15)
        Issue.record("expected connectionClosed after stdout EOF")
    } catch LSPError.connectionClosed {
        // expected
    } catch {
        Issue.record("expected connectionClosed, got \(error)")
    }
    #expect(
        Date().timeIntervalSince(started) < 8,
        "stdout EOF must end the pending request, not the 15s timeout"
    )
    #expect(client.isRunning, "the child process itself is still alive")
}

@Test
func lspClientProcessExitUninstallsMonitorsAndCloseStaysIdempotent() throws {
    let client = try LSPClient(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "exit 0"]
    )
    let termination = DispatchSemaphore(value: 0)
    client.observeTermination { _ in termination.signal() }
    #expect(
        termination.wait(timeout: .now() + 5) == .success,
        "process exit must publish termination"
    )
    client.close(grace: 0.05)
    client.close(grace: 0.05)
    #expect(!client.isRunning)
    #expect(!client.didForceKill)
}

@Test
func lspClientDeinitUninstallsStreamMonitors() throws {
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    var client: LSPClient? = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    client = nil
    #expect(
        serverToClient.fileHandleForReading.readabilityHandler == nil,
        "a released client must not leave stream monitors installed"
    )
}

@Test
func lspClientCloseRacesBothStreamEOFWithoutHanging() throws {
    let client = try LSPClient(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "exec 1>&-; exec 2>&-; sleep 10"]
    )
    client.close(grace: 0.05)
    client.close(grace: 0.05)
    #expect(!client.isRunning)
}

@Test
func byteAndLSPUTF16PositionsRoundTrip() throws {
    let bytes = Array("a你😀z\n汉🙂b".utf8)
    let map = try #require(LSPPositionMap(utf8: bytes))
    let positions = [
        (0, LSPPosition(line: 0, character: 0)),
        (1, LSPPosition(line: 0, character: 1)),
        (4, LSPPosition(line: 0, character: 2)),
        (8, LSPPosition(line: 0, character: 4)),
        (10, LSPPosition(line: 1, character: 0)),
        (13, LSPPosition(line: 1, character: 1)),
        (17, LSPPosition(line: 1, character: 3)),
        (18, LSPPosition(line: 1, character: 4)),
    ]

    for (byteOffset, position) in positions {
        #expect(map.position(forByteOffset: byteOffset) == position)
        #expect(map.byteOffset(for: position) == byteOffset)
    }
    #expect(map.position(forByteOffset: 2) == nil)
    #expect(map.byteOffset(for: LSPPosition(line: 0, character: 3)) == nil)
}

@Test
func exactProfileKeyHashesCargoFileBytes() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/exact_fixture", isDirectory: true)

    let profile = try ExactProfileKey(projectURL: root)

    #expect(profile.language == .rust)
    #expect(
        profile.configFingerprint
            == "940ac77af3bcb2c15c059645193eceadc81f5d3b516f312736ef6d6b7afd40a9"
    )
    #expect(
        profile.environmentFingerprint
            == "7f33dae8274d15e6219fcb8705a73a5f5e952fe8404d815ac8cb68685605e3e4"
    )
    #expect(profile.featureSelection == .defaultFeatures)
    #expect(
        try ExactProfileKey(
            projectURL: root,
            featureSelection: .allFeatures
        ).featureSelection == .allFeatures
    )
    #expect(
        try ExactProfileKey(
            projectURL: root,
            language: .rust
        ) == profile
    )
    do {
        _ = try ExactProfileKey(projectURL: root, language: .javascript)
        Issue.record("expected unsupported exact fingerprint language")
    } catch let error as CocoaError {
        #expect(error.code == .featureUnsupported)
        #expect(
            (error.userInfo[NSLocalizedFailureReasonErrorKey] as? String)?
                .contains("javascript") == true
        )
    }
}

@Test
func exactProfileKeySnapshotReadsNestedConfigurationPrefixes() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }

    func write(_ contents: String, to path: String) throws {
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(path).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(contents.utf8).write(to: root.appendingPathComponent(path))
    }

    let cargo = "[package]\nname = 'fx'\nversion = '0.1.0'\n"
    let lock = "version = 3\n"
    try write(cargo, to: "Cargo.toml")
    try write(lock, to: "Cargo.lock")
    try write(cargo, to: "crates/engine/Cargo.toml")
    try write(lock, to: "crates/engine/Cargo.lock")
    let rustSnapshot = try DirectorySnapshot(
        root: root,
        files: [
            "Cargo.toml",
            "Cargo.lock",
            "crates/engine/Cargo.toml",
            "crates/engine/Cargo.lock",
        ]
    )
    let rustRoot = try ExactProfileKey(snapshot: rustSnapshot, language: .rust)
    let rustNested = try ExactProfileKey(
        snapshot: rustSnapshot,
        language: .rust,
        pathPrefix: "crates/engine"
    )
    #expect(rustRoot == (try ExactProfileKey(
        snapshot: rustSnapshot,
        language: .rust,
        pathPrefix: ""
    )))
    #expect(rustRoot == (try ExactProfileKey(
        snapshot: rustSnapshot,
        language: .rust,
        pathPrefix: "."
    )))
    #expect(rustNested.configFingerprint == rustRoot.configFingerprint)
    #expect(rustNested.environmentFingerprint == rustRoot.environmentFingerprint)

    let pyproject = "[project]\nname = 'p'\n"
    let uvLock = "uv.lock\n"
    try write(pyproject, to: "pyproject.toml")
    try write(uvLock, to: "uv.lock")
    try write(pyproject, to: "tools/py/pyproject.toml")
    try write(uvLock, to: "tools/py/uv.lock")
    let pythonSnapshot = try DirectorySnapshot(
        root: root,
        files: [
            "pyproject.toml",
            "uv.lock",
            "tools/py/pyproject.toml",
            "tools/py/uv.lock",
        ]
    )
    let pythonRoot = try ExactProfileKey(
        snapshot: pythonSnapshot,
        language: .python
    )
    let pythonNested = try ExactProfileKey(
        snapshot: pythonSnapshot,
        language: .python,
        pathPrefix: "tools/py"
    )
    #expect(pythonNested.configFingerprint == pythonRoot.configFingerprint)
    #expect(pythonNested.environmentFingerprint == pythonRoot.environmentFingerprint)

    let tsConfig = "{ }\n"
    let package = "{ \"name\": \"p\" }\n"
    let bunLock = "lock\n"
    try write(tsConfig, to: "tsconfig.json")
    try write(package, to: "package.json")
    try write(bunLock, to: "bun.lockb")
    try write(tsConfig, to: "web/ts/tsconfig.json")
    try write(package, to: "web/ts/package.json")
    try write(bunLock, to: "web/ts/bun.lockb")
    let typescriptSnapshot = try DirectorySnapshot(
        root: root,
        files: [
            "tsconfig.json",
            "package.json",
            "bun.lockb",
            "web/ts/tsconfig.json",
            "web/ts/package.json",
            "web/ts/bun.lockb",
        ]
    )
    let typescriptRoot = try ExactProfileKey(
        snapshot: typescriptSnapshot,
        language: .typescript
    )
    let typescriptNested = try ExactProfileKey(
        snapshot: typescriptSnapshot,
        language: .typescript,
        pathPrefix: "web/ts"
    )
    #expect(typescriptNested.configFingerprint == typescriptRoot.configFingerprint)
    #expect(
        typescriptNested.environmentFingerprint
            == typescriptRoot.environmentFingerprint
    )
}

@Test
func exactProfileKeySnapshotMissingNestedRustConfigReportsJoinedPath() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("[package]\nname = 'fx'\n".utf8)
        .write(to: root.appendingPathComponent("Cargo.toml"))
    let snapshot = try DirectorySnapshot(root: root, files: ["Cargo.toml"])

    do {
        _ = try ExactProfileKey(
            snapshot: snapshot,
            language: .rust,
            pathPrefix: "crates/engine"
        )
        Issue.record("expected missing nested cargo configuration")
    } catch let error as ExactError {
        guard case .missingConfiguration(let path) = error else {
            Issue.record("expected missingConfiguration, got \(error)")
            return
        }
        #expect(path == "crates/engine/Cargo.toml")
    }
}

@Test
func exactProfileKeySnapshotRejectsUnsafeProfilePrefixes() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("[package]\nname = 'fx'\n".utf8)
        .write(to: root.appendingPathComponent("Cargo.toml"))
    let snapshot = try DirectorySnapshot(root: root, files: ["Cargo.toml"])

    for prefix in [
        "/absolute",
        "nested/..",
        "nested/../engine",
        "./nested",
        "nested/.",
        "nested//engine",
        "nested/",
    ] {
        do {
            _ = try ExactProfileKey(
                snapshot: snapshot,
                language: .rust,
                pathPrefix: prefix
            )
            Issue.record("expected invalid path prefix: \(prefix)")
        } catch let error as ExactError {
            guard case .invalidPath(let path) = error else {
                Issue.record("expected invalidPath, got \(error)")
                return
            }
            #expect(path == prefix)
        }
    }
}

@Test
func rustAnalyzerMapsFeatureSelectionsToInitializationOptions() {
    let defaultOptions = RustAnalyzerProvider.initializationOptions(
        trustMode: .safe,
        featureSelection: .defaultFeatures
    )
    let allOptions = RustAnalyzerProvider.initializationOptions(
        trustMode: .safe,
        featureSelection: .allFeatures
    )
    let noDefaultOptions = RustAnalyzerProvider.initializationOptions(
        trustMode: .trusted,
        featureSelection: .noDefaultFeatures
    )
    let defaultCargo = defaultOptions["cargo"] as? [String: Any]
    let allCargo = allOptions["cargo"] as? [String: Any]
    let noDefaultCargo = noDefaultOptions["cargo"] as? [String: Any]

    #expect(defaultCargo?["features"] == nil)
    #expect(defaultCargo?["noDefaultFeatures"] == nil)
    #expect(allCargo?["features"] as? String == "all")
    #expect(allCargo?["noDefaultFeatures"] == nil)
    #expect(noDefaultCargo?["features"] == nil)
    #expect(noDefaultCargo?["noDefaultFeatures"] as? Bool == true)
}

@Test
func dependencyFreeProjectIgnoresGenericOfflineFailure() {
    let diagnostic = "workspace loading failed; --offline was specified"

    let base = ExactAnalysisEnvironment(
        trustMode: .safe,
        limitations: [.buildScriptsDisabled, .procMacrosDisabled]
    )
    #expect(rustAnalyzerEnvironment(
        base: base,
        diagnostic: diagnostic
    ).limitations == base.limitations)
}

@Test
func explicitOfflineDependencyFailureAddsLimitation() {
    let diagnostic = """
        error: failed to get `codeinsight-definitely-missing-offline-dependency` \
        as a dependency of package `exact_fixture`

        Caused by:
          error in environment variable `CARGO_NET_OFFLINE`: \
        provided string was not `true` or `false`
        """

    let environment = rustAnalyzerEnvironment(
        base: ExactAnalysisEnvironment(
            trustMode: .trusted,
            limitations: []
        ),
        diagnostic: diagnostic
    )
    #expect(environment.trustMode == .trusted)
    #expect(environment.limitations == [.dependenciesUnavailableOffline])

    let safeEnvironment = rustAnalyzerEnvironment(
        base: ExactAnalysisEnvironment(
            trustMode: .safe,
            limitations: [.buildScriptsDisabled, .procMacrosDisabled]
        ),
        diagnostic: diagnostic
    )
    #expect(safeEnvironment.trustMode == .safe)
    #expect(safeEnvironment.limitations == [
        .buildScriptsDisabled,
        .procMacrosDisabled,
        .dependenciesUnavailableOffline,
    ])
}

@Test(.enabled(if: RustAnalyzerProvider.findExecutable() != nil, "rust-analyzer is not installed"))
func rustAnalyzerUsesEachCheckedOutCommitWhenInstalled() throws {
    let executable = try #require(RustAnalyzerProvider.findExecutable())
    let fixture = try ExactGitFixture()
    defer { fixture.remove() }
    try fixture.write("[package]\nname='history'\nversion='0.1.0'\nedition='2021'\n", to: "Cargo.toml")
    try fixture.write("pub fn answer() -> u8 { 1 }\n", to: "src/lib.rs")
    try fixture.write("use history::answer;\nfn main() { let _ = answer(); }\n", to: "src/main.rs")
    try fixture.commit("definition line 1")
    try fixture.write("// moved\n// again\npub fn answer() -> u8 { 2 }\n", to: "src/lib.rs")
    try fixture.commit("definition line 3")

    let head = try CommitSnapshot(repositoryURL: fixture.root)
    let previous = try CommitSnapshot(
        repositoryURL: fixture.root,
        revision: "HEAD~1"
    )
    // One window's checkout directory follows the commit, and one warm
    // session follows it: HEAD first, then HEAD~1 in the same directory.
    let scratch = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: scratch) }
    let checkout = try CheckoutRoot(
        directory: scratch.appendingPathComponent("checkouts/window"),
        source: fixture.root
    )
    defer { try? checkout.remove() }
    func answerCall(_ snapshot: CommitSnapshot) throws -> Int {
        let source = try #require(String(
            data: Data(snapshot.readBytes(path: "src/main.rs")),
            encoding: .utf8
        ))
        let call = try #require(source.range(of: "answer();"))
        return source[..<call.lowerBound].utf8.count
    }
    do {
        let session = try warmCheckoutSession(
            snapshot: head,
            checkout: checkout,
            executable: executable,
            cache: fixture.root.appendingPathComponent("ra-cache")
        )
        defer { session.close() }
        let headLocation = try onlyDefinitionLocation(try session.definition(
            file: "src/main.rs",
            byteOffset: answerCall(head)
        ))
        try switchCheckoutSession(session, from: head, to: previous, checkout: checkout)
        let previousLocation = try onlyDefinitionLocation(try session.definition(
            file: "src/main.rs",
            byteOffset: answerCall(previous)
        ))
        #expect(headLocation.line == 3)
        #expect(previousLocation.line == 1)
        print(
            "historical-exact warm HEAD=\(headLocation.line):\(headLocation.column)"
                + " HEAD~1=\(previousLocation.line):\(previousLocation.column)"
        )
    } catch ExactError.unavailable(let detail)
        where detail.contains("sandbox-exec")
    {
        try Test.cancel("historical exact: \(detail); noBareExecution=true")
    }
}

private let toydb = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("work/rust/toydb", isDirectory: true)

/// S0 evidence item 2 on the real corpus: after a warm switch of toydb
/// from 46308de to babe5de, `src/sql/execution/mod.rs:40:79` resolves to
/// the `HashJoin` declared in `join.rs` by the target commit. Reads the
/// user's clone only through the checkout's alternates.
@Test(.enabled(
    if: RustAnalyzerProvider.findExecutable() != nil
        && FileManager.default.fileExists(atPath: toydb.appendingPathComponent(".git").path)
        && (try? CommitSnapshot(repositoryURL: toydb, revision: "46308de")) != nil
        && (try? CommitSnapshot(repositoryURL: toydb, revision: "babe5de")) != nil,
    "rust-analyzer or ~/work/rust/toydb at 46308de/babe5de unavailable"
))
func rustAnalyzerWarmSwitchResolvesACrossFileDeclarationOnToydb() throws {
    let executable = try #require(RustAnalyzerProvider.findExecutable())
    let from = try CommitSnapshot(repositoryURL: toydb, revision: "46308de")
    let to = try CommitSnapshot(repositoryURL: toydb, revision: "babe5de")
    let scratch = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: scratch) }
    let checkout = try CheckoutRoot(
        directory: scratch.appendingPathComponent("checkouts/window"),
        source: toydb
    )
    defer { try? checkout.remove() }
    let file = "src/sql/execution/mod.rs"
    let source = try #require(String(data: Data(to.readBytes(path: file)), encoding: .utf8))
    // Line 40, UTF-16 column 79 (1-based), as the probe addressed it.
    let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
    let lineStart = lines[..<39].reduce(0) { $0 + $1.utf8.count + 1 }
    let column = String(decoding: Array(lines[39].utf16.prefix(78)), as: UTF16.self)
    let offset = lineStart + column.utf8.count
    do {
        let coldStart = Date()
        let session = try warmCheckoutSession(
            snapshot: from,
            checkout: checkout,
            executable: executable,
            cache: scratch.appendingPathComponent("ra-cache")
        )
        defer { session.close() }
        // Warm: wait until the server answers at the old commit.
        _ = try session.definition(file: file, byteOffset: 0)
        let cold = Date().timeIntervalSince(coldStart)

        let switchStart = Date()
        try switchCheckoutSession(session, from: from, to: to, checkout: checkout)
        let switched = Date().timeIntervalSince(switchStart)
        var location: ExactLocation?
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            location = try? onlyDefinitionLocation(
                try session.definition(file: file, byteOffset: offset)
            )
            if location?.file == "src/sql/execution/join.rs" { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        let firstCorrect = Date().timeIntervalSince(switchStart)
        #expect(location?.file == "src/sql/execution/join.rs")
        #expect(location?.line == 142)
        print(String(
            format: "toydb-warm-switch 46308de->babe5de coldReady=%.2fs"
                + " switchReturned=%.2fs firstCorrectDefinition=%.2fs target=%@:%d",
            cold, switched, firstCorrect,
            location?.file ?? "nil", location?.line ?? -1
        ))
    } catch ExactError.unavailable(let detail)
        where detail.contains("sandbox-exec")
    {
        try Test.cancel("toydb warm switch: \(detail)")
    }
}

/// S0 evidence item 4 on the real corpus: toydb 69c46e5 ↔ 5b72c04 changes
/// Cargo.toml and Cargo.lock (tokio 0.2 → 1.6). After each warm switch no
/// answer may come from the old crate graph; `TcpListener` in
/// `src/server.rs` must land in the tokio the target commit locks.
@Test(.enabled(
    if: RustAnalyzerProvider.findExecutable() != nil
        && (try? CommitSnapshot(repositoryURL: toydb, revision: "69c46e5")) != nil
        && (try? CommitSnapshot(repositoryURL: toydb, revision: "5b72c04")) != nil,
    "rust-analyzer or ~/work/rust/toydb at 69c46e5/5b72c04 unavailable"
))
func rustAnalyzerWarmSwitchFollowsACargoLockChangeOnToydb() throws {
    let executable = try #require(RustAnalyzerProvider.findExecutable())
    let old = try CommitSnapshot(repositoryURL: toydb, revision: "69c46e5")
    let new = try CommitSnapshot(repositoryURL: toydb, revision: "5b72c04")
    let file = "src/server.rs"
    func listenerOffset(_ snapshot: CommitSnapshot) throws -> Int {
        let source = try #require(String(
            data: Data(snapshot.readBytes(path: file)),
            encoding: .utf8
        ))
        let use = try #require(
            source.range(of: "TcpListener::bind") ?? source.range(of: "TcpListener")
        )
        return source[..<use.lowerBound].utf8.count
    }
    let scratch = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: scratch) }
    let checkout = try CheckoutRoot(
        directory: scratch.appendingPathComponent("checkouts/window"),
        source: toydb
    )
    defer { try? checkout.remove() }
    /// Polls until the answer names a tokio; any answer naming `stale`
    /// is recorded.
    func tokio(
        _ session: any ExactSession,
        _ snapshot: CommitSnapshot,
        stale: String?
    ) throws -> (version: String?, seconds: Double) {
        let offset = try listenerOffset(snapshot)
        let start = Date()
        while Date().timeIntervalSince(start) < 120 {
            let location = try? onlyDefinitionLocation(
                try session.definition(file: file, byteOffset: offset)
            )
            if let path = location?.file,
               let version = path.split(separator: "/")
                .first(where: { $0.hasPrefix("tokio-") })
            {
                if let stale, version == stale {
                    Issue.record("answer from the old crate graph: \(path)")
                }
                return (String(version), Date().timeIntervalSince(start))
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return (nil, Date().timeIntervalSince(start))
    }
    do {
        let session = try warmCheckoutSession(
            snapshot: old,
            checkout: checkout,
            executable: executable,
            cache: scratch.appendingPathComponent("ra-cache")
        )
        defer { session.close() }
        let cold = try tokio(session, old, stale: nil)
        guard cold.version == "tokio-0.2.19" else {
            try Test.cancel(Comment(
                rawValue: "toydb manifest switch: cold start at 69c46e5 resolved "
                    + "\(cold.version ?? "nothing") (registry lacks a locked crate offline)"
            ))
        }
        var timings: [String] = []
        for (from, to, expected, stale) in [
            (old, new, "tokio-1.6.2", "tokio-0.2.19"),
            (new, old, "tokio-0.2.19", "tokio-1.6.2"),
        ] {
            let switchStart = Date()
            try switchCheckoutSession(session, from: from, to: to, checkout: checkout)
            let switched = Date().timeIntervalSince(switchStart)
            let answer = try tokio(session, to, stale: stale)
            #expect(answer.version == expected)
            timings.append(String(
                format: "%@: switchReturned=%.2fs firstAnswer=+%.2fs",
                expected, switched, answer.seconds
            ))
        }
        print("toydb-manifest-switch 69c46e5<->5b72c04 cold=\(String(format: "%.2fs", cold.seconds)) "
            + timings.joined(separator: " "))
    } catch ExactError.unavailable(let detail)
        where detail.contains("sandbox-exec")
    {
        try Test.cancel("toydb manifest switch: \(detail)")
    }
}

@Test
func pipeFakeRunsInitializeDefinitionShutdownLifecycle() async throws {
    let (exitEvents, exitContinuation) = AsyncStream<Void>.makeStream()
    let (diagnostics, diagnosticContinuation) = AsyncStream<String>.makeStream()

    try await confirmation("fake LSP server received exit") { receivedExit in
        let clientToServer = Pipe()
        let serverToClient = Pipe()
        let server = PipeFakeLSPServer(
            input: clientToServer.fileHandleForReading,
            output: serverToClient.fileHandleForWriting,
            done: {
                receivedExit()
                exitContinuation.finish()
            }
        )
        server.start()
        let client = LSPClient(
            readHandle: serverToClient.fileHandleForReading,
            writeHandle: clientToServer.fileHandleForWriting
        )
        client.observeDiagnostics { [weak client] diagnostic in
            _ = client?.diagnosticText
            diagnosticContinuation.yield(diagnostic)
        }

        _ = try client.initialize(
            rootURL: URL(fileURLWithPath: "/fixture", isDirectory: true),
            timeout: 30
        )
        let diagnostic = await nextDiagnostic(diagnostics)
        let result = try client.request(
            "textDocument/definition",
            params: [
                "textDocument": ["uri": "file:///fixture/src/main.rs"],
                "position": ["line": 0, "character": 0],
            ],
            timeout: 30
        )
        client.close(grace: 30)

        for await _ in exitEvents {}
        #expect(server.error == nil)
        #expect(
            server.requestMethods == [
                "initialize", "textDocument/definition", "shutdown",
            ])
        #expect(Set(server.requestIDs).count == 3)
        #expect(server.receivedInitialized)
        #expect(server.receivedExit)
        #expect(server.receivedRegisterCapabilityResponse)
        #expect(server.receivedImplementationCapability)
        #expect(server.receivedCallHierarchyCapability)
        #expect(server.receivedReferencesCapability)
        #expect(diagnostic?.contains("failed to resolve dependency in offline mode") == true)
        let location = try #require(result as? [String: Any])
        #expect(location["uri"] as? String == "file:///fixture/src/lib.rs")
    }
}

@Test
func rustAnalyzerParsesEveryLocationLinkImplementation() throws {
    let targetURI = exactFixtureURL()
        .appendingPathComponent("src/lib.rs")
        .absoluteString
    let links: [[String: Any]] = [
        [
            "targetUri": targetURI,
            "targetRange": lspRange(line: 0, character: 0),
            "targetSelectionRange": lspRange(line: 0, character: 7),
        ],
        [
            "targetUri": targetURI,
            "targetRange": lspRange(line: 2, character: 0),
            "targetSelectionRange": lspRange(line: 2, character: 7),
        ],
    ]

    try withFakeRustAnalyzerSession(implementationResult: links) { session in
        let startedAt = ContinuousClock.now
        let locations = try #require(try session.implementations(
            file: "src/lib.rs",
            byteOffset: 7
        ))
        print(String(
            format: "M6_IMPLEMENTATIONS shape=LocationLink[] elapsedMS=%.3f",
            exactTestMilliseconds(since: startedAt)
        ))

        #expect(locations.count == 2)
        #expect(locations.map(\.line) == [1, 3])
        #expect(locations.map(\.column) == [8, 8])
    }
}

@Test
func rustAnalyzerSessionRestartsOnceThenExhaustsAndIsUnavailable() throws {
    let root = exactFixtureURL()
    let snapshot = try DirectorySnapshot(
        root: root,
        files: ["src/lib.rs", "src/main.rs"]
    )
    let firstClientToServer = Pipe()
    let firstServerToClient = Pipe()
    let firstDone = DispatchSemaphore(value: 0)
    let firstServer = PipeFakeLSPServer(
        input: firstClientToServer.fileHandleForReading,
        output: firstServerToClient.fileHandleForWriting,
        done: { firstDone.signal() }
    )
    let secondClientToServer = Pipe()
    let secondServerToClient = Pipe()
    let secondDone = DispatchSemaphore(value: 0)
    let secondServer = PipeFakeLSPServer(
        input: secondClientToServer.fileHandleForReading,
        output: secondServerToClient.fileHandleForWriting,
        requestResponder: { method, _ in
            guard method == "textDocument/definition" else {
                return .useDefault
            }
            try? secondServerToClient.fileHandleForWriting.close()
            return .noResponse
        },
        done: { secondDone.signal() }
    )
    firstServer.start()
    let restartCounter = NSLockedCounter()
    let session = try LSPLanguageSession.start(
        client: LSPClient(
            readHandle: firstServerToClient.fileHandleForReading,
            writeHandle: firstClientToServer.fileHandleForWriting
        ),
        restartClient: {
            restartCounter.increment()
            secondServer.start()
            return LSPClient(
                readHandle: secondServerToClient.fileHandleForReading,
                writeHandle: secondClientToServer.fileHandleForWriting
            )
        },
        projectURL: root,
        snapshot: snapshot,
        language: .rustAnalyzer(
            initializationOptions: [:],
            diagnosticObserver: nil
        ),
        requestTimeout: 1,
        closeGrace: 0.05,
        attribution: exactTestAttribution(provider: "fake-rust-analyzer")
    )
    defer {
        session.close()
        _ = firstDone.wait(timeout: .now() + 5)
        _ = secondDone.wait(timeout: .now() + 5)
    }
    // The failed server closes its own output. The client owns its pipe endpoints.
    try firstServerToClient.fileHandleForWriting.close()

    do {
        _ = try session.definition(file: "src/lib.rs", byteOffset: 7)
        Issue.record("expected rust-analyzer unavailable after restart exhaustion")
    } catch ExactError.unavailable(let detail) {
        #expect(detail.contains("rust-analyzer restart exhausted"))
        #expect(restartCounter.value == 1)
        if case .unavailable(let reason) = session.readiness {
            #expect(reason.contains("rust-analyzer restart"))
        } else {
            Issue.record("expected rust-analyzer unavailable after second crash")
        }
    } catch {
        Issue.record("expected ExactError.unavailable, got \(error)")
    }
}

@Test
func rustAnalyzerRestartFactoryFailureBecomesUnavailable() throws {
    let root = exactFixtureURL()
    let snapshot = try DirectorySnapshot(
        root: root,
        files: ["src/lib.rs", "src/main.rs"]
    )
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let server = PipeFakeLSPServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        done: { done.signal() }
    )
    server.start()
    let session = try LSPLanguageSession.start(
        client: LSPClient(
            readHandle: serverToClient.fileHandleForReading,
            writeHandle: clientToServer.fileHandleForWriting
        ),
        restartClient: {
            throw ExactError.unavailable("restart factory failed")
        },
        projectURL: root,
        snapshot: snapshot,
        language: .rustAnalyzer(
            initializationOptions: [:],
            diagnosticObserver: nil
        ),
        requestTimeout: 1,
        closeGrace: 0.05,
        attribution: exactTestAttribution(provider: "fake-rust-analyzer")
    )
    defer {
        session.close()
        _ = done.wait(timeout: .now() + 5)
    }
    try serverToClient.fileHandleForWriting.close()

    do {
        _ = try session.definition(file: "src/lib.rs", byteOffset: 7)
        Issue.record("expected restart factory failure")
    } catch ExactError.unavailable(let detail) {
        #expect(detail.contains("restart factory failed"))
    }
    guard case .unavailable(let reason) = session.readiness else {
        Issue.record("expected unavailable readiness after restart factory failure")
        return
    }
    #expect(reason.contains("rust-analyzer restart exhausted"))
}

@Test
func rustAnalyzerParsesSingleLocationImplementation() throws {
    let location: [String: Any] = [
        "uri": exactFixtureURL()
            .appendingPathComponent("src/lib.rs")
            .absoluteString,
        "range": lspRange(line: 0, character: 7),
    ]

    try withFakeRustAnalyzerSession(implementationResult: location) { session in
        let startedAt = ContinuousClock.now
        let locations = try #require(try session.implementations(
            file: "src/lib.rs",
            byteOffset: 7
        ))
        print(String(
            format: "M6_IMPLEMENTATIONS shape=Location elapsedMS=%.3f",
            exactTestMilliseconds(since: startedAt)
        ))

        #expect(locations.count == 1)
        #expect(locations[0].file == "src/lib.rs")
        #expect(locations[0].line == 1)
        #expect(locations[0].column == 8)
    }
}

@Test
func rustAnalyzerParsesEveryLocationImplementation() throws {
    let dependencyRoot = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: dependencyRoot) }
    let dependency = dependencyRoot.appendingPathComponent("dependency.rs")
    try Data("pub fn external() {}\n".utf8).write(to: dependency)
    let locations: [[String: Any]] = [
        [
            "uri": exactFixtureURL()
                .appendingPathComponent("src/lib.rs")
                .absoluteString,
            "range": lspRange(line: 0, character: 7),
        ],
        [
            "uri": dependency.absoluteString,
            "range": lspRange(line: 0, character: 7),
        ],
    ]

    try withFakeRustAnalyzerSession(implementationResult: locations) { session in
        let startedAt = ContinuousClock.now
        let parsed = try #require(try session.implementations(
            file: "src/lib.rs",
            byteOffset: 7
        ))
        print(String(
            format: "M6_IMPLEMENTATIONS shape=Location[] elapsedMS=%.3f",
            exactTestMilliseconds(since: startedAt)
        ))

        #expect(parsed.count == 2)
        #expect(parsed.map(\.file) == ["src/lib.rs", dependency.path])
        #expect(parsed.map(\.column) == [8, 8])
    }
}

@Test
func rustAnalyzerTreatsNullImplementationAsNoResult() throws {
    try withFakeRustAnalyzerSession(
        implementationResult: NSNull()
    ) { session in
        let startedAt = ContinuousClock.now
        let result = try session.implementations(
            file: "src/lib.rs",
            byteOffset: 7
        )
        print(String(
            format: "M6_IMPLEMENTATIONS shape=null elapsedMS=%.3f",
            exactTestMilliseconds(since: startedAt)
        ))
        #expect(result == nil)
    }
}

@Test
func rustAnalyzerRequestsReferencesWithoutTheDeclaration() throws {
    let locations: [[String: Any]] = [[
        "uri": exactFixtureURL()
            .appendingPathComponent("src/main.rs")
            .absoluteString,
        "range": lspRange(line: 3, character: 12),
    ]]

    try withFakeRustAnalyzerSession(
        referencesProvider: true,
        referenceResult: locations,
        serverCheck: { server in
            #expect(server.receivedReferencesCapability)
            #expect(server.referenceIncludeDeclarations == [false])
        }
    ) { session in
        #expect(session.negotiatedCapabilities.contains(.references))
        let references = try #require(try session.references(
            file: "src/lib.rs",
            byteOffset: 7,
            includeDeclaration: false
        ))
        #expect(references.count == 1)
        #expect(references[0].file == "src/main.rs")
        #expect(references[0].line == 4)
        #expect(references[0].column == 13)
    }
}

@Test
func rustAnalyzerRequestsMarkdownHoverWhenNegotiated() throws {
    let hover: [String: Any] = ["contents": [
        "kind": "markdown",
        "value": "```rust\nfixture\n```\n\n```rust\npub fn target()\n```\n\n---\n\nDocs.",
    ]]
    try withFakeRustAnalyzerSession(
        hoverProvider: true,
        requestResponder: { method, _ in
            method == "textDocument/hover" ? .result(hover) : .useDefault
        },
        serverCheck: { server in
            #expect(server.receivedHoverContentFormat == ["markdown", "plaintext"])
            #expect(server.requestMethods.contains("textDocument/hover"))
        }
    ) { session in
        #expect(session.negotiatedCapabilities.contains(.hover))
        let result = try session.hover(
            file: "src/lib.rs",
            byteOffset: 7,
            batch: ExactRequestBatch()
        )
        #expect(result == .completed(
            "```rust\nfixture\n```\n\n```rust\npub fn target()\n```\n\n---\n\nDocs."
        ))
    }
}

@Test
func rustAnalyzerSkipsHoverWithoutProviderAndReportsEmptyHover() throws {
    try withFakeRustAnalyzerSession(hoverProvider: nil) { session in
        #expect(!session.negotiatedCapabilities.contains(.hover))
        let result = try session.hover(
            file: "src/lib.rs",
            byteOffset: 7,
            batch: ExactRequestBatch()
        )
        #expect(result == nil)
    }
    try withFakeRustAnalyzerSession(hoverProvider: [String: Any]()) { session in
        let result = try session.hover(
            file: "src/lib.rs",
            byteOffset: 7,
            batch: ExactRequestBatch()
        )
        #expect(result == .completed(nil))
    }
}

@Test
func hoverMarkdownFlattensEveryLSPContentShape() {
    #expect(exactHoverMarkdown(NSNull()) == nil)
    #expect(exactHoverMarkdown(["contents": ["kind": "markdown", "value": "  \n"]]) == nil)
    #expect(exactHoverMarkdown(["contents": "plain"]) == "plain")
    #expect(exactHoverMarkdown(["contents": ["language": "rust", "value": "fn a()"]])
        == "```rust\nfn a()\n```")
    #expect(exactHoverMarkdown(["contents": [
        ["language": "rust", "value": "fn a()"],
        "Docs.",
    ]]) == "```rust\nfn a()\n```\n\nDocs.")
}

@Test
func pyrightRequestsMarkdownHoverWhenNegotiated() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("def target():\n    \"\"\"Docs.\"\"\"\n".utf8)
        .write(to: root.appendingPathComponent("main.py"))
    let snapshot = try DirectorySnapshot(root: root, files: ["main.py"])
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let hover: [String: Any] = ["contents": [
        "kind": "markdown",
        "value": "```python\ndef target()\n```\n\nDocs.",
    ]]
    let server = PyrightFakeServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        hoverProvider: true,
        requestResponder: { method, _ in
            method == "textDocument/hover" ? .result(hover) : .useDefault
        },
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    let session = try LSPLanguageSession.start(
        client: client,
        restartClient: { throw ExactError.unavailable("fake restart unavailable") },
        projectURL: root,
        snapshot: snapshot,
        language: .pyright,
        requestTimeout: 5,
        closeGrace: 5,
        attribution: exactTestAttribution(provider: "fake-pyright")
    )
    defer {
        session.close()
        _ = done.wait(timeout: .now() + 5)
    }

    #expect(session.negotiatedCapabilities.contains(.hover))
    let result = try session.hover(
        file: "main.py",
        byteOffset: 4,
        batch: ExactRequestBatch()
    )
    #expect(result == .completed("```python\ndef target()\n```\n\nDocs."))
    #expect(server.requestMethods.contains("textDocument/hover"))
}

@Test
func pyrightSkipsHoverWithoutProviderAndReportsEmptyHover() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("def target():\n    pass\n".utf8)
        .write(to: root.appendingPathComponent("main.py"))
    let snapshot = try DirectorySnapshot(root: root, files: ["main.py"])
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let server = PyrightFakeServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        hoverProvider: nil,
        requestResponder: { method, _ in
            method == "textDocument/hover" ? .result(NSNull()) : .useDefault
        },
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    let session = try LSPLanguageSession.start(
        client: client,
        restartClient: { throw ExactError.unavailable("fake restart unavailable") },
        projectURL: root,
        snapshot: snapshot,
        language: .pyright,
        requestTimeout: 5,
        closeGrace: 5,
        attribution: exactTestAttribution(provider: "fake-pyright")
    )
    defer {
        session.close()
        _ = done.wait(timeout: .now() + 5)
    }

    #expect(!session.negotiatedCapabilities.contains(.hover))
    try #expect(session.hover(
        file: "main.py",
        byteOffset: 4,
        batch: ExactRequestBatch()
    ) == nil)

    // A server that advertises hover but answers null reports an empty
    // result, not an unsupported one.
    try withFakePyrightSession(
        root: root,
        snapshot: snapshot,
        hoverProvider: true,
        requestResponder: { method, _ in
            method == "textDocument/hover" ? .result(NSNull()) : .useDefault
        }
    ) { session in
        #expect(session.negotiatedCapabilities.contains(.hover))
        try #expect(session.hover(
            file: "main.py",
            byteOffset: 4,
            batch: ExactRequestBatch()
        ) == .completed(nil))
    }
}

private func withFakePyrightSession<T>(
    root: URL,
    snapshot: any Snapshot,
    hoverProvider: Any?,
    requestResponder: @escaping (String, Int) -> PipeFakeRequestResponse,
    body: (LSPLanguageSession) throws -> T
) throws -> T {
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let server = PyrightFakeServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        implementationProvider: false,
        hoverProvider: hoverProvider,
        requestResponder: requestResponder,
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    let session = try LSPLanguageSession.start(
        client: client,
        restartClient: { throw ExactError.unavailable("fake restart unavailable") },
        projectURL: root,
        snapshot: snapshot,
        language: .pyright,
        requestTimeout: 5,
        closeGrace: 5,
        attribution: exactTestAttribution(provider: "fake-pyright")
    )
    defer {
        session.close()
        _ = done.wait(timeout: .now() + 5)
    }
    return try body(session)
}

@Test
func typeScriptLanguageServerRequestsMarkdownHoverWhenNegotiated() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("// 你😀\nexport function target(): void {}\n".utf8)
        .write(to: root.appendingPathComponent("main.ts"))
    let snapshot = try DirectorySnapshot(root: root, files: ["main.ts"])
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let hover: [String: Any] = ["contents": [
        "kind": "markdown",
        "value": "```typescript\nexport function target(): void\n```\n\nDocs.",
    ]]
    let server = TypeScriptFakeServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        hoverProvider: true,
        requestResponder: { method, _ in
            method == "textDocument/hover" ? .result(hover) : .useDefault
        },
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    let session = try LSPLanguageSession.start(
        client: client,
        restartClient: { throw ExactError.unavailable("fake restart unavailable") },
        projectURL: root,
        snapshot: snapshot,
        language: .typeScript(
            initializationOptions: TypeScriptLanguageServerProvider.initializationOptions(
                tsserverPath: URL(fileURLWithPath: "/tmp/tsserver.js")
            )
        ),
        requestTimeout: 5,
        closeGrace: 5,
        attribution: exactTestAttribution(provider: "fake-typescript")
    )
    defer {
        session.close()
        _ = done.wait(timeout: .now() + 5)
    }

    #expect(session.negotiatedCapabilities.contains(.hover))
    let result = try session.hover(
        file: "main.ts",
        byteOffset: 22,
        batch: ExactRequestBatch()
    )
    #expect(result == .completed(
        "```typescript\nexport function target(): void\n```\n\nDocs."
    ))
    #expect(server.requestMethods.contains("textDocument/hover"))
}

@Test
func typeScriptLanguageServerSkipsHoverWithoutProvider() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("export function target(): void {}\n".utf8)
        .write(to: root.appendingPathComponent("main.ts"))
    let snapshot = try DirectorySnapshot(root: root, files: ["main.ts"])
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let server = TypeScriptFakeServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        hoverProvider: nil,
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    let session = try LSPLanguageSession.start(
        client: client,
        restartClient: { throw ExactError.unavailable("fake restart unavailable") },
        projectURL: root,
        snapshot: snapshot,
        language: .typeScript(
            initializationOptions: TypeScriptLanguageServerProvider.initializationOptions(
                tsserverPath: URL(fileURLWithPath: "/tmp/tsserver.js")
            )
        ),
        requestTimeout: 5,
        closeGrace: 5,
        attribution: exactTestAttribution(provider: "fake-typescript")
    )
    defer {
        session.close()
        _ = done.wait(timeout: .now() + 5)
    }

    #expect(!session.negotiatedCapabilities.contains(.hover))
    try #expect(session.hover(
        file: "main.ts",
        byteOffset: 22,
        batch: ExactRequestBatch()
    ) == nil)
}

@Test
func rustAnalyzerNegotiatesReferenceOptionsProvider() throws {
    try withFakeRustAnalyzerSession(
        referencesProvider: [String: Any]()
    ) { session in
        #expect(session.negotiatedCapabilities.contains(.references))
    }
}

@Test
func rustAnalyzerDoesNotNegotiateMissingReferenceProvider() throws {
    try withFakeRustAnalyzerSession(referencesProvider: nil) { session in
        #expect(!session.negotiatedCapabilities.contains(.references))
    }
}

@Test
func rustAnalyzerNegotiatesImplementationBooleanProvider() throws {
    try withFakeRustAnalyzerSession(
        implementationProvider: true,
        implementationResult: NSNull()
    ) { session in
        #expect(session.negotiatedCapabilities.contains(.implementations))
    }
}

@Test
func rustAnalyzerNegotiatesImplementationObjectProvider() throws {
    try withFakeRustAnalyzerSession(
        implementationProvider: [String: Any](),
        implementationResult: NSNull()
    ) { session in
        #expect(session.negotiatedCapabilities.contains(.implementations))
    }
}

@Test
func rustAnalyzerDoesNotNegotiateMissingImplementationProvider() throws {
    try withFakeRustAnalyzerSession(
        implementationProvider: nil,
        implementationResult: NSNull()
    ) { session in
        #expect(!session.negotiatedCapabilities.contains(.implementations))
    }
}

@Test
func rustAnalyzerDoesNotNegotiateFalseImplementationProvider() throws {
    try withFakeRustAnalyzerSession(
        implementationProvider: false,
        implementationResult: NSNull()
    ) { session in
        #expect(!session.negotiatedCapabilities.contains(.implementations))
    }
}

@Test
func rustAnalyzerParsesIncomingCallHierarchyRelation() throws {
    let root = try temporaryCallHierarchyFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let aURI = root.appendingPathComponent("src/a.rs").absoluteString
    let bURI = root.appendingPathComponent("src/b.rs").absoluteString
    let incoming: [[String: Any]] = [[
        "from": [
            "name": "foo",
            "kind": 12,
            "uri": aURI,
            "range": lspRange(line: 2, character: 0),
            "selectionRange": lspRange(line: 2, character: 7),
        ],
        "fromRanges": [
            lspRange(line: 3, character: 16),
            lspRange(line: 4, character: 17),
        ],
    ]]
    let bar = ExactCallHierarchyItem(
        name: "bar",
        kind: 12,
        uri: bURI,
        range: ExactLocation(file: "src/b.rs", byteOffset: 0, line: 1, column: 1),
        selectionRange: ExactLocation(
            file: "src/b.rs",
            byteOffset: 7,
            line: 1,
            column: 8
        ),
        data: nil
    )

    try withFakeRustAnalyzerSession(
        root: root,
        snapshotFiles: ["src/a.rs", "src/b.rs"],
        incomingCallResult: incoming
    ) { session in
        let startedAt = ContinuousClock.now
        let relations = try #require(try session.incomingCalls(item: bar))
        print(String(
            format: "M6_CALL_HIERARCHY step=incoming elapsedMS=%.3f",
            exactTestMilliseconds(since: startedAt)
        ))

        #expect(relations.count == 1)
        #expect(relations[0].item.name == "foo")
        #expect(relations[0].item.selectionRange.file == "src/a.rs")
        #expect(relations[0].callSites.count == 2)
        #expect(relations[0].callSites.map(\.file) == ["src/a.rs", "src/a.rs"])
        #expect(relations[0].callSites.map(\.line) == [4, 5])
    }
}

@Test
func rustAnalyzerPreparesEveryItemAndUsesSourceURIForOutgoingCallSites() throws {
    let root = try temporaryCallHierarchyFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let aURI = root.appendingPathComponent("src/a.rs").absoluteString
    let bURI = root.appendingPathComponent("src/b.rs").absoluteString
    let foo: [String: Any] = [
        "name": "foo",
        "kind": 12,
        "uri": aURI,
        "range": lspRange(line: 2, character: 0),
        "selectionRange": lspRange(line: 2, character: 7),
    ]
    let bar: [String: Any] = [
        "name": "bar",
        "kind": 12,
        "uri": bURI,
        "range": lspRange(line: 0, character: 0),
        "selectionRange": lspRange(line: 0, character: 7),
    ]
    let outgoing: [[String: Any]] = [[
        "to": bar,
        "fromRanges": [
            lspRange(line: 3, character: 16),
            lspRange(line: 4, character: 17),
        ],
    ]]

    try withFakeRustAnalyzerSession(
        root: root,
        snapshotFiles: ["src/a.rs", "src/b.rs"],
        prepareCallHierarchyResult: [foo, bar],
        outgoingCallResult: outgoing
    ) { session in
        let prepareStartedAt = ContinuousClock.now
        let items = try #require(try session.prepareCallHierarchy(
            file: "src/a.rs",
            byteOffset: 0
        ))
        print(String(
            format: "M6_CALL_HIERARCHY step=prepare elapsedMS=%.3f",
            exactTestMilliseconds(since: prepareStartedAt)
        ))
        #expect(items.map(\.name) == ["foo", "bar"])

        let outgoingStartedAt = ContinuousClock.now
        let relations = try #require(try session.outgoingCalls(item: items[0]))
        print(String(
            format: "M6_CALL_HIERARCHY step=outgoing elapsedMS=%.3f",
            exactTestMilliseconds(since: outgoingStartedAt)
        ))
        #expect(relations.count == 1)
        #expect(relations[0].item.selectionRange.file == "src/b.rs")
        #expect(relations[0].callSites.count == 2)
        #expect(relations[0].callSites.map(\.file) == ["src/a.rs", "src/a.rs"])
        #expect(!relations[0].callSites.contains { $0.file == "src/b.rs" })
        #expect(relations[0].callSites.map(\.line) == [4, 5])
    }
}

@Test
func rustAnalyzerTreatsEmptyCallHierarchyPrepareAsEmpty() throws {
    let root = try temporaryCallHierarchyFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try withFakeRustAnalyzerSession(
        root: root,
        snapshotFiles: ["src/a.rs", "src/b.rs"],
        prepareCallHierarchyResult: []
    ) { session in
        let items = try #require(try session.prepareCallHierarchy(
            file: "src/a.rs",
            byteOffset: 0
        ))
        #expect(items.isEmpty)
    }
}

@Test
func rustAnalyzerNegotiatesCallHierarchyBooleanProvider() throws {
    try withFakeRustAnalyzerSession(callHierarchyProvider: true) { session in
        #expect(session.negotiatedCapabilities.contains(.callHierarchy))
    }
}

@Test
func rustAnalyzerNegotiatesCallHierarchyObjectProvider() throws {
    try withFakeRustAnalyzerSession(
        callHierarchyProvider: [String: Any]()
    ) { session in
        #expect(session.negotiatedCapabilities.contains(.callHierarchy))
    }
}

@Test
func rustAnalyzerDoesNotNegotiateMissingCallHierarchyProvider() throws {
    try withFakeRustAnalyzerSession(callHierarchyProvider: nil) { session in
        #expect(!session.negotiatedCapabilities.contains(.callHierarchy))
    }
}

@Test
func lspClientWaitsForServerStatusQuiescent() throws {
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let server = PipeFakeLSPServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        serverStatusQuiescent: false,
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    defer {
        client.close(grace: 1)
        _ = done.wait(timeout: .now() + 1)
    }

    _ = try client.initialize(
        rootURL: URL(fileURLWithPath: "/fixture", isDirectory: true),
        timeout: 1
    )
    #expect(!client.isQuiescent)
    Thread.detachNewThread {
        Thread.sleep(forTimeInterval: 0.05)
        try? server.sendServerStatus(quiescent: true)
    }
    try client.waitForQuiescence(method: "test/readiness", timeout: 1)

    #expect(client.isQuiescent)
    #expect(server.receivedServerStatusCapability)
}

@Test
func rustAnalyzerReturnsReadyNullWithoutBlindRetry() throws {
    try withFakeRustAnalyzerSession(
        requestResponder: { method, _ in
            method == "textDocument/definition" ? .result(NSNull()) : .useDefault
        },
        serverCheck: { server in
            #expect(
                server.requestMethods.filter { $0 == "textDocument/definition" }
                    .count == 1
            )
            #expect(server.receivedServerStatusCapability)
        }
    ) { session in
        let result = try session.definition(file: "src/main.rs", byteOffset: 0)
        guard case .completed(let targets) = result else {
            Issue.record("expected completed empty definition result")
            return
        }
        #expect(targets.isEmpty)
    }
}

@Test
func rustAnalyzerPreservesEveryDefinitionTarget() throws {
    let targetURI = exactFixtureURL()
        .appendingPathComponent("src/lib.rs")
        .absoluteString
    let targets: [[String: Any]] = [0, 2].map { line in
        [
            "targetUri": targetURI,
            "targetRange": lspRange(line: line, character: 0),
            "targetSelectionRange": lspRange(line: line, character: 7),
        ]
    }
    try withFakeRustAnalyzerSession(
        requestResponder: { method, _ in
            method == "textDocument/definition"
                ? .result(targets) : .useDefault
        }
    ) { session in
        let result = try session.definition(file: "src/main.rs", byteOffset: 0)
        guard case .completed(let parsed) = result else {
            Issue.record("definition query did not complete")
            return
        }
        #expect(parsed.map(\.location.line) == [1, 3])
    }
}

/// A cold-started rust-analyzer is ready once it reports quiescence, with
/// no request needed; the coordinator learns it through `onReady`.
@Test
func rustAnalyzerSessionBecomesReadyOnQuiescenceWithoutARequest() throws {
    try withFakeRustAnalyzerSession(
        serverCheck: { server in
            #expect(!server.requestMethods.contains("textDocument/definition"))
        }
    ) { session in
        let notified = DispatchSemaphore(value: 0)
        session.onReady = { notified.signal() }
        #expect(notified.wait(timeout: .now() + 5) == .success)
        #expect(session.readiness == .ready)
    }
}

@Test
func rustAnalyzerCancelledReadinessWaitDoesNotSendRequest() throws {
    try withFakeRustAnalyzerSession(
        serverStatusQuiescent: false,
        serverCheck: { server in
            #expect(
                !server.requestMethods.contains("textDocument/definition")
            )
        }
    ) { session in
        let batch = ExactRequestBatch()
        let finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            _ = try? session.definition(
                file: "src/main.rs",
                byteOffset: 0,
                batch: batch
            )
            finished.signal()
        }
        Thread.sleep(forTimeInterval: 0.05)
        session.cancel(batch: batch)
        #expect(finished.wait(timeout: .now() + 1) == .success)
    }
}

@Test
func rustAnalyzerContentModifiedRetryDoesNotBlockOperationLock() throws {
    let responses = RetryResponseState()
    try withFakeRustAnalyzerSession(
        requestResponder: { method, _ in
            guard method == "textDocument/definition" else {
                return .useDefault
            }
            return responses.next()
        }
    ) { session in
        let firstDone = DispatchSemaphore(value: 0)
        let secondDone = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            _ = try? session.definition(file: "src/main.rs", byteOffset: 0)
            firstDone.signal()
        }
        #expect(waitUntil("content-modified request reaches the provider", timeout: 1) {
            responses.count >= 1
        })

        Thread.detachNewThread {
            _ = try? session.definition(file: "src/main.rs", byteOffset: 0)
            secondDone.signal()
        }
        let secondEnteredDuringRetry =
            secondDone.wait(timeout: .now() + 0.5) == .success
        #expect(firstDone.wait(timeout: .now() + 3) == .success)
        #expect(
            secondEnteredDuringRetry
                || secondDone.wait(timeout: .now() + 3) == .success
        )

        print(
            "retry lock releasedDuringDelay=\(secondEnteredDuringRetry)"
                + " requests=\(responses.count)"
        )
        #expect(secondEnteredDuringRetry)
    }
}

@Test
func rustAnalyzerNotReadyEmptyRetryDoesNotSpendContentModifiedBudget() throws {
    let root = exactFixtureURL()
    let snapshot = try DirectorySnapshot(
        root: root,
        files: ["src/lib.rs", "src/main.rs"]
    )
    let location: [String: Any] = [
        "uri": root.appendingPathComponent("src/lib.rs").absoluteString,
        "range": lspRange(line: 0, character: 7),
    ]
    let requests = NSLockedCounter()
    var statusServer: PipeFakeLSPServer?
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let server = PipeFakeLSPServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        requestResponder: { method, _ in
            guard method == "textDocument/implementation" else {
                return .useDefault
            }
            requests.increment()
            switch requests.value {
            case 1:
                // Empty answer while the server stops being quiescent.
                let server = statusServer
                try? server?.sendServerStatus(quiescent: false)
                Thread.detachNewThread {
                    Thread.sleep(forTimeInterval: 0.05)
                    try? server?.sendServerStatus(quiescent: true)
                }
                return .result(NSNull())
            case 4:
                return .result([location])
            default:
                return .error(code: -32801, message: "content modified")
            }
        },
        done: { done.signal() }
    )
    statusServer = server
    server.start()
    let session = try LSPLanguageSession.start(
        client: LSPClient(
            readHandle: serverToClient.fileHandleForReading,
            writeHandle: clientToServer.fileHandleForWriting
        ),
        restartClient: { throw ExactError.unavailable("fake restart unavailable") },
        projectURL: root,
        snapshot: snapshot,
        language: .rustAnalyzer(
            initializationOptions: [:],
            diagnosticObserver: nil
        ),
        requestTimeout: 5,
        closeGrace: 5,
        attribution: exactTestAttribution(provider: "fake-rust-analyzer")
    )
    defer {
        session.close()
        _ = done.wait(timeout: .now() + 5)
    }

    // Not-ready empty (free), content modified twice (budget 2), then found.
    let found = try #require(try session.implementations(
        file: "src/lib.rs",
        byteOffset: 7
    ))
    #expect(found.count == 1)
    #expect(requests.value == 4)

    // The third consecutive content-modified reply is not retried.
    do {
        _ = try session.implementations(file: "src/lib.rs", byteOffset: 7)
        Issue.record("expected the third content-modified reply to surface")
    } catch LSPError.requestFailed(let code, _) {
        #expect(code == -32801)
    }
    #expect(requests.value == 7)
}

@Test
func exactRequestBatchCapsProviderBoundaryConcurrency() {
    let expectedLimit = 4
    #expect(ExactRequestBatch.maximumConcurrentRequests == expectedLimit)
    let batch = ExactRequestBatch()
    let probe = BatchConcurrencyProbe()
    let workersDone = DispatchGroup()
    for _ in 0..<12 {
        workersDone.enter()
        Thread.detachNewThread {
            defer { workersDone.leave() }
            guard batch.acquire() else { return }
            probe.enter()
            probe.waitForRelease()
            probe.leave()
            batch.release()
        }
    }

    #expect(waitUntil("provider batch reaches its concurrency cap", timeout: 1) {
        probe.active == expectedLimit
    })
    probe.release()
    #expect(workersDone.wait(timeout: .now() + 3) == .success)

    print(
        "batch concurrency limit=\(ExactRequestBatch.maximumConcurrentRequests)"
            + " maxInFlight=\(probe.maximumActive)"
    )
    #expect(probe.maximumActive == expectedLimit)
}

@Test
func rustAnalyzerCancelledBatchNeverEntersProviderAfterOperationQueue()
    throws
{
    let responses = CancellationResponseState(
        successURI: exactFixtureURL()
            .appendingPathComponent("src/lib.rs")
            .absoluteString
    )
    try withFakeRustAnalyzerSession(
        requestResponder: { method, _ in
            guard method == "textDocument/definition" else {
                return .useDefault
            }
            return responses.next()
        }
    ) { session in
        let staleBatch = ExactRequestBatch()
        let staleFanout = 32
        let cancellationFailures = NSLockedCounter()
        let started = DispatchSemaphore(value: 0)
        let staleDone = DispatchGroup()
        for _ in 0..<staleFanout {
            staleDone.enter()
            Thread.detachNewThread {
                defer { staleDone.leave() }
                started.signal()
                let result = Result {
                    try session.definition(
                        file: "src/main.rs",
                        byteOffset: 0,
                        batch: staleBatch
                    )
                }
                if case .success(.cancelled) = result {} else {
                    cancellationFailures.increment()
                }
            }
        }
        for _ in 0..<staleFanout {
            #expect(started.wait(timeout: .now() + 1) == .success)
        }
        #expect(waitUntil("first stale-batch request reaches the provider", timeout: 1) {
            responses.count == 1
        })
        Thread.sleep(forTimeInterval: 0.05)

        session.cancel(batch: staleBatch)
        #expect(staleDone.wait(timeout: .now() + 3) == .success)
        #expect(cancellationFailures.value == 0)
        let staleRequestsAfterCancel = responses.count
        Thread.sleep(forTimeInterval: 0.05)
        #expect(responses.count == staleRequestsAfterCancel)
        let current = try session.definition(
            file: "src/main.rs",
            byteOffset: 0,
            batch: ExactRequestBatch()
        )

        print(
            "cancelled batch provider requests staleQueued=\(staleFanout)"
                + " staleActual=\(staleRequestsAfterCancel)"
                + " totalAfterCurrent=\(responses.count)"
        )
        if case .completed = current {
            // expected
        } else {
            Issue.record("current definition request did not complete")
        }
        #expect(staleRequestsAfterCancel == 1)
        #expect(responses.count == 2)
    }
}

@Test
func pyrightExitReadinessIncludesBoundedDiagnosticTail() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let response = try LSPFraming.encode([
        "jsonrpc": "2.0", "id": 1,
        "result": ["capabilities": ["definitionProvider": true]],
    ])
    let frame = try #require(String(data: response, encoding: .utf8))
    let output = String(repeating: "x", count: 70_000)
        + "\nError: Cannot find module pyright-langserver\n"
    let client = try LSPClient(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "printf '%s' '\(frame)'; sleep 0.2; printf '%s' '\(output)' >&2; exit 1"]
    )
    let session = try LSPLanguageSession.start(
        client: client,
        restartClient: { throw ExactError.unavailable("unexpected restart") },
        projectURL: root,
        snapshot: DirectorySnapshot(root: root, files: []),
        language: .pyright,
        requestTimeout: 2,
        closeGrace: 0.05,
        attribution: exactTestAttribution(provider: "fake-pyright")
    )
    defer { session.close() }
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
        if case .unavailable = session.readiness,
           client.diagnosticText.contains("Cannot find module") { break }
        Thread.sleep(forTimeInterval: 0.01)
    }
    guard case .unavailable(let reason) = session.readiness else {
        Issue.record("expected exited provider to be unavailable")
        return
    }
    #expect(reason.contains("pyright exited (1)"))
    #expect(reason.contains("Error: Cannot find module pyright-langserver"))
    #expect(reason.count < 1_100)
    #expect(client.diagnosticText.utf8.count <= 16_384)
}

@Test
func diagnosticObserverFiresForStderrOutsideClientLock() async throws {
    let client = try LSPClient(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: [
            "-c",
            "printf 'failed to resolve dependency; --offline was specified' >&2; sleep 5",
        ]
    )
    defer { client.close(grace: 0.05) }
    let (diagnostics, continuation) = AsyncStream<String>.makeStream()
    client.observeDiagnostics { [weak client] diagnostic in
        _ = client?.diagnosticText
        continuation.yield(diagnostic)
    }

    let diagnostic = await nextDiagnostic(diagnostics)

    #expect(diagnostic?.contains("--offline was specified") == true)
}

@Test
func closeForceKillsAndReapsUnresponsiveProcess() throws {
    let client = try LSPClient(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "trap '' 15; while :; do :; done"]
    )
    let pid = try #require(client.processIdentifier)
    Thread.sleep(forTimeInterval: 0.05)

    let started = Date()
    client.close(grace: 0.05)

    #expect(Date().timeIntervalSince(started) < 1)
    #expect(!client.isRunning)
    #expect(client.didForceKill)
    #expect(client.didReap)
    errno = 0
    #expect(waitpid(pid, nil, WNOHANG) == -1)
    #expect(errno == ECHILD)
}

@Test
func childProcessRegistryRegistersAndUnregistersConcurrently() async {
    #expect(ci_process_guard_install())
    let results = await withTaskGroup(
        of: (pid_t, Bool).self,
        returning: [(pid_t, Bool)].self
    ) { group in
        for worker in 0..<24 {
            group.addTask {
                let pid = pid_t(2_000_000 + worker)
                for _ in 0..<500 {
                    guard ci_process_guard_register(pid, false),
                          ci_process_guard_contains(pid),
                          ci_process_guard_unregister(pid)
                    else {
                        return (pid, false)
                    }
                }
                return (pid, !ci_process_guard_contains(pid))
            }
        }
        var results: [(pid_t, Bool)] = []
        for await result in group {
            results.append(result)
        }
        return results
    }

    let failures = results.filter { !$0.1 }.map(\.0).sorted()
    print(
        "process-guard concurrency workers=24 iterations=500"
            + " failures=\(failures)"
    )
    #expect(failures.isEmpty)
}

@Test
func crashGuardKillsRegisteredGrandchildAndReraisesAbort() throws {
    var helperPID: pid_t = 0
    var fakeChildPID: pid_t = 0
    try #require(ci_test_spawn_abort_helper(
        false,
        &helperPID,
        &fakeChildPID
    ))
    let unguardedStatus = try waitForProcess(helperPID)
    let unguardedSignal = unguardedStatus & 0x7f
    let orphanSurvived = processExists(fakeChildPID)
    print(
        "process-guard control handler=off"
            + " helperSignal=\(unguardedSignal)"
            + " orphanAlive=\(orphanSurvived)"
    )
    #expect(unguardedSignal == SIGABRT)
    #expect(orphanSurvived)
    Darwin.kill(fakeChildPID, SIGKILL)
    #expect(waitForProcessToDisappear(fakeChildPID))

    try #require(ci_test_spawn_abort_helper(
        true,
        &helperPID,
        &fakeChildPID
    ))
    let guardedStatus = try waitForProcess(helperPID)
    let guardedSignal = guardedStatus & 0x7f
    let orphanDisappeared = waitForProcessToDisappear(fakeChildPID)
    print(
        "process-guard fixed handler=on"
            + " helperSignal=\(guardedSignal)"
            + " orphanAlive=\(!orphanDisappeared)"
    )
    #expect(guardedSignal == SIGABRT)
    #expect(orphanDisappeared)
    if !orphanDisappeared {
        Darwin.kill(fakeChildPID, SIGKILL)
    }
}

@Test
func terminationGuardKillsRegisteredGrandchildAndPreservesDefaultSignal()
    async throws
{
    for signal in [SIGTERM, SIGINT, SIGHUP] {
        let (deliveredSignal, orphanDisappeared) =
            try await guardedSignalResult(signal)
        print(
            "process-guard termination signal=\(signal)"
                + " helperSignal=\(deliveredSignal)"
                + " orphanAlive=\(!orphanDisappeared)"
        )

        #expect(deliveredSignal == signal)
        #expect(orphanDisappeared)
    }
}

@Test
func reaperKillsRegisteredGrandchildAfterParentSIGKILL() async throws {
    let (deliveredSignal, orphanDisappeared) =
        try await guardedSignalResult(SIGKILL)
    print(
        "process-guard uncatchable signal=\(SIGKILL)"
            + " helperSignal=\(deliveredSignal)"
            + " orphanAlive=\(!orphanDisappeared)"
    )

    #expect(deliveredSignal == SIGKILL)
    #expect(orphanDisappeared)
}

@Test
func ciProcessGuardUnregisterKillsOwnedGroupLeaderAndGrandchild() throws {
    var leaderPID: pid_t = 0
    var grandchildPID: pid_t = 0
    var grandchildAliveAfterUnregister = false
    try #require(ci_test_spawn_guard_leader(
        true,
        &leaderPID,
        &grandchildPID,
        &grandchildAliveAfterUnregister
    ))
    #expect(!processExists(leaderPID))
    #expect(!processExists(grandchildPID))
    print(
        "process-guard owned-pgid cleanup"
            + " grandchildAliveAfterUnregister=\(grandchildAliveAfterUnregister)"
    )
    #expect(!grandchildAliveAfterUnregister)
}

@Test
func pyrightSurvivesParentProbeIntervalsAndFindsDefinitionWhenInstalled() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    guard let executable = PyrightProvider.findExecutable(projectURL: root) else {
        try Test.cancel("pyright parent-probe regression: pyright-langserver is not installed")
    }
    let cache = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: cache) }
    try Data("class Reply: ...\ndef answer():\n    return Reply()\n".utf8)
        .write(to: root.appendingPathComponent("helper.py"))
    let source = "from helper import answer\nanswer()\nreply = answer()\n"
    try Data(source.utf8).write(to: root.appendingPathComponent("main.py"))
    let snapshot = try DirectorySnapshot(root: root, files: ["helper.py", "main.py"])
    let session: any ExactSession
    do {
        let provider = try PyrightProvider(
            projectURL: root,
            executableURL: executable,
            cacheURL: cache,
            requestTimeout: 10,
            closeGrace: 1
        )
        session = try provider.prepare(
            snapshot: snapshot,
            profile: ExactProfileKey(snapshot: snapshot, language: .python),
            trustMode: .safe
        )
        print("pyright parent-probe regression: \(provider.toolVersion)")
    } catch ExactError.unavailable(let detail) where detail.contains("sandbox-exec") {
        try Test.cancel("pyright parent-probe regression: \(detail); noBareExecution=true")
    }
    defer { session.close() }
    // Pyright probes the parent every 3 seconds; cross two probes before querying.
    Thread.sleep(forTimeInterval: 6.5)
    if case .unavailable(let reason) = session.readiness {
        Issue.record("Pyright exited before the definition request: \(reason)")
        return
    }
    let call = try #require(source.range(of: "answer()\nreply"))
    let location = try onlyDefinitionLocation(try session.definition(
        file: "main.py",
        byteOffset: source[..<call.lowerBound].utf8.count
    ))
    #expect(session.readiness == .ready)
    #expect(location.file == "helper.py")
    #expect(location.line == 2)
    #expect(location.column == 5)
    // Pyright answers typeDefinition: the inferred binding lands on its class.
    let reply = try #require(source.range(of: "reply"))
    let type = try onlyDefinitionLocation(try session.typeDefinition(
        file: "main.py",
        byteOffset: source[..<reply.lowerBound].utf8.count
    ))
    #expect(type.file == "helper.py")
    #expect(type.line == 1)
    session.close()
    #expect(session.readiness == .closed)
}

@Test(.enabled(if: RustAnalyzerProvider.findExecutable() != nil, "rust-analyzer is not installed"))
func rustAnalyzerFindsCrossFileDefinitionWhenInstalled() throws {
    let executableURL = try #require(RustAnalyzerProvider.findExecutable())
    let fixture = try copiedFixture()
    defer { try? FileManager.default.removeItem(at: fixture) }
    let cache = FileManager.default.temporaryDirectory.appendingPathComponent(
        "CodeInsightExactCache-\(UUID().uuidString)",
        isDirectory: true
    )
    defer { try? FileManager.default.removeItem(at: cache) }
    let snapshot = try DirectorySnapshot(root: fixture)
    let provider: RustAnalyzerProvider
    let session: any ExactSession
    do {
        provider = try RustAnalyzerProvider(
            projectURL: fixture,
            executableURL: executableURL,
            cacheURL: cache,
            requestTimeout: 30,
            closeGrace: 30
        )
        session = try provider.prepare(
            snapshot: snapshot,
            profile: ExactProfileKey(projectURL: fixture),
            trustMode: .safe
        )
    } catch ExactError.unavailable(let detail)
        where detail.contains("sandbox-exec")
    {
        // Safe exact is intentionally disabled instead of running bare.
        try Test.cancel("rust-analyzer: \(detail); noBareExecution=true")
    }
    defer { session.close() }
    #expect(session.readiness == .preparing)
    let bytes = try snapshot.readBytes(path: "src/main.rs")
    let source = try #require(String(data: Data(bytes), encoding: .utf8))
    let call = try #require(
        source.range(of: "answer();", options: .backwards)
    )
    let byteOffset = source[..<call.lowerBound].utf8.count

    let location = try onlyDefinitionLocation(try session.definition(
        file: "src/main.rs",
        byteOffset: byteOffset
    ))

    #expect(session.readiness == .ready)
    #expect(location.file == "src/lib.rs")
    #expect(location.line == 1)
    #expect(location.column == 8)
    // This fixture's build.rs makes Cargo load its cc toolchain dependency.
    // Safe limitations remain explicit; an offline miss is an additional,
    // orthogonal limitation.
    #expect(session.attribution.environment.trustMode == .safe)
    #expect(session.attribution.environment.limitations.contains(.buildScriptsDisabled))
    #expect(session.attribution.environment.limitations.contains(.procMacrosDisabled))
    #expect(session.attribution.configFingerprint.count == 64)
    #expect(session.attribution.environmentFingerprint.count == 64)
}

@Test
func sandboxRejectsOverlappingCacheBeforeCreatingDirectories() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project", isDirectory: true)
    let link = root.appendingPathComponent("linked-project", isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: project)
    for cache in [project.appendingPathComponent("cache"), link.appendingPathComponent("cache"), root] {
        #expect {
            try Sandbox(projectURL: project, cacheURL: cache, trustMode: .safe,
                        helperURL: URL(fileURLWithPath: "/usr/bin/true"))
        } throws: { error in
            guard case ExactError.unavailable(let reason) = error else { return false }
            return reason.contains("overlap")
        }
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: project.path).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("tmp").path))
}

@Test
func sandboxDeniesProjectWrites() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project", isDirectory: true)
    let cache = root.appendingPathComponent("cache", isDirectory: true)
    try FileManager.default.createDirectory(
        at: project, withIntermediateDirectories: true)
    let denied = project.appendingPathComponent("DENIED")
    let sandbox = try availableSandbox(
        project: project,
        cache: cache,
        mode: .safe,
        helper: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "printf denied > \"$1\"", "probe", denied.path]
    )

    let result = try run(sandbox)

    #expect(result.status != 0)
    #expect(!FileManager.default.fileExists(atPath: denied.path))
    #expect(sandbox.environment["CARGO_NET_OFFLINE"] == "true")
    print("sandbox-semantics projectWrite=denied status=\(result.status)")
}

@Test
func sandboxAllowsPrivateCacheWrites() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project", isDirectory: true)
    let cache = root.appendingPathComponent("cache", isDirectory: true)
    try FileManager.default.createDirectory(
        at: project, withIntermediateDirectories: true)
    let allowed = cache.appendingPathComponent("ALLOWED")
    let sandbox = try availableSandbox(
        project: project,
        cache: cache,
        mode: .safe,
        helper: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "printf allowed > \"$1\"", "probe", allowed.path]
    )

    let result = try run(sandbox)

    if result.status != 0 { print("cache-write output=\(result.output)") }
    #expect(result.status == 0)
    #expect(try String(contentsOf: allowed, encoding: .utf8) == "allowed")
    print("sandbox-semantics cacheWrite=allowed status=\(result.status)")
}

@Test
func sandboxReadsBorrowedDependenciesThroughLinksButNeverWritesThem() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("checkout", isDirectory: true)
    let cache = root.appendingPathComponent("cache", isDirectory: true)
    let modules = root.appendingPathComponent("workspace/node_modules", isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
    try Data("export {}\n".utf8).write(to: modules.appendingPathComponent("index.d.ts"))
    try FileManager.default.createSymbolicLink(
        at: project.appendingPathComponent("node_modules"),
        withDestinationURL: modules
    )
    let sandbox = try availableSandbox(
        project: project,
        cache: cache,
        mode: .safe,
        helper: URL(fileURLWithPath: "/bin/sh"),
        arguments: [
            "-c",
            "cat \"$1/index.d.ts\" && ! printf x > \"$1/linked\" 2>/dev/null"
                + " && ! printf x > \"$2/real\" 2>/dev/null",
            "probe",
            project.appendingPathComponent("node_modules").path,
            modules.path,
        ]
    )

    let result = try run(sandbox)

    #expect(result.status == 0, "\(result.output)")
    #expect(result.output.contains("export {}"))
    #expect(try FileManager.default.contentsOfDirectory(atPath: modules.path) == ["index.d.ts"])
}

@Test
func sandboxDeniesNetworkToLocalListener() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project", isDirectory: true)
    let cache = root.appendingPathComponent("cache", isDirectory: true)
    try FileManager.default.createDirectory(
        at: project, withIntermediateDirectories: true)
    _ = try availableSandbox(
        project: project,
        cache: cache,
        mode: .safe,
        helper: URL(fileURLWithPath: "/usr/bin/true"),
        arguments: []
    )
    let (listener, port) = try localListener()
    defer { Darwin.close(listener) }

    let direct = try run(
        executable: URL(fileURLWithPath: "/usr/bin/nc"),
        arguments: ["-z", "-w", "1", "127.0.0.1", String(port)]
    )
    #expect(direct.status == 0)
    let deniedLaunch = try availableSandbox(
        project: project,
        cache: cache,
        mode: .safe,
        helper: URL(fileURLWithPath: "/usr/bin/nc"),
        arguments: ["-z", "-w", "1", "127.0.0.1", String(port)]
    )
    let denied = try run(deniedLaunch)

    #expect(denied.status != 0)
    print("sandbox-semantics network=denied status=\(denied.status)")
}

@Test
func trustedSandboxAllowsTargetButStillDeniesNetwork() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project", isDirectory: true)
    let target = project.appendingPathComponent("target", isDirectory: true)
    let cache = root.appendingPathComponent("cache", isDirectory: true)
    try FileManager.default.createDirectory(
        at: target, withIntermediateDirectories: true)
    let allowed = target.appendingPathComponent("ALLOWED")
    let writeSandbox = try availableSandbox(
        project: project,
        cache: cache,
        mode: .trusted,
        helper: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "printf target > \"$1\"", "probe", allowed.path]
    )

    let write = try run(writeSandbox)
    if write.status != 0 { print("target-write output=\(write.output)") }
    #expect(write.status == 0)
    #expect(try String(contentsOf: allowed, encoding: .utf8) == "target")
    #expect(writeSandbox.environment["CARGO_NET_OFFLINE"] == "true")

    let (listener, port) = try localListener()
    defer { Darwin.close(listener) }
    let networkSandbox = try Sandbox(
        projectURL: project,
        cacheURL: cache,
        trustMode: .trusted,
        helperURL: URL(fileURLWithPath: "/usr/bin/nc"),
        helperArguments: ["-z", "-w", "1", "127.0.0.1", String(port)]
    )
    let network = try run(networkSandbox)
    #expect(network.status != 0)
    print(
        "sandbox-semantics trustedTarget=allowed network=denied"
            + " offline=1"
    )
}

@Test
func sandboxShimSetsTheAddressSpaceLimitButNoCPULimit() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project", isDirectory: true)
    let cache = root.appendingPathComponent("cache", isDirectory: true)
    try FileManager.default.createDirectory(
        at: project, withIntermediateDirectories: true)
    let script = """
        test "$(ulimit -S -t)" = unlimited && test "$(ulimit -S -v)" = "$1"
        """
    let sandbox = try availableSandbox(
        project: project,
        cache: cache,
        mode: .safe,
        helper: URL(fileURLWithPath: "/bin/sh"),
        arguments: [
            "-c", script, "probe",
            String(Sandbox.addressSpaceLimitKiB),
        ]
    )

    let result = try run(sandbox)

    #expect(result.status == 0)
    print(
        "rlimit cpuSeconds=unlimited"
            + " addressSpaceKiB=\(Sandbox.addressSpaceLimitKiB)"
    )
}

@Test
func trustRegistryRoundTrip() async throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("trust.json")
    let repository = root.appendingPathComponent("repo", isDirectory: true)
    try FileManager.default.createDirectory(
        at: repository,
        withIntermediateDirectories: true
    )
    let registry = TrustRegistry(fileURL: file)
    let grantedAt = Date(timeIntervalSince1970: 1_700_000_000)

    try await registry.grant(
        repository.appendingPathComponent("../repo"),
        mode: .trusted,
        grantedAt: grantedAt
    )
    #expect(modeName(await registry.query(repository)) == "trusted")
    let object = try #require(
        try JSONSerialization.jsonObject(with: Data(contentsOf: file))
            as? [String: Any]
    )
    let entry = try #require(object[repository.path] as? [String: Any])
    #expect(entry["mode"] as? String == "trusted")
    #expect(entry["grantedAt"] as? String != nil)
    let reloaded = TrustRegistry(fileURL: file)
    #expect(modeName(await reloaded.query(repository)) == "trusted")
    try await reloaded.revoke(repository)
    #expect(await reloaded.query(repository) == nil)
}

@Test
func trustRegistryTreatsCorruptJSONAsEmptyAndRecovers() async throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("trust.json")
    try Data("{not-json".utf8).write(to: file)
    let repository = root.appendingPathComponent("repo", isDirectory: true)
    let registry = TrustRegistry(fileURL: file)

    #expect(await registry.query(repository) == nil)
    try await registry.grant(repository, mode: .safe)
    let reloaded = TrustRegistry(fileURL: file)
    #expect(modeName(await reloaded.query(repository)) == "safe")
}

@Test
func trustRegistrySerializesConcurrentWrites() async throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("trust.json")
    let registry = TrustRegistry(fileURL: file)
    let repositories = (0..<24).map {
        root.appendingPathComponent("repo-\($0)", isDirectory: true)
    }

    try await withThrowingTaskGroup(of: Void.self) { group in
        for repository in repositories {
            group.addTask {
                try await registry.grant(repository, mode: .trusted)
            }
        }
        try await group.waitForAll()
    }

    let reloaded = TrustRegistry(fileURL: file)
    for repository in repositories {
        #expect(modeName(await reloaded.query(repository)) == "trusted")
    }
}

/// Two registries on one file stand for two Cairn processes.
@Test
func trustRegistryKeepsAnotherProcessesRevoke() async throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("trust.json")
    let revoked = root.appendingPathComponent("revoked", isDirectory: true)
    let granted = root.appendingPathComponent("granted", isDirectory: true)
    try await TrustRegistry(fileURL: file).grant(revoked, mode: .trusted)
    let first = TrustRegistry(fileURL: file)
    let second = TrustRegistry(fileURL: file)
    #expect(modeName(await second.query(revoked)) == "trusted")

    try await first.revoke(revoked)
    #expect(await second.query(revoked) == nil, "a running process must see the revoke")
    try await second.grant(granted, mode: .trusted)

    let reloaded = TrustRegistry(fileURL: file)
    #expect(await reloaded.query(revoked) == nil, "another process's grant must not undo the revoke")
    #expect(modeName(await reloaded.query(granted)) == "trusted")
}

@Test(.timeLimit(.minutes(1)))
func trustRegistryReportsAnotherProcessesChanges() async throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("trust.json")
    let repository = root.appendingPathComponent("repo", isDirectory: true)
    let other = TrustRegistry(fileURL: file)
    let watching = TrustRegistry(fileURL: file)
    var changes = watching.changes().makeAsyncIterator()

    // Written at once, perhaps before the watch is registered.
    try await other.grant(repository, mode: .trusted)
    let granted: Void? = await changes.next()
    try #require(granted != nil)
    #expect(modeName(await watching.query(repository)) == "trusted")

    // Another file in the directory is not a change of trust.
    let unrelated = Task {
        var changes = watching.changes().makeAsyncIterator()
        return await changes.next() != nil
    }
    try await Task.sleep(for: .milliseconds(100))
    try Data("{}".utf8).write(to: root.appendingPathComponent("session.json"), options: .atomic)
    try await Task.sleep(for: .milliseconds(300))
    unrelated.cancel()
    #expect(await unrelated.value == false)

    try await other.revoke(repository)
    let revoked: Void? = await changes.next()
    try #require(revoked != nil)
    #expect(await watching.query(repository) == nil)
}

@Test
func trustRegistriesSharingAFileLoseNoConcurrentGrant() async throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("trust.json")
    let registries = (0..<4).map { _ in TrustRegistry(fileURL: file) }
    let repositories = (0..<48).map {
        root.appendingPathComponent("repo-\($0)", isDirectory: true)
    }

    try await withThrowingTaskGroup(of: Void.self) { group in
        for (index, repository) in repositories.enumerated() {
            group.addTask {
                try await registries[index % registries.count].grant(repository, mode: .trusted)
            }
        }
        try await group.waitForAll()
    }

    #expect(await TrustRegistry(fileURL: file).trustedRepositories().count == repositories.count)
}

@Test
func trustRegistryReportsARevokeItCouldNotMake() async throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    // A directory in the file's place cannot be read.
    let file = root.appendingPathComponent("trust.json", isDirectory: true)
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
    let registry = TrustRegistry(fileURL: file)
    let repository = root.appendingPathComponent("repo", isDirectory: true)

    #expect(await registry.query(repository) == nil)
    await #expect(throws: (any Error).self) { try await registry.revoke(repository) }
}

@Test(.enabled(if: RustAnalyzerProvider.findExecutable() != nil, "rust-analyzer is not installed"))
func rustAnalyzerSafeMarkerControlWhenInstalled() throws {
    let executableURL = try #require(RustAnalyzerProvider.findExecutable())
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let safeFixture = try copiedFixture(into: root.appendingPathComponent("safe"))
    let trustedFixture = try copiedFixture(
        into: root.appendingPathComponent("trusted")
    )

    do {
        let safe = try runDefinition(
            fixture: safeFixture,
            cache: root.appendingPathComponent("safe-cache"),
            executable: executableURL,
            mode: .safe
        )
        #expect(safe.file == "src/lib.rs")
        #expect(safe.line == 1)
        #expect(safe.column == 8)
        let safeTarget = safeFixture.appendingPathComponent("target")
        let safeMarker = safeTarget.appendingPathComponent("BUILD_SCRIPT_RAN")
        #expect(!FileManager.default.fileExists(atPath: safeMarker.path))
        #expect(!FileManager.default.fileExists(atPath: safeTarget.path))

        let marker = trustedFixture.appendingPathComponent(
            "target/BUILD_SCRIPT_RAN"
        )
        let trusted = try runDefinition(
            fixture: trustedFixture,
            cache: root.appendingPathComponent("trusted-cache"),
            executable: executableURL,
            mode: .trusted,
            waitFor: marker
        )
        #expect(trusted.file == "src/lib.rs")
        #expect(trusted.line == 1)
        #expect(trusted.column == 8)
        #expect(FileManager.default.fileExists(atPath: marker.path))
        print(
            "marker-control safeMarkerAbsent=true safeTargetAbsent=true"
                + " trustedMarkerPresent=true"
        )
    } catch ExactError.unavailable(let detail)
        where detail.contains("sandbox-exec")
    {
        // The control must never bypass an unavailable OS sandbox.
        try Test.cancel("marker-control: \(detail); noBareExecution=true")
    }
}

private func copiedFixture() throws -> URL {
    let source = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/exact_fixture", isDirectory: true)
    let destination = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "CodeInsightExactTests-\(UUID().uuidString)",
            isDirectory: true
        )
    try FileManager.default.copyItem(at: source, to: destination)
    return destination
}

private func copiedFixture(into destination: URL) throws -> URL {
    let source = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/exact_fixture", isDirectory: true)
    try FileManager.default.copyItem(at: source, to: destination)
    return destination
}

func temporaryTestDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "CodeInsightExactTests-\(UUID().uuidString)",
        isDirectory: true
    )
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func runShell(
    _ command: String,
    environment: [String: String]? = nil,
    workingDirectory: URL? = nil
) throws -> ProcessResult {
    try run(
        executable: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", command],
        environment: environment,
        workingDirectory: workingDirectory
    )
}

@discardableResult
private func writeExecutableScript(
    _ contents: String,
    at url: URL
) throws -> URL {
    try Data(contents.utf8).write(to: url)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o755],
        ofItemAtPath: url.path
    )
    return url
}

private func writeUnresponsivePyrightHelper(at url: URL) throws -> URL {
    let script = """
        #!/usr/bin/env python3
        import os, signal, sys, time

        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        data = b""

        def write_message(obj):
            body = obj.encode("utf-8")
            sys.stdout.buffer.write(
                b"Content-Length: " + str(len(body)).encode() + b"\\r\\n\\r\\n" + body
            )
            sys.stdout.buffer.flush()

        while True:
            chunk = sys.stdin.buffer.read(1)
            if not chunk:
                break
            data += chunk
            if b"initialize" in data:
                write_message(
                    '{"jsonrpc":"2.0","id":1,"result":{"capabilities":{"definitionProvider":true}}}'
                )
                data = b""
            if b"shutdown" in data:
                write_message('{"jsonrpc":"2.0","id":2,"result":null}')
                data = b""
            if b"exit" in data:
                sys.stdout.flush()
                while True:
                    time.sleep(1)
        """
    return try writeExecutableScript(script, at: url)
}

@Test
func pyrightSessionCloseForceKillsAndReapsUnresponsiveProcess() throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("def target(): pass\n".utf8)
        .write(to: root.appendingPathComponent("main.py"))
    let helper = try writeUnresponsivePyrightHelper(
        at: root.appendingPathComponent("pyright-fake-helper")
    )
    let client = try LSPClient(
        executableURL: helper,
        arguments: []
    )
    let snapshot = try DirectorySnapshot(root: root, files: ["main.py"])
    let session = try LSPLanguageSession.start(
        client: client,
        restartClient: { throw ExactError.unavailable("fake restart unavailable") },
        projectURL: root,
        snapshot: snapshot,
        language: .pyright,
        requestTimeout: 5,
        closeGrace: 0.05,
        attribution: exactTestAttribution(provider: "fake-pyright")
    )
    session.close()
    #expect(client.didForceKill)
    #expect(client.didReap)
}

private func availableSandbox(
    project: URL,
    cache: URL,
    mode: TrustMode,
    helper: URL,
    arguments: [String]
) throws -> Sandbox {
    do {
        return try Sandbox(
            projectURL: project,
            cacheURL: cache,
            trustMode: mode,
            helperURL: helper,
            helperArguments: arguments
        )
    } catch ExactError.unavailable(let detail) {
        #expect(detail.contains("sandbox-exec"))
        try Test.cancel("sandbox-exec unavailable: \(detail); noBareExecution=true")
    }
}

struct ProcessResult {
    let status: Int32
    let output: String
}

private func run(_ sandbox: Sandbox) throws -> ProcessResult {
    try run(
        executable: sandbox.executableURL,
        arguments: sandbox.arguments,
        environment: sandbox.environment,
        workingDirectory: sandbox.workingDirectoryURL
    )
}

func run(
    executable: URL,
    arguments: [String],
    environment: [String: String]? = nil,
    workingDirectory: URL? = nil
) throws -> ProcessResult {
    let process = Process()
    let output = Pipe()
    process.executableURL = executable
    process.arguments = arguments
    process.environment = environment
    process.currentDirectoryURL = workingDirectory
    process.standardOutput = output
    process.standardError = output
    try process.run()
    process.waitUntilExit()
    return ProcessResult(
        status: process.terminationStatus,
        output: String(
            data: output.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ) ?? ""
    )
}

private func localListener() throws -> (descriptor: Int32, port: UInt16) {
    let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw currentPOSIXError() }
    do {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(
                    descriptor,
                    $0,
                    socklen_t(MemoryLayout<sockaddr_in>.size)
                )
            }
        }
        guard bindResult == 0 else { throw currentPOSIXError() }
        guard Darwin.listen(descriptor, 4) == 0 else {
            throw currentPOSIXError()
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(descriptor, $0, &length)
            }
        }
        guard nameResult == 0 else { throw currentPOSIXError() }
        return (descriptor, UInt16(bigEndian: address.sin_port))
    } catch {
        Darwin.close(descriptor)
        throw error
    }
}

private func currentPOSIXError() -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
}

private func modeName(_ mode: TrustMode?) -> String? {
    switch mode {
    case .safe: "safe"
    case .trusted: "trusted"
    case nil: nil
    }
}

private func runDefinition(
    fixture: URL,
    cache: URL,
    executable: URL,
    mode: TrustMode,
    waitFor marker: URL? = nil
) throws -> ExactLocation {
    let snapshot = try DirectorySnapshot(root: fixture)
    let provider = try RustAnalyzerProvider(
        projectURL: fixture,
        executableURL: executable,
        cacheURL: cache,
        requestTimeout: 30,
        // The test only needs the definition + marker; force-kill promptly on
        // close instead of waiting up to 30s for a busy rust-analyzer to exit
        // gracefully (that wait dominated the runtime — two sessions x 30s).
        closeGrace: 2
    )
    let session = try provider.prepare(
        snapshot: snapshot,
        profile: ExactProfileKey(projectURL: fixture),
        trustMode: mode
    )
    defer { session.close() }
    let bytes = try snapshot.readBytes(path: "src/main.rs")
    let source = try #require(String(data: Data(bytes), encoding: .utf8))
    let call = try #require(source.range(of: "answer();", options: .backwards))
    let location = try onlyDefinitionLocation(try session.definition(
        file: "src/main.rs",
        byteOffset: source[..<call.lowerBound].utf8.count
    ))
    if let marker {
        // Cargo/build-script completion is asynchronous; this is a hang fuse,
        // not a performance budget.
        try #require(waitForFile(marker, timeout: 120))
    }
    return location
}

/// A sandboxed rust-analyzer session over `checkout` at `snapshot`.
private func warmCheckoutSession(
    snapshot: CommitSnapshot,
    checkout: CheckoutRoot,
    executable: URL,
    cache: URL
) throws -> any ExactSession {
    try checkout.checkout(commit: snapshot.commitOID)
    let provider = try RustAnalyzerProvider(
        projectURL: checkout.url,
        executableURL: executable,
        cacheURL: cache,
        requestTimeout: 60,
        closeGrace: 30
    )
    return try provider.prepare(
        snapshot: snapshot,
        profile: try ExactProfileKey(snapshot: snapshot),
        trustMode: .safe
    )
}

/// The coordinator's warm path: diff, check out inside the switch.
private func switchCheckoutSession(
    _ session: any ExactSession,
    from old: CommitSnapshot,
    to new: CommitSnapshot,
    checkout: CheckoutRoot
) throws {
    let oldProfile = try ExactProfileKey(snapshot: old)
    let newProfile = try ExactProfileKey(snapshot: new)
    try session.switchSnapshot(
        to: new,
        profile: newProfile,
        changes: ExactFileChange.changes(from: old, to: new, under: checkout.url),
        configChanged: oldProfile.configFingerprint != newProfile.configFingerprint,
        prepareFiles: { try checkout.checkout(commit: new.commitOID) }
    )
}

func onlyDefinitionLocation(
    _ result: ExactDefinitionQueryResult
) throws -> ExactLocation {
    guard case .completed(let targets) = result else {
        throw DefinitionTestError.notCompleted
    }
    // Throws without recording an issue, so polling callers can use `try?`.
    guard let first = targets.first else { throw DefinitionTestError.noTarget }
    return first.location
}

enum DefinitionTestError: Error {
    case notCompleted
    case noTarget
}

final class ExactGitFixture {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "CodeInsightExactGitTests-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        do {
            try git("init", "-q")
            try git("config", "user.name", "CodeInsight Tests")
            try git("config", "user.email", "tests@codeinsight.invalid")
        } catch {
            remove()
            throw error
        }
    }

    func write(_ contents: String, to path: String) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(contents.utf8).write(to: file)
    }

    func commit(_ message: String) throws {
        try git("add", "-A")
        try git("commit", "-q", "-m", message)
    }

    @discardableResult
    func git(_ arguments: String...) throws -> String {
        let result = try run(
            executable: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: arguments,
            environment: ProcessInfo.processInfo.environment.merging([
                // Hermetic: no user/system config, fixed identity for commits.
                "GIT_CONFIG_GLOBAL": "/dev/null",
                "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_AUTHOR_NAME": "CodeInsight Tests",
                "GIT_AUTHOR_EMAIL": "codeinsight@example.com",
                "GIT_COMMITTER_NAME": "CodeInsight Tests",
                "GIT_COMMITTER_EMAIL": "codeinsight@example.com",
            ]) { $1 },
            workingDirectory: root
        )
        guard result.status == 0 else {
            throw ExactGitFixtureError.git(result.output)
        }
        return result.output
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private enum ExactGitFixtureError: Error {
    case git(String)
}

private func waitForFile(_ url: URL, timeout: TimeInterval) -> Bool {
    let deadline = ContinuousClock.now + .seconds(timeout)
    while ContinuousClock.now < deadline {
        if FileManager.default.fileExists(atPath: url.path) { return true }
        Thread.sleep(forTimeInterval: 0.05)
    }
    if FileManager.default.fileExists(atPath: url.path) { return true }
    FileHandle.standardError.write(Data(
        "Hang fuse expired while waiting for file: \(url.path)\n".utf8
    ))
    return false
}

private func waitUntil(
    _ description: String,
    timeout: TimeInterval,
    _ predicate: () -> Bool
) -> Bool {
    let deadline = ContinuousClock.now + .seconds(timeout)
    while ContinuousClock.now < deadline {
        if predicate() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    if predicate() { return true }
    FileHandle.standardError.write(Data(
        "Timed out after \(timeout)s waiting for: \(description)\n".utf8
    ))
    return false
}

enum PipeFakeRequestResponse {
    case useDefault
    case result(Any)
    case error(code: Int, message: String)
    case noResponse
}

private final class RetryResponseState: @unchecked Sendable {
    private let lock = NSLock()
    private var responses = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return responses
    }

    func next() -> PipeFakeRequestResponse {
        lock.lock()
        defer { lock.unlock() }
        responses += 1
        return responses == 1
            ? .error(code: -32801, message: "content modified")
            : .useDefault
    }
}

private final class CancellationResponseState: @unchecked Sendable {
    private let lock = NSLock()
    private let successURI: String
    private var responses = 0

    init(successURI: String) {
        self.successURI = successURI
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return responses
    }

    func next() -> PipeFakeRequestResponse {
        lock.lock()
        defer { lock.unlock() }
        responses += 1
        guard responses > 1 else { return .noResponse }
        return .result([
            "uri": successURI,
            "range": [
                "start": ["line": 0, "character": 7],
                "end": ["line": 0, "character": 13],
            ],
        ])
    }
}

private final class BatchConcurrencyProbe: @unchecked Sendable {
    private let condition = NSCondition()
    private var released = false
    private var activeCount = 0
    private var maximumActiveCount = 0

    var active: Int {
        condition.lock()
        defer { condition.unlock() }
        return activeCount
    }

    var maximumActive: Int {
        condition.lock()
        defer { condition.unlock() }
        return maximumActiveCount
    }

    func enter() {
        condition.lock()
        activeCount += 1
        maximumActiveCount = max(maximumActiveCount, activeCount)
        condition.broadcast()
        condition.unlock()
    }

    func leave() {
        condition.lock()
        activeCount -= 1
        condition.unlock()
    }

    func waitForRelease() {
        condition.lock()
        let deadline = Date().addingTimeInterval(120)
        while !released, condition.wait(until: deadline) {}
        condition.unlock()
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

final class PipeFakeLSPServer: @unchecked Sendable {
    private let input: FileHandle
    private let output: FileHandle
    private let done: () -> Void
    private let lock = NSLock()
    private var _requestMethods: [String] = []
    private var _requestIDs: [Int] = []
    private var _receivedInitialized = false
    private var _receivedExit = false
    private var _receivedRegisterCapabilityResponse = false
    private var _receivedImplementationCapability = false
    private var _receivedCallHierarchyCapability = false
    private var _receivedReferencesCapability = false
    private var _receivedHoverContentFormat: [String]?
    private var _receivedServerStatusCapability = false
    private var _referenceIncludeDeclarations: [Bool] = []
    private var _notifications: [(method: String, params: [String: Any])] = []
    private let implementationProvider: Any?
    private let implementationResult: Any
    private let callHierarchyProvider: Any?
    private let prepareCallHierarchyResult: Any
    private let incomingCallResult: Any
    private let outgoingCallResult: Any
    private let referencesProvider: Any?
    private let referenceResult: Any
    private let hoverProvider: Any?
    private let typeDefinitionProvider: Any?
    private let typeDefinitionResult: Any
    private let serverStatusQuiescent: Bool
    private let requestResponder: ((String, Int) -> PipeFakeRequestResponse)?
    private var _error: Error?

    var requestMethods: [String] { locked { _requestMethods } }
    var requestIDs: [Int] { locked { _requestIDs } }
    var receivedInitialized: Bool { locked { _receivedInitialized } }
    var receivedExit: Bool { locked { _receivedExit } }
    var receivedRegisterCapabilityResponse: Bool {
        locked { _receivedRegisterCapabilityResponse }
    }
    var receivedImplementationCapability: Bool {
        locked { _receivedImplementationCapability }
    }
    var receivedCallHierarchyCapability: Bool {
        locked { _receivedCallHierarchyCapability }
    }
    var receivedReferencesCapability: Bool {
        locked { _receivedReferencesCapability }
    }
    var receivedHoverContentFormat: [String]? {
        locked { _receivedHoverContentFormat }
    }
    var receivedServerStatusCapability: Bool {
        locked { _receivedServerStatusCapability }
    }
    var referenceIncludeDeclarations: [Bool] {
        locked { _referenceIncludeDeclarations }
    }
    /// Client notifications in arrival order.
    var notifications: [(method: String, params: [String: Any])] {
        locked { _notifications }
    }
    var error: Error? { locked { _error } }

    init(
        input: FileHandle,
        output: FileHandle,
        implementationProvider: Any? = true,
        implementationResult: Any = NSNull(),
        callHierarchyProvider: Any? = true,
        prepareCallHierarchyResult: Any = NSNull(),
        incomingCallResult: Any = NSNull(),
        outgoingCallResult: Any = NSNull(),
        referencesProvider: Any? = true,
        referenceResult: Any = NSNull(),
        hoverProvider: Any? = nil,
        typeDefinitionProvider: Any? = nil,
        typeDefinitionResult: Any = NSNull(),
        serverStatusQuiescent: Bool = true,
        requestResponder: ((String, Int) -> PipeFakeRequestResponse)? = nil,
        done: @escaping () -> Void
    ) {
        self.input = input
        self.output = output
        self.implementationProvider = implementationProvider
        self.implementationResult = implementationResult
        self.callHierarchyProvider = callHierarchyProvider
        self.prepareCallHierarchyResult = prepareCallHierarchyResult
        self.incomingCallResult = incomingCallResult
        self.outgoingCallResult = outgoingCallResult
        self.referencesProvider = referencesProvider
        self.referenceResult = referenceResult
        self.hoverProvider = hoverProvider
        self.typeDefinitionProvider = typeDefinitionProvider
        self.typeDefinitionResult = typeDefinitionResult
        self.serverStatusQuiescent = serverStatusQuiescent
        self.requestResponder = requestResponder
        self.done = done
    }

    func start() {
        Thread.detachNewThread { self.run() }
    }

    private func run() {
        var decoder = LSPFrameDecoder()
        do {
            while true {
                let data = input.availableData
                guard !data.isEmpty else { break }
                for message in try decoder.append(data) {
                    if try handle(message) { return }
                }
            }
        } catch {
            locked { _error = error }
        }
        done()
    }

    private func handle(_ message: [String: Any]) throws -> Bool {
        if let method = message["method"] as? String {
            if let id = (message["id"] as? NSNumber)?.intValue {
                locked {
                    _requestMethods.append(method)
                    _requestIDs.append(id)
                }
                switch requestResponder?(method, id) ?? .useDefault {
                case .useDefault:
                    break
                case .result(let result):
                    try write([
                        "jsonrpc": "2.0", "id": id, "result": result,
                    ])
                    return false
                case let .error(code, message):
                    try write([
                        "jsonrpc": "2.0", "id": id,
                        "error": ["code": code, "message": message],
                    ])
                    return false
                case .noResponse:
                    return false
                }
                switch method {
                case "initialize":
                    let params = message["params"] as? [String: Any]
                    let capabilities = params?["capabilities"] as? [String: Any]
                    let textDocument = capabilities?["textDocument"]
                        as? [String: Any]
                    let experimental = capabilities?["experimental"]
                        as? [String: Any]
                    locked {
                        _receivedImplementationCapability =
                            textDocument?["implementation"] != nil
                        _receivedCallHierarchyCapability =
                            textDocument?["callHierarchy"] != nil
                        _receivedReferencesCapability =
                            textDocument?["references"] != nil
                        _receivedHoverContentFormat = (
                            textDocument?["hover"] as? [String: Any]
                        )?["contentFormat"] as? [String]
                        _receivedServerStatusCapability =
                            experimental?["serverStatusNotification"] as? Bool
                                == true
                    }
                    try write([
                        "jsonrpc": "2.0",
                        "method": "window/logMessage",
                        "params": [
                            "type": 2,
                            "message": "failed to resolve dependency in offline mode",
                        ],
                    ])
                    try write([
                        "jsonrpc": "2.0", "id": 900,
                        "method": "client/registerCapability",
                        "params": ["registrations": []],
                    ])
                    var serverCapabilities: [String: Any] = [:]
                    if let implementationProvider {
                        serverCapabilities["implementationProvider"] =
                            implementationProvider
                    }
                    if let callHierarchyProvider {
                        serverCapabilities["callHierarchyProvider"] =
                            callHierarchyProvider
                    }
                    if let referencesProvider {
                        serverCapabilities["referencesProvider"] =
                            referencesProvider
                    }
                    if let hoverProvider {
                        serverCapabilities["hoverProvider"] = hoverProvider
                    }
                    if let typeDefinitionProvider {
                        serverCapabilities["typeDefinitionProvider"] =
                            typeDefinitionProvider
                    }
                    try write([
                        "jsonrpc": "2.0", "id": id,
                        "result": [
                            "capabilities": serverCapabilities,
                        ],
                    ])
                    if serverStatusQuiescent {
                        try sendServerStatus(quiescent: true)
                    }
                case "textDocument/definition":
                    try write([
                        "jsonrpc": "2.0", "id": id,
                        "result": [
                            "uri": "file:///fixture/src/lib.rs",
                            "range": [
                                "start": ["line": 0, "character": 7],
                                "end": ["line": 0, "character": 13],
                            ],
                        ],
                    ])
                case "textDocument/typeDefinition":
                    try write([
                        "jsonrpc": "2.0", "id": id,
                        "result": typeDefinitionResult,
                    ])
                case "textDocument/implementation":
                    try write([
                        "jsonrpc": "2.0", "id": id,
                        "result": implementationResult,
                    ])
                case "textDocument/references":
                    let params = message["params"] as? [String: Any]
                    let context = params?["context"] as? [String: Any]
                    let includeDeclaration = context?["includeDeclaration"]
                        as? Bool
                    locked {
                        if let includeDeclaration {
                            _referenceIncludeDeclarations.append(
                                includeDeclaration
                            )
                        }
                    }
                    try write([
                        "jsonrpc": "2.0", "id": id,
                        "result": referenceResult,
                    ])
                case "textDocument/prepareCallHierarchy":
                    try write([
                        "jsonrpc": "2.0", "id": id,
                        "result": prepareCallHierarchyResult,
                    ])
                case "callHierarchy/incomingCalls":
                    try write([
                        "jsonrpc": "2.0", "id": id,
                        "result": incomingCallResult,
                    ])
                case "callHierarchy/outgoingCalls":
                    try write([
                        "jsonrpc": "2.0", "id": id,
                        "result": outgoingCallResult,
                    ])
                case "shutdown":
                    try write([
                        "jsonrpc": "2.0", "id": id, "result": NSNull(),
                    ])
                default:
                    try write([
                        "jsonrpc": "2.0", "id": id, "result": NSNull(),
                    ])
                }
            } else {
                locked {
                    _notifications.append(
                        (method, message["params"] as? [String: Any] ?? [:])
                    )
                }
                if method == "initialized" {
                    locked { _receivedInitialized = true }
                } else if method == "exit" {
                    locked { _receivedExit = true }
                    try output.close()
                    done()
                    return true
                }
            }
        } else if (message["id"] as? NSNumber)?.intValue == 900,
                  message.keys.contains("result")
        {
            locked { _receivedRegisterCapabilityResponse = true }
        }
        return false
    }

    func sendServerStatus(quiescent: Bool) throws {
        try write([
            "jsonrpc": "2.0",
            "method": "experimental/serverStatus",
            "params": ["health": "ok", "quiescent": quiescent],
        ])
    }

    func sendNotification(_ method: String, _ params: [String: Any]) throws {
        try write(["jsonrpc": "2.0", "method": method, "params": params])
    }

    private func write(_ message: [String: Any]) throws {
        try output.write(contentsOf: LSPFraming.encode(message))
    }

    private func locked<T>(_ operation: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return operation()
    }
}

private final class PyrightFakeServer: @unchecked Sendable {
    private let input: FileHandle
    private let output: FileHandle
    private let done: () -> Void
    private let implementationProvider: Any?
    private let hoverProvider: Any?
    private let incoming: Any
    private let outgoing: Any
    private let requestResponder: ((String, Int) -> PipeFakeRequestResponse)?
    private let closeOutputAfterInitialize: Bool
    private let lock = NSLock()
    private var _receivedLanguageID: String?
    private var _receivedServerStatusCapability = false
    private var _serverStatusSent = 0
    private var _requestMethods: [String] = []
    private var _error: Error?

    var receivedLanguageID: String? { locked { _receivedLanguageID } }
    var receivedServerStatusCapability: Bool {
        locked { _receivedServerStatusCapability }
    }
    var serverStatusSent: Int {
        locked { _serverStatusSent }
    }
    var requestMethods: [String] { locked { _requestMethods } }
    var error: Error? { locked { _error } }

    init(
        input: FileHandle,
        output: FileHandle,
        implementationProvider: Any? = true,
        hoverProvider: Any? = nil,
        incoming: Any = NSNull(),
        outgoing: Any = NSNull(),
        requestResponder: ((String, Int) -> PipeFakeRequestResponse)? = nil,
        closeOutputAfterInitialize: Bool = false,
        done: @escaping () -> Void
    ) {
        self.input = input
        self.output = output
        self.implementationProvider = implementationProvider
        self.hoverProvider = hoverProvider
        self.incoming = incoming
        self.outgoing = outgoing
        self.requestResponder = requestResponder
        self.closeOutputAfterInitialize = closeOutputAfterInitialize
        self.done = done
    }

    func start() {
        Thread.detachNewThread { self.run() }
    }

    private func run() {
        var decoder = LSPFrameDecoder()
        do {
            while true {
                let data = input.availableData
                guard !data.isEmpty else { break }
                for message in try decoder.append(data) {
                    if try handle(message) { return }
                }
            }
        } catch {
            locked { _error = error }
        }
        done()
    }

    private func handle(_ message: [String: Any]) throws -> Bool {
        if let method = message["method"] as? String {
            if let id = (message["id"] as? NSNumber)?.intValue {
                locked { _requestMethods.append(method) }
                switch requestResponder?(method, id) ?? .useDefault {
                case .result(let result):
                    try write([
                        "jsonrpc": "2.0", "id": id, "result": result,
                    ])
                    return false
                case let .error(code, message):
                    try write([
                        "jsonrpc": "2.0", "id": id,
                        "error": ["code": code, "message": message],
                    ])
                    return false
                case .noResponse:
                    return false
                case .useDefault:
                    break
                }
                switch method {
                case "initialize":
                    let capabilities = (message["params"] as? [String: Any])?["capabilities"]
                        as? [String: Any]
                    let experimental = capabilities?["experimental"]
                        as? [String: Any]
                    locked {
                        _receivedServerStatusCapability =
                            experimental?["serverStatusNotification"] as? Bool == true
                    }
                    var serverCapabilities: [String: Any] = [
                        "definitionProvider": true,
                        "referencesProvider": true,
                        "callHierarchyProvider": true,
                    ]
                    if let implementationProvider {
                        serverCapabilities["implementationProvider"] =
                            implementationProvider
                    }
                    if let hoverProvider {
                        serverCapabilities["hoverProvider"] = hoverProvider
                    }
                    try write([
                        "jsonrpc": "2.0", "id": id,
                        "result": ["capabilities": serverCapabilities],
                    ])
                    if closeOutputAfterInitialize {
                        try output.close()
                        done()
                    }
                case "textDocument/definition":
                    try write([
                        "jsonrpc": "2.0", "id": id,
                        "result": [
                            "uri": (message["params"] as? [String: Any])
                                .flatMap { $0["textDocument"] as? [String: Any] }
                                .flatMap { $0["uri"] } ?? NSNull(),
                            "range": [
                                "start": ["line": 0, "character": 4],
                                "end": ["line": 0, "character": 10],
                            ],
                        ] as [String: Any],
                    ])
                case "textDocument/references":
                    try write([
                        "jsonrpc": "2.0", "id": id,
                        "result": [[
                            "uri": (message["params"] as? [String: Any])
                                .flatMap { $0["textDocument"] as? [String: Any] }
                                .flatMap { $0["uri"] } ?? "file:///tmp/main.py",
                            "range": [
                                "start": ["line": 3, "character": 4],
                                "end": ["line": 3, "character": 10],
                            ],
                        ]],
                    ])
                case "textDocument/prepareCallHierarchy":
                    try write([
                        "jsonrpc": "2.0", "id": id,
                        "result": [[
                            "name": "target",
                            "kind": 12,
                            "uri": (message["params"] as? [String: Any])
                                .flatMap { $0["textDocument"] as? [String: Any] }
                                .flatMap { $0["uri"] } ?? "file:///tmp/main.py",
                            "range": [
                                "start": ["line": 0, "character": 0],
                                "end": ["line": 1, "character": 0],
                            ],
                            "selectionRange": [
                                "start": ["line": 0, "character": 4],
                                "end": ["line": 0, "character": 10],
                            ],
                        ]],
                    ])
                case "callHierarchy/incomingCalls":
                    try write([
                        "jsonrpc": "2.0", "id": id, "result": incoming,
                    ])
                case "callHierarchy/outgoingCalls":
                    try write([
                        "jsonrpc": "2.0", "id": id, "result": outgoing,
                    ])
                case "shutdown":
                    try write([
                        "jsonrpc": "2.0", "id": id, "result": NSNull(),
                    ])
                default:
                    try write([
                        "jsonrpc": "2.0", "id": id, "result": NSNull(),
                    ])
                }
            } else if method == "initialized" {
                // not a notification carrying languageId
            } else if method == "textDocument/didOpen" {
                let textDocument = (message["params"] as? [String: Any])?["textDocument"]
                    as? [String: Any]
                locked {
                    _receivedLanguageID = textDocument?["languageId"] as? String
                }
            } else if method == "exit" {
                try output.close()
                done()
                return true
            }
        }
        return false
    }

    private func write(_ message: [String: Any]) throws {
        try output.write(contentsOf: LSPFraming.encode(message))
    }

    private func locked<T>(_ operation: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return operation()
    }
}

private final class TypeScriptFakeServer: @unchecked Sendable {
    private let input: FileHandle
    private let output: FileHandle
    private let done: () -> Void
    private let definitionProvider: Bool
    private let referencesProvider: Bool
    private let hoverProvider: Any?
    private let closeOutputAfterInitialize: Bool
    private let requestResponder: ((String, Int) -> PipeFakeRequestResponse)?
    private let lock = NSLock()
    private var _initializationOptions: Any?
    private var _receivedLanguageIDs: [String] = []
    private var _definedPositions: [[String: Any]] = []
    private var _referencesPositions: [[String: Any]] = []
    private var _requestMethods: [String] = []
    private var _error: Error?

    var initializationOptions: Any? { locked { _initializationOptions } }
    var initializationTSServerPath: String? {
        let options = initializationOptions as? [String: Any]
        return (options?["tsserver"] as? [String: Any])?["path"] as? String
    }
    var receivedLanguageIDs: [String] { locked { _receivedLanguageIDs } }
    var definedPositions: [[String: Any]] { locked { _definedPositions } }
    var referencesPositions: [[String: Any]] { locked { _referencesPositions } }
    var requestMethods: [String] { locked { _requestMethods } }
    var error: Error? { locked { _error } }

    init(
        input: FileHandle,
        output: FileHandle,
        definitionProvider: Bool = true,
        referencesProvider: Bool = true,
        hoverProvider: Any? = nil,
        closeOutputAfterInitialize: Bool = false,
        requestResponder: ((String, Int) -> PipeFakeRequestResponse)? = nil,
        done: @escaping () -> Void
    ) {
        self.input = input
        self.output = output
        self.definitionProvider = definitionProvider
        self.referencesProvider = referencesProvider
        self.hoverProvider = hoverProvider
        self.closeOutputAfterInitialize = closeOutputAfterInitialize
        self.requestResponder = requestResponder
        self.done = done
    }

    func start() {
        Thread.detachNewThread { self.run() }
    }

    private func run() {
        var decoder = LSPFrameDecoder()
        do {
            while true {
                let data = input.availableData
                guard !data.isEmpty else { break }
                for message in try decoder.append(data) {
                    if try handle(message) { return }
                }
            }
        } catch {
            locked { _error = error }
        }
        done()
    }

    private func handle(_ message: [String: Any]) throws -> Bool {
        if let method = message["method"] as? String {
            if let id = (message["id"] as? NSNumber)?.intValue {
                locked { _requestMethods.append(method) }
                switch requestResponder?(method, id) ?? .useDefault {
                case .result(let result):
                    try write([
                        "jsonrpc": "2.0", "id": id, "result": result,
                    ])
                    return false
                case let .error(code, message):
                    try write([
                        "jsonrpc": "2.0", "id": id,
                        "error": ["code": code, "message": message],
                    ])
                    return false
                case .noResponse:
                    return false
                case .useDefault:
                    break
                }
                switch method {
                case "initialize":
                    locked {
                        _initializationOptions =
                            (message["params"] as? [String: Any])?[
                                "initializationOptions"
                            ]
                    }
                    var serverCapabilities: [String: Any] = [
                        "definitionProvider": definitionProvider,
                        "referencesProvider": referencesProvider,
                        "implementationProvider": true,
                        "callHierarchyProvider": true,
                    ]
                    if let hoverProvider {
                        serverCapabilities["hoverProvider"] = hoverProvider
                    }
                    try write([
                        "jsonrpc": "2.0", "id": id,
                        "result": [
                            "capabilities": serverCapabilities,
                        ],
                    ])
                    if closeOutputAfterInitialize {
                        try output.close()
                        done()
                    }
                case "textDocument/definition":
                    let params = message["params"] as? [String: Any]
                    let position = (params?["position"] as? [String: Any]) ?? [:]
                    locked { _definedPositions.append(position) }
                    try write([
                        "jsonrpc": "2.0", "id": id,
                        "result": [
                            "uri": params
                                .flatMap { $0["textDocument"] as? [String: Any] }
                                .flatMap { $0["uri"] } ?? "file:///tmp/main.ts",
                            "range": [
                                "start": ["line": 0, "character": 0],
                                "end": ["line": 0, "character": 1],
                            ],
                        ] as [String: Any],
                    ])
                case "textDocument/references":
                    let params = message["params"] as? [String: Any]
                    let position = (params?["position"] as? [String: Any]) ?? [:]
                    locked { _referencesPositions.append(position) }
                    try write([
                        "jsonrpc": "2.0", "id": id,
                        "result": [[
                            "uri": params
                                .flatMap { $0["textDocument"] as? [String: Any] }
                                .flatMap { $0["uri"] } ?? "file:///tmp/main.ts",
                            "range": [
                                "start": ["line": 0, "character": 0],
                                "end": ["line": 0, "character": 1],
                            ],
                        ]],
                    ])
                case "shutdown":
                    try write([
                        "jsonrpc": "2.0", "id": id, "result": NSNull(),
                    ])
                default:
                    try write([
                        "jsonrpc": "2.0", "id": id, "result": NSNull(),
                    ])
                }
            } else if method == "textDocument/didOpen" {
                let textDocument = (message["params"] as? [String: Any])?[
                    "textDocument"
                ] as? [String: Any]
                locked {
                    if let languageId = textDocument?["languageId"] as? String {
                        _receivedLanguageIDs.append(languageId)
                    }
                }
            } else if method == "exit" {
                try output.close()
                done()
                return true
            }
        }
        return false
    }

    private func write(_ message: [String: Any]) throws {
        try output.write(contentsOf: LSPFraming.encode(message))
    }

    private func locked<T>(_ operation: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return operation()
    }
}

private func exactTestMilliseconds(
    since start: ContinuousClock.Instant
) -> Double {
    let duration = start.duration(to: .now)
    return Double(duration.components.seconds) * 1_000
        + Double(duration.components.attoseconds) / 1_000_000_000_000_000
}

func exactTestAttribution(provider: String) -> ExactAttribution {
    ExactAttribution(
        provider: provider,
        toolVersion: "fake",
        configFingerprint: "config",
        environmentFingerprint: "",
        environment: ExactAnalysisEnvironment(
            trustMode: .safe,
            limitations: [.dependenciesUnavailableOffline]
        ),
        generatedAt: Date(timeIntervalSince1970: 0)
    )
}

private final class NSLockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

private func withFakeRustAnalyzerSession<T>(
    root: URL = exactFixtureURL(),
    snapshotFiles: [String] = ["src/lib.rs", "src/main.rs"],
    implementationProvider: Any? = true,
    implementationResult: Any = NSNull(),
    callHierarchyProvider: Any? = true,
    prepareCallHierarchyResult: Any = NSNull(),
    incomingCallResult: Any = NSNull(),
    outgoingCallResult: Any = NSNull(),
    referencesProvider: Any? = true,
    referenceResult: Any = NSNull(),
    hoverProvider: Any? = nil,
    typeDefinitionProvider: Any? = nil,
    typeDefinitionResult: Any = NSNull(),
    serverStatusQuiescent: Bool = true,
    requestResponder: ((String, Int) -> PipeFakeRequestResponse)? = nil,
    serverCheck: ((PipeFakeLSPServer) -> Void)? = nil,
    body: (any ExactSession) throws -> T
) throws -> T {
    let snapshot = try DirectorySnapshot(root: root, files: snapshotFiles)
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let server = PipeFakeLSPServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        implementationProvider: implementationProvider,
        implementationResult: implementationResult,
        callHierarchyProvider: callHierarchyProvider,
        prepareCallHierarchyResult: prepareCallHierarchyResult,
        incomingCallResult: incomingCallResult,
        outgoingCallResult: outgoingCallResult,
        referencesProvider: referencesProvider,
        referenceResult: referenceResult,
        hoverProvider: hoverProvider,
        typeDefinitionProvider: typeDefinitionProvider,
        typeDefinitionResult: typeDefinitionResult,
        serverStatusQuiescent: serverStatusQuiescent,
        requestResponder: requestResponder,
        done: { done.signal() }
    )
    server.start()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting
    )
    let session = try LSPLanguageSession.start(
        client: client,
        restartClient: {
            throw ExactError.unavailable("fake restart unavailable")
        },
        projectURL: root,
        snapshot: snapshot,
        language: .rustAnalyzer(
            initializationOptions: [:],
            diagnosticObserver: nil
        ),
        requestTimeout: 5,
        closeGrace: 5,
        attribution: ExactAttribution(
            provider: "fake-rust-analyzer",
            toolVersion: "fake",
            configFingerprint: "config",
            environmentFingerprint: "",
            environment: ExactAnalysisEnvironment(
                trustMode: .safe,
                limitations: [.buildScriptsDisabled, .procMacrosDisabled]
            ),
            generatedAt: Date(timeIntervalSince1970: 0)
        )
    )
    defer {
        session.close()
        _ = done.wait(timeout: .now() + 5)
    }
    let result = try body(session)
    serverCheck?(server)
    return result
}

private func exactFixtureURL() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/exact_fixture", isDirectory: true)
}

private func temporaryCallHierarchyFixture() throws -> URL {
    let root = try temporaryTestDirectory()
    let source = root.appendingPathComponent("src", isDirectory: true)
    try FileManager.default.createDirectory(
        at: source,
        withIntermediateDirectories: true
    )
    try Data("""
        use crate::b::bar;

        pub fn foo() -> i32 {
            let first = bar();
            let second = bar();
            first + second
        }
        """.utf8).write(to: source.appendingPathComponent("a.rs"))
    try Data("""
        pub fn bar() -> i32 {
            1
        }
        // wrong-base padding
        // wrong-base padding
        """.utf8).write(to: source.appendingPathComponent("b.rs"))
    return root
}

private func lspRange(line: Int, character: Int) -> [String: Any] {
    [
        "start": ["line": line, "character": character],
        "end": ["line": line, "character": character + 1],
    ]
}

private func nextDiagnostic(_ diagnostics: AsyncStream<String>) async -> String? {
    await withTaskGroup(of: String?.self) { group in
        group.addTask {
            var iterator = diagnostics.makeAsyncIterator()
            return await iterator.next()
        }
        group.addTask {
            try? await Task.sleep(for: .seconds(2))
            return nil
        }
        let diagnostic = await group.next() ?? nil
        group.cancelAll()
        return diagnostic
    }
}

private func waitForProcess(_ pid: pid_t) throws -> Int32 {
    var status: Int32 = 0
    while waitpid(pid, &status, 0) == -1 {
        if errno != EINTR {
            throw CocoaError(.executableRuntimeMismatch)
        }
    }
    return status
}

private func processExists(_ pid: pid_t) -> Bool {
    errno = 0
    return Darwin.kill(pid, 0) == 0 || errno != ESRCH
}

private func waitForProcessToDisappear(_ pid: pid_t) -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while ContinuousClock.now < deadline {
        if !processExists(pid) { return true }
        usleep(1_000)
    }
    return !processExists(pid)
}

private func guardedSignalResult(
    _ signal: Int32
) async throws -> (deliveredSignal: Int32, orphanDisappeared: Bool) {
    try await withCheckedThrowingContinuation { continuation in
        Thread.detachNewThread {
            var helperPID: pid_t = 0
            var fakeChildPID: pid_t = 0
            guard ci_test_spawn_signal_helper(
                true,
                signal,
                &helperPID,
                &fakeChildPID
            ) else {
                continuation.resume(
                    throwing: CocoaError(.executableRuntimeMismatch)
                )
                return
            }
            do {
                let status = try waitForProcess(helperPID)
                let orphanDisappeared =
                    waitForProcessToDisappear(fakeChildPID)
                if !orphanDisappeared {
                    Darwin.kill(fakeChildPID, SIGKILL)
                }
                continuation.resume(
                    returning: (status & 0x7f, orphanDisappeared)
                )
            } catch {
                if fakeChildPID > 1 {
                    Darwin.kill(fakeChildPID, SIGKILL)
                }
                continuation.resume(throwing: error)
            }
        }
    }
}

struct DirectorySnapshot: Snapshot {
    let snapshotID = SnapshotID(rawValue: UUID())
    let objectFormat: GitObjectFormat = .sha1
    let sourceKind: SourceKind = .untracked
    let root: URL
    private let files: [String]

    init(
        root: URL,
        files: [String] = ["src/lib.rs", "src/main.rs"]
    ) throws {
        self.root = root
        self.files = files
        for file in files {
            _ = try Data(contentsOf: root.appendingPathComponent(file))
        }
    }

    func listFiles() -> [(
        path: String,
        contentID: ContentID,
        fileMode: FileMode
    )] {
        files.compactMap { path in
            guard let bytes = try? readBytes(path: path) else { return nil }
            return (path, ContentID.sha256(of: bytes), .regular)
        }
    }

    func readBytes(path: String) throws -> [UInt8] {
        guard files.contains(path) else { throw GitError.missingPath(path) }
        return [UInt8](try Data(
            contentsOf: root.appendingPathComponent(path),
            options: .mappedIfSafe
        ))
    }
}

// MARK: P2 — typeDefinition capability and method

@Test
func rustAnalyzerNegotiatesTypeDefinition() throws {
    try withFakeRustAnalyzerSession(typeDefinitionProvider: true) { session in
        #expect(session.negotiatedCapabilities.contains(.typeDefinition))
    }
    // Servers that do not advertise it keep the capability off.
    try withFakeRustAnalyzerSession { session in
        #expect(!session.negotiatedCapabilities.contains(.typeDefinition))
    }
}

@Test
func exactTypeDefinitionSendsTypeDefinitionMethod() throws {
    final class MethodLog: @unchecked Sendable {
        private let lock = NSLock()
        private var methods: [String] = []
        func append(_ method: String) {
            lock.lock()
            methods.append(method)
            lock.unlock()
        }
        var recorded: [String] {
            lock.lock()
            defer { lock.unlock() }
            return methods
        }
    }
    let log = MethodLog()
    let fixtureURI = exactFixtureURL()
        .appendingPathComponent("src/lib.rs")
        .absoluteString
    let location: [String: Any] = [
        "uri": fixtureURI,
        "range": [
            "start": ["line": 0, "character": 7],
            "end": ["line": 0, "character": 13],
        ],
    ]
    try withFakeRustAnalyzerSession(
        typeDefinitionProvider: true,
        typeDefinitionResult: location,
        requestResponder: { method, _ in
            if method.contains("typeDefinition") || method.contains("definition") {
                log.append(method)
            }
            return .useDefault
        }
    ) { session in
        let result = try session.typeDefinition(file: "src/lib.rs", byteOffset: 7)
        guard case .completed(let targets) = result else {
            Issue.record("typeDefinition did not complete")
            return
        }
        #expect(targets.count == 1)
        #expect(targets.first?.location.file.hasSuffix("src/lib.rs") == true)
    }
    #expect(log.recorded == ["textDocument/typeDefinition"])
}

// MARK: S2 — warm switch

/// A session over directory `before` whose snapshot can be switched to
/// `after`: `src/main.rs` changes, `src/extra.rs` appears, `src/old.rs`
/// goes away, `src/lib.rs` stays.
private func withSwitchableFakeSession(
    language: LSPLanguageSpec,
    body: (
        LSPLanguageSession,
        PipeFakeLSPServer,
        _ before: DirectorySnapshot,
        _ after: DirectorySnapshot
    ) throws -> Void
) throws {
    let root = try temporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let before = root.appendingPathComponent("before", isDirectory: true)
    let after = root.appendingPathComponent("after", isDirectory: true)
    for (directory, files) in [
        (before, [
            "src/lib.rs": "pub fn answer() -> i32 { 1 }\n",
            "src/main.rs": "fn main() { answer(); }\n",
            "src/old.rs": "pub fn old() {}\n",
        ]),
        (after, [
            "src/lib.rs": "pub fn answer() -> i32 { 1 }\n",
            "src/main.rs": "fn main() { let _ = answer(); }\n",
            "src/extra.rs": "pub fn extra() {}\n",
        ]),
    ] {
        for (path, text) in files {
            let url = directory.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(text.utf8).write(to: url)
        }
    }
    let beforeSnapshot = try DirectorySnapshot(
        root: before,
        files: ["src/lib.rs", "src/main.rs", "src/old.rs"]
    )
    let afterSnapshot = try DirectorySnapshot(
        root: after,
        files: ["src/extra.rs", "src/lib.rs", "src/main.rs"]
    )
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let libURI = before.appendingPathComponent("src/lib.rs").absoluteString
    let server = PipeFakeLSPServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        requestResponder: { method, _ in
            method == "textDocument/definition"
                ? .result(["uri": libURI, "range": lspRange(line: 0, character: 7)])
                : .useDefault
        },
        done: { done.signal() }
    )
    server.start()
    let session = try LSPLanguageSession.start(
        client: LSPClient(
            readHandle: serverToClient.fileHandleForReading,
            writeHandle: clientToServer.fileHandleForWriting
        ),
        restartClient: { throw ExactError.unavailable("fake restart unavailable") },
        projectURL: before,
        snapshot: beforeSnapshot,
        language: language,
        requestTimeout: 5,
        closeGrace: 5,
        attribution: exactTestAttribution(provider: "fake-switch")
    )
    defer {
        session.close()
        _ = done.wait(timeout: .now() + 5)
    }
    try body(session, server, beforeSnapshot, afterSnapshot)
}

private func plainSwitchSpec(
    _ readiness: LSPSwitchReadiness?
) -> LSPLanguageSpec {
    LSPLanguageSpec(
        serverName: "fake",
        switchReadiness: readiness,
        capabilities: { _ in [.definition] },
        languageID: { _ in "rust" }
    )
}

private func switchProfile(config: String = "config") -> ExactProfileKey {
    ExactProfileKey(
        language: .rust,
        configFingerprint: config,
        environmentFingerprint: ""
    )
}

private func switchChanges(
    _ from: DirectorySnapshot,
    _ to: DirectorySnapshot,
    server root: DirectorySnapshot
) -> [ExactFileChange] {
    ExactFileChange.changes(from: from, to: to, under: root.root)
}

/// Polls `condition` for up to five seconds.
func eventually(_ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return condition()
}

/// Runs `work` on its own thread; the returned closure waits for it and
/// reports whether it finished without throwing.
private func inBackground(
    _ work: @escaping @Sendable () throws -> Void
) -> () -> Bool {
    let finished = DispatchSemaphore(value: 0)
    let outcome = NSLockedFlag()
    Thread.detachNewThread {
        if (try? work()) != nil { outcome.set() }
        finished.signal()
    }
    return {
        _ = finished.wait(timeout: .now() + 10)
        return outcome.value
    }
}

final class NSLockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
    func set() {
        lock.lock()
        stored = true
        lock.unlock()
    }
}

private func notificationMethods(_ server: PipeFakeLSPServer) -> [String] {
    server.notifications.map(\.method).filter { $0 != "initialized" }
}

@Test
func warmSwitchClosesOpenDocumentsBeforeTheCheckoutAndReportsEveryChange() throws {
    try withSwitchableFakeSession(language: plainSwitchSpec(nil)) {
        session, server, before, after in
        _ = try session.definition(file: "src/main.rs", byteOffset: 12)
        let changes = switchChanges(before, after, server: before)
        #expect(changes.map { $0.url.lastPathComponent } == [
            "extra.rs", "main.rs", "old.rs",
        ])
        #expect(changes.map(\.kind) == [.created, .changed, .deleted])

        var seenAtCheckout: [String] = []
        var answered: (() -> Bool)?
        try session.switchSnapshot(
            to: after,
            profile: switchProfile(config: "config-2"),
            changes: changes,
            configChanged: true,
            prepareFiles: {
                _ = eventually { notificationMethods(server).count >= 2 }
                seenAtCheckout = notificationMethods(server)
                // A request arriving mid-checkout must not read the old
                // snapshot.
                answered = inBackground {
                    _ = try session.definition(file: "src/main.rs", byteOffset: 12)
                }
                Thread.sleep(forTimeInterval: 0.2)
            }
        )
        // The checkout ran after the open document closed, with nothing
        // reopened in between.
        #expect(seenAtCheckout == ["textDocument/didOpen", "textDocument/didClose"])
        #expect(session.readiness == .ready)
        #expect(session.attribution.configFingerprint == "config-2")
        // The request made mid-checkout waited for the switch, then
        // opened the new bytes.
        #expect(answered?() == true)
        #expect(eventually { notificationMethods(server).count == 4 })
        #expect(notificationMethods(server) == [
            "textDocument/didOpen", "textDocument/didClose",
            "workspace/didChangeWatchedFiles", "textDocument/didOpen",
        ])
        let watched = server.notifications.first {
            $0.method == "workspace/didChangeWatchedFiles"
        }
        let reported = (watched?.params["changes"] as? [[String: Any]])?.compactMap {
            $0["type"] as? Int
        }
        #expect(reported == [1, 2, 3])
        let reopened = try #require(server.notifications.last)
        let document = reopened.params["textDocument"] as? [String: Any]
        #expect(reopened.method == "textDocument/didOpen")
        #expect(document?["text"] as? String == "fn main() { let _ = answer(); }\n")
    }
}

@Test
func warmSwitchHoldsRequestsUntilRustAnalyzerFinishesTheReload() throws {
    try withSwitchableFakeSession(
        language: .rustAnalyzer(initializationOptions: [:], diagnosticObserver: nil)
    ) { session, server, before, after in
        _ = try session.definition(file: "src/main.rs", byteOffset: 12)
        let changes = switchChanges(before, after, server: before)
        let switched = inBackground {
            try session.switchSnapshot(
                to: after,
                profile: switchProfile(config: "manifest-2"),
                changes: changes,
                configChanged: true,
                prepareFiles: {}
            )
        }
        #expect(eventually {
            notificationMethods(server).last == "workspace/didChangeWatchedFiles"
        })
        // A manifest reload: Fetching begins, quiescent=false never comes.
        try server.sendNotification("$/progress", [
            "token": "rustAnalyzer/Fetching",
            "value": ["kind": "begin", "title": "Fetching"],
        ])
        let answered = inBackground {
            _ = try session.definition(file: "src/main.rs", byteOffset: 12)
        }
        Thread.sleep(forTimeInterval: 1.3)
        // Past the signal window, neither the switch nor the request got
        // past the reload.
        #expect(session.readiness == .preparing)
        #expect(server.requestMethods.filter { $0 == "textDocument/definition" }.count == 1)
        #expect(notificationMethods(server).last == "workspace/didChangeWatchedFiles")

        try server.sendServerStatus(quiescent: true)
        #expect(switched())
        #expect(answered())
        #expect(server.requestMethods.filter { $0 == "textDocument/definition" }.count == 2)
        #expect(session.attribution.configFingerprint == "manifest-2")
    }
}

@Test
func warmSwitchReleasesRustAnalyzerWhenNoReloadStarts() throws {
    try withSwitchableFakeSession(
        language: .rustAnalyzer(initializationOptions: [:], diagnosticObserver: nil)
    ) { session, _, before, after in
        let started = Date()
        try session.switchSnapshot(
            to: after,
            profile: switchProfile(),
            changes: switchChanges(before, after, server: before),
            configChanged: false,
            prepareFiles: {}
        )
        let elapsed = Date().timeIntervalSince(started)
        // In the sandbox a source-only switch sends nothing; the session
        // waits out the signal window and then answers.
        #expect(elapsed >= LSPLanguageSession.signalWindow * 0.9)
        #expect(elapsed < LSPLanguageSession.signalWindow + 2)
        #expect(session.readiness == .ready)
        guard case .completed(let targets) = try session.definition(
            file: "src/main.rs",
            byteOffset: 12
        ) else {
            Issue.record("definition after the switch did not complete")
            return
        }
        #expect(targets.first?.location.file == "src/lib.rs")
    }
}

@Test
func warmSwitchWaitsForPyrightOnlyWhenTheConfigurationChanged() throws {
    try withSwitchableFakeSession(language: plainSwitchSpec(.pyright)) {
        session, server, before, after in
        let started = Date()
        try session.switchSnapshot(
            to: after,
            profile: switchProfile(),
            changes: switchChanges(before, after, server: before),
            configChanged: false,
            prepareFiles: {}
        )
        #expect(Date().timeIntervalSince(started) < 0.5)

        let changes = switchChanges(after, before, server: before)
        let switched = inBackground {
            try session.switchSnapshot(
                to: before,
                profile: switchProfile(config: "pyright-2"),
                changes: changes,
                configChanged: true,
                prepareFiles: {}
            )
        }
        #expect(eventually {
            notificationMethods(server).filter {
                $0 == "workspace/didChangeWatchedFiles"
            }.count == 2
        })
        Thread.sleep(forTimeInterval: 0.3)
        #expect(session.readiness == .preparing)
        try server.sendNotification("window/logMessage", [
            "type": 3,
            "message": "Reloading configuration file at /fixture/pyrightconfig.json",
        ])
        #expect(switched())
        #expect(session.readiness == .ready)
    }
}

@Test
func warmSwitchWaitsForTheTypeScriptProjectLoadToEnd() throws {
    try withSwitchableFakeSession(language: plainSwitchSpec(.typeScript)) {
        session, server, before, after in
        let changes = switchChanges(before, after, server: before)
        let switched = inBackground {
            try session.switchSnapshot(
                to: after,
                profile: switchProfile(),
                changes: changes,
                configChanged: false,
                prepareFiles: {}
            )
        }
        #expect(eventually {
            notificationMethods(server).last == "workspace/didChangeWatchedFiles"
        })
        try server.sendNotification("$/progress", [
            "token": "load-1",
            "value": [
                "kind": "begin",
                "title": "Initializing JS/TS language features…",
            ],
        ])
        Thread.sleep(forTimeInterval: 1.3)
        // Past the signal window: the load that began still holds it.
        #expect(session.readiness == .preparing)
        try server.sendNotification("$/progress", [
            "token": "load-1",
            "value": ["kind": "end"],
        ])
        #expect(switched())
        #expect(session.readiness == .ready)
    }
}

@Test
func warmSwitchWhoseCheckoutFailsLeavesTheSessionUnavailable() throws {
    try withSwitchableFakeSession(language: plainSwitchSpec(nil)) {
        session, server, before, after in
        _ = try session.definition(file: "src/main.rs", byteOffset: 12)
        #expect(throws: CheckoutError.self) {
            try session.switchSnapshot(
                to: after,
                profile: switchProfile(),
                changes: switchChanges(before, after, server: before),
                configChanged: false,
                prepareFiles: {
                    throw CheckoutError.sourceObjectsUnavailable("/gone")
                }
            )
        }
        guard case .unavailable = session.readiness else {
            Issue.record("a failed switch left the session \(session.readiness)")
            return
        }
        // No silent restart onto the half-written directory, and no
        // document opened after the failure.
        #expect(throws: ExactError.self) {
            _ = try session.definition(file: "src/main.rs", byteOffset: 12)
        }
        guard case .unavailable(let reason) = session.readiness,
              reason.contains("switch failed")
        else {
            Issue.record("the request restarted the session: \(session.readiness)")
            return
        }
        #expect(notificationMethods(server) == [
            "textDocument/didOpen", "textDocument/didClose",
        ])
    }
}

@Test
func switchSnapshotDoesNotRunPrepareFilesAfterCloseWhileWaitingForOperationLock() throws {
    try withSwitchableFakeSession(language: plainSwitchSpec(nil)) {
        session, _, _, after in
        let enteredFirstPrepare = DispatchSemaphore(value: 0)
        let releaseFirstPrepare = DispatchSemaphore(value: 0)
        let waitFirst = inBackground {
            try session.switchSnapshot(
                to: after,
                profile: switchProfile(),
                changes: [],
                configChanged: false,
                prepareFiles: {
                    enteredFirstPrepare.signal()
                    _ = releaseFirstPrepare.wait(timeout: .now() + 5)
                    throw LSPError.cancelled("first-switch")
                }
            )
        }
        #expect(enteredFirstPrepare.wait(timeout: .now() + 5) == .success)

        // Start a second switchSnapshot that passes the initial stateLock check
        // and blocks waiting for operationLock.
        let secondPrepareRan = NSLockedFlag()
        let secondFailed = NSLockedFlag()
        let waitSecond = inBackground {
            do {
                try session.switchSnapshot(
                    to: after,
                    profile: switchProfile(),
                    changes: [],
                    configChanged: false,
                    prepareFiles: { secondPrepareRan.set() }
                )
            } catch {
                secondFailed.set()
            }
        }
        Thread.sleep(forTimeInterval: 0.05)

        // Close the session while the second switch is waiting on operationLock.
        session.close()
        releaseFirstPrepare.signal()
        _ = waitFirst()
        _ = waitSecond()

        #expect(secondFailed.value)
        #expect(!secondPrepareRan.value)
    }
}

@Test
func switchSnapshotWaitsForRestartClientInitializationInsteadOfCancellingIt() throws {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("codeinsight-switch-restart-\(UUID().uuidString)", isDirectory: true)
    let before = base.appendingPathComponent("before", isDirectory: true)
    let after = base.appendingPathComponent("after", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: base) }
    for dir in [before, after] {
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("src"), withIntermediateDirectories: true)
        try Data("fn main() {}\n".utf8).write(to: dir.appendingPathComponent("src/main.rs"))
    }
    let beforeSnapshot = try DirectorySnapshot(root: before, files: ["src/main.rs"])
    let afterSnapshot = try DirectorySnapshot(root: after, files: ["src/main.rs"])

    let c2s1 = Pipe()
    let s2c1 = Pipe()
    let done1 = DispatchSemaphore(value: 0)
    let server1 = PipeFakeLSPServer(
        input: c2s1.fileHandleForReading,
        output: s2c1.fileHandleForWriting,
        requestResponder: { method, _ in
            if method == "textDocument/definition" {
                try? s2c1.fileHandleForWriting.close()
                return .noResponse
            }
            return .useDefault
        },
        done: { done1.signal() }
    )
    server1.start()

    let c2s2 = Pipe()
    let s2c2 = Pipe()
    let done2 = DispatchSemaphore(value: 0)
    let enteredSecondInit = DispatchSemaphore(value: 0)
    let releaseSecondInit = DispatchSemaphore(value: 0)
    let server2 = PipeFakeLSPServer(
        input: c2s2.fileHandleForReading,
        output: s2c2.fileHandleForWriting,
        requestResponder: { method, _ in
            if method == "initialize" {
                enteredSecondInit.signal()
                _ = releaseSecondInit.wait(timeout: .now() + 5)
            }
            return .useDefault
        },
        done: { done2.signal() }
    )

    let session = try LSPLanguageSession.start(
        client: LSPClient(
            readHandle: s2c1.fileHandleForReading,
            writeHandle: c2s1.fileHandleForWriting
        ),
        restartClient: {
            server2.start()
            return LSPClient(
                readHandle: s2c2.fileHandleForReading,
                writeHandle: c2s2.fileHandleForWriting
            )
        },
        projectURL: before,
        snapshot: beforeSnapshot,
        language: plainSwitchSpec(nil),
        requestTimeout: 5,
        closeGrace: 1,
        attribution: exactTestAttribution(provider: "fake-switch-restart")
    )
    defer {
        releaseSecondInit.signal()
        session.close()
        _ = done1.wait(timeout: .now() + 5)
        _ = done2.wait(timeout: .now() + 5)
    }

    // Trigger crash + restart; restartAfterCrash blocks inside newClient.initialize().
    let waitReq = inBackground {
        _ = try? session.definition(file: "src/main.rs", byteOffset: 3)
    }
    #expect(enteredSecondInit.wait(timeout: .now() + 5) == .success)

    // Start switchSnapshot while replacement client is still initializing.
    let waitSwitch = inBackground {
        try session.switchSnapshot(
            to: afterSnapshot,
            profile: switchProfile(),
            changes: [],
            configChanged: false,
            prepareFiles: {}
        )
    }
    Thread.sleep(forTimeInterval: 0.05)

    // Let newClient.initialize() complete; switchSnapshot must NOT have cancelled it
    // and must complete cleanly on the initialized replacement client.
    releaseSecondInit.signal()
    _ = waitReq()
    #expect(waitSwitch())
    #expect(session.readiness == .ready)
}

@Test
func queuedRequestCancelledBeforeAcquiringOperationLockDoesNotResurrect() throws {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("codeinsight-cancel-gen-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base.appendingPathComponent("src"), withIntermediateDirectories: true)
    try Data("fn main() {}\n".utf8).write(to: base.appendingPathComponent("src/main.rs"))
    let snapshot = try DirectorySnapshot(root: base, files: ["src/main.rs"])

    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let done = DispatchSemaphore(value: 0)
    let firstEntered = DispatchSemaphore(value: 0)
    let releaseFirst = DispatchSemaphore(value: 0)
    let lock = NSLock()
    var definitionCount = 0
    let server = PipeFakeLSPServer(
        input: clientToServer.fileHandleForReading,
        output: serverToClient.fileHandleForWriting,
        requestResponder: { method, _ in
            if method == "textDocument/definition" {
                let count = lock.withLock {
                    definitionCount += 1
                    return definitionCount
                }
                if count == 1 {
                    firstEntered.signal()
                    _ = releaseFirst.wait(timeout: .now() + 5)
                }
                return .result(NSNull())
            }
            return .useDefault
        },
        done: { done.signal() }
    )
    server.start()
    let session = try LSPLanguageSession.start(
        client: LSPClient(
            readHandle: serverToClient.fileHandleForReading,
            writeHandle: clientToServer.fileHandleForWriting
        ),
        restartClient: { throw ExactError.unavailable("no restart") },
        projectURL: base,
        snapshot: snapshot,
        language: plainSwitchSpec(nil),
        requestTimeout: 5,
        closeGrace: 1,
        attribution: exactTestAttribution(provider: "fake-cancel-gen")
    )
    defer {
        releaseFirst.signal()
        session.close()
        _ = done.wait(timeout: .now() + 5)
    }

    let waitFirst = inBackground {
        _ = try? session.definition(file: "src/main.rs", byteOffset: 3)
    }
    #expect(firstEntered.wait(timeout: .now() + 5) == .success)

    // Start a second request that reads currentView() and queues behind operationLock.
    let secondWasCancelled = NSLockedFlag()
    let waitSecond = inBackground {
        let result = try session.definition(file: "src/main.rs", byteOffset: 3)
        if case .cancelled = result {
            secondWasCancelled.set()
        }
    }
    Thread.sleep(forTimeInterval: 0.05)

    // Cancel the session before the queued second request enters operationLock.
    session.cancel()
    releaseFirst.signal()
    _ = waitFirst()
    _ = waitSecond()

    #expect(secondWasCancelled.value)
    #expect(lock.withLock { definitionCount } == 1)
}

@Test
func serverReverseRequestDoesNotBlockStdoutReaderDuringPartialClientWrite() throws {
    let clientToServer = Pipe()
    let serverToClient = Pipe()
    let client = LSPClient(
        readHandle: serverToClient.fileHandleForReading,
        writeHandle: clientToServer.fileHandleForWriting,
        configuration: ["demo": ["enabled": true]]
    )
    defer {
        try? clientToServer.fileHandleForReading.close()
        try? serverToClient.fileHandleForWriting.close()
        client.close(grace: 0.2)
    }

    // Start a large write that fills the stdin pipe (holding `writing = true` in POLLOUT).
    let bigPayload = String(repeating: "x", count: 256_000)
    let writeDone = DispatchSemaphore(value: 0)
    let writeOK = NSLockedFlag()
    Thread.detachNewThread {
        if (try? client.notify("demo/large", params: ["blob": bigPayload], timeout: 5)) != nil {
            writeOK.set()
        }
        writeDone.signal()
    }
    Thread.sleep(forTimeInterval: 0.05)

    // While the client writer is blocked on POLLOUT, the server sends a reverse request
    // followed immediately by a diagnostic notification on stdout. If receive() blocked
    // synchronously inside send(), the diagnostic notification would never be read!
    let reverseFrame = try LSPFraming.encode([
        "jsonrpc": "2.0",
        "id": 77,
        "method": "workspace/configuration",
        "params": ["items": [["section": "demo"]]],
    ])
    let logFrame = try LSPFraming.encode([
        "jsonrpc": "2.0",
        "method": "window/logMessage",
        "params": ["type": 3, "message": "stdout-reader-unblocked"],
    ])
    try serverToClient.fileHandleForWriting.write(contentsOf: reverseFrame + logFrame)

    // Must observe the second stdout frame BEFORE draining stdin (proves stdout reader did not deadlock).
    #expect(eventually {
        client.diagnosticText.contains("stdout-reader-unblocked")
    })

    // Now drain stdin: both the large notification and the async reverse-request reply must arrive.
    let readAllDone = DispatchSemaphore(value: 0)
    let sawReply = NSLockedFlag()
    Thread.detachNewThread {
        var decoder = LSPFrameDecoder()
        while !sawReply.value {
            let chunk = clientToServer.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            if let messages = try? decoder.append(chunk) {
                for message in messages {
                    if (message["id"] as? NSNumber)?.intValue == 77 {
                        sawReply.set()
                    }
                }
            }
        }
        readAllDone.signal()
    }
    #expect(writeDone.wait(timeout: .now() + 5) == .success)
    #expect(readAllDone.wait(timeout: .now() + 5) == .success)
    #expect(writeOK.value)
    #expect(sawReply.value)
}
