import Foundation

/// Protocol seam so SuggestionsService can be tested with a fake.
protocol DDGFetching: Sendable {
    func fetch(query: String) async throws -> [Suggestion]
}

/// Hits DuckDuckGo's autocomplete endpoint and returns search-kind
/// suggestions. Failures (network, decode, timeout) throw — the caller
/// (SuggestionsService) catches and treats them as empty results so the
/// UI never surfaces autocomplete errors.
final class DDGSource: Sendable {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    enum Error: Swift.Error {
        case badResponse
        case decodingFailed
    }

    func fetch(query: String) async throws -> [Suggestion] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return []
        }
        guard let url = URL(string: "https://duckduckgo.com/ac/?q=\(encoded)&type=list") else {
            throw Error.badResponse
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw Error.badResponse
        }

        // Response shape: ["query", ["suggestion1", "suggestion2", ...]]
        guard
            let parsed = try? JSONSerialization.jsonObject(with: data),
            let outer = parsed as? [Any],
            outer.count >= 2,
            let suggestions = outer[1] as? [String]
        else {
            throw Error.decodingFailed
        }

        return suggestions.compactMap { s -> Suggestion? in
            guard !s.isEmpty else { return nil }
            guard let q = s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return nil }
            return Suggestion(
                kind: .search,
                displayText: s,
                navigationURL: "https://duckduckgo.com/?q=\(q)",
                rank: 0
            )
        }
    }
}

extension DDGSource: DDGFetching {}
