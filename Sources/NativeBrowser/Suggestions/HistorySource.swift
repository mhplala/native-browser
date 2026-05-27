import Foundation

@MainActor
protocol HistorySourceProtocol {
    func suggestions(for query: String, limit: Int) -> [Suggestion]
}

/// Adapts HistoryStore rows into Suggestion values for the autocomplete
/// merger. Pure adapter — no caching, no extra logic. Synchronous and
/// runs on the main actor.
@MainActor
final class HistorySource: HistorySourceProtocol {
    private let store: HistoryStore

    init(store: HistoryStore) {
        self.store = store
    }

    /// Up to `limit` history hits for `query`. Empty query returns no
    /// suggestions (the dropdown should close instead of showing
    /// "everything ever visited").
    func suggestions(for query: String, limit: Int) -> [Suggestion] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }
        let rows = store.query(matching: trimmed, limit: limit)
        return rows.map { row in
            // displayText is title (if any) else the URL; later UI bolds the
            // matched substring inside this string.
            let display = row.title.isEmpty ? row.url : "\(row.title) — \(row.url)"
            return Suggestion(
                kind: .history,
                displayText: display,
                navigationURL: row.url,
                rank: Double(row.visitCount) - 0.1 * daysSince(row.lastVisited)
            )
        }
    }

    private func daysSince(_ date: Date) -> Double {
        max(0, -date.timeIntervalSinceNow / 86400.0)
    }
}
