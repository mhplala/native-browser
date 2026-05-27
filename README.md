# Native Browser

A lightweight macOS browser shell with Swift/AppKit chrome and Chromium
rendering through CEF 148 in off-screen-rendering (OSR) mode.

## Architecture

OSR: CEF runs headless and paints into a host-provided BGRA buffer; the
Swift `OSRRenderingView` blits each buffer to a `CALayer` and forwards
NSEvents back into CEF via `CefBrowserHost::SendXxx`. A multi-helper
bundle layout (Helper / Helper (Renderer) / Helper (GPU) / Helper
(Plugin) / Helper (Alerts)) is required for CEF 148 to spawn the renderer
subprocess on macOS. See
`docs/superpowers/specs/2026-05-26-cef-osr-migration-design.md` for the
design rationale.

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
- 120 Hz ProMotion scroll, HiDPI Retina render, mouse / keyboard input,
  window resize reflow, navigation buttons (from the OSR migration).

## Deferred (out of MVP scope)

- Multi-tab support — Spec 2
- Sidebar / tab groups — Spec 2
- Bookmarks UI
- Settings panel
- Clear-history menu item
- Private / incognito mode
- IME / Chinese / Japanese input methods in the address bar
- Clipboard (Cmd+C / Cmd+V interop with NSPasteboard)
- Drag-and-drop
- Right-click context menu
- `target="_blank"` / `window.open` popups
- Pinch / two-finger zoom gestures
- Touch Bar
- Dark-mode adaptation for the new-tab page (stays pure white)
- Accelerated paint (IOSurface / `OnAcceleratedPaint`) — current path is
  software paint
- Spellcheck, PDF viewer
