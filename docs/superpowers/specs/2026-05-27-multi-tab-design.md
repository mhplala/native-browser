# Multi-Tab Support Design

## Goal

Add multi-tab support to NativeBrowser. Each tab owns an independent CEF browser
instance. The toolbar merges the tab strip and address bar into a single centre
region: the active tab is the expanded address bar; inactive tabs are compact pills
to its left. Navigation controls (Back / Forward / Reload) stay pinned to the left;
New Tab (+) and Menu (⋯) stay pinned to the right.

## Layout

```
[←][→][↻]  ──flex──  [pill]…[address bar]  ──flex──  [+][⋯]
```

- **Left group** — Back, Forward, Reload (unchanged, `isBordered = true`)
- **Centre** — dynamic tab pills + active address bar (`NSSearchToolbarItem`,
  unchanged visually)
- **Right group** — New Tab (`+`), Menu (`⋯`) (unchanged)

Inactive tab pills are inserted as individual `NSToolbarItem`s immediately to the
left of the address bar item. NSToolbar's built-in `»` overflow menu handles the
case where too many pills no longer fit — no custom scrolling needed.

## Data Model

### TabItem

```swift
struct TabItem: Identifiable {
    let id: UUID
    let browserHost: ChromiumBrowserHost
    var state: BrowserState         // title, displayURL, isLoading, canGoBack/Forward
    var favicon: NSImage?           // nil → show letter placeholder
    var faviconURL: String?         // last URL received from OnFaviconURLChange
}
```

### TabManager

```swift
@MainActor
final class TabManager {
    private(set) var tabs: [TabItem] = []
    private(set) var activeIndex: Int = 0

    var activeTab: TabItem { tabs[activeIndex] }

    // Callbacks → BrowserWindowController
    var onTabsChanged: (() -> Void)?       // insert / remove / reorder
    var onActiveTabChanged: (() -> Void)?  // switch active tab
    var onTabStateChanged: ((UUID) -> Void)? // title / url / favicon update

    func createTab(url: String = "app://newtab") -> TabItem
    func activateTab(id: UUID)
    func closeTab(id: UUID)             // no-op if last tab
    func updateState(_ state: BrowserState, for id: UUID)
    func updateFavicon(_ image: NSImage?, url: String, for id: UUID)
}
```

`TabManager` owns all `ChromiumBrowserHost` instances. It is created by
`BrowserAppDelegate` and injected into `BrowserWindowController`.

## Toolbar Item Management

### Identifiers

```swift
// Static items (unchanged)
"back", "forward", "reload", "address", "newTab", "menu"

// Dynamic — one per inactive tab
"tab-\(uuid.uuidString)"   // e.g. "tab-A1B2C3…"
```

### Insertion / removal

When tabs change, `BrowserWindowController` reconciles the toolbar:

1. Collect current dynamic item identifiers from `toolbar.items`.
2. Desired = `tabManager.tabs` minus the active tab, in order.
3. Remove identifiers that are no longer in desired list.
4. Insert new identifiers immediately to the left of `"address"`.

`NSToolbar` requires items to be declared in `toolbarAllowedItemIdentifiers` before
insertion. `BrowserWindowController` implements the toolbar delegate and returns the
full set of live tab identifiers dynamically.

### TabPillItem

`TabPillItem: NSToolbarItem` — wraps a `TabPillView`.

```swift
final class TabPillView: NSView {
    var favicon: NSImage?       // 16×16; nil → letter label
    var title: String           // truncated to ~80 pt
    var onActivate: () -> Void
    var onClose: () -> Void
    // Shows × button only while mouse is inside (tracking area)
}
```

Styling: `NSButton` with `isBordered = true` gives the native Tahoe pill glass look
for free. No custom drawing needed. The close button (×) is an overlaid
`NSButton` with `isHidden` toggled by the tracking area.

## View Hierarchy

```
NSWindow.contentView
  └─ tab0.browserHost.view (BrowserContainerView)   visible when activeIndex == 0
  └─ tab1.browserHost.view (BrowserContainerView)   isHidden = true
  └─ tab2.browserHost.view (BrowserContainerView)   isHidden = true
  …
```

All `BrowserContainerView`s are added as subviews of `contentView` with identical
Auto Layout constraints (fill below toolbar via `contentLayoutGuide`). Only the
active tab's view has `isHidden = false`.

When `activateTab(id:)` is called:
1. Old active view → `isHidden = true`
2. New active view → `isHidden = false`
3. Address bar text updated to new tab's URL
4. Back / Forward / Reload enabled state updated

## Favicon

`CefDisplayHandler::OnFaviconURLChange` is already wired through
`NativeBrowserClient`. New work:

1. Add `OnFaviconURLChange` declaration + implementation to
   `NativeBrowserClient`.
2. Dispatch URL to bridge via a new delegate method
   `browserBridgeDidChangeFaviconURL:`.
3. `ChromiumBrowserHost` fetches the image with `URLSession` (background queue),
   resizes to 16×16, delivers to `TabManager` via a new `faviconDidUpdate` closure.
4. `BrowserWindowController` refreshes the corresponding pill.

Placeholder while favicon is loading or unavailable: first letter of the domain,
displayed in a small `NSTextField` inside the pill, styled with system font.

## Keyboard Shortcuts

| Shortcut | Action |
|----------|--------|
| Cmd+T | `tabManager.createTab()` → new tab at `app://newtab`, address bar focused |
| Cmd+W | `tabManager.closeTab(activeTab.id)` — no-op when only one tab |
| Cmd+1 … Cmd+9 | Switch to tab at index 0…8; no-op if index out of range |

Shortcuts installed via `NSApp.mainMenu` responder chain or a local monitor in
`BrowserWindowController.windowDidLoad`.

## Popup Handling

`OnBeforePopup` currently loads the target URL in the current browser. Once
multi-tab lands, it should instead call `tabManager.createTab(url: targetURL)` and
return `true` (still suppress the native popup window). The README "Deferred" entry
for `target="_blank"` is resolved by this change.

## Lifecycle

**Create tab:**
1. `TabManager.createTab(url:)` allocs `ChromiumBrowserHost`, adds `TabItem`.
2. `BrowserWindowController` adds the new `BrowserContainerView` to `contentView`.
3. `activateTab(id:)` is called immediately (new tab becomes active).
4. Toolbar reconciliation runs — previous active tab pill appears.
5. Address bar cleared, focused (Safari-style).

**Close tab (not last):**
1. `TabManager.closeTab(id:)` — if closing active tab, activate previous (or next
   if at index 0) first.
2. `ChromiumBrowserHost.close()` — triggers `OnBeforeClose` → `detachBrowser`.
3. `BrowserContainerView` removed from `contentView`.
4. Toolbar reconciliation removes the pill.

**Close tab (last tab):**
`closeTab` is a no-op. `Cmd+W` and the hover × on the last remaining tab (which
is always the address bar, not a pill) do nothing.

**Close window:**
`applicationShouldTerminateAfterLastWindowClosed` remains `true`. Closing the
window calls `close()` on all tabs in order.

## Error Display

`BrowserState.errorMessage` already exists. Each tab tracks its own error. When the
active tab has an error, `BrowserWindowController` shows the existing error UI
(unchanged).

## Out of Scope

- Tab reordering by drag
- Per-tab mute / picture-in-picture
- Tab restore after crash
- Session persistence across launches
- Pinned tabs
