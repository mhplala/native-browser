import Foundation

/// Orchestrates the autocomplete pipeline. For each user keystroke:
///
/// 1. Synchronously queries the history source and invokes the callback
///    with history-only results immediately (so the dropdown updates as
///    fast as the user can type).
/// 2. Schedules a debounced DDG fetch (`debounceMs` later). If a
///    subsequent `update(...)` (or `cancelPending()`) arrives before the
///    deadline, the scheduled fetch is cancelled.
/// 3. When DDG returns, merges results: history rows come first (max 3),
///    then DDG rows fill the remaining slots up to 5 total. Duplicates
///    by `navigationURL` are dropped from the DDG side.
@MainActor
final class SuggestionsService {
    private let history: HistorySourceProtocol
    private let ddg: DDGFetching
    private let debounceMs: Int
    private let historyLimit = 3
    private let totalLimit = 5

    private var pendingTask: Task<Void, Never>?

    init(history: HistorySourceProtocol, ddg: DDGFetching, debounceMs: Int = 150) {
        self.history = history
        self.ddg = ddg
        self.debounceMs = debounceMs
    }

    func update(query: String, onResults: @escaping @MainActor ([Suggestion]) -> Void) {
        cancelPending()

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onResults([])
            return
        }

        let historyResults = history.suggestions(for: trimmed, limit: historyLimit)
        onResults(historyResults)

        let debounce = debounceMs
        pendingTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(debounce) * 1_000_000)
            if Task.isCancelled { return }
            guard let self else { return }
            let ddgResults: [Suggestion]
            do {
                ddgResults = try await self.ddg.fetch(query: trimmed)
            } catch {
                // Silent failure — caller already has history-only results.
                ddgResults = []
            }
            if Task.isCancelled { return }
            let merged = self.merge(history: historyResults, ddg: ddgResults)
            onResults(merged)
        }
    }

    func cancelPending() {
        pendingTask?.cancel()
        pendingTask = nil
    }

    private func merge(history: [Suggestion], ddg: [Suggestion]) -> [Suggestion] {
        let historyURLs = Set(history.map(\.navigationURL))
        let dedupedDDG = ddg.filter { !historyURLs.contains($0.navigationURL) }
        let remaining = max(0, totalLimit - history.count)
        return history + Array(dedupedDDG.prefix(remaining))
    }
}
