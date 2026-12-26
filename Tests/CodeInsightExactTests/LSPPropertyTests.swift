import Foundation
import Testing
@testable import CodeInsightExact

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

/// A pipe may cut the stream anywhere, inside a header or a character.
@Test
func framesDecodeTheSameHoweverTheStreamIsCut() throws {
    for seed in UInt64(0)..<200 {
        var rng = SplitMix64(state: seed)
        let texts = (0..<Int.random(in: 0...6, using: &rng)).map { _ in
            String((0..<Int.random(in: 0...12, using: &rng)).map { _ in "a你😀\r\n:\"".randomElement(using: &rng)! })
        }
        var stream = Data()
        for (id, text) in texts.enumerated() {
            stream.append(try LSPFraming.encode(["jsonrpc": "2.0", "id": id, "result": text]))
        }
        var decoder = LSPFrameDecoder()
        var messages: [[String: Any]] = []
        while !stream.isEmpty {
            let count = Int.random(in: 1...[1, 20, 400].randomElement(using: &rng)!, using: &rng)
            messages += try decoder.append(stream.prefix(count))
            stream = Data(stream.dropFirst(count))
        }
        #expect(messages.map { $0["id"] as? Int } == Array(texts.indices), "seed \(seed)")
        #expect(messages.map { $0["result"] as? String } == texts, "seed \(seed)")
    }
}

/// Offsets and positions against Foundation's own UTF-8 and UTF-16 views.
@Test
func positionsMatchStringViewsAtEveryOffset() throws {
    for seed in UInt64(0)..<200 {
        var rng = SplitMix64(state: seed)
        let source = (0..<Int.random(in: 0...30, using: &rng))
            .map { _ in ["a", "é", "你", "😀", "\n", "\r\n"].randomElement(using: &rng)! }
            .joined()
        let map = try #require(LSPPositionMap(utf8: Array(source.utf8)))

        var expected: [Int: LSPPosition] = [:]
        var line = 0
        var character = 0
        var offset = 0
        for scalar in source.unicodeScalars {
            expected[offset] = LSPPosition(line: line, character: character)
            offset += String(scalar).utf8.count
            character += String(scalar).utf16.count
            if scalar == "\n" { (line, character) = (line + 1, 0) }
        }
        expected[offset] = LSPPosition(line: line, character: character)

        for byte in -1...offset + 1 {
            #expect(map.position(forByteOffset: byte) == expected[byte], "seed \(seed) byte \(byte)")
        }
        let bytes = Array(source.utf8)
        for row in -1...line + 1 {
            for column in -1...offset + 1 {
                // Between the CR and LF of one line break is not a place to stand.
                let match = expected.first {
                    $0.value.line == row && $0.value.character == column
                        && !($0.key > 0 && bytes[$0.key - 1] == 0x0D)
                }
                #expect(
                    map.byteOffset(for: LSPPosition(line: row, character: column)) == match?.key,
                    "seed \(seed) \(row):\(column)"
                )
            }
        }
    }
}

/// A capability is on when its provider is `true` or an options object, for
/// every combination of the six providers and every language server.
@Test
func negotiatedCapabilitiesFollowTheAdvertisedProviders() throws {
    let providers: [(String, ExactCapabilities)] = [
        ("definitionProvider", .definition),
        ("referencesProvider", .references),
        ("implementationProvider", .implementations),
        ("typeDefinitionProvider", .typeDefinition),
        ("callHierarchyProvider", .callHierarchy),
        ("hoverProvider", .hover),
    ]
    let all = providers.reduce(into: ExactCapabilities()) { $0.formUnion($1.1) }
    let servers: [(LSPLanguageSpec, assumed: ExactCapabilities, supported: ExactCapabilities)] = [
        (.rustAnalyzer(initializationOptions: [:], diagnosticObserver: nil), .definition, all),
        (.gopls, [], GoplsProvider.supportedCapabilities),
        (.pyright, [], PyrightProvider.supportedCapabilities),
        (.typeScript(initializationOptions: [:]), [], TypeScriptLanguageServerProvider.supportedCapabilities),
    ]
    // Four values per provider: absent, false, true, options.
    for combination in 0..<(1 << (2 * providers.count)) {
        var advertised: [String: Any] = [:]
        var expected: ExactCapabilities = []
        for (index, (key, capability)) in providers.enumerated() {
            switch (combination >> (2 * index)) & 3 {
            case 0: break
            case 1: advertised[key] = false
            case 2:
                advertised[key] = true
                expected.formUnion(capability)
            default:
                advertised[key] = ["workDoneProgress": false]
                expected.formUnion(capability)
            }
        }
        // As it arrives: decoded from JSON.
        let result = try JSONSerialization.jsonObject(
            with: JSONSerialization.data(withJSONObject: ["capabilities": advertised])
        )
        for (server, assumed, supported) in servers {
            #expect(
                server.capabilities(result) == expected.union(assumed).intersection(supported),
                "\(server.serverName) \(advertised)"
            )
        }
    }
}
