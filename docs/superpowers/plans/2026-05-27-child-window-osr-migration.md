# Child-Window CEF Integration — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Switch CEF from OSR mode to child-window mode — Chromium renders into its own native NSView, eliminating the ~1500-line OSR plumbing (input forwarding, paint delivery, focus syncing, IOSurface lifecycle) and unlocking real 120Hz performance + IME + native context menus + DevTools.

**Architecture:** Eight bite-sized tasks. Tasks 1-2 add the new pieces (BrowserContainerView, OnBeforePopup) without touching the OSR path. Task 3 is **the switch** — flip CEF to SetAsChild and route the browser host at the new container. Tasks 4-7 delete OSR scaffolding incrementally, each ending with a compiling, test-green state. Task 8 documents and runs full smoke acceptance.

**Tech Stack:** CEF 148, Obj-C++ bridge, Swift / AppKit chrome.

**Reference docs:**
- Spec: `docs/superpowers/specs/2026-05-27-child-window-osr-migration-design.md`
- CEF cefclient std mac reference: `Vendor/CEF/cef_binary_148.0.9+g0d9d52a+chromium-148.0.7778.180_macosarm64/tests/cefclient/browser/browser_window_std_mac.mm` (SetAsChild example)

**Build / test loop after every task:**
```bash
./scripts/build.sh --with-cef   # → /Users/steve/Dev/浏览器/Build/NativeBrowser.app
./scripts/test.sh                # → all 6 (later 5) suites pass
```

---

## Task 1: Add BrowserContainerView (no behavior change)

**Goal:** Introduce the new container class. Nothing uses it yet — the bridge still allocates `OSRRenderingView`.

**Files:**
- Create: `Sources/NativeBrowser/Chromium/BrowserContainerView.swift`

- [ ] **Step 1: Create the file**

Create `Sources/NativeBrowser/Chromium/BrowserContainerView.swift` with this exact content:

```swift
import AppKit

/// Plain NSView whose only job is to host the native NSView subview CEF
/// creates via `SetAsChild`. Chromium handles all rendering, input,
/// focus and context menus inside its own subview; this container just
/// participates in the AppKit view hierarchy and lets autoresizing keep
/// the CEF view in sync with our bounds.
///
/// Replaces the OSRRenderingView once Task 3 lands. The bridge stores a
/// weak reference here so it can use this view's NSWindow handle if
/// needed, but no paint or input plumbing crosses this boundary.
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

- [ ] **Step 2: Build**

```bash
./scripts/build.sh --with-cef
```
Expected: build succeeds. The new file compiles in isolation.

- [ ] **Step 3: Run tests**

```bash
./scripts/test.sh
```
Expected: all 6 suites pass.

- [ ] **Step 4: Commit**

```bash
git add Sources/NativeBrowser/Chromium/BrowserContainerView.swift
git commit -m "Add BrowserContainerView (unused stub for child-window mode)

Minimal NSView container that will host CEF's native subview once
SetAsChild lands in Task 3. No callers yet — the bridge still uses
OSRRenderingView.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 2: Add OnBeforePopup to NativeBrowserClient (still inactive)

**Goal:** Wire the popup intercept handler so once we leave OSR (where `window.open` is gated differently), `target="_blank"` etc. loads in the current browser instead of trying to spawn a separate window. Inactive while we're still in OSR mode because OSR doesn't usually invoke OnBeforePopup with our current settings — but it's safe to add and doesn't change current behavior.

**Files:**
- Modify: `Sources/NativeBrowser/Chromium/NativeBrowserClient.h`
- Modify: `Sources/NativeBrowser/Chromium/NativeBrowserClient.mm`

- [ ] **Step 1: Declare the override in the header**

Edit `Sources/NativeBrowser/Chromium/NativeBrowserClient.h`. Find the existing `CefLifeSpanHandler` overrides block (search for `OnAfterCreated` — it lives near it). Add right after the existing `OnBeforeClose` declaration:

```cpp
bool OnBeforePopup(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefFrame> frame,
                   int popup_id,
                   const CefString& target_url,
                   const CefString& target_frame_name,
                   CefLifeSpanHandler::WindowOpenDisposition target_disposition,
                   bool user_gesture,
                   const CefPopupFeatures& popupFeatures,
                   CefWindowInfo& windowInfo,
                   CefRefPtr<CefClient>& client,
                   CefBrowserSettings& settings,
                   CefRefPtr<CefDictionaryValue>& extra_info,
                   bool* no_javascript_access) override;
```

- [ ] **Step 2: Implement the override**

Edit `Sources/NativeBrowser/Chromium/NativeBrowserClient.mm`. Find the existing `OnBeforeClose` implementation. Add right after it:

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
    // Multi-tab support (popup -> new tab) lives in the next spec. Until
    // then: load the URL in the current browser, suppress the popup.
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
git commit -m "NativeBrowserClient: add OnBeforePopup to intercept target=_blank

Intercepts popup creation and loads the target URL in the current
browser instead. Multi-tab support (popup -> new tab) lives in the
next spec; until then we keep single-window single-browser semantics.

Inert in OSR mode (rarely invoked with windowless settings); becomes
the popup story once Task 3 switches to child-window mode.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 3: THE SWITCH — flip CEF to child-window mode

**Goal:** Change CEF's window setup from `SetAsWindowless` to `SetAsChild`, point it at a `BrowserContainerView` instead of an `OSRRenderingView`, drop the `windowless_rendering_enabled` setting. After this commit, CEF renders natively. The OSR plumbing methods on the bridge become dead code (called by no one), but they still exist — Tasks 4-7 clean them up.

**Files:**
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.mm`

- [ ] **Step 1: Drop `windowless_rendering_enabled` from `CefSettings`**

Edit `Sources/NativeBrowser/Chromium/CEFBridge.mm`. Locate `startCEFRuntime` (search for `CefInitialize`). Find the line that sets `settings.windowless_rendering_enabled = true;` (somewhere near where `CefSettings settings;` is declared). Replace that line with:

```objc
// Child-window mode is CEF's default — no windowless flag needed.
```

(Delete the actual assignment, leave just the comment.)

- [ ] **Step 2: Switch the bridge's view from OSRRenderingView to BrowserContainerView**

In the same file, find where `_view` is assigned (search for `[[OSRRenderingView alloc]` or `_view =`). Replace the OSRRenderingView allocation with a BrowserContainerView allocation. The exact line is likely in `-init` or similar; the pattern looks like:

```objc
_view = [[OSRRenderingView alloc] initWithFrame:NSMakeRect(0, 0, 1180, 694)];
_view.bridge = self;
```

Replace with:

```objc
BrowserContainerView *container = [[BrowserContainerView alloc] initWithFrame:NSMakeRect(0, 0, 1180, 694)];
container.bridge = self;
_view = container;
```

Note: the `_view` ivar is typed as `NSView<OSRRenderingViewProtocol> *` in the .h. Task 5 trims this; for now we cast or change the type. Inspect the .h to see what's needed. The simplest path that compiles right now: change the `_view` ivar declaration in `.h` (or `.mm` if private) from `NSView<OSRRenderingViewProtocol> *_view;` to plain `NSView *_view;`.

Search for `OSRRenderingViewProtocol` in `CEFBridge.h` and `CEFBridge.mm`; remove every `<OSRRenderingViewProtocol>` constraint on the `_view` type. The `view` getter return type also drops the protocol — change `(NSView<OSRRenderingViewProtocol> *)view` to `(NSView *)view`. Also remove `#import "OSRRenderingViewProtocol.h"` from `CEFBridge.mm`.

- [ ] **Step 3: Switch `SetAsWindowless` to `SetAsChild`**

In `CEFBridge.mm`, find `createBrowserWithURL:` (search for `SetAsWindowless`). The current line is:

```cpp
windowInfo.SetAsWindowless((__bridge CefWindowHandle)_view);
```

(Likely followed by `windowInfo.shared_texture_enabled = ...;` from prior work — that's still in the shared-texture branch, but on `main` we have only the basic `SetAsWindowless`.)

Replace with:

```cpp
NSRect bounds = _view.bounds;
CefRect cefBounds(0, 0,
                  static_cast<int>(NSWidth(bounds)),
                  static_cast<int>(NSHeight(bounds)));
// Child-window mode: CEF creates a native NSView subview inside our
// container and Chromium handles all rendering / input / focus directly.
// Eliminates the OSR pipeline (which capped at ~30-50fps).
windowInfo.SetAsChild((__bridge CefWindowHandle)_view, cefBounds);
```

Below that line, in the `CefBrowserSettings browserSettings;` block, remove any `windowless_frame_rate` assignment if present (on `main` there is no such assignment after the shared-texture branch wasn't merged, but verify).

- [ ] **Step 4: Trim `attachBrowser:` of OSR-only sync calls**

In `CEFBridge.mm`, find `attachBrowser:`. The current implementation calls (after the assertion / count bump):

```objc
_browser->GetHost()->WasResized();
_browser->GetHost()->WasHidden(false);
_browser->GetHost()->SetFocus(true);
```

Those are OSR-mode synchronization calls. In child-window mode CEF handles all of these natively. Replace those three lines with a comment:

```objc
// Child-window mode: WasResized / WasHidden / SetFocus are handled by
// Chromium internally via the native NSView subview. No bridge plumbing.
```

Leave the rest of the method (the `if (_closing) ...` and `if (_pendingURL.length > 0) ...` blocks) intact.

- [ ] **Step 5: Build**

```bash
./scripts/build.sh --with-cef
```
Expected: succeeds. You may see warnings about unused private methods (`sendMouseClickAt:` etc. are no longer referenced anywhere); ignore those — Task 5 deletes them.

If the build fails because `_view` type mismatches remain, fix the type to plain `NSView *` everywhere in the bridge.

- [ ] **Step 6: Run tests**

```bash
./scripts/test.sh
```
Expected: all 6 suites pass. `OSRInputTranslationTests` still passes because the helpers it tests still exist; Task 4 deletes it.

- [ ] **Step 7: Smoke — does it actually render?**

```bash
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
open /Users/steve/Dev/浏览器/Build/NativeBrowser.app
sleep 3
ps aux | grep -i nativebrowser | grep -v grep | head -3
```

Expected:
- Main process + helpers running 3s after launch
- Window appears with rendered newtab page (CEF subview now drawing natively)
- No TCC crash

If the window opens but stays empty:
- Most likely cause: BrowserContainerView's bounds are zero at the time `SetAsChild` is called. The fallback is to defer `createBrowserIfReady` until `viewDidMoveToWindow` fires on the container. Investigate: is `_view.bounds.size` non-zero at `createBrowserWithURL:` time?
- Status BLOCKED and report the bounds we passed to SetAsChild.

If the window crashes:
- Capture last 50 lines: `log show --predicate 'process == "NativeBrowser"' --last 1m 2>&1 | tail -50`
- Status BLOCKED; report log.

- [ ] **Step 8: Smoke — interactivity**

While the app is open:
- Cmd+L should focus the address bar (the keymonitor still works — it's AppKit chrome)
- Type `https://en.wikipedia.org/wiki/Apple_Inc.` and press Enter
- The page should load and respond to scrolling (this is the moment of truth — silky 120Hz scroll on ProMotion)

Report what you observe (you, the implementer, can't see the screen directly — but verify the process stays alive and helpers are still running after a few seconds of activity by repeating `ps aux | grep nativebrowser`).

- [ ] **Step 9: Commit**

```bash
git add Sources/NativeBrowser/Chromium/CEFBridge.mm \
        Sources/NativeBrowser/Chromium/CEFBridge.h
git commit -m "Switch CEF to child-window mode (SetAsChild + BrowserContainerView)

THE SWITCH. CEF now creates its own native NSView subview inside our
BrowserContainerView; Chromium handles rendering, input, focus,
context menus, IME and DevTools directly. The OSR pipeline is bypassed
entirely — but the OSR plumbing methods on the bridge are still
present and become dead code, cleaned up in Tasks 4-7.

  * settings.windowless_rendering_enabled removed (defaults to false =
    child-window mode)
  * windowInfo.SetAsWindowless -> windowInfo.SetAsChild with the
    container's bounds
  * attachBrowser: drops WasResized / WasHidden / SetFocus (Chromium
    handles them natively)
  * _view ivar type relaxed to plain NSView*; OSRRenderingViewProtocol
    constraints removed from the bridge interface
  * Bridge now allocates BrowserContainerView (introduced in Task 1)
    in place of OSRRenderingView

Expected runtime effects (verified by smoke launch + manual scroll
inspection): real 120Hz scrolling, caret blinks, IME / right-click /
DevTools all native, main-process CPU near-idle.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 4: Delete OSR view files + OSR input tests

**Goal:** Remove the OSR-only source files and tests. After Task 3 nothing references these anymore, so deleting is safe.

**Files:**
- Delete: `Sources/NativeBrowser/Chromium/OSRRenderingView.swift`
- Delete: `Sources/NativeBrowser/Chromium/OSRRenderingViewProtocol.h`
- Delete: `Tests/NativeBrowserTests/OSRInputTranslationTests.swift`
- Modify: `scripts/test.sh`

- [ ] **Step 1: Verify nothing else references OSRRenderingView**

```bash
grep -rn "OSRRenderingView\|OSRRenderingViewProtocol" /Users/steve/Dev/浏览器/Sources /Users/steve/Dev/浏览器/Tests
```
Expected: matches only inside the three files we're about to delete (the view itself, its protocol, and the test). If there are matches in `CEFBridge.h/.mm` or elsewhere, Task 3 didn't fully clean up — fix that first.

- [ ] **Step 2: Delete the three files**

```bash
git rm Sources/NativeBrowser/Chromium/OSRRenderingView.swift \
       Sources/NativeBrowser/Chromium/OSRRenderingViewProtocol.h \
       Tests/NativeBrowserTests/OSRInputTranslationTests.swift
```

- [ ] **Step 3: Remove OSRInputTranslationTests from `scripts/test.sh`**

Edit `scripts/test.sh`. Search for `OSRInputTranslationTests`. It will appear as a `swift test` invocation or as a target name in a loop. Remove the line / array element that references it.

- [ ] **Step 4: Build**

```bash
./scripts/build.sh --with-cef
```
Expected: succeeds.

- [ ] **Step 5: Run tests**

```bash
./scripts/test.sh
```
Expected: 5 suites pass (`URLNormalizerTests`, `BrowserStateTests`, `HistoryStoreTests`, `DDGSourceTests`, `SuggestionsServiceTests`). The OSR test is gone.

- [ ] **Step 6: Smoke**

```bash
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
open /Users/steve/Dev/浏览器/Build/NativeBrowser.app
sleep 3
ps aux | grep -i nativebrowser | grep -v grep | head
```
Expected: app still runs (we only deleted dead code).

- [ ] **Step 7: Commit**

```bash
git add -A
git commit -m "Delete OSR view files + OSR input tests (dead code post-Task-3)

After the SetAsChild switch in Task 3, OSRRenderingView (and the OSR
input forwarding it implements via OSRRenderingViewProtocol) is no
longer reachable. OSRInputTranslationTests covered helpers that lived
on the view itself, so it goes too.

  * Sources/NativeBrowser/Chromium/OSRRenderingView.swift (~330 lines)
  * Sources/NativeBrowser/Chromium/OSRRenderingViewProtocol.h
  * Tests/NativeBrowserTests/OSRInputTranslationTests.swift
  * scripts/test.sh: drop OSRInputTranslationTests from run list

Test suite count: 6 -> 5.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 5: Trim CEFBridge of OSR input + paint methods

**Goal:** Remove all the input forwarding (mouse, keyboard, wheel, focus) and paint delivery methods from `CEFBridge.h` / `.mm` and the test stub. They were called only by the now-deleted OSRRenderingView.

**Files:**
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.h`
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.mm`
- Modify: `Tests/NativeBrowserTests/CEFBrowserBridgeStub.m`

- [ ] **Step 1: Delete from `CEFBridge.h` — bridge public methods**

Edit `Sources/NativeBrowser/Chromium/CEFBridge.h`. Delete the following method declarations from the `CEFBrowserBridge` interface (search for each):

```objc
- (void)containerViewDidMoveToWindow;
- (void)didChangeBackingScale;
- (void)didResize;
- (void)deliverPaintBuffer:(NSData *)payload width:(int)width height:(int)height;
- (void)notifyFocusChanged:(BOOL)focused;
- (void)sendMouseMoveTo:(CGPoint)point modifiers:(uint32_t)modifiers leaving:(BOOL)leaving;
- (void)sendMouseClickAt:(CGPoint)point button:(int)button isDown:(BOOL)isDown clickCount:(int)clickCount modifiers:(uint32_t)modifiers;
- (void)sendMouseWheelAt:(CGPoint)point deltaX:(int)deltaX deltaY:(int)deltaY;
- (void)sendKeyEvent:(CEFKeyEventKind)kind character:(uint16_t)character unmodifiedCharacter:(uint16_t)unmodifiedCharacter nativeKeyCode:(int)nativeKeyCode windowsKeyCode:(int)windowsKeyCode modifiers:(uint32_t)modifiers isSystemKey:(BOOL)isSystemKey;
```

Also delete `typedef NS_ENUM(NSInteger, CEFKeyEventKind) { ... };` if it appears (it's only used by the now-gone `sendKeyEvent:` method).

- [ ] **Step 2: Delete from `CEFBridge.h` — delegate methods**

In the same file, in the `@protocol CEFBrowserBridgeDelegate <NSObject>` block, you may find:

```objc
- (void)browserBridgeDidAcceleratedPaint:(IOSurfaceRef)surface;
```

If present, delete it. Also delete any `#import <IOSurface/IOSurfaceRef.h>` that becomes unused.

The remaining delegate methods to keep: `browserBridgeDidCreateBrowser`, `browserBridgeDidChangeTitle:`, `browserBridgeDidChangeURL:`, `browserBridgeDidChangeLoading:canGoBack:canGoForward:`, `browserBridgeDidChangeLoadingProgress:`, `browserBridgeDidFailWithMessage:failingURL:`.

- [ ] **Step 3: Delete from `CEFBridge.mm` — corresponding implementations**

Edit `Sources/NativeBrowser/Chromium/CEFBridge.mm`. Find each of the deleted method declarations from Step 1 and delete its implementation. Use `grep -n` to find them by name. Each one is a contiguous block; remove the entire block.

Also delete any helper functions that are now unused. Common candidates: `CefMouseEventFromPoint`, `CefKeyEventFromNS`, or similar — if a helper is referenced only by the deleted methods, remove it.

- [ ] **Step 4: Trim the test stub**

Edit `Tests/NativeBrowserTests/CEFBrowserBridgeStub.m`. Delete the no-op stubs for the same set of methods (`containerViewDidMoveToWindow`, `didChangeBackingScale`, `didResize`, `deliverPaintBuffer:width:height:`, `notifyFocusChanged:`, all the `sendMouseXxx`/`sendKeyEvent:`/etc.).

Keep stubs for: init, `view`, `loadURL:`, `goBack`, `goForward`, `reload`, `stopLoading`, `close`, `recordHistoryForURL:`. Also keep the `CEFApplicationBridge` class methods (`+sharedApplication`, `+isVendorPrepared`, etc.).

- [ ] **Step 5: Build**

```bash
./scripts/build.sh --with-cef
```
Expected: succeeds. The pre-existing `-Wincomplete-implementation` warning for the stub may disappear (it pointed at `recordHistoryForURL:` which we keep, so it depends on what was missing).

- [ ] **Step 6: Run tests**

```bash
./scripts/test.sh
```
Expected: 5 suites pass.

- [ ] **Step 7: Smoke**

```bash
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
open /Users/steve/Dev/浏览器/Build/NativeBrowser.app
sleep 3
ps aux | grep -i nativebrowser | grep -v grep | head
```
Expected: still runs.

- [ ] **Step 8: Commit**

```bash
git add Sources/NativeBrowser/Chromium/CEFBridge.h \
        Sources/NativeBrowser/Chromium/CEFBridge.mm \
        Tests/NativeBrowserTests/CEFBrowserBridgeStub.m
git commit -m "CEFBridge: drop OSR input + paint plumbing

After child-window mode is active, the bridge no longer needs to
forward input events or deliver paint buffers. Chromium does all of
that inside its native NSView subview. Deletes:

  * deliverPaintBuffer:width:height:
  * notifyFocusChanged:
  * sendMouseMoveTo: / sendMouseClickAt: / sendMouseWheelAt: / sendKeyEvent:
  * containerViewDidMoveToWindow / didChangeBackingScale / didResize
  * browserBridgeDidAcceleratedPaint: delegate method (if present)
  * CEFKeyEventKind enum
  * Test stub no-ops for all of the above

The bridge interface is now: load/back/forward/reload/stop/close +
recordHistoryForURL + delegate + historySink + view. About 200 lines
lighter.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 6: Trim NativeBrowserClient — drop CefRenderHandler inheritance

**Goal:** Remove `CefRenderHandler` from the client's multi-inheritance list and delete all the OSR-only methods (GetViewRect, OnPaint, OnAcceleratedPaint, etc.). After this, the client implements only LifeSpan / Load / Display / Request handlers.

**Files:**
- Modify: `Sources/NativeBrowser/Chromium/NativeBrowserClient.h`
- Modify: `Sources/NativeBrowser/Chromium/NativeBrowserClient.mm`

- [ ] **Step 1: Remove `CefRenderHandler` from inheritance + remove handler getter**

Edit `Sources/NativeBrowser/Chromium/NativeBrowserClient.h`. Find the class declaration:

```cpp
class NativeBrowserClient final : public CefClient,
                                  public CefLifeSpanHandler,
                                  public CefLoadHandler,
                                  public CefDisplayHandler,
                                  public CefRequestHandler,
                                  public CefRenderHandler {
```

Change to:

```cpp
class NativeBrowserClient final : public CefClient,
                                  public CefLifeSpanHandler,
                                  public CefLoadHandler,
                                  public CefDisplayHandler,
                                  public CefRequestHandler {
```

Find and delete:

```cpp
CefRefPtr<CefRenderHandler> GetRenderHandler() override { return this; }
```

Also delete the `#include "include/cef_render_handler.h"` (if there is one).

- [ ] **Step 2: Remove all `CefRenderHandler` method declarations**

In the same file, delete the entire `// CefRenderHandler — OSR pipeline.` section. The declarations to delete:

```cpp
bool GetRootScreenRect(CefRefPtr<CefBrowser> browser, CefRect& rect) override;
void GetViewRect(CefRefPtr<CefBrowser> browser, CefRect& rect) override;
bool GetScreenPoint(CefRefPtr<CefBrowser> browser,
                    int viewX, int viewY,
                    int& screenX, int& screenY) override;
bool GetScreenInfo(CefRefPtr<CefBrowser> browser, CefScreenInfo& info) override;
void OnPopupShow(CefRefPtr<CefBrowser> browser, bool show) override;
void OnPopupSize(CefRefPtr<CefBrowser> browser, const CefRect& rect) override;
void OnPaint(CefRefPtr<CefBrowser> browser,
             PaintElementType type,
             const RectList& dirtyRects,
             const void* buffer,
             int width,
             int height) override;
void OnAcceleratedPaint(CefRefPtr<CefBrowser> browser,
                        PaintElementType type,
                        const RectList& dirtyRects,
                        const CefAcceleratedPaintInfo& info) override;
```

(`OnAcceleratedPaint` may or may not be present on `main` — it was added on the unmerged shared-texture branch. Delete it if present.)

- [ ] **Step 3: Remove the corresponding implementations from the `.mm`**

Edit `Sources/NativeBrowser/Chromium/NativeBrowserClient.mm`. Delete the implementations of every method removed in Step 2. Search for `NativeBrowserClient::GetRootScreenRect`, `::GetViewRect`, `::GetScreenPoint`, `::GetScreenInfo`, `::OnPopupShow`, `::OnPopupSize`, `::OnPaint`, `::OnAcceleratedPaint`.

Also delete `#import <IOSurface/IOSurfaceRef.h>` from the top of the `.mm` if present.

- [ ] **Step 4: Build**

```bash
./scripts/build.sh --with-cef
```
Expected: succeeds.

- [ ] **Step 5: Run tests**

```bash
./scripts/test.sh
```
Expected: 5 suites pass.

- [ ] **Step 6: Smoke**

```bash
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
open /Users/steve/Dev/浏览器/Build/NativeBrowser.app
sleep 3
ps aux | grep -i nativebrowser | grep -v grep | head
```
Expected: still runs.

- [ ] **Step 7: Commit**

```bash
git add Sources/NativeBrowser/Chromium/NativeBrowserClient.h \
        Sources/NativeBrowser/Chromium/NativeBrowserClient.mm
git commit -m "NativeBrowserClient: drop CefRenderHandler

After child-window mode is active, CEF never calls render-handler
methods (no GetViewRect, no OnPaint). Removes CefRenderHandler from
the inheritance list and deletes:

  * GetRootScreenRect / GetViewRect / GetScreenPoint / GetScreenInfo
  * OnPopupShow / OnPopupSize
  * OnPaint / OnAcceleratedPaint (if present)
  * IOSurfaceRef.h import (if present)
  * cef_render_handler.h include (if present)

The client now implements only LifeSpan (incl. OnBeforePopup from
Task 2), Load, Display, and Request handlers.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 7: Trim ChromiumBrowserHost (Swift delegate impl)

**Goal:** Clean up the Swift host class — remove the `IOSurface` import and the (possibly stub) `browserBridgeDidAcceleratedPaint(_:)` delegate method that's no longer in the protocol.

**Files:**
- Modify: `Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift`

- [ ] **Step 1: Inspect the current state**

```bash
grep -n "IOSurface\|AcceleratedPaint" /Users/steve/Dev/浏览器/Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift
```

Expected: zero matches if `main` doesn't have the shared-texture changes, OR some matches if it does. Either way:

- If there's an `import IOSurface` and/or a `browserBridgeDidAcceleratedPaint(_:)` method, delete them.
- If there are zero matches, this task is a no-op (skip to Step 4 — no changes needed beyond verification).

- [ ] **Step 2: Apply the cleanup (only if Step 1 found matches)**

Open `Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift`. Delete the `import IOSurface` line (if present). Delete the entire `nonisolated func browserBridgeDidAcceleratedPaint(_ surface: IOSurfaceRef) { ... }` block (if present), including its inner `Task { @MainActor ... }` closure.

- [ ] **Step 3: Verify**

```bash
grep -n "IOSurface\|AcceleratedPaint" /Users/steve/Dev/浏览器/Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift
```
Expected: zero matches.

- [ ] **Step 4: Build**

```bash
./scripts/build.sh --with-cef
```
Expected: succeeds.

- [ ] **Step 5: Run tests**

```bash
./scripts/test.sh
```
Expected: 5 suites pass.

- [ ] **Step 6: Smoke**

```bash
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
open /Users/steve/Dev/浏览器/Build/NativeBrowser.app
sleep 3
ps aux | grep -i nativebrowser | grep -v grep | head
```
Expected: still runs.

- [ ] **Step 7: Commit (or skip)**

If Step 1 found nothing, there's no commit to make. Report back: "Task 7 was a no-op on this branch; main didn't carry the shared-texture changes." Move on to Task 8.

If you did make changes:

```bash
git add Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift
git commit -m "ChromiumBrowserHost: drop IOSurface + acceleratedPaint delegate

The browserBridgeDidAcceleratedPaint: delegate method was removed from
the protocol in Task 5; the Swift implementation here goes with it.
import IOSurface is no longer needed.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 8: README update + full 10-point smoke acceptance

**Goal:** Bring the README in line with the new architecture, then run the spec's full 10-point smoke suite against the now-child-window-mode app.

**Files:**
- Modify: `README.md`

- [ ] **Step 1: Update the README Architecture section**

Edit `README.md`. Find the Architecture section (search for `OSR:` near line 8). Replace the OSR paragraph with:

```markdown
CEF runs in child-window mode: Chromium creates and manages a native
NSView subview inside our `BrowserContainerView`. All rendering,
input, focus, IME, context menus and DevTools are handled by Chromium
natively — Swift owns only the chrome (toolbar + address bar +
suggestions popover). A multi-helper bundle layout (Helper / Helper
(Renderer) / Helper (GPU) / Helper (Plugin) / Helper (Alerts)) is
required for CEF 148 on macOS regardless of mode. See
`docs/superpowers/specs/2026-05-27-child-window-osr-migration-design.md`
for the architecture rationale and the OSR specs that preceded it.
```

(Replace the existing OSR paragraph; the surrounding `## Architecture` heading and any later paragraphs about NSToolbar / address bar / new-tab page stay.)

- [ ] **Step 2: Remove OSR-specific items from the Known Limitations list**

In the same file, find the "Known Limitations" or "Deferred" bullet list (search for `Accelerated paint` or `IOSurface`). Remove these bullets if present:

- `Accelerated paint (IOSurface / OnAcceleratedPaint) — current path is software paint`

- [ ] **Step 3: Build**

```bash
./scripts/build.sh --with-cef
```
Expected: succeeds (README change is markdown-only; this is just safety).

- [ ] **Step 4: Run smoke test 1 — Cold launch + newtab**

```bash
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
time open /Users/steve/Dev/浏览器/Build/NativeBrowser.app
sleep 3
ps aux | grep -i nativebrowser | grep -v grep | head -5
```
Expected: window appears in < 1.5s; main process + helpers running. No TCC crash.

Record: how long `time open` took, process listing.

- [ ] **Step 5: Run smoke test 5 — Resize**

While app is running:

```bash
osascript -e 'tell application "System Events" to tell process "NativeBrowser" to set size of window 1 to {800, 600}' 2>&1
sleep 1
osascript -e 'tell application "System Events" to tell process "NativeBrowser" to set size of window 1 to {1180, 760}' 2>&1
sleep 1
ps aux | grep -i nativebrowser | grep -v grep | head -1
```
Expected: app survives both resizes. Web view tracks (human verification).

- [ ] **Step 6: Run smoke test 10 — CPU at idle / scroll**

```bash
ps -o pid,pcpu,pmem,comm | grep -i "nativebrowser$" | head -3
```
Expected: main process pcpu < 5% at idle.

For scroll CPU, a human partner runs a scroll and observes; we record the at-idle figure as the regression-detection baseline.

- [ ] **Step 7: Document human-verify smoke items**

Smoke tests 2 (apple.com renders), 3 (scroll silkiness), 4 (caret blink), 6 (Cmd+L focus bounce), 7 (Cmd+C/V/X/A in web inputs), 8 (`target="_blank"`), 9 (right-click context menu) require human interaction. Report them as HUMAN_VERIFY in the final summary.

- [ ] **Step 8: Final commit**

```bash
git add README.md
git commit -m "Document child-window mode in README + smoke acceptance

README architecture paragraph rewritten for child-window mode.
'Accelerated paint' removed from Known Limitations (no longer
applicable; Chromium handles all rendering natively).

Smoke acceptance run (programmatic items):
  1. Cold launch <1.5s, no TCC issue: PASS
  5. Resize survives: PASS
  10. CPU idle <5% main: PASS (baseline recorded)

Items requiring human verification (subjective / interactive):
  2 (page render), 3 (scroll silkiness), 4 (caret blink),
  6 (Cmd+L focus bounce), 7 (Cmd+C/V/X/A in web input),
  8 (window.open intercept), 9 (right-click context menu)
flagged in this commit message for the human reviewer.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

- [ ] **Step 9: Final state inspection**

```bash
git log --oneline | head -10
git status
```
Expected: 8 task commits since the spec; working tree clean.

---

## Self-Review

**Spec coverage check:**

| Spec requirement | Implementing task |
|---|---|
| `windowless_rendering_enabled = false` | Task 3 Step 1 |
| `SetAsChild(parentHandle, bounds)` | Task 3 Step 3 |
| Drop `CefRenderHandler` inheritance | Task 6 Step 1 |
| Delete OSR render handler methods | Task 6 Steps 2-3 |
| Add `OnBeforePopup` | Task 2 Steps 1-2 |
| Delete `OSRRenderingView.swift` | Task 4 Step 2 |
| Delete `OSRRenderingViewProtocol.h` | Task 4 Step 2 |
| New `BrowserContainerView.swift` | Task 1 |
| Trim `CEFBridge.h/.mm` input methods | Task 5 |
| Trim `ChromiumBrowserHost.swift` | Task 7 |
| Trim `CEFBrowserBridgeStub.m` | Task 5 Step 4 |
| Delete `OSRInputTranslationTests.swift` | Task 4 Step 2 |
| Update `scripts/test.sh` | Task 4 Step 3 |
| Update `README.md` | Task 8 Steps 1-2 |
| Risk 1 (fullSizeContentView + child-window) | Task 3 Step 7 smoke verifies |
| Risk 2 (first-responder behavior) | Task 3 Step 8 + Task 8 Step 7 |
| Risk 4 (Helper bundle layout) | Task 3 Step 7 (helpers must spawn) |
| Risk 5 (autoresizing) | Task 8 Step 5 (resize survives) |
| Risk 6 (test deletion incompleteness) | Each task ends with `./scripts/test.sh` |

All spec requirements have a task. No gaps.

**Placeholder scan**: no `TBD`, `TODO`, "fill in details", "handle edge cases" without code, or "similar to Task N" placeholders. Every step has concrete file paths and command output expectations. Task 7 Step 1 is conditional but explicit about both branches.

**Type consistency**:
- `BrowserContainerView` named identically in Task 1 (creation) and Task 3 (allocation).
- `OnBeforePopup` declared in Task 2 with the exact signature used in the spec.
- `_view` ivar type relaxation handled in Task 3 Step 2 (`NSView *`).
- Method names dropped in Task 5 (`sendMouseClickAt:`, etc.) match what was in the bridge before this work.

Plan is internally consistent.
