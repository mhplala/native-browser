# Toolbar + New Tab Page + Address Bar Autocomplete — Design Spec

**Date**: 2026-05-27
**Branch context**: TBD (a `feature/toolbar-autocomplete` to be cut from `main`)
**Status**: Draft, pending user review

## Background

The current NativeBrowser shell uses a custom `BrowserToolbarView` (NSView)
hosted inside a hand-rolled `NSVisualEffectView` 66pt-tall toolbar band. The
address bar lives inside that custom view as an `NSTextField`; pressing
Enter normalizes the input via `URLNormalizer` and navigates. The default
URL is `https://www.apple.com`. There is no history, no autocomplete, no
new-tab concept, no native NSToolbar integration.

The user wants a UI overhaul phased as two specs. **This is Spec 1**
covering the parts of the overhaul that do not require a multi-tab data
model: native NSToolbar, autocomplete in the address bar, and a refined
new-tab page rendered as HTML. Spec 2 will cover tabs, sidebar, and tab
groups.

The visual direction is anchored to macOS Tahoe (macOS 26) Safari with
heavy restraint — `unifiedCompact` toolbar style, a minimalist new-tab
page (greeting + single search field, pure white), and an autocomplete
dropdown that mixes local history with DuckDuckGo suggestions.

## Goals

After this spec is implemented, all of the following must hold:

1. The chrome around the web area uses `NSToolbar(style: .unifiedCompact)`
   with six items: Back, Forward, Reload/Stop, **address bar (flexible,
   takes remaining width)**, New Tab (⨁), Menu (⋯). The custom
   `NSVisualEffectView`/`BrowserToolbarView` band is gone.
2. Typing in the address bar shows a popover dropdown with up to **5
   suggestions** mixing local history (top of list, max 3) and DuckDuckGo
   live results (filling remaining slots). Keyboard navigation works:
   ↑ ↓ Enter Esc. Tab autocompletes the highlighted item into the field.
3. Suggestions are debounced 150ms; in-flight DDG requests are cancelled
   when the user keeps typing. The DDG endpoint failing or timing out is
   silent — only history results show.
4. Visited URLs are persisted in a SQLite database at
   `~/Library/Application Support/NativeBrowser/history.sqlite` with
   schema `(url, title, visit_count, last_visited)`. Each successful
   load (`OnLoadEnd` with `httpStatusCode 2xx`) updates the row.
5. Application launch opens `app://newtab` instead of `https://www.apple.com`.
   The new-tab page is a layout-stable single HTML document showing a
   time-of-day greeting and one centered search field on a pure white
   background. Enter in that field navigates the browser the same way the
   toolbar's address bar does.
6. `URLNormalizer` correctly routes `apple.com`/`https://...` as a URL
   navigate, and treats any input that fails URL parsing as a DuckDuckGo
   search (`https://duckduckgo.com/?q=...`).
7. The ⨁ New Tab toolbar button navigates the current web area to
   `app://newtab`. (Spec 2 rebinds this action to "create a new tab".)
8. The ⋯ Menu button shows an NSMenu with two items: "About
   NativeBrowser" and "Quit NativeBrowser ⌘Q". Both work.
9. Existing OSR functionality unaffected: `--type=renderer` still spawns,
   mouse/keyboard input works, page renders, 120Hz scroll preserved.
10. All previous tests still pass; three new test files added (see
    Testing Strategy below) and all pass.

## Non-Goals (Deferred)

- Multi-tab support — Spec 2
- Sidebar / tab groups — Spec 2
- Bookmarks UI — Spec 3 candidate
- Settings panel — Spec 3+
- IME / Chinese input in the address bar — sticking with current
  best-effort behavior; full `NSTextInputClient` work deferred
- Clear-history UI — deferred (history file can be deleted manually for
  now; user setting comes later)
- Private / incognito mode — deferred
- Cursor change forwarding (`OnCursorChange`) — deferred
- Spelling check in address bar — deferred (NSTextField default off)
- Drag-to-rearrange toolbar items — `NSToolbar` allows this by default
  if `allowsUserCustomization = true`; we leave it `false` to preserve
  the deliberate layout

## Architecture

### Component map

```
NativeBrowserApplication (NSApplication subclass — unchanged)
  └─ BrowserAppDelegate
     └─ BrowserWindowController                ← REWRITTEN
        └─ NSWindow (toolbarStyle: .unifiedCompact)
           ├─ NSToolbar                        ← NEW
           │   ├─ NSToolbarItem id="back"      → state.canGoBack
           │   ├─ NSToolbarItem id="forward"   → state.canGoForward
           │   ├─ NSToolbarItem id="reload"    → state.isLoading toggles ↻/✕
           │   ├─ NSToolbarItem id="address"   (.flexibleSpace neighbours)
           │   │   └─ AddressBarField (custom NSTextField subclass)   ← NEW
           │   │      ↕ owns
           │   │      SuggestionsPopover (NSWindow attached)           ← NEW
           │   ├─ NSToolbarItem id="newtab"    → load(app://newtab)
           │   └─ NSToolbarItem id="menu"      → NSMenu (About / Quit)
           └─ contentView
              └─ ChromiumBrowserHost.view (the OSRRenderingView)
                 (unchanged — fills the entire content area; the toolbar
                  is now a real NSToolbar above)

Suggestions pipeline
  AddressBarField
    │  user keystroke
    ▼
  SuggestionsService                                                   ← NEW
    ├─ HistorySource (synchronous, fast)                               ← NEW
    │     queries HistoryStore                                          ← NEW
    │       SQLite at ~/Library/Application Support/NativeBrowser/
    │              history.sqlite
    └─ DDGSource (async, cancellable, debounced 150ms)                 ← NEW
          URLSession.shared.dataTask
          GET https://duckduckgo.com/ac/?q={url-encoded}&type=list
          → ["q", ["s1","s2",...]]

CEF scheme handler
  NativeBrowserCEFApp.OnRegisterCustomSchemes()                        ← ADDED
    registers "app" as standard, secure, CSP-bypassing scheme
  AppSchemeHandlerFactory (CefSchemeHandlerFactory)                    ← NEW
    Create(browser, frame, scheme, request) →
       AppSchemeHandler reading Resources/newtab.{html,css}            ← NEW

History write-back
  NativeBrowserClient (existing)
    OnLoadEnd(frame, httpStatusCode)                                   ← NEW
      if frame.IsMain() and 200 ≤ status < 400 and url scheme is http(s):
         DispatchToBridge → bridge writes (url, title, now) to HistoryStore
```

### Data flow on a typical user gesture

**User types `git` in the address bar:**

1. `AddressBarField.controlTextDidChange:` fires.
2. Field calls `SuggestionsService.update(query: "git")`.
3. SuggestionsService cancels any in-flight DDG request.
4. SuggestionsService calls HistorySource synchronously → returns top 3
   history matches for "git". Pushed to popover immediately.
5. SuggestionsService schedules `dispatchAfter(150ms)` for DDG. If user
   types again within 150ms, the work item is cancelled.
6. After 150ms quiet: DDG HTTP call fires, response merged in. Popover
   updates.
7. User presses ↓ → highlights first item.
8. User presses Enter → AddressBarField navigates to the highlighted
   item's URL via `BrowserHosting.load(_:)`. Popover closes.

**User opens a new tab via ⨁:**

1. Toolbar button action fires `BrowserWindowController.openNewTabPage()`.
2. Controller calls `browserHost.load("app://newtab")`.
3. URL hits CEF. Chromium consults the registered scheme handler for `app`.
4. `AppSchemeHandlerFactory.Create` returns an `AppSchemeHandler`.
5. Handler reads `Resources/newtab.html` from the app bundle, returns it
   with `Content-Type: text/html`.
6. CEF renders. Greeting + search field appear in OSR.

**User clicks New Tab page's search field, types, presses Enter:**

The HTML page contains a `<form action="" method="GET">` with a
`<script>` that, on submit, runs `window.location.href = '<navigation
url derived from input>'`. Same `URLNormalizer` logic via a small inline
JS implementation (just enough for "looks like URL → load as URL;
otherwise → DDG search URL"). This **does not** round-trip through the
native address bar; it's a normal in-page navigation, which CEF handles
identically to clicking a link.

## Component Designs

### AddressBarField (Swift, ~150 LOC)

```swift
@MainActor
final class AddressBarField: NSTextField {
    weak var browserHost: BrowserHosting?
    var suggestionsService: SuggestionsService?
    private var popover: SuggestionsPopover?

    // NSTextField overrides
    override var acceptsFirstResponder: Bool { true }
    override func textDidBeginEditing(_ notification: Notification) {
        super.textDidBeginEditing(notification)
        currentEditor()?.selectedRange = NSRange(location: 0, length: stringValue.count)
    }
    override func textDidChange(_ notification: Notification) {
        super.textDidChange(notification)
        suggestionsService?.update(query: stringValue) { [weak self] results in
            // Called once synchronously with history-only results, then
            // again ~150ms later with merged history+DDG results.
            guard let self else { return }
            self.popover?.show(results: results, anchorBelow: self)
        }
    }
    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        popover?.close()
    }

    // Key handling: ↑ ↓ Enter Esc Tab routed to popover when open
    override func performKeyEquivalent(with event: NSEvent) -> Bool { ... }

    // Global Cmd+L
    static func installFocusShortcut(in window: NSWindow, target: AddressBarField) { ... }
}
```

Behaviour:

- On Cmd+L: window's `makeFirstResponder(addressBarField)` + select all.
- Focus + first keystroke: replace selection (don't append).
- Esc when popover open: close popover, keep focus.
- Esc when popover closed: blur back to web view.
- Enter with no highlighted suggestion: navigate to the typed text via
  `URLNormalizer.normalize(stringValue) ?? DDG search`.
- Enter with highlighted suggestion: navigate to that suggestion's URL.

### SuggestionsPopover (Swift, ~120 LOC)

Backed by a borderless `NSWindow` (not `NSPopover` — `NSPopover` has its
own anchor chrome and arrow; we want a plain dropdown). Layout:

- Window: same width as the AddressBarField, ~280pt tall max, rounded
  9pt corners, shadow, `.popUpMenuWindow` level so it sits above the
  toolbar.
- Content: a single `NSTableView` with one column, custom row view per
  suggestion.
- Row content:
  - Leading 16pt icon: search-glass for DDG hits, globe for history hits
  - Bold-highlighted matched portion of the URL/title
  - Trailing small grey "history" / "search" label

API:

```swift
@MainActor
final class SuggestionsPopover: NSObject {
    func show(results: [Suggestion], anchorBelow: NSView)
    func close()
    var selectedIndex: Int? { get }
    var selectedSuggestion: Suggestion? { get }
    func selectNext()
    func selectPrevious()
    var onSelect: ((Suggestion) -> Void)?
}
```

### Suggestion (Swift, ~30 LOC)

```swift
struct Suggestion: Equatable {
    enum Kind: Equatable { case history, search }
    let kind: Kind
    let displayText: String     // what to highlight + show
    let navigationURL: String   // the actual URL to navigate to on Enter
    let rank: Double            // for sorting before merge
}
```

### SuggestionsService (Swift, ~120 LOC)

```swift
@MainActor
final class SuggestionsService {
    init(history: HistorySource, ddg: DDGSource)

    /// Drives the popover for a query. The closure may be invoked
    /// **multiple times** for the same `update(...)` call:
    ///   1. immediately, with history-only results (sync, fast)
    ///   2. ~150ms later, with merged history + DDG results
    /// `cancelPending()` (or a subsequent `update(...)`) prevents the
    /// second invocation if the user keeps typing.
    func update(query: String, onResults: @escaping @MainActor ([Suggestion]) -> Void)
    func cancelPending()
}
```

Implementation:

- Empty query → `onResults([])`, cancel.
- Non-empty query:
  - synchronously query `HistorySource.suggestions(for: q, limit: 3)` →
    call `onResults(historyOnly)` immediately
  - schedule DDG via `DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150))`
    — store the work item so a subsequent `update(...)` can `.cancel()` it
  - DDG returns (or fails silently) → merge: keep history first 3, fill
    up to 5 with DDG results that aren't dup of history navigation URLs
  - call `onResults(merged)` — the popover diff-updates its rows so the
    user sees the history results appear first, then the search rows
    fill in below without flicker.

### HistorySource (Swift, ~60 LOC)

```swift
@MainActor
final class HistorySource {
    init(store: HistoryStore)
    func suggestions(for query: String, limit: Int) -> [Suggestion]
}
```

Logic:

- If query empty or fewer than 1 char: return `[]`.
- SQL: `SELECT url, title, visit_count, last_visited FROM visits WHERE url LIKE ? OR title LIKE ? ORDER BY (visit_count + ((? - last_visited) / 86400.0 * -0.1)) DESC LIMIT ?`
  - The decay term reduces rank by 0.1 per day since last visit; visit
    count dominates for frequently-visited sites
  - `?` bind: `%query%`, `%query%`, `now`, `limit`
- Maps rows to `Suggestion(kind: .history, ...)`.

### DDGSource (Swift, ~80 LOC)

```swift
final class DDGSource {
    func fetch(query: String) async throws -> [Suggestion]
}
```

Implementation:

- Builds `https://duckduckgo.com/ac/?q={percentEncoded}&type=list`
- `URLSession.shared.data(for: request)` with 3s timeout
- Decodes JSON array `[String, [String]]`, takes the inner array
- Maps each to `Suggestion(kind: .search, displayText: s, navigationURL: "https://duckduckgo.com/?q=\(percentEncoded(s))", rank: 0)`
- Throws on cancellation, network error, decode error — service catches
  and treats as empty list (no UI noise)

### HistoryStore (Swift + sqlite3, ~120 LOC)

Direct use of macOS's bundled `sqlite3` C library via Swift import. No
third-party dependency.

```swift
@MainActor
final class HistoryStore {
    init(path: URL) throws    // opens / creates DB; runs migrations
    func recordVisit(url: String, title: String, at date: Date = .init())
    func query(matching: String, limit: Int) -> [HistoryRow]
    func close()
}

struct HistoryRow {
    let url: String
    let title: String
    let visitCount: Int
    let lastVisited: Date
}
```

Schema migration:

```sql
PRAGMA user_version;
-- if 0 →
CREATE TABLE visits (
  url TEXT PRIMARY KEY,
  title TEXT NOT NULL DEFAULT '',
  visit_count INTEGER NOT NULL DEFAULT 1,
  last_visited INTEGER NOT NULL   -- unix epoch seconds
);
CREATE INDEX idx_visits_recency ON visits(last_visited DESC);
PRAGMA user_version = 1;
```

Write path:

```sql
INSERT INTO visits(url, title, visit_count, last_visited)
VALUES (?, ?, 1, ?)
ON CONFLICT(url) DO UPDATE SET
  title = excluded.title,
  visit_count = visit_count + 1,
  last_visited = excluded.last_visited;
```

DB path: `FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!.appendingPathComponent("NativeBrowser/history.sqlite")`

Concurrency: all access on the main actor for v1. SuggestionsService and
NativeBrowserClient write/read on main thread; SQLite single-threaded
mode is fine.

### app:// scheme handler (Obj-C++, ~120 LOC)

`Sources/NativeBrowser/Chromium/AppSchemeHandler.h` + `.mm`. Implements:

```cpp
class AppSchemeHandlerFactory : public CefSchemeHandlerFactory {
public:
    CefRefPtr<CefResourceHandler> Create(
        CefRefPtr<CefBrowser> browser,
        CefRefPtr<CefFrame> frame,
        const CefString& scheme_name,
        CefRefPtr<CefRequest> request) override;
};

class AppSchemeHandler : public CefResourceHandler {
public:
    explicit AppSchemeHandler(NSString *bundleResourcePath);
    bool Open(...) override;
    void GetResponseHeaders(...) override;
    bool Read(...) override;
};
```

`NativeBrowserCEFApp` gets two new overrides:

```cpp
void OnRegisterCustomSchemes(CefRawPtr<CefSchemeRegistrar> registrar) override {
    registrar->AddCustomScheme(
        "app",
        CEF_SCHEME_OPTION_STANDARD | CEF_SCHEME_OPTION_SECURE | CEF_SCHEME_OPTION_CORS_ENABLED);
}
// + in BrowserProcessHandler::OnContextInitialized, after Notify:
CefRegisterSchemeHandlerFactory("app", "" /* domain */, new AppSchemeHandlerFactory());
```

URL routing inside the handler:

- `app://newtab` (also `app://newtab/`) → `Resources/newtab.html`
- Any other `app://...` → 404 response handler
- Static assets referenced from newtab.html (e.g., `app://newtab/style.css`)
  → `Resources/newtab.css` etc.

### Resources/newtab.html + newtab.css

```html
<!DOCTYPE html>
<html>
<head>
  <meta charset="utf-8">
  <title>New Tab</title>
  <link rel="stylesheet" href="app://newtab/style.css">
</head>
<body>
  <main>
    <h1 id="greet"></h1>
    <form id="searchForm">
      <input id="searchInput" type="text" placeholder="Search the web or type a URL" autofocus spellcheck="false">
    </form>
  </main>
  <script>
    // Greeting by hour
    const h = new Date().getHours();
    const g = h < 5  ? 'Good night'
           : h < 12 ? 'Good morning'
           : h < 18 ? 'Good afternoon'
           :          'Good evening';
    document.getElementById('greet').textContent = g;

    // Submit
    document.getElementById('searchForm').addEventListener('submit', (e) => {
      e.preventDefault();
      const q = document.getElementById('searchInput').value.trim();
      if (!q) return;
      // Mirror URLNormalizer's URL-or-search logic minimally.
      const looksURL = /^(https?:\/\/|[a-z0-9-]+\.[a-z]{2,}(\/|$))/i.test(q);
      window.location.href = looksURL
        ? (q.startsWith('http') ? q : 'https://' + q)
        : 'https://duckduckgo.com/?q=' + encodeURIComponent(q);
    });
  </script>
</body>
</html>
```

CSS targets:

- `body`: pure `#ffffff` background, system font stack (`-apple-system`),
  full viewport flex-centered
- `h1#greet`: 36pt, weight 300, letter-spacing -0.5px, color `#1d1d1f`,
  margin-bottom 28pt
- `form`: max-width 480pt
- `input`: padding 14×18pt, font-size 15pt, background `#f5f5f7`,
  border `0.5px solid rgba(0,0,0,.06)`, border-radius 10pt, focus
  state grows the border to `rgba(0,122,255,.5)`

Dark mode adaptation: out of scope for v1. The page renders pure white
even when system is in dark mode. Future addition flagged in spec.

### URLNormalizer extension

Current `URLNormalizer.normalize(_:)` returns `nil` on parse failure.
Add a second function:

```swift
extension URLNormalizer {
    /// Returns either a normalized URL, or a DuckDuckGo search URL for
    /// the input treated as a query.
    static func resolve(_ input: String) -> String? {
        if let u = normalize(input) { return u }
        let q = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }
        let encoded = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? q
        return "https://duckduckgo.com/?q=\(encoded)"
    }
}
```

The address-bar Enter path uses `resolve(_:)` instead of `normalize(_:)`.

### NativeBrowserClient::OnLoadEnd

```cpp
void OnLoadEnd(CefRefPtr<CefBrowser> browser,
               CefRefPtr<CefFrame> frame,
               int httpStatusCode) override {
    if (!frame || !frame->IsMain()) return;
    if (httpStatusCode < 200 || httpStatusCode >= 400) return;
    NSString *url = NSStringFromCefString(frame->GetURL());
    if (![url hasPrefix:@"http://"] && ![url hasPrefix:@"https://"]) return;
    DispatchToBridge(^(CEFBrowserBridge *bridge) {
        // Bridge reads its own lastKnownTitle (updated by OnTitleChange);
        // Chromium has no separate "current title" accessor — title arrives
        // via OnTitleChange before OnLoadEnd in practice.
        [bridge recordHistoryForURL:url];
    });
}
```

Bridge gains a `lastKnownTitle` ivar (set in `-browserBridgeDidChangeTitle:`
indirectly via storing the most recent title pushed from the client) and
`-recordHistoryForURL:` which reads that cached title and forwards to
`HistoryStore.recordVisit(url:title:)`.

## File-by-File Changes

### New files

- `Sources/NativeBrowser/UI/AddressBarField.swift` (~160 LOC)
- `Sources/NativeBrowser/UI/SuggestionsPopover.swift` (~130 LOC)
- `Sources/NativeBrowser/Suggestions/Suggestion.swift` (~35 LOC)
- `Sources/NativeBrowser/Suggestions/SuggestionsService.swift` (~120 LOC)
- `Sources/NativeBrowser/Suggestions/HistorySource.swift` (~60 LOC)
- `Sources/NativeBrowser/Suggestions/DDGSource.swift` (~85 LOC)
- `Sources/NativeBrowser/History/HistoryStore.swift` (~140 LOC)
- `Sources/NativeBrowser/Chromium/AppSchemeHandler.h` (~20 LOC)
- `Sources/NativeBrowser/Chromium/AppSchemeHandler.mm` (~150 LOC)
- `Resources/newtab.html` (~30 lines)
- `Resources/newtab.css` (~60 lines)
- `Tests/NativeBrowserTests/HistoryStoreTests.swift`
- `Tests/NativeBrowserTests/SuggestionsMergeTests.swift`
- `Tests/NativeBrowserTests/URLNormalizerSearchTests.swift`

### Modified files

- `Sources/NativeBrowser/UI/BrowserWindowController.swift` — strip the
  custom toolbarBackground / BrowserToolbarView setup; replace with an
  `NSToolbar` + `NSToolbarDelegate` conformance. ~200 lines net (~50
  removed, ~250 added).
- `Sources/NativeBrowser/UI/BrowserToolbarView.swift` — **delete**. Its
  navigation-binding logic moves to `BrowserWindowController`.
- `Sources/NativeBrowser/Core/URLNormalizer.swift` — add `resolve(_:)`.
- `Sources/NativeBrowser/App/BrowserAppDelegate.swift` — default URL
  becomes `"app://newtab"`. Wires up `HistoryStore`,
  `SuggestionsService`, scheme-handler registration.
- `Sources/NativeBrowser/Chromium/CEFBridge.h` — declare
  `-recordHistoryForURL:title:` on `CEFBrowserBridge`.
- `Sources/NativeBrowser/Chromium/CEFBridge.mm` — new method, plus
  `lastKnownTitle` ivar updated from `OnTitleChange`.
- `Sources/NativeBrowser/Chromium/NativeBrowserClient.h` + `.mm` — add
  `OnLoadEnd` override calling into the bridge.
- `Sources/NativeBrowser/Chromium/CEFBridge.mm` (the
  `NativeBrowserCEFApp` class) — add `OnRegisterCustomSchemes`.
  In `OnContextInitialized` after `NotifyCEFContextReady`, call
  `CefRegisterSchemeHandlerFactory("app", "", new AppSchemeHandlerFactory());`
- `scripts/build.sh` — copy `Resources/newtab.html` and `newtab.css`
  into the bundle; compile `AppSchemeHandler.mm` into a new .o linked
  with the binary.
- `scripts/test.sh` — compile and run the three new tests.
- `README.md` — add a section on the new-tab page and address bar
  autocomplete.

## Testing Strategy

### Unit-testable

1. **HistoryStoreTests** — open a temporary on-disk SQLite db, write a
   handful of visits with varying counts and timestamps, query with
   different substrings, verify ordering matches the expected
   `visit_count - decay(recency)` formula. Cover the migration path
   from `user_version = 0`.
2. **SuggestionsMergeTests** — feed the service a fake HistorySource
   returning canned results and a fake DDGSource via a protocol.
   Test: empty query → empty results; query with only history matches
   → history results; query with overlap → no duplicate navigation
   URLs; ddg failure → only history results returned.
3. **URLNormalizerSearchTests** — `resolve("apple.com")` → `https://apple.com`,
   `resolve("hello world")` → DDG search URL with percent-encoded space,
   `resolve("https://x.com")` → preserved, `resolve("")` → nil, `resolve("   ")`
   → nil.

### Manual / smoke (Task in plan)

- App launches → new-tab page renders.
- Type `apple.com` + Enter → navigates to apple.com.
- Press Cmd+L → focus jumps to address bar with full selection.
- Type `app` → popover shows mixed history + search results within
  ~200ms of last keystroke.
- ↓ Enter → navigates to highlighted suggestion.
- ⨁ button → re-loads `app://newtab`.
- ⋯ menu → About (opens NSAlert) and Quit (works).
- Resize window → toolbar address bar grows/shrinks; new-tab content
  stays centered.
- Visit several sites, restart app, type prefix → history persists.

### Regression

- All previous tests still pass.
- `--type=renderer` still spawns on launch.
- `apple.com` (via direct address bar input) still renders correctly.
- Resize / scroll / click / keyboard still work.

## Risks

| Risk | Mitigation |
|---|---|
| `NSToolbar` integration with our SetAsWindowless OSR view: the toolbar adds height that we previously hand-managed via constraints. Frame math may regress. | Easy fix — `NSToolbar` is handled by `NSWindow`; we just set `window.toolbarStyle = .unifiedCompact` and put the toolbar items in. The contentView's height shrinks automatically. |
| Cmd+L while focus is in the web view: Chromium normally captures Cmd-shortcuts. We need to handle Cmd+L at the NSResponder level before Chromium sees it. | Override `NSApplication.sendEvent(_:)` (the existing NativeBrowserApplication subclass) to intercept Cmd+L and route to the address bar. The OSR view's `keyDown` no longer sees it. |
| DuckDuckGo Autocomplete API changes format or rate-limits us. | Treat all DDG failures as "no search results". Worst case: address bar still shows history. Add a TODO to support a secondary provider in v2. |
| SQLite migration in a future version when the schema changes. | Use `PRAGMA user_version` from the start. Initial version is `1`; later migrations bump and run guarded SQL. |
| The `app://` scheme handler reading bundle resources at every paint of the new-tab page is wasteful. | Cache the HTML/CSS bytes in memory on first read; invalidate on app launch only. (Resources don't change at runtime.) |
| New-tab page's inline JS submitting `window.location.href = ...` for DDG search may be flagged by Chromium as cross-origin navigation requiring user gesture. Form submit IS a user gesture, so this should be fine, but is worth verifying. | Manual smoke check: type and press Enter on the new-tab page → confirm DDG opens. If blocked, fall back to `target="_self"` or a small bridging path. |
| Custom NSWindow popover positioning across multi-display setups, Spaces, and during window dragging. | Use the AddressBarField's window-coordinate frame and recompute popover origin on `NSWindowDidResize`, `NSWindowDidMove`, and `NSWindow.didChangeScreen` notifications. |

## Open Questions / Deferred Decisions

- **History pruning**: no auto-pruning of old entries in v1. The DB grows
  forever. Add a setting + a SQL-based pruner in a future spec.
- **Private browsing**: deferred.
- **Suggestion icons**: v1 uses unicode glyphs (🔍 / 🌐). Real SVG icons
  later.
- **Search engine choice**: hardcoded to DDG in v1. User-configurable
  search engine in a later settings spec.
- **Toolbar customization** (drag-rearrange items, hide-show via menu):
  `allowsUserCustomization = false` in v1 — toolbar is the deliberate
  layout from this spec.
- **New-tab page in dark mode**: stays pure white. Adapting to system
  appearance is a future polish.
- **Address bar token field for hosts** (Safari's pretty URL chip
  display showing only the host): v1 shows raw URL. Token rendering
  is a later polish.

## Estimated Effort

| Phase | Days |
|---|---|
| HistoryStore + SQLite plumbing | 0.5 |
| URLNormalizer.resolve + tests | 0.25 |
| Suggestion model + HistorySource + tests | 0.5 |
| DDGSource + tests | 0.5 |
| SuggestionsService + merge tests | 0.5 |
| `app://` scheme handler + newtab.html/css | 1.0 |
| NSToolbar rewrite of BrowserWindowController | 1.0 |
| AddressBarField | 1.0 |
| SuggestionsPopover | 0.75 |
| OnLoadEnd → history wiring | 0.25 |
| Cmd+L global shortcut | 0.25 |
| ⋯ menu (About + Quit) | 0.25 |
| Polish, manual smoke, regression check | 1.25 |
| **Total** | **~8 working days** |

## Out-of-Scope Notes (for Spec 2 readers)

- The ⨁ toolbar item's `target/action` will be re-bound in Spec 2 from
  "navigate to app://newtab" to "create a new tab".
- The AddressBarField is per-window in Spec 1. Spec 2's multi-tab model
  will need the address bar to reflect the active tab's URL — a small
  state-binding change, no architectural rewrite.
- HistoryStore is global (single SQLite file across the app). Multi-
  tab does not change this.
- New-tab page stays a single shared HTML file; per-tab state lives in
  the tab model in Spec 2, not in the page itself.
