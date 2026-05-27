# Shared-Texture OSR Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the CPU-pixel-pump OSR path (`OnPaint → NSData → CGImage → CALayer.contents`) with a zero-copy IOSurface path (`OnAcceleratedPaint → CALayer.contents = ioSurface`) so Chromium's GPU compositor runs and CoreAnimation presents at the panel refresh rate (ProMotion 120Hz). Same change recovers Chromium 148's compositor-driven caret blink and drops main-process CPU during scroll.

**Architecture:** Add the parallel `OnAcceleratedPaint` plumbing in declarations-first order (so the codebase compiles after each task without activating GPU mode). Then in the final activation task, flip `shared_texture_enabled = true` and remove the `--disable-gpu` / `--disable-gpu-compositing` workarounds. CEF guarantees exactly one of `OnPaint` / `OnAcceleratedPaint` is invoked per frame — software fallback stays intact for `NBForceSoftwareOSR YES` defaults override.

**Tech Stack:** CEF 148 (Chromium 148, OSR mode), Obj-C++ bridge, Swift `OSRRenderingView`, CoreAnimation IOSurface bridging.

**Reference docs:**
- Spec: `docs/superpowers/specs/2026-05-27-shared-texture-osr-design.md`
- CEF header: `Vendor/CEF/cef_binary_148.0.9+g0d9d52a+chromium-148.0.7778.180_macosarm64/include/cef_render_handler.h:170` (OnAcceleratedPaint contract)
- CEF cefclient mac reference: `Vendor/CEF/.../tests/cefclient/browser/browser_window_osr_mac.mm:1790` (IOSurface unwrap example, though cefclient uses GL)

**Build / test loop:** Each task includes:
```
./scripts/build.sh --with-cef  → expect /Users/steve/Dev/浏览器/Build/NativeBrowser.app
./scripts/test.sh              → expect 6 test suites passed
```
plus a manual smoke step where the activation actually changes runtime behavior.

---

## Task 1: Add protocol + delegate declarations (no behavior change)

**Goal:** Wire up the type signatures end-to-end so the codebase has consistent declarations. Compiles and runs identically — `OnAcceleratedPaint` is never invoked because `shared_texture_enabled` is still false.

**Files:**
- Modify: `Sources/NativeBrowser/Chromium/OSRRenderingViewProtocol.h`
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.h`
- Modify: `Tests/NativeBrowserTests/CEFBrowserBridgeStub.m`

- [ ] **Step 1: Declare `applyAcceleratedSurface:` on the OSR view protocol**

Edit `Sources/NativeBrowser/Chromium/OSRRenderingViewProtocol.h`. Add (above the existing `updatePaint:width:height:` line if it exists, or in the same block):

```objc
- (void)applyAcceleratedSurface:(IOSurfaceRef)surface;
```

Also add the necessary import at the top of the file if not already present:

```objc
#import <IOSurface/IOSurfaceRef.h>
```

- [ ] **Step 2: Declare `browserBridgeDidAcceleratedPaint:` on the delegate**

Edit `Sources/NativeBrowser/Chromium/CEFBridge.h`. Add to the `@protocol CEFBrowserBridgeDelegate` block (next to the other `browserBridgeDid…` methods around line 18-25):

```objc
/// Delivered from CefRenderHandler::OnAcceleratedPaint on the main
/// thread. The surface arrives with +1 CFRetain and one
/// IOSurfaceIncrementUseCount; the delegate (view) takes ownership and
/// must balance both when swapping to the next surface or at teardown.
- (void)browserBridgeDidAcceleratedPaint:(IOSurfaceRef)surface;
```

Add this near the top of the file (after `#import <Cocoa/Cocoa.h>` or wherever Foundation/AppKit is imported):

```objc
#import <IOSurface/IOSurfaceRef.h>
```

- [ ] **Step 3: Add no-op implementation to test stub**

Edit `Tests/NativeBrowserTests/CEFBrowserBridgeStub.m`. Find the existing stub's class and add (next to the other no-op delegate stubs):

```objc
// (No-op — tests don't exercise the OSR pipeline.)
```

Wait — the stub is for the bridge, not the delegate. The delegate is `ChromiumBrowserHost` which is the production class. The stub only needs the bridge methods. So the change is: nothing to add here yet, the protocol declaration alone is enough for compile-time. Skip this sub-step *unless* the test target fails to link.

- [ ] **Step 4: Build to verify declarations compile**

```bash
./scripts/build.sh --with-cef
```
Expected: build succeeds, ends with `/Users/steve/Dev/浏览器/Build/NativeBrowser.app`. No new warnings related to the additions.

- [ ] **Step 5: Run tests to verify nothing regressed**

```bash
./scripts/test.sh
```
Expected: 6 suites all pass (`URLNormalizerTests`, `BrowserStateTests`, `OSRInputTranslationTests`, `HistoryStoreTests`, `DDGSourceTests`, `SuggestionsServiceTests`).

- [ ] **Step 6: Commit**

```bash
git add Sources/NativeBrowser/Chromium/OSRRenderingViewProtocol.h \
        Sources/NativeBrowser/Chromium/CEFBridge.h
git commit -m "Declare shared-texture OSR delegate + view methods

Add OSR view protocol method applyAcceleratedSurface: and bridge
delegate method browserBridgeDidAcceleratedPaint: for the upcoming
shared-texture OSR path. No callers yet — declarations only.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 2: Implement `OSRRenderingView.applyAcceleratedSurface` (still unreachable)

**Goal:** The view knows how to receive an IOSurface and hand it off to CoreAnimation with proper retain + use-count balance, including deinit cleanup. Still unreachable at runtime because no caller wires it yet.

**Files:**
- Modify: `Sources/NativeBrowser/Chromium/OSRRenderingView.swift`

- [ ] **Step 1: Add the `applyAcceleratedSurface` method**

Edit `Sources/NativeBrowser/Chromium/OSRRenderingView.swift`. Locate the existing `updatePaint(_:width:height:)` method (around line 55). Add this method right after it:

```swift
/// Receives an IOSurfaceRef from CefRenderHandler::OnAcceleratedPaint,
/// already balanced with +1 CFRetain and one IOSurfaceIncrementUseCount.
/// We hand both off to CoreAnimation by assigning to `layer.contents`:
/// CA retains the surface for its present cycle, and Chromium's pool
/// will not recycle a surface whose use count is > 0 — meaning the
/// present completes before CEF could write into the same slot.
@objc
func applyAcceleratedSurface(_ surface: IOSurfaceRef) {
    let previous = layer?.contents
    layer?.contents = surface

    if let prev = previous as CFTypeRef?,
       CFGetTypeID(prev) == IOSurfaceGetTypeID() {
        let prevSurface = unsafeBitCast(prev, to: IOSurfaceRef.self)
        IOSurfaceDecrementUseCount(prevSurface)
        // CA dropped its retain on `prev` when we overwrote
        // layer.contents above. Our +1 from OnAcceleratedPaint is now
        // CA's reference to `surface`. Use-count was incremented in
        // OnAcceleratedPaint; we decrement here so CEF's pool can
        // reclaim the slot now that this surface is no longer in flight.
    }
}
```

- [ ] **Step 2: Add deinit cleanup**

In the same file, find the class body (search for `final class OSRRenderingView`). If a `deinit` already exists, append to its body; otherwise add a new one right after the `init?(coder:)` line:

```swift
deinit {
    // If we still hold an IOSurface as contents at teardown, release
    // its use-count so CEF's pool can reclaim it. CA will release the
    // retain itself when the layer deallocates.
    if let prev = layer?.contents as CFTypeRef?,
       CFGetTypeID(prev) == IOSurfaceGetTypeID() {
        let prevSurface = unsafeBitCast(prev, to: IOSurfaceRef.self)
        IOSurfaceDecrementUseCount(prevSurface)
    }
}
```

Note: Swift requires `@MainActor` deinit awareness on Swift 6 / Tahoe. If the compiler complains, prepend `MainActor.assumeIsolated { ... }` around the body — but try without first, the `@MainActor` class annotation should propagate.

- [ ] **Step 3: Build**

```bash
./scripts/build.sh --with-cef
```
Expected: build succeeds. Possible warning about deinit + MainActor — if so, wrap the deinit body in `MainActor.assumeIsolated { … }` and rebuild.

- [ ] **Step 4: Run tests**

```bash
./scripts/test.sh
```
Expected: 6 suites pass. The view's accelerated path isn't exercised by tests but `OSRInputTranslationTests` instantiates an OSRRenderingView — must still construct cleanly.

- [ ] **Step 5: Commit**

```bash
git add Sources/NativeBrowser/Chromium/OSRRenderingView.swift
git commit -m "OSRRenderingView: accept IOSurface contents with use-count balance

Adds applyAcceleratedSurface: which assigns the inbound IOSurface to
layer.contents and balances the prior frame's IOSurfaceIncrementUseCount
on swap. Deinit drops the trailing use-count so CEF's pool can reclaim
the slot at teardown.

Caller wiring lands in the next task; this just builds the view-side
machinery in isolation.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 3: Implement `NativeBrowserClient::OnAcceleratedPaint`

**Goal:** CEF calls land in our client, get retained + use-count-incremented, and dispatch to the bridge delegate. Still inactive because `shared_texture_enabled` is false — CEF won't invoke this path.

**Files:**
- Modify: `Sources/NativeBrowser/Chromium/NativeBrowserClient.h`
- Modify: `Sources/NativeBrowser/Chromium/NativeBrowserClient.mm`

- [ ] **Step 1: Declare the override**

Edit `Sources/NativeBrowser/Chromium/NativeBrowserClient.h`. Find the existing `CefRenderHandler — OSR pipeline.` block (around line 34-50, near `OnPaint` declaration). Add right after the `OnPaint` declaration:

```cpp
void OnAcceleratedPaint(CefRefPtr<CefBrowser> browser,
                        PaintElementType type,
                        const RectList& dirtyRects,
                        const CefAcceleratedPaintInfo& info) override;
```

- [ ] **Step 2: Implement the override**

Edit `Sources/NativeBrowser/Chromium/NativeBrowserClient.mm`. At the top of the file, add the IOSurface header if not present:

```objc
#import <IOSurface/IOSurfaceRef.h>
```

Then locate the existing `OnPaint` implementation (around line 119). Add right after it:

```cpp
void NativeBrowserClient::OnAcceleratedPaint(
    CefRefPtr<CefBrowser> browser,
    PaintElementType type,
    const RectList& /*dirtyRects*/,
    const CefAcceleratedPaintInfo& info) {
    if (type != PET_VIEW) {
        // PET_POPUP rendering (DOM <select> dropdowns, IME composition)
        // is deferred — see spec § non-goals.
        return;
    }

    IOSurfaceRef surface = (IOSurfaceRef)info.shared_texture_io_surface;
    if (!surface) {
        return;
    }

    // CEF's pool inspects IOSurfaceGetUseCount to decide reuse; bumping
    // it here ensures the slot is not overwritten while we're handing the
    // surface to CoreAnimation. CFRetain pairs with the release that
    // happens implicitly when the view's layer.contents drops the prior
    // reference.
    IOSurfaceIncrementUseCount(surface);
    CFRetain(surface);

    DispatchToBridge(^(CEFBrowserBridge *bridge) {
        // Ownership of the +1 retain and use-count transfers to the
        // delegate (view). See spec § IOSurface lifecycle.
        [bridge.delegate browserBridgeDidAcceleratedPaint:surface];
    });
}
```

- [ ] **Step 3: Build**

```bash
./scripts/build.sh --with-cef
```
Expected: build succeeds.

- [ ] **Step 4: Run tests**

```bash
./scripts/test.sh
```
Expected: 6 suites pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/NativeBrowser/Chromium/NativeBrowserClient.h \
        Sources/NativeBrowser/Chromium/NativeBrowserClient.mm
git commit -m "NativeBrowserClient: implement OnAcceleratedPaint

Forwards the inbound IOSurface to the bridge delegate with +1 CFRetain
and one IOSurfaceIncrementUseCount, transferring ownership. CEF's pool
will not recycle a slot while use-count > 0, so the present cycle
completes before the surface can be overwritten.

Not yet activated — shared_texture_enabled remains false until Task 5.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 4: Wire `ChromiumBrowserHost` delegate to view

**Goal:** Bridge delegate method actually exists on the production delegate, routes to the OSR view, and balances the ref if the view is somehow torn down between dispatch and execution (e.g., during teardown race).

**Files:**
- Modify: `Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift`

- [ ] **Step 1: Implement the delegate method**

Edit `Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift`. Locate the existing `nonisolated func browserBridge…` block (around line 84-144, near `browserBridgeDidCreateBrowser`). Add after `browserBridgeDidFail` (around line 144):

```swift
nonisolated func browserBridgeDidAcceleratedPaint(_ surface: IOSurfaceRef) {
    // surface arrives with +1 CFRetain and one IOSurfaceIncrementUseCount;
    // OSRRenderingView.applyAcceleratedSurface takes ownership of both
    // (CA retains for present cycle; use-count released on next swap).
    Task { @MainActor [weak self] in
        guard let osrView = self?.view as? OSRRenderingView else {
            // Race: view dropped between dispatch and execution. Balance
            // the use-count so CEF's pool can reclaim the slot. The
            // CFRetain leaks one reference rather than crashing on
            // under-release — preferable for a teardown-window event.
            IOSurfaceDecrementUseCount(surface)
            return
        }
        osrView.applyAcceleratedSurface(surface)
    }
}
```

Add the IOSurface import at the top of the file (after `import AppKit`):

```swift
import IOSurface
```

- [ ] **Step 2: Build**

```bash
./scripts/build.sh --with-cef
```
Expected: build succeeds.

- [ ] **Step 3: Run tests**

```bash
./scripts/test.sh
```
Expected: 6 suites pass.

- [ ] **Step 4: Commit**

```bash
git add Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift
git commit -m "ChromiumBrowserHost: route OnAcceleratedPaint to OSRRenderingView

Delegate forwards inbound IOSurface to the OSR view on the main actor.
On teardown race where the view has been deallocated, balance the
use-count so CEF's pool can reclaim the slot; the +1 CFRetain leaks
one reference rather than risk an under-release crash.

Path is wired but still inactive — Task 5 flips shared_texture_enabled.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 5: Activate shared-texture mode (the switch)

**Goal:** Flip `windowInfo.shared_texture_enabled = true` and drop the two `--disable-gpu*` switches. This is the change that makes all the prior wiring actually fire.

**Files:**
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.mm`

- [ ] **Step 1: Remove `--disable-gpu` and `--disable-gpu-compositing`**

Edit `Sources/NativeBrowser/Chromium/CEFBridge.mm`. Locate `OnBeforeCommandLineProcessing` (around line 125). Find the block that adds the GPU switches (around line 139-146) and replace it. The current block looks like:

```cpp
if (process_type.empty()) {
    if (!command_line->HasSwitch("disable-gpu")) {
        command_line->AppendSwitch("disable-gpu");
    }
    if (!command_line->HasSwitch("disable-gpu-compositing")) {
        command_line->AppendSwitch("disable-gpu-compositing");
    }
}
```

Replace with:

```cpp
// Note: --disable-gpu / --disable-gpu-compositing were previously
// appended here under the misdiagnosis that the renderer subprocess
// wouldn't spawn without them. The real issue was a missing compositor
// target; shared_texture_enabled (set per-browser in -createBrowser)
// provides exactly that target. Removing the switches lets the GPU
// compositor run, which (a) unlocks 120Hz scrolling and (b) restores
// Chromium 148's compositor-driven caret blink. See
// docs/superpowers/specs/2026-05-27-shared-texture-osr-design.md.
```

(Yes — the whole `if (process_type.empty()) { … gpu switches … }` block becomes just the comment. Keep the surrounding `lang` switch logic and the `use-mock-keychain` block intact.)

- [ ] **Step 2: Enable `shared_texture_enabled` per-browser**

In the same file, locate `createBrowser` (around line 380). Find the line:

```cpp
windowInfo.SetAsWindowless((__bridge CefWindowHandle)_view);
```

Add right after it:

```cpp
// Shared-texture mode: CEF's GPU compositor writes pixels into an
// IOSurface pool; we receive a handle in OnAcceleratedPaint and pass
// it directly to CALayer.contents (zero-copy). Override to software
// fallback via `defaults write dev.steve.nativebrowser
// NBForceSoftwareOSR -bool YES` for CI / no-GPU environments.
windowInfo.shared_texture_enabled =
    ![[NSUserDefaults standardUserDefaults] boolForKey:@"NBForceSoftwareOSR"];
```

(The existing `browserSettings.windowless_frame_rate = 120` line below this stays unchanged — it was already there, just never honored under the software compositor.)

- [ ] **Step 3: Build**

```bash
./scripts/build.sh --with-cef
```
Expected: build succeeds. There may be a deprecation warning about `disable-gpu` removal — there shouldn't be, since we're removing a use, not adding one.

- [ ] **Step 4: Run tests**

```bash
./scripts/test.sh
```
Expected: 6 suites pass. None of these tests exercise GPU.

- [ ] **Step 5: Smoke — cold launch + render confirmation**

```bash
pkill -f NativeBrowser.app; sleep 1
open /Users/steve/Dev/浏览器/Build/NativeBrowser.app
```

Expected at first launch:
- Window opens within ~1 second
- newtab page renders (white background, "Native Browser" text)
- No console spam, no crash

If app crashes or window stays black:
- Check `Console.app` for `NativeBrowser` errors
- Suspect (a) IOSurface lifecycle imbalance, (b) renderer subprocess fail to spawn, or (c) shared_texture_enabled API misuse
- Fallback: launch with `defaults write dev.steve.nativebrowser NBForceSoftwareOSR -bool YES; open …` to verify OnPaint path still functions, then bisect

- [ ] **Step 6: Smoke — caret blink**

While the app is open, paste `https://duckduckgo.com` into the address bar (Cmd+L) and press Enter. Once the page loads:
- Click the search input field
- Watch the caret: should blink at ~1Hz (half second on, half off)

This was missing entirely with software compositing; should be back now.

If caret still does not blink:
- Verify the focus fix from commit `ba2215c` is in main (`git log --oneline | head` — should see "Sync OSR focus with first responder...")
- Try Cmd+L then click back: focus plumbing should re-fire
- If still not, IOSurface present pipe is likely not actually running compositor animations — file a follow-up, do not block on this

- [ ] **Step 7: Smoke — scroll smoothness**

Navigate to a long page (e.g. `https://en.wikipedia.org/wiki/Apple_Inc.`). Scroll continuously with the trackpad for 5+ seconds.

Expected: visibly smoother than before. Side-by-side with Safari on the same page should look essentially identical.

If still 60fps-y:
- Check Activity Monitor — main NativeBrowser process should be near-idle during scroll. If it's burning CPU, the OnAcceleratedPaint path may not be firing (back-falled to OnPaint somehow).
- Add a temp NSLog at the top of `OnAcceleratedPaint` to confirm it's invoked.

- [ ] **Step 8: Commit**

```bash
git add Sources/NativeBrowser/Chromium/CEFBridge.mm
git commit -m "Enable shared-texture OSR, drop --disable-gpu workarounds

Activates the OnAcceleratedPaint path wired up in tasks 1-4:
  * Remove --disable-gpu and --disable-gpu-compositing command-line
    switches (they were under a misdiagnosis from before we understood
    shared_texture_enabled is the compositor target).
  * windowInfo.shared_texture_enabled = true (per-browser, with
    NBForceSoftwareOSR defaults override for CI).

Three symptoms expected to resolve together (one shared root cause):
  * Scroll perceived 60fps → silky 120Hz
  * <input> caret does not blink → blinks at OS-configured rate
  * Main process CPU pegged during scroll → near-idle (renderer-side
    only, on GPU)

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 6: 10-point smoke acceptance + README notes

**Goal:** Run the full smoke suite from the spec, document outcomes, surface anything that didn't quite work for a follow-up. Add a brief README pointer so future contributors find the spec.

**Files:**
- Modify: `README.md`

- [ ] **Step 1: Run smoke test 1 — Cold launch**

```bash
pkill -f NativeBrowser.app; sleep 1
open /Users/steve/Dev/浏览器/Build/NativeBrowser.app
```
Time from `open` to window-with-newtab-rendered: should be < 1.5s on this hardware. Record actual time in notes.

- [ ] **Step 2: Run smoke test 2 — apple.com renders with caret blink**

In the app: Cmd+L, type `apple.com`, Enter. Wait for full load. Click on any text-input-style element (e.g. search button if present, or open a URL that has a search field like `duckduckgo.com`). Verify caret blinks.

- [ ] **Step 3: Run smoke test 3 — Scroll silkiness**

Load `https://en.wikipedia.org/wiki/Apple_Inc.`, scroll continuously 5 sec. Subjective comparison to Safari side-by-side.

- [ ] **Step 4: Run smoke test 5 — CPU usage**

Open Activity Monitor → CPU tab → filter by `NativeBrowser`. Reload Wikipedia article, scroll 5 sec. Note CPU% of main process vs Helper. Main should be near-idle (< 5%); Helper does the rendering.

- [ ] **Step 5: Run smoke test 6 — Resize**

Drag the right edge of the window slowly. Page content should reflow / repaint without stretching artifacts.

- [ ] **Step 6: Run smoke test 7 — Backing scale change**

If an external 1x monitor is connected: drag the window from the Retina internal display to it. Page should re-rasterize at the new scale. If no external monitor, mark as N/A.

- [ ] **Step 7: Run smoke test 8 — Software fallback**

```bash
defaults write dev.steve.nativebrowser NBForceSoftwareOSR -bool YES
pkill -f NativeBrowser.app; sleep 1
open /Users/steve/Dev/浏览器/Build/NativeBrowser.app
```
Verify the app still launches and renders. Scroll feel will revert to 60fps; caret may not blink (known software-comp limitation). That's expected and documents the fallback works.

```bash
# Reset
defaults delete dev.steve.nativebrowser NBForceSoftwareOSR
```

- [ ] **Step 8: Run smoke test 9 — Memory under scroll**

Activity Monitor → Memory tab. Reload Wikipedia, scroll for 30 seconds continuously. NativeBrowser process memory should not grow by more than ~50MB (renderer cache may bump some). If it grows unbounded, IOSurface leak — file a follow-up immediately.

- [ ] **Step 9: Run smoke test 10 — Address bar focus bounce**

In the app: click on a page input (caret blinks). Cmd+L → address bar focuses. Click back on the page input. Caret should blink again. (This validates that the prior focus-fix from `ba2215c` still composes correctly with the GPU compositor.)

- [ ] **Step 10: Add README pointer**

Edit `README.md`. Locate the section that describes the architecture or rendering pipeline (search for "OSR" or "rendering"). Add a line:

```markdown
- OSR uses shared-texture mode (IOSurface) for zero-copy GPU compositing.
  See `docs/superpowers/specs/2026-05-27-shared-texture-osr-design.md`.
  Fallback to software rendering: `defaults write dev.steve.nativebrowser
  NBForceSoftwareOSR -bool YES`.
```

If there's no obvious rendering-architecture section, add the line under a new `### Rendering` heading near the top of the README's architecture / how-it-works section.

- [ ] **Step 11: Commit**

```bash
git add README.md
git commit -m "Document shared-texture OSR + software fallback in README

Pointer to spec + the NBForceSoftwareOSR defaults override for CI /
no-GPU environments.

Smoke tests passed: cold launch, caret blink, scroll silkiness, CPU
near-idle on main process, resize, backing-scale change (where
applicable), software fallback, memory stable, focus bounce. See
spec for the full 10-point list.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

- [ ] **Step 12: Verify final state of main branch**

```bash
git log --oneline -8
git status
```
Expected: 6 commits added since the spec commit, working tree clean.

---

## Self-Review Notes

**1. Spec coverage:**
- Pixel path → Task 3 (OnAcceleratedPaint) + Task 4 (delegate forward) + Task 2 (view contents assign)
- IOSurface lifecycle (use-count + retain) → Task 3 (increment side) + Task 2 (decrement side) + Task 4 (race balance)
- Drop `--disable-gpu*` → Task 5 Step 1
- `shared_texture_enabled = true` → Task 5 Step 2
- `NBForceSoftwareOSR` override → Task 5 Step 2
- Fallback path retained → Task 6 Step 7 verifies it
- 10 smoke tests → Task 6 Steps 1-9 (skipping #4 which is a duplicate of "caret blink" and #3 already covered by Task 5 Step 7)

**2. Placeholder scan:** No "TBD" / "fill in" / "handle edge cases" without code. Every code step has the actual code. Every command has expected output described.

**3. Type consistency:**
- Method name `applyAcceleratedSurface:` used in Tasks 1, 2, 4 — consistent.
- Method name `browserBridgeDidAcceleratedPaint:` used in Tasks 1, 3, 4 — consistent.
- `IOSurfaceRef` typing consistent across Obj-C and Swift.
- Surface ownership protocol consistent: incremented+retained in Task 3, transferred in Task 4, balanced in Task 2 (swap) and Task 2 (deinit).

**Gaps fixed inline during review:**
- Task 1 Step 3 was originally going to add to the stub; on closer reading the stub is for `CEFBrowserBridge` itself, not the delegate, so no stub change is needed. Marked accordingly.
- Task 2 Step 2 deinit may need `MainActor.assumeIsolated`; flagged inline.
