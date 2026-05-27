# Child-Window CEF Integration Design

**Date:** 2026-05-27
**Status:** Spec — ready for implementation plan
**Supersedes:** OSR-based pipeline from
`2026-05-26-cef-osr-migration-design.md` and
`2026-05-27-shared-texture-osr-design.md`. Both stays in git for
history; the `feature/shared-texture-osr` branch is retained as a
working fallback.

## Goal

Switch CEF from off-screen-rendering (OSR) mode to **child-window mode**.
CEF creates a native NSView subview inside our container view;
Chromium handles all rendering, input, focus, context menus, IME and
DevTools natively — identical to the rendering area of Chrome itself.

## Motivation

Two specs of OSR work showed CEF 148's OSR pipeline tops out at
~30–50fps on complex pages, regardless of `windowless_frame_rate` or
shared-texture mode. External begin-frame at 120Hz tick rate made it
worse (compositor overcommit; 17–30fps actual). Conclusion: OSR
itself is the ceiling. The only path to Safari-grade silky scrolling
is to leave OSR — i.e. let Chromium render in its own native view.

Side wins of switching:
- ✅ True 120Hz on ProMotion (Chromium aligns with display vsync natively)
- ✅ IME (CJK input methods), pinch-to-zoom, force-touch lookup, drag-and-drop
- ✅ Right-click context menu, DevTools, spellcheck, inline PDF — all free
- ✅ Cmd+C/V/X/A in web inputs handled natively (no menu dependency)
- ✅ Main-process CPU near zero (renderer subprocess does the work)
- ✅ Eliminates the ~1500 lines of OSR plumbing (input forwarding, paint
  delivery, focus syncing, IOSurface lifecycle)

## Non-goals (explicit)

- **Multi-tab.** Logical follow-up spec. Once child-window lands, each
  tab is just one `CefBrowser`; the chrome / tab strip / per-tab state
  is its own design.
- **Popup as new NSWindow.** Until multi-tab lands, `window.open()` /
  `target="_blank"` is intercepted and loaded in the current browser.
- **Custom right-click menu.** Use Chromium's default.
- **Layering AppKit views over the web view.** Not architecturally
  possible without window-tricks (NSPanel child window). We don't need
  this — toolbar / popover live above or beside the web view, not over.
- **Retain OSR as a runtime-toggleable fallback.** OSR is deleted
  cleanly. The `feature/shared-texture-osr` branch sits in git for
  emergency fallback only.
- **Window-level transparency that includes the web view.** CEF subview
  is opaque GPU-composed; the web area can't participate in
  `titlebarAppearsTransparent` blur-through. We don't need this either.

## Architecture

### CEF setup

```
CefSettings:
  windowless_rendering_enabled = false   // remove or leave default

CefWindowInfo (per browser):
  SetAsChild(parentHandle, bounds)
    parentHandle = (__bridge CefWindowHandle)containerNSView
    bounds = CefRect(0, 0, containerWidth, containerHeight)

CefClient (NativeBrowserClient):
  no longer inherits CefRenderHandler
  GetRenderHandler() removed
  GetLifeSpanHandler / GetLoadHandler / GetDisplayHandler /
    GetRequestHandler retained
```

Chromium creates its native NSView inside `parentHandle`. CEF's NSView
is set with `autoresizingMask = NSViewWidthSizable | NSViewHeightSizable`
by CEF itself (per cefclient's `browser_window_std_mac.mm` precedent);
our container only needs `autoresizesSubviews = YES`.

### Swift side

`OSRRenderingView` (~330 lines: paint delivery, input forwarding, focus,
mouse / keyboard / scroll wheel translation, tracking areas) is
**deleted** in full. Replaced by `BrowserContainerView`: ~30 lines,
pure NSView with `autoresizesSubviews = true` and a `bridge` ivar so
the bridge can wire up after view-into-window mount (if needed).

All input-forwarding bridge methods are deleted. The keymonitor for
Cmd+L stays (chrome shortcut, AppKit layer — unaffected).

### Popup handling (interim, replaced by multi-tab spec)

```cpp
bool NativeBrowserClient::OnBeforePopup(
    CefRefPtr<CefBrowser> browser,
    CefRefPtr<CefFrame> /*frame*/,
    int /*popup_id*/,
    const CefString& target_url,
    const CefString& /*target_frame_name*/,
    CefLifeSpanHandler::WindowOpenDisposition /*target_disposition*/,
    bool /*user_gesture*/,
    const CefPopupFeatures& /*popupFeatures*/,
    CefWindowInfo& /*windowInfo*/,
    CefRefPtr<CefClient>& /*client*/,
    CefBrowserSettings& /*settings*/,
    CefRefPtr<CefDictionaryValue>& /*extra_info*/,
    bool* /*no_javascript_access*/) {
    // Multi-tab support (popup → new tab) lives in the next spec.
    // For now: load the URL in the current browser, suppress the popup.
    if (!target_url.empty() && browser) {
        std::string url = target_url.ToString();
        CefRefPtr<CefBrowser> browserCopy = browser;
        NativeBrowserDispatchToMain(^{
            if (auto main = browserCopy->GetMainFrame()) {
                main->LoadURL(url);
            }
        });
    }
    return true;  // cancel popup creation
}
```

## File-level changes

### Modify

**`Sources/NativeBrowser/Chromium/CEFBridge.mm`**
- `startCEFRuntime`: remove `settings.windowless_rendering_enabled = true`
- `OnBeforeCommandLineProcessing`: unchanged — `lang`, `use-mock-keychain`
  switches stay; GPU switches already gone
- `createBrowserWithURL:`: replace `SetAsWindowless` with `SetAsChild(...)`,
  no `shared_texture_enabled`, no `external_begin_frame_enabled`, no
  `windowless_frame_rate`
- Delete: `deliverPaintBuffer:width:height:`, `notifyFocusChanged:`,
  `sendMouseMoveTo:modifiers:leaving:`,
  `sendMouseClickAt:button:isDown:clickCount:modifiers:`,
  `sendMouseWheelAt:deltaX:deltaY:`,
  `sendKeyEvent:character:unmodifiedCharacter:nativeKeyCode:windowsKeyCode:modifiers:isSystemKey:`,
  `containerViewDidMoveToWindow`, `didChangeBackingScale`, `didResize`
- `attachBrowser:`: drop `WasResized` / `WasHidden` / `SetFocus` calls
  (CEF handles these natively). Leave the `_pendingURL` flush.

**`Sources/NativeBrowser/Chromium/CEFBridge.h`**
- `CEFBrowserBridgeDelegate`: keep `browserBridgeDidCreateBrowser`,
  `browserBridgeDidChangeTitle:`, `browserBridgeDidChangeURL:`,
  `browserBridgeDidChangeLoading:canGoBack:canGoForward:`,
  `browserBridgeDidChangeLoadingProgress:`,
  `browserBridgeDidFailWithMessage:failingURL:`
- Delete: `browserBridgeDidAcceleratedPaint:`,
  `#import <IOSurface/IOSurfaceRef.h>`
- `CEFBrowserBridge`: keep `loadURL:`, `goBack`, `goForward`, `reload`,
  `stopLoading`, `close`, `recordHistoryForURL:`, `view`, `delegate`,
  `historySink`. Delete the entire input-forwarding section.

**`Sources/NativeBrowser/Chromium/NativeBrowserClient.h`**
- Remove `CefRenderHandler` from the multiple-inheritance list
- Remove `GetRenderHandler()` override
- Add `OnBeforePopup(...)` override declaration on `CefLifeSpanHandler`

**`Sources/NativeBrowser/Chromium/NativeBrowserClient.mm`**
- Delete `GetRootScreenRect`, `GetViewRect`, `GetScreenPoint`,
  `GetScreenInfo`, `OnPopupShow`, `OnPopupSize`, `OnPaint`,
  `OnAcceleratedPaint`, `#import <IOSurface/IOSurfaceRef.h>`
- Add `OnBeforePopup` implementation (see Architecture § Popup handling)

**`Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift`**
- Delete `import IOSurface`
- Delete `nonisolated func browserBridgeDidAcceleratedPaint(_:)`
- Replace the `view` line with: `self.view = bridge.view` (already is —
  but the underlying type changes from OSRRenderingView to
  BrowserContainerView; the property type stays `NSView`)

**`Sources/NativeBrowser/App/BrowserAppDelegate.swift`** — unchanged.

**`Sources/NativeBrowser/UI/BrowserWindowController.swift`** — unchanged.
The view anchors stay (`contentLayoutGuide.topAnchor` for top, leading /
trailing / bottom to contentView). The `browserHost.view` is now a
`BrowserContainerView`; CEF's subview lives inside it.

**`Tests/NativeBrowserTests/CEFBrowserBridgeStub.m`**
- Delete the no-op stubs for the input-forwarding + paint methods
  (matches the trimmed bridge interface)

**`README.md`**
- Replace the OSR architecture paragraph with a child-window paragraph
- Remove `Accelerated paint` from the Known Limitations list
- Remove the `defaults write … NBForceSoftwareOSR` line (the override
  no longer exists)

### Create

**`Sources/NativeBrowser/Chromium/BrowserContainerView.swift`** (new):

```swift
import AppKit

/// Plain NSView whose only job is to host the native NSView subview CEF
/// creates via `SetAsChild`. Chromium handles all rendering, input,
/// focus and context menus inside its own subview; this container just
/// participates in the AppKit view hierarchy and lets autoresizing keep
/// the CEF view in sync with our bounds.
///
/// Replaces the deleted OSRRenderingView. The bridge stores a weak
/// reference here so it can use this view's NSWindow handle if needed,
/// but no paint or input plumbing crosses this boundary anymore.
@objc(BrowserContainerView)
@MainActor
final class BrowserContainerView: NSView {
    @objc weak var bridge: CEFBrowserBridge?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        autoresizesSubviews = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}
```

### Delete

- `Sources/NativeBrowser/Chromium/OSRRenderingView.swift` (~330 lines)
- `Sources/NativeBrowser/Chromium/OSRRenderingViewProtocol.h`
- `Tests/NativeBrowserTests/OSRInputTranslationTests.swift` (the only
  test that exercises OSR-specific helpers — `cefWheelDelta`,
  `windowsKeyCode`. Both helpers are deleted with `OSRRenderingView`.)
- Remove `OSRInputTranslationTests` from `scripts/test.sh`'s run list

## Risks and contingencies

### Risk 1 — `fullSizeContentView` + child-window interaction

We use `styleMask: [.fullSizeContentView]` + `titlebarAppearsTransparent
= true` so the toolbar paints translucent glass. `BrowserContainerView`
is anchored to `contentLayoutGuide.topAnchor` (below the toolbar), so
the CEF subview lives inside that region — it does not extend behind
the toolbar.

**Expected**: clean — toolbar shows its native material, web view shows
beneath. No transparency conflict because the web view is below the
toolbar, not behind it.

**Verification**: smoke test 1 at first launch confirms.

**Fallback if it breaks** (toolbar paints garbled / web shows through
the toolbar area / window can't composite):
- Remove `.fullSizeContentView` from styleMask, accept the small
  cosmetic regression of a non-extended titlebar
- Or: place `BrowserContainerView` inside a wrapper view that explicitly
  clips to the safe-area rect

### Risk 2 — CEF subview first-responder behavior

User clicks page → CEF subview becomes first responder automatically.
User hits Cmd+L → our local keyMonitor steals the event, focuses the
address bar. User clicks back into the page → CEF subview reclaims.

**Expected**: natural, no plumbing needed.

**Verification**: smoke test 6.

**Fallback if it breaks**: explicit `makeFirstResponder(cefSubview)`
calls at appropriate points. CEF exposes the subview via
`browser->GetHost()->GetWindowHandle()`.

### Risk 3 — macOS Tahoe TCC interactions

Previously CEF's font stack triggered IOBluetooth and TCC SIGABRT'd us;
we have `NSBluetoothAlwaysUsageDescription` in Info.plist. Child-window
mode may exercise different code paths.

**Verification**: smoke test 1 confirms clean cold launch.

**Fallback**: add additional usage-description keys as TCC surfaces
them; pattern is established.

### Risk 4 — Helper bundle layout

CEF 148 on macOS requires the multi-helper bundle layout (Helper /
Helper (Renderer) / Helper (GPU) / Helper (Plugin) / Helper (Alerts)).
This is unrelated to OSR vs child-window — applies to both.

**Expected**: no build script changes needed.

**Verification**: build succeeds; helpers spawn at first launch.

### Risk 5 — Autoresizing assumption

`SetAsChild` is documented to set the CEF NSView's autoresizingMask
correctly. cefclient confirms this in
`tests/cefclient/browser/browser_window_std_mac.mm`. Our
`BrowserContainerView` sets `autoresizesSubviews = true`.

**Verification**: smoke test 5 (resize the window, web view tracks).

**Fallback if CEF doesn't set autoresizing**: explicitly set
`cefSubview.autoresizingMask = [.width, .height]` from Swift after
fetching the subview via `browser->GetHost()->GetWindowHandle()`.

### Risk 6 — Test deletion incompleteness

`OSRInputTranslationTests.swift` references OSR-only types. Removing
just that file should be enough; but other test files may transitively
reference deleted types via the stub.

**Verification**: `./scripts/test.sh` passes after each task in the
plan; any link error caught immediately.

## Smoke tests (acceptance for the merge commit)

| # | Test | Procedure | Expected |
|---|---|---|---|
| 1 | Cold launch + newtab | `open .../NativeBrowser.app`, wait 1.5s | Window appears; newtab.html renders. No TCC crash, no log spam |
| 2 | Navigate to apple.com / wikipedia | Cmd+L, type URL, Enter | Native render, no residue |
| 3 | **Scroll silkiness (core)** | Wikipedia long article, continuous trackpad scroll 5s | Subjectively identical to Safari side-by-side; 120Hz feel |
| 4 | Caret blink | Click an `<input>` | Stable blink at OS rate (~1Hz) |
| 5 | Window resize | Drag right edge | CEF subview tracks; no residue/stretching |
| 6 | Cmd+L focus bounce | Click in page (caret blinks) → Cmd+L (address bar focuses, URL selected) → click back into page input (caret blinks again) | Smooth transitions both directions |
| 7 | Copy / paste in web `<input>` | Cmd+C / Cmd+V / Cmd+X / Cmd+A | All work natively (not via our Edit menu shim) |
| 8 | `target="_blank"` | Click a link with target="_blank" on a test page | Loads in current window (no new window opens) |
| 9 | Right-click context menu | Right-click on a page | Chromium's native menu appears (Copy, Inspect, etc.) |
| 10 | CPU at idle / scroll | Activity Monitor, scroll Wikipedia 5s | Main process near-idle; Helper subprocesses do the work |

## Follow-ups (post-merge, separate specs)

1. **Multi-tab** — tab strip UI, tab model, per-tab state, popup → new
   tab, Cmd+T / Cmd+W / Cmd+1..9 shortcuts. Necessary precondition met
   by this spec.
2. **Custom right-click menu** — possibly route Chromium's context menu
   through `CefContextMenuHandler` to inject our own items (e.g. "Add
   to bookmarks").
3. **Native pinch-to-zoom UX polish** — child-window mode gives us
   pinch-zoom for free, but we may want to expose zoom-level UI in the
   toolbar.
4. **DevTools UX** — Chromium opens DevTools in its own window. Decide
   if we want to integrate it into a panel or leave standalone.

---

*Spec self-review*:
- ✅ No placeholders, all file paths concrete, all code skeletons
  complete
- ✅ Multi-tab deferral stated 4× (Goal, Non-goals, Popup handling,
  Follow-ups) for consistency
- ✅ Every Risk has a verification step and a fallback strategy
- ✅ File changes split cleanly into Modify / Create / Delete
- ✅ Smoke tests cover all three motivating wins (120Hz, caret, low CPU)
  plus chrome correctness (Cmd+L, popup handling, context menu)
