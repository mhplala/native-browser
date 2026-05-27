# Native Browser

A lightweight macOS browser shell with Swift/AppKit chrome and Chromium
rendering through CEF 148 in child-window mode.

## Architecture

CEF runs in child-window mode: Chromium creates and manages its own
native NSView subview inside our `BrowserContainerView`. All rendering,
input, focus, IME, context menus and DevTools are handled by Chromium
natively — Swift owns only the chrome (toolbar + address bar +
suggestions popover). A multi-helper bundle layout (Helper / Helper
(Renderer) / Helper (GPU) / Helper (Plugin) / Helper (Alerts)) is
required for CEF 148 on macOS regardless of integration mode. See
`docs/superpowers/specs/2026-05-27-child-window-osr-migration-design.md`
for the architecture rationale, and the earlier OSR specs
(`2026-05-26-cef-osr-migration-design.md`,
`2026-05-27-shared-texture-osr-design.md`) for the journey that led
here — both kept for historical context but no longer reflect the
codebase.

The shell uses a native `NSToolbar(.unifiedCompact)`. The address bar is
a custom `AddressBarField` (`NSTextField` subclass) that drives a
floating `SuggestionsPopover` mixing local SQLite history with
DuckDuckGo Autocomplete results. The new-tab page is HTML served by an
internal `app://` CEF scheme handler from bundled resources. See
`docs/superpowers/specs/2026-05-27-toolbar-newtab-autocomplete-design.md`
for the chrome design.

## Build Without CEF

```bash
./scripts/test.sh
./scripts/build.sh
open Build/NativeBrowser.app
```

Native window and toolbar with an empty browser host — no rendering.

## Build With CEF

```bash
./scripts/bootstrap-cef.sh
./scripts/build.sh --with-cef
open Build/NativeBrowser.app
```

The first CEF bootstrap downloads ~700 MB into `Vendor/CEF/` and builds
the CEF wrapper library locally.

## What works (MVP)

- App opens to a refined HTML new-tab page (`app://newtab`): time-of-day
  greeting + single search field, pure white background.
- Native `NSToolbar(.unifiedCompact)` chrome: Back / Forward / Reload
  (toggles to Stop while loading) / Address bar / New Tab (⨁) / Menu (⋯).
- Address bar autocomplete: local SQLite history + DuckDuckGo
  Autocomplete API, 150 ms debounce, ↑ ↓ Enter Esc Tab keyboard
  navigation, click-to-commit, Cmd+L global focus.
- URL Normalizer routes URL-like inputs as URLs (recognizing `http`,
  `https`, and the internal `app` scheme) and any other text to a
  DuckDuckGo search.
- Visited URLs persist into
  `~/Library/Application Support/NativeBrowser/history.sqlite` and feed
  the autocomplete dropdown.
- 120 Hz ProMotion scroll, HiDPI Retina render, native mouse / keyboard
  input, IME, right-click context menu, DevTools (Cmd+Option+I),
  pinch-to-zoom, spellcheck, inline PDF viewer, native Cmd+C/V/X/A in
  `<input>` fields — all inherited from Chromium's child-window
  integration.
- Window resize reflow, navigation buttons (Back / Forward / Reload).
- **Multi-tab**: Cmd+T new tab, Cmd+W close, Cmd+1..9 switch. Inactive tabs appear
  as native Tahoe pill items left of the address bar (favicon + title, hover ×).
  `target="_blank"` and `window.open()` open in a new tab. Last tab is permanent.

## Deferred (out of scope, in priority order)

- Bookmarks UI
- Settings panel
- Clear-history menu item
- Private / incognito mode
- Custom right-click menu items (currently Chromium's default)
- Drag-and-drop from external apps
- Touch Bar
- Dark-mode adaptation for the new-tab page (stays pure white)
