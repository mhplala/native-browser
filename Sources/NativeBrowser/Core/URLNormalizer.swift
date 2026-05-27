import Foundation

enum URLNormalizer {
    /// Schemes the normalizer recognizes as "this is already a URL, pass it
    /// through unchanged". http(s) are the obvious ones; `app` is our
    /// internal scheme for resources like `app://newtab` served by the CEF
    /// scheme handler — without it here, `app://newtab` would fall through
    /// to the DDG search fallback.
    private static let searchableSchemes: Set<String> = ["http", "https", "app"]

    static func normalize(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        if let explicitURL = explicitWebURL(from: trimmed) {
            return explicitURL
        }

        if looksLikeLocalAddress(trimmed) {
            return "http://\(trimmed)"
        }

        if looksLikeDomain(trimmed) {
            return "https://\(trimmed)"
        }

        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: ";/?:@&=+$,#")
        let encodedQuery = trimmed.addingPercentEncoding(withAllowedCharacters: allowed) ?? trimmed
        return "https://duckduckgo.com/?q=\(encodedQuery)"
    }

    private static func explicitWebURL(from text: String) -> String? {
        guard
            let url = URL(string: text),
            let scheme = url.scheme?.lowercased(),
            searchableSchemes.contains(scheme),
            url.host != nil
        else {
            return nil
        }

        return text
    }

    private static func looksLikeLocalAddress(_ text: String) -> Bool {
        let host = candidateHost(from: text)

        if host == "localhost" {
            return true
        }

        let parts = host.split(separator: ".")
        guard parts.count == 4 else {
            return false
        }

        return parts.allSatisfy { part in
            guard let value = Int(part), value >= 0, value <= 255 else {
                return false
            }
            return String(part) == "\(value)"
        }
    }

    private static func candidateHost(from text: String) -> String {
        let separators: Set<Character> = [":", "/"]
        return text.split(whereSeparator: { separators.contains($0) }).first.map(String.init) ?? text
    }

    private static func looksLikeDomain(_ text: String) -> Bool {
        guard !text.contains(where: { $0.isWhitespace }) else {
            return false
        }

        let host = text.split(separator: "/").first.map(String.init) ?? text
        guard host.contains("."), !host.hasPrefix("."), !host.hasSuffix(".") else {
            return false
        }

        return host.allSatisfy { character in
            character.isLetter || character.isNumber || character == "." || character == "-" || character == ":"
        }
    }
}
