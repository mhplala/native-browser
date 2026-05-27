import Foundation

/// One row in the address-bar autocomplete dropdown.
///
/// Produced by `HistorySource` (kind = `.history`) and `DDGSource`
/// (kind = `.search`). Merged + ranked by `SuggestionsService`.
struct Suggestion: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// A URL the user has visited before.
        case history
        /// A DuckDuckGo search query suggestion.
        case search
    }

    let kind: Kind

    /// What appears in the dropdown row. For history hits this is
    /// typically the URL with the title appended; for search hits it
    /// is the raw query string.
    let displayText: String

    /// The URL the browser navigates to when the user picks this row.
    /// For history hits this is the original URL; for search hits this
    /// is `https://duckduckgo.com/?q=<encoded>`.
    let navigationURL: String

    /// Source-internal ranking score; higher = better. The merger reads
    /// this when deciding tie-breaks between sources.
    let rank: Double
}
