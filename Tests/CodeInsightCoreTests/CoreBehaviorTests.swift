import CodeInsightCore
import Foundation
import Testing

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

@Test
func literalSearchCancellationThrowsInsteadOfPublishingPartialRanges() async {
    let worker = Task.detached {
        try literalRanges(
            [0x61],
            in: Array(repeating: 0x61, count: 20_000_000),
            caseSensitive: true
        )
    }
    worker.cancel()
    await #expect(throws: CancellationError.self) {
        _ = try await worker.value
    }
}

/// Every small range against the plain set of offsets it covers.
@Test
func byteRangeMatchesTheSetOfOffsetsItCovers() {
    let ranges = (UInt32(0)...6).flatMap { lower in
        (lower...6).map { ByteRange(lowerBound: lower, upperBound: $0) }
    }
    for range in ranges {
        let covered = Set(range.lowerBound..<range.upperBound)
        #expect(Int(range.length) == covered.count)
        for offset in UInt32(0)...7 {
            #expect(range.contains(offset) == covered.contains(offset), "\(range) \(offset)")
        }
        for other in ranges {
            let otherCovered = other.lowerBound..<other.upperBound
            #expect(
                range.overlaps(other) == !covered.isDisjoint(with: otherCovered),
                "\(range) \(other)"
            )
        }
    }
}

/// Lines counted one byte at a time instead of by binary search.
@Test
func lineTableMatchesAByteByByteWalk() {
    for seed in UInt64(0)..<300 {
        var rng = SplitMix64(state: seed)
        let alphabet: [UInt8] = [0x0A, 0x0D, 0x61, 0xE6, 0xBA]
        let bytes = (0..<Int.random(in: 0...40, using: &rng)).map { _ in alphabet.randomElement(using: &rng)! }
        let table = LineTable(bytes: bytes)

        var starts: [UInt32] = [0]
        var positions: [[UInt32]: UInt32] = [:]
        var line: UInt32 = 1
        var column: UInt32 = 1
        for offset in 0...bytes.count {
            let found = table.lineColumn(at: UInt32(offset))
            #expect(found?.line == line && found?.column == column, "seed \(seed) offset \(offset)")
            positions[[line, column]] = UInt32(offset)
            guard offset < bytes.count else { break }
            if bytes[offset] == 0x0A {
                starts.append(UInt32(offset + 1))
                line += 1
                column = 1
            } else {
                column += 1
            }
        }
        #expect(table.lineStarts == starts, "seed \(seed)")
        #expect(table.lineColumn(at: UInt32(bytes.count + 1)) == nil, "seed \(seed)")
        // Every other line and column, zero and past-the-end included, has no offset.
        for line in Array(0...line + 1) + [.max] {
            for column in Array(0...UInt32(bytes.count + 2)) + [.max] {
                #expect(
                    table.byteOffset(line: line, column: column) == positions[[line, column]],
                    "seed \(seed) \(line):\(column)"
                )
            }
        }
    }
}

@Test
func internerNumbersDistinctStringsInFirstSeenOrder() {
    for seed in UInt64(0)..<50 {
        var rng = SplitMix64(state: seed)
        let interner = Interner<NameID>()
        var firstSeen: [String] = []
        for _ in 0..<200 {
            let string = String((0..<Int.random(in: 0...3, using: &rng)).map { _ in "ab源".randomElement(using: &rng)! })
            if !firstSeen.contains(string) { firstSeen.append(string) }
            let id = interner.intern(string)
            #expect(Int(id.rawValue) == firstSeen.firstIndex(of: string), "seed \(seed) \(string)")
            #expect(interner.resolve(id) == string, "seed \(seed)")
        }
        #expect(interner.values == firstSeen, "seed \(seed)")
    }
}

/// These numbers are on disk in index caches and saved sessions, so a case
/// may be added but never renumbered. SHA-256 of "abc" is the FIPS 180-2 example.
@Test
func persistedIdentifiersKeepTheirValues() {
    let languages: [LanguageID] = [.rust, .python, .typescript, .javascript, .go, .swift]
    #expect(languages.map(\.rawValue) == Array(0...5))
    let kinds: [DeclarationKind] = [
        .rustFn, .rustStruct, .rustEnum, .rustTrait, .rustImpl, .rustMod, .rustConst,
        .rustStatic, .rustTypeAlias, .rustMethod, .rustField,
        .pythonFunction, .pythonClass, .typescriptFunction, .typescriptClass,
        .typescriptInterface, .typescriptTypeAlias, .typescriptEnum, .rustEnumVariant,
        .rustMacro, .pythonVariable, .goFunction, .goMethod, .goStruct, .goInterface,
        .goType, .goConst, .goVar, .goField, .typescriptEnumMember,
        .swiftFunction, .swiftStruct, .swiftEnum, .swiftClass, .swiftProtocol,
        .swiftExtension, .swiftProperty, .swiftTypeAlias, .swiftEnumCase,
    ]
    #expect(kinds.map(\.rawValue) == Array(0..<UInt8(kinds.count)))

    let id = ContentID.sha256(of: Array("abc".utf8))
    #expect(id.algorithm == 1)
    #expect(id.bytes.map { String(format: "%02x", $0) }.joined()
        == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    #expect(id == ContentID.sha256(of: Data("abc".utf8)))
}

/// Packages built on CodeInsightCore can store these values, so their encoded
/// form is part of the public interface.
@Test
func publicRecordsKeepTheirEncodedForm() throws {
    func json(_ value: some Encodable) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }
    #expect(try json(ScopeID(rawValue: 3)) == #"{"rawValue":3}"#)
    #expect(try json(ExecutableRegionID(rawValue: 3)) == #"{"rawValue":3}"#)
    #expect(try json(SymbolGroupID(rawValue: 3)) == #"{"rawValue":3}"#)

    let region = ContentRegion(range: ByteRange(lowerBound: 2, upperBound: 5), kind: .string)
    #expect(try json(region) == "[2,5,1]")
    #expect(try JSONDecoder().decode(ContentRegion.self, from: Data("[2,5,1]".utf8)) == region)
    for malformed in ["[2,2,1]", "[5,2,1]", "[2,5]", "[2,5,1,0]"] {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(ContentRegion.self, from: Data(malformed.utf8))
        }
    }
}
