@testable import CodeInsightExact
import Foundation
import Testing

/// Deterministic generator so a failing seed reproduces.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Checked against the same rule written on whole path strings.
@Test
func dependencyPathsAreAllowedExactlyUnderAUsableRoot() {
    let names = ["a", "ab", "node_modules", "node_modules-evil", "src", "home", "me", ".", ".."]
    var allowed = 0, dotted = 0, homeRoots = 0, lookalikes = 0
    for seed in UInt64(1)...3000 {
        var random = SplitMix64(state: seed)
        func path(_ depth: ClosedRange<Int>) -> [String] {
            ["/"] + (0..<Int.random(in: depth, using: &random)).map { _ in names.randomElement(using: &random)! }
        }
        let home = ["/", "home", "me"]
        var roots = (0..<Int.random(in: 0...3, using: &random)).map { _ in path(0...3) }
        if Bool.random(using: &random) { roots.append(Array(home.prefix(Int.random(in: 1...3, using: &random)))) }
        var file = path(0...4)
        // Most random paths share no root; start half of them from one.
        if let root = roots.randomElement(using: &random), Bool.random(using: &random) { file = root + file.dropFirst() }

        func text(_ parts: [String]) -> String { "/" + parts.dropFirst().joined(separator: "/") }
        let dots = file.contains(".") || file.contains("..")
        let expected = !dots && roots.contains { root in
            root.count > 1 && !(text(home) + "/").hasPrefix(text(root) + "/") && text(file).hasPrefix(text(root) + "/")
        }
        #expect(DependencyReader.contains(file, roots: roots, home: home) == expected, "seed \(seed): \(file) in \(roots)")
        if expected { allowed += 1 }
        if dots { dotted += 1 }
        if roots.contains(where: { home.starts(with: $0) && file.starts(with: $0) }) { homeRoots += 1 }
        if roots.contains(where: { $0.count > 1 && text(file).hasPrefix(text($0)) && !file.starts(with: $0) }) { lookalikes += 1 }
    }
    // The generator reaches every case the rule is about.
    #expect(allowed > 100 && dotted > 100 && homeRoots > 100 && lookalikes > 10,
            "\(allowed) \(dotted) \(homeRoots) \(lookalikes)")
    #expect(!DependencyReader.contains(["a", "b"], roots: [["a"]], home: ["/", "home"]))
}

#if os(macOS)
/// A repository controls its own `node_modules` and `.venv`: neither a link
/// inside them nor making one of them a link opens the user's other files.
@Test
func dependencyReaderFollowsLinksBeforeItDecides() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("dep-reader-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: base) }
    func write(_ path: String, _ text: String = "x\n") throws -> URL {
        let file = base.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
        return file
    }
    func link(_ path: String, to target: String) throws -> URL {
        let file = base.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: base.appendingPathComponent(target))
        return file
    }
    let home = base.appendingPathComponent("home")
    let diary = try write("home/documents/diary.txt", "private\n")
    let crate = try write("home/.cargo/registry/src/index/dep-1.0/lib.rs", "pub fn dep() {}\n")
    let package = try write("home/project/node_modules/pkg/index.d.ts", "export {}\n")
    let escaping = try link("home/project/node_modules/evil/index.d.ts", to: "home/documents/diary.txt")
    let venv = try write("home/project/.venv/lib/python3.12/site-packages/m.py")
    _ = try write("home/project/.venv/pyvenv.cfg", "home = /usr/bin\n")
    let linkedModules = try link("home/other/node_modules", to: "home/documents")
    let sharedModules = try link("home/shared/node_modules", to: "home/project/node_modules")

    let installed = [home.appendingPathComponent(".cargo/registry/src")]
    let project = home.appendingPathComponent("project")
    let reader = DependencyReader.local(
        installed: installed,
        borrowed: [project.appendingPathComponent("node_modules"), project.appendingPathComponent(".venv"), linkedModules],
        home: home)
    #expect(try reader.read(crate.path).bytes == Array("pub fn dep() {}\n".utf8))
    #expect(try reader.read(package.path).bytes == Array("export {}\n".utf8))
    #expect(try reader.read(venv.path).bytes == Array("x\n".utf8))
    for refused in [diary, escaping, linkedModules.appendingPathComponent("diary.txt"),
                    project.appendingPathComponent("node_modules/../../documents/diary.txt")] {
        #expect(throws: DependencyReader.Refused.self, "\(refused.path)") { try reader.read(refused.path) }
    }
    // A link to another checkout's packages is fine; a root holding the home directory is not.
    let shared = DependencyReader.local(installed: [], borrowed: [sharedModules], home: home)
    #expect(try shared.read(sharedModules.appendingPathComponent("pkg/index.d.ts").path).bytes.isEmpty == false)
    let wide = DependencyReader.local(installed: [home, base], borrowed: [], home: home)
    #expect(throws: DependencyReader.Refused.self) { try wide.read(diary.path) }

    // A link that appears after the check, in any part of the path, stops the read.
    let real = try #require(realpath(base.path, nil).map { pointer in
        defer { free(pointer) }
        return String(cString: pointer)
    })
    #expect(try DependencyReader.bytes(ofResolved: real + "/home/documents/diary.txt") == Array("private\n".utf8))
    for path in ["/home/project/node_modules/evil/index.d.ts", "/home/other/node_modules/diary.txt", "/home/documents"] {
        #expect(throws: DependencyReader.Refused.self, "\(path)") { try DependencyReader.bytes(ofResolved: real + path) }
    }
}

@Test
func providersNameWhereTheirDependenciesAreInstalled() throws {
    #expect(RustAnalyzerProvider.dependencyRoots(environment: ["CARGO_HOME": "/c", "RUSTUP_HOME": "/r"]).map(\.path)
        == ["/c/registry/src", "/c/git/checkouts", "/r/toolchains"])
    let go = URL(fileURLWithPath: "/opt/go-test/bin/go")
    #expect(GoplsProvider.dependencyRoots(goURL: go, environment: ["GOPATH": "/one:/two"]).map(\.path)
        == ["/one/pkg/mod", "/opt/go-test/src"])
    #expect(GoplsProvider.dependencyRoots(goURL: go, environment: ["GOMODCACHE": "/m", "GOPATH": "/one"]).first?.path == "/m")
    let home = FileManager.default.homeDirectoryForCurrentUser
    #expect(GoplsProvider.dependencyRoots(goURL: go, environment: [:]).first?.path == home.path + "/go/pkg/mod")
    // `go env -w` fills what the environment leaves open.
    let saved = FileManager.default.temporaryDirectory.appendingPathComponent("goenv-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: saved) }
    try "GOPATH=/saved\nGOMODCACHE=/cache\n".write(to: saved, atomically: true, encoding: .utf8)
    let merged = GoplsProvider.withSavedSettings(["GOENV": saved.path, "GOPATH": "/set", "GOMODCACHE": ""])
    #expect(merged["GOPATH"] == "/set" && merged["GOMODCACHE"] == "/cache")
    #expect(GoplsProvider.withSavedSettings(["GOENV": "off"]) == ["GOENV": "off"])

    let base = FileManager.default.temporaryDirectory.appendingPathComponent("py-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: base) }
    for directory in ["lib/python3.12", "lib/pkgconfig"] {
        try FileManager.default.createDirectory(at: base.appendingPathComponent(directory), withIntermediateDirectories: true)
    }
    let roots = PyrightProvider.dependencyRoots(
        executableURL: URL(fileURLWithPath: "/opt/pyright-test/langserver.index.js"),
        interpreter: base.appendingPathComponent("bin/python3.12"))
    #expect(roots.first?.path == "/opt/pyright-test/dist")
    #expect(roots.dropFirst().map(\.lastPathComponent) == ["python3.12"])
}
#endif
