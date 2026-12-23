import Foundation

/// What the model has read of the project, to find in search words. Case,
/// whitespace and the line numbers `read` adds make no difference.
struct AIReadText {
    /// Without whitespace; a line break, which no search has, between pieces.
    private var text = Data()

    mutating func add(_ piece: String) {
        let lines = piece.split(separator: "\n").map { $0.replacing(#/^\d+\t/#, with: "") }
        text.append(contentsOf: Self.folded(lines.joined()).filter { !$0.isWhitespace }.utf8)
        text.append(0x0A)
    }

    /// Whether `length` characters in a row of `query`, a run of whitespace
    /// counting as one, are in what was read.
    func overlaps(_ query: String, length: Int) -> Bool {
        let characters = Array(Self.folded(query).split(whereSeparator: \.isWhitespace).joined(separator: " "))
        guard characters.count >= length else { return false }
        return (0...characters.count - length).contains { start in
            text.range(of: Data(String(characters[start..<start + length].filter { $0 != " " }).utf8)) != nil
        }
    }

    private static func folded(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.lowercased()
    }
}

/// Search words leave this Mac, and the model writes them after reading
/// private code and strangers' pages. This stops what a program can
/// recognize; a reworded leak it cannot, which is why the user sees each
/// search first.
enum AIWebQuery {
    static let maxLength = 200
    static let maxOverlap = 40

    /// Why `query` may not be sent; nil when it may.
    static func problem(with query: String, read: AIReadText) -> String? {
        if query.isEmpty { return "web_search needs a query" }
        if query.count > maxLength || query.utf8.count > maxLength * 4 {
            return "the query is longer than \(maxLength) characters"
        }
        // A character that does not show would not be seen when confirming.
        if query.unicodeScalars.contains(where: { hidden.contains($0.properties.generalCategory) }) {
            return "the query must be one line of visible text"
        }
        if holdsSecret(query) { return "the query holds what looks like a key, token or password" }
        if read.overlaps(query, length: maxOverlap) {
            return "the query repeats \(maxOverlap) or more characters of what you read in the project; describe it in general words"
        }
        return nil
    }

    static let hidden: Set<Unicode.GeneralCategory> = [
        .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator,
    ]

    private static func holdsSecret(_ query: String) -> Bool {
        let known = [
            #"-----BEGIN"#,
            #"\b[spr]k[-_][A-Za-z0-9_-]{16,}"#,
            #"\bgh[pousr]_[A-Za-z0-9]{20,}|\bgithub_pat_|\bglpat-|\bxox[a-z]-"#,
            #"\b(AKIA|ASIA)[A-Z0-9]{16}\b|\bAIza[A-Za-z0-9_-]{30,}"#,
            #"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}"#,
            #"(?i)(password|passwd|secret|token|api[_-]?key|authorization)["']?\s*[:=]\s*\S{8,}"#,
            #"://[^/\s:@]+:[^/\s@]+@"#,
        ]
        if known.contains(where: { query.range(of: $0, options: .regularExpression) != nil }) { return true }
        // A long run of letters and digits: a key of another kind, a hash, or
        // something encoded.
        return query.matches(of: #/[A-Za-z0-9+\/_=\-]{32,}/#).contains { match in
            match.output.count { $0.isNumber } >= 4 && match.output.contains { $0.isLetter }
        }
    }
}

/// Which addresses a page may be fetched from: public https sites. The user's
/// own machine and network answer nobody through the model.
enum AIWebAddress {
    /// Why `url` may not be opened; nil when it may. `resolve` gives a host's
    /// addresses, 4 or 16 bytes each. The connection resolves the name again,
    /// but a private server that a changed answer leads to has no certificate
    /// for that name, and only https is allowed.
    static func problem(with url: URL, resolve: (String) -> [[UInt8]]) -> String? {
        guard url.scheme?.lowercased() == "https" else { return "only https pages can be opened" }
        guard url.port == nil || url.port == 443, url.user() == nil, url.password() == nil,
              var host = url.host()?.lowercased()
        else { return "the address is not that of a public page" }
        if host.hasSuffix(".") { host.removeLast() }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        // An address in any notation, or a name of the local network.
        guard labels.count > 1, !host.contains(":"), let last = labels.last, last.first?.isLetter == true,
              !["localhost", "local", "internal", "lan", "arpa"].contains(last)
        else { return "the address is not that of a public site" }
        let addresses = resolve(host)
        if addresses.isEmpty { return "\(host) was not found" }
        return addresses.allSatisfy(isPublic) ? nil : "\(host) is on a private network"
    }

    static func isPublic(_ address: [UInt8]) -> Bool {
        switch address.count {
        case 4:
            // 198.18.0.0/15 is let through: it is set aside for benchmarks,
            // and local proxies answer every name with it.
            switch (address[0], address[1], address[2]) {
            case (0, _, _), (10, _, _), (127, _, _), (224..., _, _), (100, 64...127, _), (169, 254, _),
                 (172, 16...31, _), (192, 168, _), (192, 0, 0), (192, 0, 2), (192, 88, 99), (198, 51, 100), (203, 0, 113): false
            default: true
            }
        case 16:
            // An IPv4 address inside: mapped, or translated by the network.
            if address.starts(with: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF])
                || address.starts(with: [0, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0]) {
                isPublic(Array(address[12...]))
            } else if address.starts(with: [0x20, 0x02]) {
                isPublic(Array(address[2..<6]))
            } else {
                // Global unicast, without 2001::/23 (Teredo and other
                // protocols' own) and the documentation ranges.
                address[0] & 0xE0 == 0x20 && !(address[0] == 0x20 && address[1] == 0x01 && address[2] < 2)
                    && !address.starts(with: [0x20, 0x01, 0x0D, 0xB8]) && !(address[0] == 0x3F && address[1] == 0xFF && address[2] < 0x10)
            }
        default: false
        }
    }

    /// The addresses the user wrote in a question, for the model to open.
    static func written(in question: String) -> [URL] {
        question.matches(of: #/https?:\/\/[A-Za-z0-9\-._~:\/?#\[\]@!$&'()*+,;=%]+/#).compactMap { match in
            var text = String(match.output)
            while let last = text.last, ".,;:!?'".contains(last) || (last == ")" && !text.contains("(")) { text.removeLast() }
            return secure(text)
        }
    }

    /// `text` as an https address; an http one is asked for over https.
    static func secure(_ text: String) -> URL? {
        guard text.count <= 2_000, var parts = URLComponents(string: text),
              ["http", "https"].contains(parts.scheme?.lowercased()), parts.host?.isEmpty == false else { return nil }
        parts.scheme = "https"
        return parts.url
    }
}
