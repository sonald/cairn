import CodeInsightCore
import CryptoKit
import Foundation

/// The persistent cache row for one extraction draft.
///
/// Layout: `CIDB`, a format byte, the body, then the SHA-256 of everything
/// before it. The body is little-endian LEB128 integers, length-prefixed
/// arrays and UTF-8 strings, in the field order `encode` writes. Optionals
/// are a 0/1 presence byte, or value+1 with 0 for absent; byte ranges are
/// lower bound plus length. The names and strings tables are the draft's
/// interner values, unique by construction. The line table is not stored:
/// decode used to accept only a stored table equal to `LineTable(bytes:)`,
/// so it now builds exactly that. Not compressed: on codex LZFSE saves
/// about 6 MB of 23 MB but makes encoding about 7 times slower.
///
/// Decoding treats the row as untrusted: every read is bounds-checked,
/// lengths may not exceed the bytes left, enum and flag values are checked,
/// and trailing bytes are rejected. Any failure throws `invalidPayload`,
/// and the caller drops the row and extracts again.
package enum ContentIndexDraftCodec {
    private static let formatVersion: UInt8 = 7
    private static let header: [UInt8] = [0x43, 0x49, 0x44, 0x42, formatVersion]
    private static let digestCount = SHA256.byteCount

    package static func encode(_ draft: ExtractionDraft) -> Data {
        var w = Writer()
        w.out.reserveCapacity(4096)
        w.out.append(contentsOf: header)
        let index = draft.index
        w.contentID(index.key.contentID)
        w.raw(index.key.languageMode.language)
        w.optional(index.key.languageMode.variant) { $0.bytes($1.utf8) }
        w.uint(index.key.grammarVersion)
        w.uint(index.key.extractorVersion)
        w.flag(draft.containsErrorNodes)
        w.array(draft.names.values) { $0.bytes($1.utf8) }
        w.array(draft.strings.values) { $0.bytes($1.utf8) }
        w.array(index.scopes) { w, s in
            w.uint(s.id.rawValue); w.opt(s.parent?.rawValue); w.raw(s.kind); w.range(s.range)
        }
        w.array(index.bindings) { w, b in
            w.uint(b.scopeID.rawValue); w.id(b.localNameID); w.raw(b.space); w.raw(b.kind)
            w.range(b.declarationRange)
            w.optRaw(b.targetHint?.hintKind)
            if let hint = b.targetHint { w.id(hint.nameID) }
            w.typeRef(b.typeRef)
        }
        w.array(index.executableRegions) { w, r in
            w.uint(r.id.rawValue); w.raw(r.kind); w.range(r.range)
            w.uint(r.enclosingScopeID.rawValue); w.opt(r.associatedFacetIndex)
        }
        w.array(index.symbols) { w, s in
            w.uint(s.symbolGroupID.rawValue); w.raw(s.space); w.raw(s.kind)
            w.id(s.nameID); w.range(s.range); w.range(s.nameRange)
            w.opt(s.parentFacetIndex); w.optional(s.signatureFingerprint) { $0.contentID($1) }
            w.optional(s.bodyFingerprint) { $0.contentID($1) }; w.typeRef(s.typeRef); w.optRaw(s.visibility)
        }
        w.array(index.implRelations) { w, r in
            w.uint(r.implFacetIndex); w.opt(r.traitNameID?.rawValue)
            w.optional(r.traitNameRange) { $0.range($1) }; w.id(r.typeNameID)
        }
        w.array(index.supertypes) { w, r in w.uint(r.facetIndex); w.id(r.nameID); w.range(r.nameRange) }
        w.array(index.calls) { w, c in
            w.uint(c.regionID.rawValue); w.id(c.nameID); w.range(c.range); w.range(c.nameRange)
            w.raw(c.syntacticKind)
            w.optional(c.qualifierRange) { $0.range($1) }; w.optional(c.receiverRange) { $0.range($1) }
            w.opt(c.argumentCount.map(UInt32.init))
        }
        w.array(index.imports) { w, i in
            w.id(i.moduleSpecifier); w.opt(i.importedName?.rawValue); w.opt(i.localName?.rawValue)
            w.raw(i.kind); w.raw(i.flags); w.uint(i.scopeID.rawValue); w.range(i.range)
        }
        w.array(index.exports) { w, e in w.id(e.exportedName); w.opt(e.sourceBindingIndex); w.range(e.range) }
        w.array(index.regions) { w, r in w.range(r.range); w.raw(r.kind) }
        return Data(sealed(w.out))
    }

    /// Appends the digest of `body`, which must already start with the header.
    static func sealed(_ body: [UInt8]) -> [UInt8] {
        body + Array(SHA256.hash(data: body))
    }

    package static func decode(
        _ data: Data,
        order: Int,
        bytes: [UInt8],
        expectedKey: ContentIndexKey
    ) throws -> ExtractionDraft {
        let invalid = DraftCodecError.invalidPayload
        return try data.withUnsafeBytes { raw in
            guard raw.count >= header.count + digestCount,
                  raw.prefix(header.count).elementsEqual(header)
            else { throw invalid }
            let bodyEnd = raw.count - digestCount
            guard SHA256.hash(data: UnsafeRawBufferPointer(rebasing: raw[..<bodyEnd]))
                .elementsEqual(raw[bodyEnd...])
            else { throw invalid }
            var r = Reader(
                base: UnsafeRawBufferPointer(rebasing: raw[..<bodyEnd]),
                byteCount: UInt32(clamping: bytes.count), position: header.count
            )

            let key = ContentIndexKey(
                contentID: try r.contentID(),
                languageMode: LanguageMode(
                    language: try r.enumValue(), variant: try r.optional { try $0.string() }
                ),
                grammarVersion: try r.uint(),
                extractorVersion: try r.uint()
            )
            guard key == expectedKey, ContentID.sha256(of: bytes) == expectedKey.contentID else { throw invalid }
            let containsErrorNodes = try r.flag()
            let names: Interner<NameID> = try r.interner(count: \.nameCount)
            let strings: Interner<StringID> = try r.interner(count: \.stringCount)
            let scopes = try r.array {
                ScopeRecord(
                    id: ScopeID(rawValue: try $0.uint()), parent: try $0.opt().map(ScopeID.init),
                    kind: try $0.enumValue(), range: try $0.range()
                )
            }
            let bindings = try r.array { r in
                BindingRecord(
                    scopeID: ScopeID(rawValue: try r.uint()), localNameID: try r.name(),
                    space: try r.enumValue(), kind: try r.enumValue(), declarationRange: try r.range(),
                    targetHint: try r.optEnum().map { UnresolvedSymbolRef(nameID: try r.name(), hintKind: $0) },
                    typeRef: try r.typeRef()
                )
            }
            let executableRegions = try r.array {
                ExecutableRegionRecord(
                    id: ExecutableRegionID(rawValue: try $0.uint()), kind: try $0.enumValue(),
                    range: try $0.range(), enclosingScopeID: ScopeID(rawValue: try $0.uint()),
                    associatedFacetIndex: try $0.opt()
                )
            }
            let symbols = try r.array { r in
                DeclarationFacet(
                    symbolGroupID: SymbolGroupID(rawValue: try r.uint()),
                    space: try r.enumValue(), kind: try r.enumValue(),
                    nameID: try r.name(), range: try r.range(), nameRange: try r.range(),
                    parentFacetIndex: try r.opt(),
                    signatureFingerprint: try r.optional { try $0.contentID() },
                    bodyFingerprint: try r.optional { try $0.contentID() },
                    typeRef: try r.typeRef(), visibility: try r.optEnum()
                )
            }
            let implRelations = try r.array {
                ImplRelation(
                    implFacetIndex: try $0.uint(), traitNameID: try $0.optName(),
                    traitNameRange: try $0.optional { try $0.range() }, typeNameID: try $0.name()
                )
            }
            let supertypes = try r.array {
                SupertypeRelation(facetIndex: try $0.uint(), nameID: try $0.name(), nameRange: try $0.range())
            }
            let calls = try r.array { r in
                UnresolvedCall(
                    regionID: ExecutableRegionID(rawValue: try r.uint()),
                    nameID: try r.name(), range: try r.range(), nameRange: try r.range(),
                    syntacticKind: try r.enumValue(), qualifierRange: try r.optional { try $0.range() },
                    receiverRange: try r.optional { try $0.range() },
                    argumentCount: try r.opt().map {
                        guard let value = UInt16(exactly: $0) else { throw invalid }
                        return value
                    }
                )
            }
            let imports = try r.array {
                ImportBinding(
                    moduleSpecifier: try $0.string(), importedName: try $0.optName(), localName: try $0.optName(),
                    kind: try $0.enumValue(), flags: try $0.importFlags(),
                    scopeID: ScopeID(rawValue: try $0.uint()), range: try $0.range()
                )
            }
            let exports = try r.array {
                ExportRecord(exportedName: try $0.name(), sourceBindingIndex: try $0.opt(), range: try $0.range())
            }
            let regions = try r.array { ContentRegion(range: try $0.range(), kind: try $0.enumValue()) }
            guard r.position == r.base.count else { throw invalid }
            let index = ContentIndex(
                key: key, scopes: scopes, bindings: bindings, executableRegions: executableRegions,
                symbols: symbols, implRelations: implRelations, supertypes: supertypes, calls: calls,
                imports: imports, exports: exports, lineTable: LineTable(bytes: bytes), regions: regions
            )
            guard refersOnlyToItself(index) else { throw invalid }
            return ExtractionDraft(
                order: order, bytes: bytes, index: index, names: names, strings: strings,
                containsErrorNodes: containsErrorNodes
            )
        }
    }

    /// Whether every scope, region and record that a record of `index` points
    /// at is there, once; the reader has checked names and byte ranges.
    private static func refersOnlyToItself(_ index: ContentIndex) -> Bool {
        let scopes = Set(index.scopes.map(\.id))
        let regions = Set(index.executableRegions.map(\.id))
        func isFacet(_ facet: UInt32?) -> Bool { facet.map { Int($0) < index.symbols.count } != false }
        return scopes.count == index.scopes.count
            && regions.count == index.executableRegions.count
            && index.regions.allSatisfy { $0.range.length > 0 }
            && zip(index.regions, index.regions.dropFirst()).allSatisfy { $0.range.upperBound <= $1.range.lowerBound }
            && index.scopes.allSatisfy { $0.parent.map(scopes.contains) != false }
            && index.bindings.allSatisfy { scopes.contains($0.scopeID) }
            && index.executableRegions.allSatisfy {
                scopes.contains($0.enclosingScopeID) && isFacet($0.associatedFacetIndex)
            }
            && index.symbols.allSatisfy { isFacet($0.parentFacetIndex) }
            && index.implRelations.allSatisfy { isFacet($0.implFacetIndex) }
            && index.supertypes.allSatisfy { isFacet($0.facetIndex) }
            && index.calls.allSatisfy {
                regions.contains($0.regionID) && $0.range.lowerBound <= $0.nameRange.lowerBound
                    && $0.nameRange.upperBound <= $0.range.upperBound
            }
            && index.imports.allSatisfy { scopes.contains($0.scopeID) }
            && index.exports.allSatisfy { $0.sourceBindingIndex.map { Int($0) < index.imports.count } != false }
    }

    private struct Writer {
        var out: [UInt8] = []

        mutating func u8(_ value: UInt8) { out.append(value) }

        mutating func flag(_ value: Bool) { out.append(value ? 1 : 0) }

        mutating func varint(_ value: UInt64) {
            var value = value
            while value >= 0x80 {
                out.append(UInt8(truncatingIfNeeded: value) | 0x80)
                value >>= 7
            }
            out.append(UInt8(value))
        }

        mutating func uint(_ value: UInt32) { varint(UInt64(value)) }

        mutating func id(_ value: some RawRepresentable<UInt32>) { uint(value.rawValue) }

        mutating func raw(_ value: some RawRepresentable<UInt8>) { u8(value.rawValue) }

        mutating func optRaw(_ value: (some RawRepresentable<UInt8>)?) { u8(value.map { $0.rawValue + 1 } ?? 0) }

        mutating func opt(_ value: UInt32?) { varint(value.map { UInt64($0) + 1 } ?? 0) }

        mutating func optional<T>(_ value: T?, _ write: (inout Writer, T) -> Void) {
            flag(value != nil)
            if let value { write(&self, value) }
        }

        mutating func array<T>(_ values: [T], _ write: (inout Writer, T) -> Void) {
            varint(UInt64(values.count))
            for value in values { write(&self, value) }
        }

        mutating func range(_ range: ByteRange) {
            uint(range.lowerBound)
            uint(range.upperBound - range.lowerBound)
        }

        mutating func bytes(_ value: some Collection<UInt8>) {
            varint(UInt64(value.count))
            out.append(contentsOf: value)
        }

        mutating func contentID(_ id: ContentID) {
            u8(id.algorithm)
            bytes(id.bytes)
        }

        mutating func typeRef(_ ref: TypeRef?) {
            let tag: UInt8 = switch ref {
            case nil: 0
            case .named: 1
            case .primitive: 2
            case .selfType: 3
            case .constructed: 4
            case .genericBound: 5
            case .genericUnbounded: 6
            case .union: 7
            }
            u8(tag)
            if case let .union(members) = ref { varint(UInt64(members.count)) }
            ref?.ranges.forEach { range($0) }
        }
    }

    private struct Reader {
        let base: UnsafeRawBufferPointer
        /// What ranges and IDs may refer to.
        let byteCount: UInt32
        var nameCount = 0
        var stringCount = 0
        var position: Int

        private var invalid: DraftCodecError { .invalidPayload }

        mutating func u8() throws -> UInt8 {
            guard position < base.count else { throw invalid }
            defer { position += 1 }
            return base[position]
        }

        mutating func flag() throws -> Bool {
            switch try u8() {
            case 0: false
            case 1: true
            default: throw invalid
            }
        }

        /// At most ten bytes, and the tenth may only carry the top bit.
        mutating func varint() throws -> UInt64 {
            var result: UInt64 = 0
            for shift in stride(from: UInt64(0), through: 63, by: 7) {
                let byte = try u8()
                guard shift < 63 || byte <= 1 else { throw invalid }
                result |= UInt64(byte & 0x7F) << shift
                if byte < 0x80 { return result }
            }
            throw invalid
        }

        mutating func uint() throws -> UInt32 {
            guard let value = UInt32(exactly: try varint()) else { throw invalid }
            return value
        }

        mutating func opt() throws -> UInt32? {
            let value = try varint()
            guard value != 0 else { return nil }
            guard let result = UInt32(exactly: value - 1) else { throw invalid }
            return result
        }

        mutating func id<ID: RawRepresentable<UInt32>>() throws -> ID {
            guard let id = ID(rawValue: try uint()) else { throw invalid }
            return id
        }

        mutating func optID<ID: RawRepresentable<UInt32>>() throws -> ID? {
            try opt().flatMap(ID.init(rawValue:))
        }

        mutating func name() throws -> NameID {
            try checked(id(), below: nameCount)
        }

        mutating func optName() throws -> NameID? {
            try optID().map { try checked($0, below: nameCount) }
        }

        mutating func string() throws -> StringID {
            try checked(id(), below: stringCount)
        }

        private func checked<ID: RawRepresentable<UInt32>>(_ id: ID, below count: Int) throws -> ID {
            guard Int(id.rawValue) < count else { throw invalid }
            return id
        }

        /// Every element takes at least one byte, so a count larger than
        /// what is left is corrupt and must not size an allocation.
        mutating func count() throws -> Int {
            let value = try varint()
            guard value <= UInt64(base.count - position) else { throw invalid }
            return Int(value)
        }

        mutating func array<T>(_ element: (inout Reader) throws -> T) throws -> [T] {
            let n = try count()
            var result: [T] = []
            result.reserveCapacity(n)
            for _ in 0..<n { result.append(try element(&self)) }
            return result
        }

        mutating func enumValue<T: RawRepresentable>() throws -> T where T.RawValue == UInt8 {
            guard let value = T(rawValue: try u8()) else { throw invalid }
            return value
        }

        /// 0 is absent, otherwise the raw value plus one.
        mutating func optEnum<T: RawRepresentable>() throws -> T? where T.RawValue == UInt8 {
            let tag = try u8()
            guard tag != 0 else { return nil }
            guard let value = T(rawValue: tag - 1) else { throw invalid }
            return value
        }

        mutating func importFlags() throws -> ImportFlags {
            // Every flag in Imports.swift. A flag added there but not here
            // fails every row that carries it, so those files re-extract.
            let known: ImportFlags = [.wildcard, .reexport, .typeOnly, .conditional, .dynamic]
            let flags = ImportFlags(rawValue: try u8())
            guard known.isSuperset(of: flags) else { throw invalid }
            return flags
        }

        mutating func optional<T>(_ read: (inout Reader) throws -> T) throws -> T? {
            try flag() ? try read(&self) : nil
        }

        mutating func range() throws -> ByteRange {
            let lower = try uint()
            let (upper, overflow) = lower.addingReportingOverflow(try uint())
            guard !overflow, upper <= byteCount else { throw invalid }
            return ByteRange(lowerBound: lower, upperBound: upper)
        }

        mutating func rawBytes() throws -> UnsafeRawBufferPointer {
            let n = try count()
            defer { position += n }
            return UnsafeRawBufferPointer(rebasing: base[position..<position + n])
        }

        mutating func string() throws -> String {
            let raw = try rawBytes()
            // `String(validating:as:)` needs macOS 15. Decoding replaces each
            // ill-formed sequence with U+FFFD, so the result spells the input
            // back exactly when the input was valid UTF-8.
            let value = String(decoding: raw, as: UTF8.self)
            guard value.utf8.elementsEqual(raw) else { throw invalid }
            return value
        }

        /// A table of distinct strings; `count` receives its size.
        mutating func interner<ID>(count: WritableKeyPath<Reader, Int>) throws -> Interner<ID>
        where ID: RawRepresentable & Hashable & Sendable, ID.RawValue == UInt32 {
            let values: [String] = try array { try $0.string() }
            let result = Interner<ID>()
            for (offset, value) in values.enumerated() {
                guard result.intern(value).rawValue == UInt32(exactly: offset) else { throw invalid }
            }
            self[keyPath: count] = values.count
            return result
        }

        mutating func contentID() throws -> ContentID {
            ContentID(algorithm: try u8(), bytes: Array(try rawBytes()))
        }

        mutating func typeRef() throws -> TypeRef? {
            switch try u8() {
            case 0: nil
            case 1: .named(try range())
            case 2: .primitive(try range())
            case 3: .selfType(try range())
            case 4: .constructed(try range())
            case 5: .genericBound(parameter: try range(), bound: try range())
            case 6: .genericUnbounded(parameter: try range())
            case 7: .union(try (0..<count()).map { _ in try range() })
            default: throw invalid
            }
        }
    }
}

package enum DraftCodecError: Error {
    case invalidPayload
}
