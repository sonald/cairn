import CryptoKit
import Foundation

public struct ContentID: Codable, Hashable, Sendable {
    public let algorithm: UInt8
    public let bytes: [UInt8]

    public init(algorithm: UInt8, bytes: [UInt8]) {
        self.algorithm = algorithm
        self.bytes = bytes
    }

    /// SHA-256 is algorithm 1. BLAKE3 will use algorithm 2 when introduced.
    public static func sha256(of data: Data) -> ContentID {
        ContentID(algorithm: 1, bytes: Array(SHA256.hash(data: data)))
    }

    public static func sha256(of bytes: [UInt8]) -> ContentID {
        ContentID(algorithm: 1, bytes: Array(SHA256.hash(data: bytes)))
    }

    /// One combine over the digest instead of one per byte; equal IDs still
    /// hash alike.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(algorithm)
        bytes.withUnsafeBytes { hasher.combine(bytes: $0) }
    }
}

public struct NameID: Codable, RawRepresentable, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }
}

public struct PathID: RawRepresentable, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }
}

public struct StringID: Codable, RawRepresentable, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }
}

/// A lock protects both maps, so callers may share an interner across extractor
/// workers without changing the synchronous extraction API into an actor API.
public final class Interner<ID>: @unchecked Sendable
where ID: RawRepresentable & Hashable & Sendable, ID.RawValue == UInt32 {
    private let lock = NSLock()
    // Keyed by raw value, not ID: callers in other modules run this body
    // unspecialized, and a dictionary of a generic type costs a runtime
    // metadata lookup on every access (codex: 311 of 892 ms of cache decode).
    private var idsByString: [String: UInt32] = [:]
    private var stringsByID: [String] = []

    public init() {}

    public func intern(_ string: String) -> ID {
        lock.lock()
        defer { lock.unlock() }

        let rawValue: UInt32
        if let existing = idsByString[string] {
            rawValue = existing
        } else {
            guard let next = UInt32(exactly: stringsByID.count) else {
                preconditionFailure("Interner exhausted UInt32 IDs")
            }
            rawValue = next
            idsByString[string] = next
            stringsByID.append(string)
        }
        guard let id = ID(rawValue: rawValue) else {
            preconditionFailure("Interner exhausted UInt32 IDs")
        }
        return id
    }

    public func resolve(_ id: ID) -> String {
        lock.lock()
        defer { lock.unlock() }

        let index = Int(id.rawValue)
        guard stringsByID.indices.contains(index) else {
            preconditionFailure("ID does not belong to this interner")
        }
        return stringsByID[index]
    }

    public var values: [String] {
        lock.withLock { stringsByID }
    }
}
