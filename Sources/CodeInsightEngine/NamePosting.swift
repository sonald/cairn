import CodeInsightCore

public struct NamePosting: Sendable {
    /// An entry names its content by ordinal in `keys`: 8 bytes an entry
    /// instead of the 56 of a whole key (codex: 87 MB of postings to 8 MB).
    public private(set) var keys: [ContentIndexKey] = []
    public private(set) var definitions: [
        NameID: [(content: UInt32, facetIndex: UInt32)]
    ] = [:]
    public private(set) var calls: [
        NameID: [(content: UInt32, callIndex: UInt32)]
    ] = [:]

    public init(indexes: [ContentIndexKey: ContentIndex]) {
        keys.reserveCapacity(indexes.count)
        for (key, index) in indexes {
            add(index, for: key)
        }
    }

    mutating func add(_ index: ContentIndex, for key: ContentIndexKey) {
        guard let content = UInt32(exactly: keys.count) else {
            preconditionFailure("Content count exceeds UInt32")
        }
        keys.append(key)
        for (facetIndex, facet) in index.symbols.enumerated() {
            guard let facetIndex = UInt32(exactly: facetIndex) else {
                preconditionFailure("Facet count exceeds UInt32")
            }
            definitions[facet.nameID, default: []].append((content, facetIndex))
        }
        for (callIndex, call) in index.calls.enumerated() {
            guard let callIndex = UInt32(exactly: callIndex) else {
                preconditionFailure("Call count exceeds UInt32")
            }
            calls[call.nameID, default: []].append((content, callIndex))
        }
    }
}
