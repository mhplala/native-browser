# CEF OSR Migration — Design Spec

**Date**: 2026-05-26
**Branch**: `feature/swift-cef-browser-mvp`
**Status**: Draft, pending user review

## Background

The original design (`2026-05-25-swift-cef-browser-design.md`) put a native Swift/AppKit chrome around a CEF browser embedded via `CefWindowInfo::SetAsChild(parentNSView, rect)`. After integration we hit a hard wall: on macOS, with CEF 148, this path never spawns a `--type=renderer` subprocess and never composites onto our `NSView`. The browser is "created" in CEF's eyes (`OnAfterCreated` fires, network requests for the URL are issued) but no `RenderProcessHost` is ever instantiated, so the window stays blank.

This is not a fixable code bug. Cross-process window embedding is a known restriction on macOS:

> *"CEF's `SetAsChild` paths are second-class on Mac. Chromium's own answer is to keep the `RenderWidgetHostViewCocoa` in the browser process and let Chromium manage subprocess spawning via `ContentMainRunner` — which requires building from chromium/src, not consuming CEF."*

Arc Browser solves this by forking `chromium/src` and writing a private Swift bridge (ADK). Atlas Browser goes further with a separate Chromium process plus the private `CALayerHost` API. Both routes need a browser-vendor-scale team.

**OSR (Off-Screen Rendering)** is the only path that:
- Keeps the real Chromium engine
- Keeps native Swift/AppKit UI
- Avoids the `SetAsChild` macOS limitation
- Has a maintained, mainstream CEF code path with examples (cefclient `--off-screen-rendering-enabled`, Spotify legacy, Steam in-game browser, every Unity/Unreal web view)
- Fits in ~8–10 working days for a single-developer MVP

In OSR mode, CEF allocates no `NSView`. Chromium paints into a host-provided pixel buffer and CEF calls back `CefRenderHandler::OnPaint(buffer, width, height)`. The host blits the buffer onto its own view using any macOS-native technique (CALayer, IOSurface, Metal). All input is translated by the host from `NSEvent` to `CefMouseEvent` / `CefKeyEvent` and pushed in via `CefBrowserHost::SendXxx`.

## Goals (MVP success criteria)

All of the following must work after the migration:

1. App opens → `https://www.apple.com` renders correctly into the window
2. Mouse click on a link navigates to the linked page
3. Click in a search box + keyboard input enters text that the page sees
4. Trackpad scroll wheel scrolls the page
5. Toolbar address bar accepting a new URL navigates to that URL
6. Back / Forward / Reload / Stop buttons control the browser as before
7. `Tests/NativeBrowserTests` still pass
8. `--with-cef` build still produces a working `.app` bundle

## Non-Goals (explicitly deferred)

The following are out of scope for this migration. Each can be a follow-up project:

- IME / Chinese input method support (`NSTextInputClient` plumbing)
- Clipboard integration (Cmd+C / Cmd+V interop with `NSPasteboard`)
- Drag and drop in or out of web content
- Right-click context menu (Chromium-style)
- Popup windows / `target="_blank"` / `window.open` — for MVP we block popups or open them in the same view
- Pinch / two-finger zoom and rotate gestures
- Touch Bar integration
- Spellcheck, PDF viewer, accelerated 2D canvas perf
- Cursor change forwarding (`OnCursorChange`) — keep system default cursor for MVP
- HiDPI Retina is *in scope* for correctness but no per-display dynamic switching

## Architecture

### Before (SetAsChild, broken on macOS)

```
NSWindow
└─ contentView (NSView)
   └─ rootView (NSView)
      └─ browserContainer (NSView)
         └─ CEFContainerView (our NSView subclass)
            └─ [CEF tries to inject its own NSView here]  ← fails silently
```

CEF wanted to insert a `RenderWidgetHostViewCocoa` (the NSView Chromium would
normally compose into). Chromium's macOS process model does not allow this
embedding pattern, so the renderer subprocess is never spawned.

### After (OSR)

```
NSWindow
└─ contentView (NSView)
   └─ rootView (NSView, layer-backed)
      └─ browserContainer (NSView, layer-backed)
         └─ OSRRenderingView (new Swift NSView, layer-backed)
            ↑                                  ↓
            │ pixel buffer (BGRA8)             │ translated NSEvent
            │                                  │
            └─ OSR pixel callback              └─ SendMouseClickEvent /
              (OnPaint → CGImage →                SendKeyEvent / etc.
               CALayer.contents)                  via CefBrowserHost

CEF / Chromium browser process
  └─ paints into host-provided buffer
  └─ spawns --type=renderer / --type=gpu-process as usual (no NSView involved)
```

CEF never touches AppKit. We feed it events and consume the pixels it paints.
Chromium spawns its own subprocesses through `ContentMainRunner` exactly as in
cefclient `--off-screen-rendering-enabled` mode, which is verified working on
macOS in CEF 148.

### Process layout (unchanged)

Still one main `NativeBrowser` process + Helper subprocesses (gpu, utility,
renderer, etc.) — but this time the renderer subprocess actually appears in
`ps`, because the in-process compositing constraint is removed.

## Component Changes

### `CefSettings` (in `CEFBridge.mm::+start`)

Add:

```cpp
settings.windowless_rendering_enabled = true;
```

Keep everything else from the recent commits (`no_sandbox=true`,
`external_message_pump=false`, `log_severity=WARNING`, locale, `cache_path`,
`log_file`). Drop the explicit `browser_subprocess_path` (already done in
`9843644`).

### `CefWindowInfo` (in `CEFBridge.mm::-createBrowserWithURL:`)

Replace:

```cpp
windowInfo.SetAsChild((__bridge CefWindowHandle)_view, rect);
windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
```

With:

```cpp
windowInfo.SetAsWindowless(/*parent=*/nullptr);
// runtime_style is implicitly Alloy in OSR.
```

### `NativeBrowserClient` (in `CEFBridge.mm`)

Add `CefRenderHandler` to the inheritance list and implement at least these
overrides:

| Method | Purpose | MVP behaviour |
|---|---|---|
| `GetViewRect(browser, rect)` | Tell CEF the viewport size | Return current view bounds in CEF coords (top-left, DIP) |
| `GetScreenInfo(browser, info)` | HiDPI + screen geometry | Fill from `_view.window.backingScaleFactor`; one-display assumption fine for MVP |
| `OnPaint(browser, type, dirtyRects, buffer, width, height)` | Pixel buffer ready | Forward to bridge → Swift → `OSRRenderingView.update(buffer:width:height:)` |
| `OnPopupShow` / `OnPopupSize` | DOM popups (e.g. `<select>` dropdowns) | MVP: no-op; deferred |
| `GetScreenPoint` | Convert view-local point to screen | Convert via `NSView.convert(_:to:nil)` + window frame |
| `OnAcceleratedPaint` | GPU-shared-texture path (mode C) | Not implemented; we use software OnPaint |

Also add `GetRenderHandler()` returning `this`.

Side effects in `CefClient`: keep `CefLifeSpanHandler`, `CefLoadHandler`,
`CefDisplayHandler`, `CefRequestHandler` exactly as in `9843644`.

### `CEFBrowserBridge` (in `CEFBridge.mm`)

Internal rewiring:

- `_view` is now an `OSRRenderingView *` (Swift NSView subclass exposed to
  Obj-C via the generated bridging header)
- The deferred-until-laid-out logic in `createBrowserIfReady` stays; OSR
  benefits from the same "wait for non-trivial bounds" behaviour
- New method: `-deliverPaintBuffer:width:height:` invoked from
  `CefRenderHandler::OnPaint`, forwards to the Swift view
- New method: `-resizeOSR` invoked when the view's frame changes; calls
  `_browser->GetHost()->WasResized()` so CEF re-paints at the new size
- Input forwarding entry points (called from Swift):
  - `-sendMouseClickAt:button:isDown:clickCount:modifiers:`
  - `-sendMouseMoveTo:modifiers:leaving:`
  - `-sendMouseWheelAt:deltaX:deltaY:`
  - `-sendKeyEvent:type:character:unmodifiedCharacter:nativeKeyCode:modifiers:`

### `OSRRenderingView` (new Swift class)

`Sources/NativeBrowser/Chromium/OSRRenderingView.swift`

- `final class OSRRenderingView: NSView`
- `wantsLayer = true`, `layer?.contentsGravity = .topLeft`
- Single public method called from bridge:
  ```swift
  func update(buffer: UnsafeRawPointer, width: Int, height: Int)
  ```
  Constructs a `CGImage` from a `CGDataProvider` over the buffer, sets
  `layer?.contents = cgImage`. Copies the buffer once into a private
  `Data` so the CEF-owned buffer doesn't outlive the callback.
- `override func acceptsFirstResponder` → `true`
- Event overrides forward into the bridge:
  - `mouseDown / mouseUp / mouseDragged / mouseMoved / rightMouseDown / ...`
  - `keyDown / keyUp / flagsChanged`
  - `scrollWheel`
  - `mouseEntered / mouseExited` via `NSTrackingArea`
- Override `setFrameSize(_:)` to notify the bridge of size changes (for
  `WasResized`)
- HiDPI: report `bounds.size * backingScaleFactor` to CEF as pixel size;
  `GetScreenInfo` returns `device_scale_factor = backingScaleFactor`

### `CEFInputTranslator` (new, in `CEFBridge.mm` namespace or separate)

Pure helper, no Swift exposure:

- `NSEvent.locationInWindow` → view-local point → CEF point (origin flip:
  CEF top-left, AppKit bottom-left)
- `NSEvent.modifierFlags` → CEF `EVENTFLAG_*` bitmask (Shift, Control,
  Option, Command, Caps Lock)
- `NSEvent.scrollingDeltaX/Y` → CEF wheel deltaX/deltaY (handle
  `hasPreciseScrollingDeltas` and momentum phase)
- `NSEvent.keyCode` → CEF `native_key_code` (passthrough), plus
  `cef_key_event_type_t` (RAW_KEYDOWN / KEYDOWN / KEYUP / CHAR)
- Cmd-modifier key events: forward but be aware Chromium has its own
  shortcut handling

### `BrowserHosting` / `ChromiumBrowserHost` (in Swift)

No interface changes. `ChromiumBrowserHost.view` returns the `OSRRenderingView`
instead of the `SetAsChild`-style container. `BrowserHosting.view: NSView`
contract is preserved; the rest of the Swift UI layer (`BrowserWindowController`,
toolbar, state) needs **zero changes**.

### `BrowserWindowController` (Swift)

No changes. Keep the layer-backed `contentView`/`rootView`/`browserContainer`
from `9843644` — they are still desirable for the layer-compositing path
the OSR view participates in.

## File-by-File Change List

**Modified**:

- `Sources/NativeBrowser/Chromium/CEFBridge.h` — new bridge methods for paint
  delivery and input forwarding; expose `OSRRenderingView` via bridging
- `Sources/NativeBrowser/Chromium/CEFBridge.mm` — settings change, windowInfo
  change, `CefRenderHandler` impl, input forwarding entry points
- `Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift` — instantiate
  `OSRRenderingView` instead of relying on the bridge to create the container

**New**:

- `Sources/NativeBrowser/Chromium/OSRRenderingView.swift` — the painted view
  + event forwarder
- `Tests/NativeBrowserTests/OSRRenderingViewTests.swift` — unit tests for
  buffer→CGImage path and event translation edge cases

**Removed / vestigial**:

- The `CEFContainerView` Obj-C class in `CEFBridge.mm` is no longer needed;
  delete it once `OSRRenderingView` is wired in.

## Testing Strategy

1. **Build smoke** — `./scripts/test.sh && ./scripts/build.sh --with-cef`
   must succeed. Existing tests (`URLNormalizerTests`, `BrowserStateTests`)
   stay green.
2. **Pixel-arrival smoke** — Add a new test target or just an instrumented
   run-mode that asserts `OnPaint` fires within 5 seconds of `CreateBrowser`.
3. **Process check** — `ps -ef | grep "NativeBrowser Helper"` must show at
   least one `--type=renderer` process within 3 seconds of app launch (the
   thing that was missing before). This is the load-bearing verification.
4. **Manual MVP checklist** — go through the 8 goal criteria interactively
5. **HiDPI** — verify on the native Retina display that text is sharp, not
   2× scaled blurry, by comparing screenshot of `apple.com` to Safari's
   render
6. **Resize** — drag window edges, content should re-layout (CEF
   `WasResized` plumbing)

## Risks

| Risk | Mitigation |
|---|---|
| Coordinate flip bugs (mouse clicks land in wrong place) | Write unit tests for `CEFInputTranslator` with hand-checked fixtures; cefclient has reference impl to copy |
| HiDPI math wrong → text blurry or input misaligned | Mirror cefclient's `GetScreenInfo` + `GetViewRect` exactly; have a side-by-side Safari sanity check |
| Buffer lifetime — CEF reuses the pointer in `OnPaint`; if we hold past return we get torn frames | Copy into a fresh `Data` inside the OnPaint callback before scheduling the Swift update |
| Keyboard event mapping is notoriously fragile (Chromium expects specific KEYDOWN/CHAR ordering) | Lift cefclient's `osr_window_mac.mm` implementation; it's BSD-licensed and battle-tested |
| 60Hz repaint with copy = ~120MB/s memcpy at 1080p | Acceptable for MVP; upgrade path is IOSurface or `OnAcceleratedPaint` in v2 |
| `NSView.makeBackingLayer` setup on retina screens needs `layer.contentsScale` set | Set explicitly when bounds or `backingScaleFactor` changes |
| Cmd+W / Cmd+Q / system shortcuts may be eaten by Chromium if forwarded | Keep an allow-list of shortcuts the Swift layer handles before forwarding |

## Open Questions / Decisions Deferred

- **IOSurface upgrade**: Once MVP renders, profile. If we ever need 60fps
  smooth video / canvas, we switch from `CGImage`-on-`CALayer.contents` to
  `IOSurfaceRef`-backed `CAMetalLayer` or `CALayer.contents = IOSurface`.
  Spec'd in a future v2 doc.
- **`OnAcceleratedPaint`**: CEF 148 has a "shared texture" mode where
  Chromium gives us an `IOSurface` handle directly. Saves the CPU copy
  entirely. Not in MVP scope but the natural progression.
- **Multi-browser / multi-window**: Bridge currently assumes one browser
  per bridge. OSR makes multi-browser easier (each is just another view).
  Out of scope for this migration; trivial to extend later.
- **IME**: When we add it, `OSRRenderingView` adopts `NSTextInputClient`
  and we add IME state forwarding via `CefBrowserHost::ImeSetComposition`
  etc. ~2–3 days; do as a follow-up project.

## Estimated Effort

| Phase | Days |
|---|---|
| OSR settings + render handler skeleton, pixels visible (even if buggy) | 2 |
| Resize + HiDPI correctness | 1 |
| Mouse input (click, move, wheel, drag) | 2 |
| Keyboard input (basic ASCII, modifiers, arrow keys) | 2 |
| Polish + tests + cleanup of `CEFContainerView` vestige | 2 |
| Buffer | 1 |
| **Total** | **10 working days** |

## Out-of-Scope: Things This Doc Does Not Decide

- Long-term tab UI design
- AI integration architecture (still per
  `2026-05-25-swift-cef-browser-design.md`; OSR doesn't affect it)
- Profile / cookie storage (Chromium defaults are fine for now)
- Settings / preferences surfaces
