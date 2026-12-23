import CodeInsightReaderCore
import Foundation
import Security

/// The one provider profile from Settings → AI. The key is in the Keychain;
/// everything else is in user defaults.
public struct AIProviderSettings: Equatable, Sendable {
    public enum WireProtocol: String, CaseIterable, Sendable {
        case openAI = "openai"
        case anthropic
        /// A ChatGPT plan, through Sign in with ChatGPT instead of a key; always OpenAI's API.
        case chatGPT = "chatgpt"
    }

    public var wireProtocol: WireProtocol
    /// OpenAI-compatible: the base including the version (`https://api.openai.com/v1`);
    /// Anthropic: the host (`https://api.anthropic.com`).
    public var baseURL: String
    public var model: String

    public init(wireProtocol: WireProtocol = .openAI, baseURL: String = "", model: String = "") {
        self.wireProtocol = wireProtocol
        self.baseURL = baseURL
        self.model = model
    }

    private static let protocolKey = "ai.protocol"
    private static let baseURLKey = "ai.baseURL"
    private static let modelKey = "ai.model"

    public static func load(_ defaults: UserDefaults = .standard) -> AIProviderSettings {
        AIProviderSettings(
            wireProtocol: defaults.string(forKey: protocolKey).flatMap(WireProtocol.init(rawValue:)) ?? .openAI,
            baseURL: defaults.string(forKey: baseURLKey) ?? "",
            model: defaults.string(forKey: modelKey) ?? ""
        )
    }

    public func save(_ defaults: UserDefaults = .standard) {
        defaults.set(wireProtocol.rawValue, forKey: Self.protocolKey)
        defaults.set(baseURL.trimmingCharacters(in: .whitespaces), forKey: Self.baseURLKey)
        defaults.set(model.trimmingCharacters(in: .whitespaces), forKey: Self.modelKey)
    }

    /// The endpoint's host, shown when asking to send code there.
    public var host: String? {
        guard let url = URL(string: resolvedBaseURL),
              url.scheme == "https" || url.scheme == "http"
        else { return nil }
        return url.host
    }

    /// What an empty Base URL means: the protocol's official service.
    public static func defaultBaseURL(for wireProtocol: WireProtocol) -> String {
        wireProtocol == .anthropic ? "https://api.anthropic.com" : "https://api.openai.com/v1"
    }

    var resolvedBaseURL: String {
        if wireProtocol == .chatGPT { return Self.defaultBaseURL(for: .chatGPT) }
        let typed = baseURL.trimmingCharacters(in: .whitespaces)
        return typed.isEmpty ? Self.defaultBaseURL(for: wireProtocol) : typed
    }

    public var isComplete: Bool { host != nil && !model.trimmingCharacters(in: .whitespaces).isEmpty }

    /// A model on this machine needs no key.
    public var isLocal: Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".localhost")
    }

    func helperConfig(apiKey: String) -> [String: Any] {
        [
            "protocol": wireProtocol.rawValue,
            "base_url": resolvedBaseURL,
            "model": model.trimmingCharacters(in: .whitespaces),
            "api_key": apiKey,
        ]
    }
}

/// The AI provider's API key, and the Jev scoring key in an item of its own.
public enum AIKeychain {
    private static let provider = KeychainKey(service: "Cairn AI provider")
    /// Used by Overview to score skeletons; never by questions or guides.
    public static let jev = KeychainKey(service: "Cairn Jev scoring")
    /// The search service of the AI panel's web search.
    public static let web = KeychainKey(service: "Cairn web search")
    private static let openAIScoring = KeychainKey(service: "Cairn OpenAI Decisions scoring")
    private static let cloudflareScoring = KeychainKey(service: "Cairn Cloudflare scoring")

    /// The key of a service that scores Overview skeletons.
    public static func scoring(_ service: SkeletonQuestions.Service) -> KeychainKey {
        switch service {
        case .jev: jev
        case .openAI: openAIScoring
        case .cloudflare: cloudflareScoring
        }
    }

    public static func read() -> String? { provider.read() }
    public static func exists() -> Bool { provider.exists() }
    @discardableResult
    public static func write(_ key: String) -> Bool { provider.write(key) }
}

/// A key, as a generic password in the login Keychain.
public final class KeychainKey: @unchecked Sendable {
    private let service: String
    private let account = "api-key"
    /// Read once per launch: a build whose signature changed is asked about
    /// every read until the user picks Always Allow.
    private var cached: String??
    private var writes = 0
    private let lock = NSLock()

    /// A build with another bundle identifier (a test build, `swift test`)
    /// gets its own item: it never asks for the release build's key, so it
    /// never brings up the Keychain access prompt for it.
    init(service: String) {
        self.service = Bundle.main.bundleIdentifier == "dev.cairn.Cairn"
            ? service : "\(service) (\(Bundle.main.bundleIdentifier ?? "unbundled"))"
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    /// Changes on every save or removal in this run.
    public var revision: Int { lock.withLock { writes } }

    public func read() -> String? {
        lock.lock(); defer { lock.unlock() }
        if let cached { return cached }
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { cached = .some(nil) }
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        cached = .some(String(data: data, encoding: .utf8))
        return cached!
    }

    /// Asks only for the item's attributes, which needs no access prompt.
    public func exists() -> Bool {
        var query = query
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess
    }

    /// An empty key removes it.
    @discardableResult
    public func write(_ key: String) -> Bool {
        write(key, ifRevision: nil)
    }

    /// A refresh response may arrive after sign-out or another sign-in.
    @discardableResult
    func write(_ key: String, ifRevision expected: Int?) -> Bool {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock(); defer { lock.unlock() }
        guard expected == nil || expected == writes else { return false }
        if key.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { return false }
        } else {
            let data = Data(key.utf8)
            var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if status == errSecItemNotFound {
                var item = query
                item[kSecValueData as String] = data
                item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
                status = SecItemAdd(item as CFDictionary, nil)
            }
            guard status == errSecSuccess else { return false }
        }
        cached = .some(key.isEmpty ? nil : key)
        writes += 1
        return true
    }
}
