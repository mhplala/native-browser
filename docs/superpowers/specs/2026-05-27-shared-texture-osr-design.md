# Shared-Texture OSR Design

**Date:** 2026-05-27
**Status:** Spec — ready for implementation plan

## Goal

Replace the current CPU-pixel-pump OSR path with a zero-copy IOSurface
path so Chromium's compositor runs on the GPU and CoreAnimation presents
at the panel's actual refresh rate. Concretely: hit silky 120Hz scrolling
on ProMotion, and recover Chromium 148's compositor-driven caret blink
that the software compositor never animates.

## Motivation — measured facts

The motivation isn't just "120Hz would be nice." It's that **three
visible bugs share one root cause**, and shared-texture fixes all three
in one move:

| Symptom | Measured | Root cause |
|---|---|---|
| Scroll feels 60fps, not 120fps | Trackpad delivers ~120-140 scrollWheel/sec; OSR repaint is the cap | Software compositor + per-frame `NSData` → `CGImage` allocation can't sustain 120fps at 1180×760 @2x (~18MB/frame) |
| `<input>` caret never blinks | DOM focus works (typing functional), caret simply never drawn | Chromium 148 moved caret animation onto the compositor; `--disable-gpu-compositing` never ticks it |
| CPU pegged during scroll | ~80-100% CPU on heavy pages | All compositing in software |

Today's CEF bridge passes `--disable-gpu --disable-gpu-compositing` as a
workaround for "no compositor target" — a misdiagnosis dating from
before we understood `shared_texture_enabled` provides exactly that
target.

## Non-goals (explicit)

- **Safari-style scroll-through under translucent toolbar.** Requires
  Chromium's `BrowserControlsParams` (mobile address-bar machinery)
  which CEF doesn't expose. Documented in
  `2026-04-XX-toolbar-scroll-through-deferred.md` (when written).
- **External-begin-frame pacing.** CEF's
  `external_begin_frame_enabled` + `SendExternalBeginFrame()` tied to a
  `CADisplayLink` would give tighter alignment with display vsync. We
  start with the internal timer (`windowless_frame_rate = 120`) and add
  external begin frame only if visible judder remains.
- **HDR / wide-color rendering.** `CALayer.contents = ioSurface`
  preserves whatever color space CEF wrote. HDR support would need a
  `CAMetalLayer` path with explicit colorspace handling.
- **PET_POPUP rendering.** DOM `<select>` dropdowns currently no-op
  (`OnPopupShow` / `OnPopupSize`). Out of scope here; will need their
  own surface eventually.

## Architecture

### Pixel path

```
CEF GPU process renders frame
   → writes pixels into an IOSurface from a recycling pool
   → OnAcceleratedPaint(info) on CEF UI thread (= our main thread)
   → IOSurfaceIncrementUseCount + CFRetain (in OnAcceleratedPaint)
   → dispatch to main thread (already main, but go through bridge)
   → osrView.layer.contents = (id)ioSurface  (zero-copy handoff to CA)
   → previous surface's use count + retain dropped
   → CoreAnimation presents at display rate (ProMotion 120Hz auto)
```

### IOSurface lifecycle (the only really delicate part)

CEF documents the pool contract clearly:

> The underlying implementation uses a pool to deliver frames. As a
> result, the handle may differ every frame depending on how many frames
> are in-progress. The handle's resource cannot be cached and cannot be
> accessed outside of this callback. It should be reopened each time
> this callback is executed and the contents should be copied to a
> texture owned by the client application. The contents of |info| will
> be released back to the pool after this callback returns.

We don't copy — we hold a use-count + retain, hand off to CoreAnimation,
and let CA release on next swap. Mechanics:

1. **In `OnAcceleratedPaint` (CEF UI thread = main)**:
   ```cpp
   IOSurfaceRef surface = (IOSurfaceRef)info.shared_texture_io_surface;
   if (!surface) return;
   IOSurfaceIncrementUseCount(surface);  // kernel: don't recycle me
   CFRetain(surface);                    // ARC: keep alive across IPC
   // dispatch to bridge delegate (also main thread)
   ```

2. **On the view (main thread)**:
   ```swift
   let previous = layer?.contents as CFTypeRef?
   layer?.contents = surface              // CA retains
   if let prev = previous,
      CFGetTypeID(prev) == IOSurfaceGetTypeID() {
       let prevSurface = prev as! IOSurfaceRef
       IOSurfaceDecrementUseCount(prevSurface)
       // CFRelease implicit when local drops
   }
   ```

3. **Why this is safe**: CEF's pool inspects `IOSurfaceGetUseCount` to
   decide reuse. While CA holds the surface for the present cycle, the
   use count is > 0 → CEF picks a different pool slot for the next frame
   → no write-during-display tearing.

### Why drop `--disable-gpu*`?

The two switches `--disable-gpu` and `--disable-gpu-compositing` were
added in an earlier session with the comment "without them the renderer
subprocess never spawns because there is no compositor target to bind
to." That was true *at that time* because we had
`windowless_rendering_enabled = true` but `shared_texture_enabled =
false` — Chromium's GPU compositor needs somewhere to write frames, and
without shared texture mode it had no target.

`shared_texture_enabled = true` *is* the target. The pool of IOSurfaces
is what the compositor writes into. Remove both switches; renderer
subprocess will spawn happily, GPU compositing kicks in, all three
symptom bugs above resolve.

### Fallback path retained

`OnPaint` (CPU buffer) implementation stays. CEF guarantees only one of
`OnPaint` / `OnAcceleratedPaint` is invoked, selected by
`shared_texture_enabled`. Build flag `NB_USE_SHARED_TEXTURE` (default ON
for `--with-cef` builds) selects the mode at runtime via the
`CefWindowInfo` flag, with a CLI override for diagnostic builds:

```cpp
windowInfo.shared_texture_enabled =
    [[NSUserDefaults standardUserDefaults] boolForKey:@"NBForceSoftwareOSR"]
        ? false
        : true;
```

CI / VM environments with no GPU can pass
`-NBForceSoftwareOSR YES` and exercise the OnPaint path; production
launches use shared-texture.

## File-level changes

### `Sources/NativeBrowser/Chromium/CEFBridge.mm`

`OnBeforeCommandLineProcessing` (~line 139):

```cpp
// REMOVE these two — shared_texture mode IS the compositor target.
// The 2026-03 commit that added them misdiagnosed a missing target as
// a missing GPU.
// command_line->AppendSwitch("disable-gpu");
// command_line->AppendSwitch("disable-gpu-compositing");
```

`createBrowser` (~line 389):

```cpp
windowInfo.SetAsWindowless((__bridge CefWindowHandle)_view);
windowInfo.shared_texture_enabled =
    ![[NSUserDefaults standardUserDefaults] boolForKey:@"NBForceSoftwareOSR"];
// external_begin_frame_enabled stays false (non-goal)

CefBrowserSettings browserSettings;
browserSettings.windowless_frame_rate = 120;  // already present, now actually honored
```

### `Sources/NativeBrowser/Chromium/CEFBridge.h`

Add to `CEFBrowserBridgeDelegate`:

```objc
/// Delivered from CefRenderHandler::OnAcceleratedPaint on the main
/// thread. The surface arrives with +1 CFRetain and one
/// IOSurfaceIncrementUseCount; the delegate (view) takes ownership and
/// must balance both when swapping to the next surface or at teardown.
- (void)browserBridgeDidAcceleratedPaint:(IOSurfaceRef)surface;
```

### `Sources/NativeBrowser/Chromium/NativeBrowserClient.h`

Add override:

```cpp
void OnAcceleratedPaint(CefRefPtr<CefBrowser> browser,
                        PaintElementType type,
                        const RectList& dirtyRects,
                        const CefAcceleratedPaintInfo& info) override;
```

### `Sources/NativeBrowser/Chromium/NativeBrowserClient.mm`

```cpp
void NativeBrowserClient::OnAcceleratedPaint(
    CefRefPtr<CefBrowser> browser,
    PaintElementType type,
    const RectList& /*dirtyRects*/,
    const CefAcceleratedPaintInfo& info) {
    if (type != PET_VIEW) return;  // PET_POPUP deferred (non-goal)

    IOSurfaceRef surface = (IOSurfaceRef)info.shared_texture_io_surface;
    if (!surface) return;

    // See spec § IOSurface lifecycle. CEF's pool will skip recycling a
    // surface whose use count is > 0.
    IOSurfaceIncrementUseCount(surface);
    CFRetain(surface);

    DispatchToBridge(^(CEFBrowserBridge *bridge) {
        // bridge → view takes ownership of the retain + use-count
        [bridge.delegate browserBridgeDidAcceleratedPaint:surface];
    });
}
```

`OnPaint` body unchanged — only invoked when shared_texture_enabled is
false (CEF contract).

### `Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift`

Add delegate method forwarding to view:

```swift
nonisolated func browserBridgeDidAcceleratedPaint(_ surface: IOSurfaceRef) {
    Task { @MainActor [weak self] in
        guard let osrView = self?.view as? OSRRenderingView else {
            // No view to receive — balance the inbound retain + usecount.
            IOSurfaceDecrementUseCount(surface)
            // CFRelease implicit via __bridge_transfer in Swift's bridging,
            // but to be explicit on a dropped surface, treat it as unbalanced
            // and let it leak ONE retain — preferable to crashing on under-release.
            return
        }
        osrView.applyAcceleratedSurface(surface)
    }
}
```

### `Sources/NativeBrowser/Chromium/OSRRenderingView.swift`

New method (called from main thread):

```swift
@objc func applyAcceleratedSurface(_ surface: IOSurfaceRef) {
    // The inbound surface arrives with +1 CFRetain and one
    // IOSurfaceIncrementUseCount. We hand both off to layer.contents:
    //   - CA retains the IOSurface for the present cycle
    //   - We balance the prior frame's retain + use count
    let previous = layer?.contents
    layer?.contents = surface

    if let prev = previous as CFTypeRef?,
       CFGetTypeID(prev) == IOSurfaceGetTypeID() {
        let prevSurface = unsafeBitCast(prev, to: IOSurfaceRef.self)
        IOSurfaceDecrementUseCount(prevSurface)
        // CFRelease happens implicitly when CA dropped its prior reference
        // (assignment above replaced it). Our +1 retain from OnAcceleratedPaint
        // is now CA's reference.
    }
}
```

Also: at view deinit, if `layer?.contents` is an IOSurface, decrement
its use count before letting CA release.

### `Sources/NativeBrowser/Chromium/OSRRenderingViewProtocol.h`

Add:

```objc
- (void)applyAcceleratedSurface:(IOSurfaceRef)surface;
```

### `Tests/NativeBrowserTests/CEFBrowserBridgeStub.m`

Stub the new delegate method as no-op. Add an IOSurface lifecycle unit
test target (see Smoke tests below) if feasible, but main coverage is
manual.

## Smoke tests

These are manual / instrumented since OSR rendering can't be
unit-tested at this level. List goes in the merge commit.

1. **Cold launch + newtab page.** Window opens with newtab visible. No
   blank flash > 100ms.
2. **Navigate to apple.com.** Page renders. Cursor blinks in any
   focused input.
3. **Scroll silkiness.** Open a long page (Wikipedia article).
   Continuous trackpad scroll for 5 seconds. Should subjectively feel
   like Safari — no perceived 60Hz "stepping." Visual confirmation
   alongside Safari side-by-side.
4. **Caret blink.** Focus a search input. Caret blinks at OS-configured
   rate (~1 Hz, half second on / half off).
5. **CPU usage.** Activity Monitor — scrolling a heavy page should
   show *renderer* subprocess (Chromium Helper) at moderate CPU; the
   main NativeBrowser process should be near-idle (no per-frame
   CGImage allocation).
6. **Resize.** Drag window edge to resize. OSR should track without
   stretching artifacts. (CEF emits `OnAcceleratedPaint` at new size on
   `WasResized`.)
7. **Backing scale change.** Drag window between Retina + external
   1x monitor. Resolution should snap correctly.
8. **CI / no-GPU fallback.** Launch with
   `defaults write dev.steve.nativebrowser NBForceSoftwareOSR YES`.
   Verify OnPaint path still works (slower, but functional).
9. **Memory under sustained scroll.** Activity Monitor — memory should
   not grow unbounded. If it does, we have an IOSurface leak.
10. **Tab key / address bar focus transitions.** Verify focus-fix from
    `ba2215c` still works (caret blinks in `<input>` after Cmd+L
    bounce-back).

## Risks and uncertainties

- **IOSurface bridging in Swift.** `layer.contents` accepts `Any?` and
  toll-free-bridges CF types. Empirically Chrome's macOS browser uses
  exactly this pattern (`CALayer.contents = ioSurface`), but if Swift
  ARC handling of the cast turns out to mis-balance retains, fallback
  is to wrap the surface in a tiny Obj-C+ helper that explicitly does
  `CFBridgingRelease` / `__bridge_retained`. Smoke test #9 catches it.
- **Pool exhaustion.** If we somehow hold too many surfaces (held by
  CA + held by a slow swap), CEF's pool could starve. Pool size is
  managed inside CEF; we have no API to enlarge it. Smoke test #3 will
  show if this manifests as stutter.
- **Mock-keychain interaction.** Removing `--disable-gpu` might re-
  trigger keychain prompts if GPU process is sandboxed differently.
  Smoke test #1 verifies clean cold launch.
- **OnAccessibility / OnIme handlers** were not added before; not
  required for this work, but we should verify they don't fire
  unexpectedly with GPU compositor on. Smoke test #2 covers basic
  text-input flow.

## Out-of-scope follow-ups (post-merge)

- External begin frame for pacing (`CADisplayLink` + `SendExternalBeginFrame()`)
- PET_POPUP rendering (DOM `<select>`, IME composition popup)
- Browser-controls scroll-through (separate spec)
- 120Hz trackpad raw-event hook for *future* spec only if needed —
  current measurement (120-140Hz at NSEvent layer) says we don't need
  this.

---

*Spec self-review*: All file changes have exact paths and code shapes.
No placeholders. IOSurface lifecycle handling explicit. Smoke tests
cover all three motivating symptoms. Fallback path retained for CI.
