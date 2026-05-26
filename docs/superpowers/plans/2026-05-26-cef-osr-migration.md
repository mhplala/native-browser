# CEF OSR Migration Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Switch the NativeBrowser app from CEF's `SetAsChild` mode (which never spawns a renderer subprocess on macOS) to CEF's OSR mode, so the existing Swift/AppKit toolbar + window can display real Chromium-rendered web pages and accept mouse + keyboard input.

**Architecture:** CEF runs headless and paints into a host-provided BGRA pixel buffer. A new `OSRRenderingView : NSView` blits each buffer to its `CALayer.contents` via `CGImage`, and forwards `NSEvent`s back to CEF via translated `cef_mouse_event_t` / `cef_key_event_t` structures. The Obj-C++ `CEFBrowserBridge` becomes the bidirectional gateway. All Swift UI (`BrowserWindowController`, toolbar, state) stays unchanged.

**Tech Stack:** Swift 6, Obj-C++, CEF 148 (Chromium 148.0.7778.180), AppKit, CoreAnimation. Build via `scripts/build.sh --with-cef`; tests via `scripts/test.sh`.

**Reference spec:** `docs/superpowers/specs/2026-05-26-cef-osr-migration-design.md`

**Reference impl (BSD-licensed, can be copied / adapted):**
- `Vendor/CEF/current/tests/cefclient/browser/browser_window_osr_mac.mm`
- `Vendor/CEF/current/tests/cefclient/browser/osr_window_mac.mm` (event translation gold standard)
- `Vendor/CEF/current/tests/cefclient/browser/osr_renderer.cc`

---

## Task 1: Switch CEF to OSR mode (smoke-test renderer spawn)

**Goal of this task:** Prove the OSR migration unblocks renderer subprocess spawning. After this task, `ps` should show `--type=renderer`. No paint pipeline yet; the window can still be blank.

**Files:**
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.mm`
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.h`

### Steps

- [ ] **Step 1.1: Add `windowless_rendering_enabled` to CefSettings**

Open `Sources/NativeBrowser/Chromium/CEFBridge.mm`. Find the block in `+ (BOOL)start` that initializes `settings`:

```cpp
    CefSettings settings;
    settings.no_sandbox = true;
    // Internal CEF-driven message loop: ...
    settings.external_message_pump = false;
    settings.log_severity = LOGSEVERITY_WARNING;
```

Add immediately after `external_message_pump`:

```cpp
    // OSR mode: Chromium will paint into a host-provided buffer rather than
    // composing into an NSView, which is the only viable path on macOS for a
    // Swift/AppKit host (cross-process NSView embedding is forbidden — see
    // docs/superpowers/specs/2026-05-26-cef-osr-migration-design.md).
    settings.windowless_rendering_enabled = true;
```

- [ ] **Step 1.2: Add a minimal `CefRenderHandler` to `NativeBrowserClient`**

In `CEFBridge.mm`, find the `NativeBrowserClient` class declaration:

```cpp
class NativeBrowserClient final : public CefClient,
                                  public CefLifeSpanHandler,
                                  public CefLoadHandler,
                                  public CefDisplayHandler,
                                  public CefRequestHandler {
```

Append `CefRenderHandler` to the inheritance list:

```cpp
class NativeBrowserClient final : public CefClient,
                                  public CefLifeSpanHandler,
                                  public CefLoadHandler,
                                  public CefDisplayHandler,
                                  public CefRequestHandler,
                                  public CefRenderHandler {
```

Add the include near the other CEF includes at the top of the file:

```cpp
#include "include/cef_render_handler.h"
```

Add `GetRenderHandler` next to the other `Get*Handler` overrides:

```cpp
    CefRefPtr<CefRenderHandler> GetRenderHandler() override { return this; }
```

Add the minimal required `CefRenderHandler` overrides inside the class body (anywhere among the existing handler methods):

```cpp
    // CefRenderHandler overrides — OSR plumbing. Task 1 only logs; later
    // tasks add real paint + screen-info wiring.
    void GetViewRect(CefRefPtr<CefBrowser> browser, CefRect& rect) override {
        // Hardcoded for Task 1; replaced in Task 4 with view bounds.
        rect = CefRect(0, 0, 1180, 694);
    }

    void OnPaint(CefRefPtr<CefBrowser> browser,
                 PaintElementType type,
                 const RectList& dirtyRects,
                 const void* buffer,
                 int width,
                 int height) override {
        if (type != PET_VIEW) {
            return;
        }
        static int counter = 0;
        if (counter++ < 3) {
            NSLog(@"NativeBrowserCEF OnPaint %dx%d (frame %d)", width, height, counter);
        }
    }
```

- [ ] **Step 1.3: Switch `createBrowserWithURL` to `SetAsWindowless` (passing the host view)**

Find the method `- (void)createBrowserWithURL:(NSString *)url` in `CEFBridge.mm`. Replace the body that currently does `SetAsChild` + `runtime_style = ALLOY`:

```cpp
- (void)createBrowserWithURL:(NSString *)url {
    CefWindowInfo windowInfo;
    NSRect bounds = _view.bounds;
    int width = MAX(1, static_cast<int>(NSWidth(bounds)));
    int height = MAX(1, static_cast<int>(NSHeight(bounds)));
    windowInfo.SetAsChild((__bridge CefWindowHandle)_view, CefRect(0, 0, width, height));
    windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
    ...
```

with:

```cpp
- (void)createBrowserWithURL:(NSString *)url {
    CefWindowInfo windowInfo;
    // OSR: CEF paints into a buffer we receive via OnPaint. Pass our host
    // NSView as parent_view — cefclient's browser_window_osr_mac.mm:1462
    // does this even in OSR mode (the view is the focus / screen-positioning
    // anchor for Chromium). Passing nullptr causes the renderer subprocess
    // never to spawn. SetAsWindowless implicitly sets runtime_style to Alloy.
    windowInfo.SetAsWindowless((__bridge CefWindowHandle)_view);
    ...
```

Leave the rest of the method (browserSettings, CefString URL, `CefBrowserHost::CreateBrowser` call, error handling) unchanged.

- [ ] **Step 1.4: Loosen the layout-size precondition in `createBrowserIfReady`**

In `CEFBridge.mm`, find `- (void)createBrowserIfReady`. The existing check `if (NSWidth(bounds) < 32 || NSHeight(bounds) < 32)` was a SetAsChild workaround. OSR doesn't need a sized parent NSView — Chromium uses `GetViewRect` instead. Replace that block:

```cpp
    // Wait until the view has a real, laid-out size. Creating with a 1x1
    // viewport leaves Chromium unable to fully bootstrap the renderer.
    NSRect bounds = _view.bounds;
    if (NSWidth(bounds) < 32 || NSHeight(bounds) < 32) {
        NSLog(@"NativeBrowserCEF deferring browser until view laid out (bounds=%.0fx%.0f)",
              NSWidth(bounds), NSHeight(bounds));
        [DeferredBrowserBridges() addObject:self];
        // Force a layout pass so we get called back via -layout soon.
        [_view setNeedsLayout:YES];
        return;
    }
```

with:

```cpp
    // OSR doesn't need a sized parent view at creation; CefRenderHandler
    // reports the viewport via GetViewRect on demand. We still need the view
    // to be inside a window so the eventual paint has something to draw on.
```

- [ ] **Step 1.4.5: Inject `--disable-gpu` + `--disable-gpu-compositing` in OSR mode**

**This step is load-bearing.** Empirically (verified against cefclient's `client_app_browser.cc:52-61`), Chromium will not spawn a renderer subprocess in OSR mode without GPU compositing being explicitly disabled (unless shared-texture mode is also enabled, which is a deferred upgrade). Without these switches, `OnAfterCreated` fires but no `--type=renderer` process appears and `OnPaint` is never called.

In `CEFBridge.mm`, find the existing `OnBeforeCommandLineProcessing` override on `NativeBrowserCEFApp`:

```cpp
    void OnBeforeCommandLineProcessing(
        const CefString& process_type,
        CefRefPtr<CefCommandLine> command_line) override {
        // Chrome runtime CHECKs that subprocesses carry --lang. Inject it
        // for every process type if not already present.
        if (!command_line->HasSwitch("lang")) {
            command_line->AppendSwitchWithValue("lang", "en-US");
        }
    }
```

Replace with:

```cpp
    void OnBeforeCommandLineProcessing(
        const CefString& process_type,
        CefRefPtr<CefCommandLine> command_line) override {
        // Chrome runtime CHECKs that subprocesses carry --lang. Inject it
        // for every process type if not already present.
        if (!command_line->HasSwitch("lang")) {
            command_line->AppendSwitchWithValue("lang", "en-US");
        }

        // OSR-mode switches. Only meaningful on the main (browser) process,
        // but propagated to children by Chromium automatically.
        // Match cefclient's client_app_browser.cc:52-61: without
        // --disable-gpu + --disable-gpu-compositing, the renderer subprocess
        // is never spawned because there is no compositor target to bind to.
        // Shared-texture mode would be the alternative; we don't use it.
        if (process_type.empty()) {
            if (!command_line->HasSwitch("disable-gpu")) {
                command_line->AppendSwitch("disable-gpu");
            }
            if (!command_line->HasSwitch("disable-gpu-compositing")) {
                command_line->AppendSwitch("disable-gpu-compositing");
            }
        }
    }
```

- [ ] **Step 1.5: Build**

Run:
```bash
./scripts/build.sh --with-cef
```

Expected: ends with `BUILD OK` (or just the path `/Users/steve/Dev/浏览器/Build/NativeBrowser.app`). No compile errors. `libtool: warning: ... has no symbols` warnings are normal.

If build fails on missing `CefRenderHandler` symbols, double-check Step 1.2's `#include` is in the same include block as the other CEF includes.

- [ ] **Step 1.6: Smoke-test renderer subprocess spawn**

Kill any stale instance, launch, capture output:

```bash
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
rm -f /tmp/native.out
"./Build/NativeBrowser.app/Contents/MacOS/NativeBrowser" > /tmp/native.out 2>&1 &
APP_PID=$!
sleep 7
ps -ef | grep "NativeBrowser Helper" | grep -v grep | grep -oE -- '--type=[a-z-]+' | sort | uniq -c
```

Expected output must include `--type=renderer`:

```
   1 --type=gpu-process
   1 --type=renderer            ← LOAD-BEARING: this is the whole point of the task
   2 --type=utility
```

(Counts may vary; the only required line is the one with `--type=renderer`.)

Then check that OnPaint fired at least once:

```bash
grep "OnPaint" /tmp/native.out | head -3
```

Expected: at least one line like `NativeBrowserCEF OnPaint 1180x694 (frame 1)`.

If `--type=renderer` does NOT appear: stop, do not proceed. Re-read the task; the OSR migration has not actually taken effect.

Kill the app:
```bash
pkill -f NativeBrowser.app
```

- [ ] **Step 1.7: Commit**

```bash
git add Sources/NativeBrowser/Chromium/CEFBridge.mm Sources/NativeBrowser/Chromium/CEFBridge.h
git commit -m "Switch CEF to OSR mode; renderer subprocess now spawns

windowless_rendering_enabled=true + SetAsWindowless(nullptr) +
CefRenderHandler with placeholder GetViewRect/OnPaint, plus the
--disable-gpu / --disable-gpu-compositing switches required by
Chromium's OSR path when shared-texture mode is not enabled (see
cefclient's client_app_browser.cc:52-61 for the canonical pattern).
ps -ef now shows --type=renderer, confirming the macOS SetAsChild
dead-end is behind us. Window still blank; paint plumbing arrives
in Task 3.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 2: Introduce `OSRRenderingView` Swift NSView

**Goal of this task:** Stand up the new Swift view that will eventually receive paint buffers and input. Wired up but inert: window shows a blank NSView, OnPaint still logs but doesn't paint, no input forwarding yet. Build green; renderer still spawns.

**Files:**
- Create: `Sources/NativeBrowser/Chromium/OSRRenderingView.swift`
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.h`
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.mm`
- Modify: `scripts/build.sh` (add the new file to the swiftc command)

### Steps

- [ ] **Step 2.1: Create `OSRRenderingView.swift`**

Create file `Sources/NativeBrowser/Chromium/OSRRenderingView.swift` with:

```swift
import AppKit

/// NSView that hosts Chromium's off-screen-rendered output.
///
/// Owns no input forwarding yet (added in Tasks 6 and 7). For Task 2 it is
/// just an empty layer-backed view that announces itself to the bridge when
/// it moves into a window, so the existing `createBrowserIfReady` flow can
/// trigger.
@MainActor
final class OSRRenderingView: NSView {
    /// Set by the bridge when the bridge instantiates the view. Used in
    /// later tasks to forward resize / paint / input events.
    weak var bridge: CEFBrowserBridge?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        // Layer-backed compositing target. Subsequent tasks will set
        // layer.contents to a CGImage produced from the OnPaint buffer.
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Bridge listens for this transition to know when it is safe to
        // create the browser (existing behaviour preserved from SetAsChild
        // era — though OSR doesn't strictly require it, it's a cheap signal).
        bridge?.containerViewDidMoveToWindow()
    }

    override var acceptsFirstResponder: Bool { true }

    override var isFlipped: Bool {
        // CEF reports coordinates in a top-left origin. Making the view
        // flipped means our subview / event math matches CEF's expectations
        // directly without per-event Y-flipping.
        true
    }
}
```

- [ ] **Step 2.2: Expose the new bridge entry point**

Modify `Sources/NativeBrowser/Chromium/CEFBridge.h`. The existing `@interface CEFBrowserBridge` block declares public methods. Add one method:

```objc
@interface CEFBrowserBridge : NSObject
@property (nonatomic, readonly) NSView *view;
@property (nonatomic, weak, nullable) id<CEFBrowserBridgeDelegate> delegate;

- (instancetype)initWithInitialURL:(NSString *)initialURL;
- (void)loadURL:(NSString *)url;
- (void)goBack;
- (void)goForward;
- (void)reload;
- (void)stopLoading;
- (void)close;

/// Invoked by OSRRenderingView when it moves into a window. Triggers the
/// deferred browser-creation path if all preconditions are now satisfied.
- (void)containerViewDidMoveToWindow;
@end
```

- [ ] **Step 2.3: Use `OSRRenderingView` in the bridge**

In `Sources/NativeBrowser/Chromium/CEFBridge.mm`:

Find the `@implementation CEFBrowserBridge` instance variables block:

```objc
@implementation CEFBrowserBridge {
    CEFContainerView *_view;
    ...
```

Change `_view`'s type:

```objc
@implementation CEFBrowserBridge {
    OSRRenderingView *_view;
    ...
```

`OSRRenderingView` is a Swift class; since this is `CEFBridge.mm` compiled inside the same Swift module via the `-import-objc-header` bridging header, Obj-C++ doesn't see Swift types by default. The simplest fix is to forward-declare the class as `NSView`-typed and access it by selectors at runtime. For Task 2, declare it as `NSView *_view` and cast where needed.

Replace the ivar with:

```objc
@implementation CEFBrowserBridge {
    NSView<NSObject> *_view;  // actually an OSRRenderingView at runtime
    CefRefPtr<NativeBrowserClient> _client;
    CefRefPtr<CefBrowser> _browser;
    NSString *_pendingURL;
    BOOL _creating;
    BOOL _closing;
}
```

In `-initWithInitialURL:`, replace the `CEFContainerView` allocation. Find:

```objc
    _view = [[CEFContainerView alloc] initWithFrame:NSRectFromCGRect(CGRectMake(0, 0, 1, 1))];
    _view.bridge = self;
    _view.wantsLayer = YES;
    _view.autoresizesSubviews = YES;
```

Replace with (note: the Swift class name from Obj-C is mangled but accessible via `NSClassFromString`):

```objc
    Class osrViewClass = NSClassFromString(@"NativeBrowser.OSRRenderingView");
    NSAssert(osrViewClass != Nil, @"OSRRenderingView Swift class not found; check build.sh includes it");
    _view = [[osrViewClass alloc] initWithFrame:NSMakeRect(0, 0, 1, 1)];
    [_view setValue:self forKey:@"bridge"];
```

Add the new method anywhere in `@implementation CEFBrowserBridge`:

```objc
- (void)containerViewDidMoveToWindow {
    [self createBrowserIfReady];
}
```

- [ ] **Step 2.4: Add `OSRRenderingView.swift` to the build**

Modify `scripts/build.sh`. Find the `swiftc` command in the `--with-cef` branch. The current source-file argument list is:

```bash
    "$ROOT_DIR/Sources/NativeBrowser/Core/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/BrowserHosting.swift" \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/EmptyBrowserHost.swift" \
    "$CHROMIUM_HOST" \
    "$ROOT_DIR/Sources/NativeBrowser/UI/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/App/"*.swift \
```

Add the OSR view to the explicit list — insert after the `EmptyBrowserHost.swift` line:

```bash
    "$ROOT_DIR/Sources/NativeBrowser/Core/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/BrowserHosting.swift" \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/EmptyBrowserHost.swift" \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/OSRRenderingView.swift" \
    "$CHROMIUM_HOST" \
    "$ROOT_DIR/Sources/NativeBrowser/UI/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/App/"*.swift \
```

- [ ] **Step 2.5: Delete vestigial `CEFContainerView`**

In `CEFBridge.mm`, find and delete the entire `CEFContainerView` declaration + implementation:

```objc
@interface CEFContainerView : NSView
@property (nonatomic, weak) CEFBrowserBridge *bridge;
@end

@implementation CEFContainerView
- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    [self.bridge createBrowserIfReady];
}

- (void)layout {
    [super layout];
    [self.bridge createBrowserIfReady];
    [self.bridge resizeBrowser];
}
@end
```

Delete the entire block. Replace nothing — `OSRRenderingView` is the replacement.

Also remove the now-orphaned forward declaration if there is one:

```objc
- (void)createBrowserIfReady;
```

This is in an interior `@interface CEFBrowserBridge ()` extension near the top of the file. Keep `createBrowserIfReady` itself; just keep the existing forward decl, no change needed.

- [ ] **Step 2.6: Build**

```bash
./scripts/build.sh --with-cef
```

Expected: `BUILD OK`. If swiftc complains about not finding `CEFBrowserBridge` from `OSRRenderingView.swift`, verify the existing bridging header (`-import-objc-header "$ROOT_DIR/Sources/NativeBrowser/Chromium/CEFBridge.h"`) is still in the swiftc invocation. It is — we did not touch that line.

If Obj-C++ complains about `OSRRenderingView` symbol, recall that we use `NSClassFromString` and `NSView` typing in Step 2.3 — Obj-C++ does not need to know Swift's symbol layout.

- [ ] **Step 2.7: Smoke-test**

```bash
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
"./Build/NativeBrowser.app/Contents/MacOS/NativeBrowser" > /tmp/native.out 2>&1 &
sleep 6
ps -ef | grep "NativeBrowser Helper" | grep -v grep | grep -oE -- '--type=[a-z-]+' | sort | uniq -c
grep -E "OnPaint|context initialized|OnAfterCreated" /tmp/native.out | head -5
pkill -f NativeBrowser.app
```

Expected: still see `--type=renderer`; still see at least one `OnPaint` log line. Window will be blank (no paint plumbing yet) — that's expected.

If `--type=renderer` disappeared, Task 2 broke something; do not commit. Most likely culprit: `NSClassFromString` returning nil → bridge can't create view. Check the bundle's runtime-class name: it should be `NativeBrowser.OSRRenderingView` (module name + class name).

- [ ] **Step 2.8: Commit**

```bash
git add Sources/NativeBrowser/Chromium/OSRRenderingView.swift \
        Sources/NativeBrowser/Chromium/CEFBridge.h \
        Sources/NativeBrowser/Chromium/CEFBridge.mm \
        scripts/build.sh
git commit -m "Introduce OSRRenderingView Swift NSView

Layer-backed, flipped, acceptsFirstResponder. Bridge instantiates it via
NSClassFromString and routes containerViewDidMoveToWindow back through
the existing createBrowserIfReady deferred path. Vestigial
CEFContainerView Obj-C class deleted.

No paint or input yet — those land in Tasks 3+. Window is blank; renderer
subprocess still spawns; build green.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 3: Wire `OnPaint` → `CALayer.contents` (page becomes visible)

**Goal of this task:** Get pixels on screen. After this task, `apple.com` actually renders in the window — possibly with wrong scaling on Retina (Task 4 fixes that). No interactivity yet.

**Files:**
- Modify: `Sources/NativeBrowser/Chromium/OSRRenderingView.swift`
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.h`
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.mm`

### Steps

- [ ] **Step 3.1: Add the paint delivery method on `OSRRenderingView`**

In `OSRRenderingView.swift`, add this method to the class:

```swift
    /// Called from CEFBrowserBridge on the main thread when a new pixel
    /// buffer arrives from CefRenderHandler::OnPaint.
    ///
    /// `buffer` is BGRA8 packed, row-major, no padding. The pointer is owned
    /// by Chromium and must not be retained — the bridge has already copied
    /// it into a Data before calling us, so it is now safe to keep.
    @objc
    func updatePaint(_ data: Data, width: Int, height: Int) {
        guard width > 0, height > 0, data.count >= width * height * 4 else {
            return
        }

        // Build a CGImage that references the Data's bytes. The Data is
        // retained by the dataProvider release callback until the CGImage
        // is gone, so the bytes outlive the CGImage.
        let bytesPerRow = width * 4
        let dataRef = data as CFData

        guard let provider = CGDataProvider(data: dataRef) else { return }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        // BGRA8888 = little-endian, premultiplied first (alpha first when
        // viewed big-endian). Chromium uses kBGRA_8888 which on little-endian
        // ARM64 is byte order B, G, R, A in memory.
        let bitmapInfo: CGBitmapInfo = [
            CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue),
            .byteOrder32Little,
        ]

        guard let cgImage = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) else { return }

        // Direct layer-content assignment — CoreAnimation handles the
        // compositing without going through drawRect. Faster than
        // -lockFocus drawing and avoids triggering repaints.
        layer?.contents = cgImage
    }
```

- [ ] **Step 3.2: Declare the bridge → view path on `CEFBrowserBridge`**

In `CEFBridge.h`, add to the `CEFBrowserBridge` interface block (after `containerViewDidMoveToWindow`):

```objc
/// Invoked from CefRenderHandler::OnPaint on the main thread. The bridge
/// copies the incoming buffer and forwards to the view via -[OSRRenderingView
/// updatePaint:width:height:]. Exposed in the header only so the
/// CefRenderHandler bridging code in CEFBridge.mm can reach it.
- (void)deliverPaintBuffer:(const void *)buffer
                     width:(int)width
                    height:(int)height;
```

- [ ] **Step 3.3: Implement `deliverPaintBuffer` and wire `OnPaint`**

In `CEFBridge.mm`, add to `@implementation CEFBrowserBridge`:

```objc
- (void)deliverPaintBuffer:(const void *)buffer
                     width:(int)width
                    height:(int)height {
    if (buffer == NULL || width <= 0 || height <= 0) {
        return;
    }
    // Chromium owns `buffer` only for the duration of OnPaint. Copy now so
    // it is safe to hold; the Data is then handed off to the Swift view.
    NSUInteger bytes = (NSUInteger)width * (NSUInteger)height * 4;
    NSData *payload = [NSData dataWithBytes:buffer length:bytes];
    NSView *viewLocal = _view;
    // We are already on the main thread when this is dispatched from
    // OnPaint via DispatchToMain, but be defensive in case future code
    // paths call us off-main.
    if ([NSThread isMainThread]) {
        [viewLocal performSelector:@selector(updatePaint:width:height:)
                        withObject:payload
                        withObject:nil];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [viewLocal performSelector:@selector(updatePaint:width:height:)
                            withObject:payload
                            withObject:nil];
        });
    }
}
```

Note: `performSelector:withObject:withObject:` won't pass primitive `int` args. Replace the call above with a direct NSInvocation, or simpler — add a small Obj-C trampoline. Use this instead:

```objc
- (void)deliverPaintBuffer:(const void *)buffer
                     width:(int)width
                    height:(int)height {
    if (buffer == NULL || width <= 0 || height <= 0) {
        return;
    }
    NSUInteger bytes = (NSUInteger)width * (NSUInteger)height * 4;
    NSData *payload = [NSData dataWithBytes:buffer length:bytes];
    NSView *viewLocal = _view;
    int w = width, h = height;
    dispatch_block_t apply = ^{
        SEL sel = NSSelectorFromString(@"updatePaint:width:height:");
        if (![viewLocal respondsToSelector:sel]) {
            return;
        }
        NSMethodSignature *sig = [viewLocal methodSignatureForSelector:sel];
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        inv.target = viewLocal;
        inv.selector = sel;
        [inv setArgument:&payload atIndex:2];
        [inv setArgument:&w atIndex:3];
        [inv setArgument:&h atIndex:4];
        [inv invoke];
    };
    if ([NSThread isMainThread]) {
        apply();
    } else {
        dispatch_async(dispatch_get_main_queue(), apply);
    }
}
```

In the `NativeBrowserClient::OnPaint` override (from Task 1.2), replace the placeholder body with:

```cpp
    void OnPaint(CefRefPtr<CefBrowser> browser,
                 PaintElementType type,
                 const RectList& dirtyRects,
                 const void* buffer,
                 int width,
                 int height) override {
        if (type != PET_VIEW) {
            // PET_POPUP is for DOM popups (e.g. <select>) — deferred per spec.
            return;
        }
        DispatchToBridge(^(CEFBrowserBridge *bridge) {
            [bridge deliverPaintBuffer:buffer width:width height:height];
        });
    }
```

Important: `DispatchToBridge` runs the block on the main thread but **after returning from OnPaint**, by which time `buffer` is no longer valid. The fix: copy inside OnPaint synchronously, then dispatch the copy. Replace the override body with:

```cpp
    void OnPaint(CefRefPtr<CefBrowser> browser,
                 PaintElementType type,
                 const RectList& dirtyRects,
                 const void* buffer,
                 int width,
                 int height) override {
        if (type != PET_VIEW) {
            return;
        }
        // Copy now — `buffer` is owned by Chromium and only valid for the
        // duration of this call. Wrap into NSData; the bridge will hand
        // that off to the Swift view.
        NSUInteger bytes = (NSUInteger)width * (NSUInteger)height * 4;
        NSData *payload = [NSData dataWithBytes:buffer length:bytes];
        int w = width, h = height;
        DispatchToBridge(^(CEFBrowserBridge *bridge) {
            [bridge deliverPaintBuffer:payload.bytes width:w height:h];
            // Hold `payload` until bridge's invocation has copied it again
            // (deliverPaintBuffer makes a second copy into NSData; this is
            // wasteful but Task 3 prioritises correctness over perf).
            (void)payload;
        });
    }
```

(`OnPaint` doesn't capture `payload` retain because blocks copy `NSData *` by retain. The `(void)payload` is a no-op that keeps the variable in scope for clarity.)

- [ ] **Step 3.4: Build**

```bash
./scripts/build.sh --with-cef
```

Expected: `BUILD OK`.

- [ ] **Step 3.5: Smoke-test pixel arrival**

```bash
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
"./Build/NativeBrowser.app/Contents/MacOS/NativeBrowser" > /tmp/native.out 2>&1 &
sleep 8
ps -ef | grep "NativeBrowser Helper" | grep -v grep | grep -oE -- '--type=[a-z-]+' | sort | uniq -c
echo "---"
grep "OnPaint" /tmp/native.out | wc -l
```

Expected:
- `--type=renderer` present
- More than one `OnPaint` log line (page renders → many paints; if frame-throttled by Task 1's `counter < 3` filter you only see 3, that's fine for now)

**Visually inspect the window**: switch to the NativeBrowser app. You should see `apple.com` actually rendered. Likely at non-Retina scale (small, blurry on Retina) — that's Task 4.

If window is still blank but renderer is spawning + OnPaint is firing:
- Check `layer?.contents` assignment by adding a temporary `print("painted \(width)x\(height)")` in `updatePaint`
- Check the bitmap byte order; if colors look swapped (red where blue should be), Chromium's BGRA may need different `bitmapInfo` flags

Kill app:
```bash
pkill -f NativeBrowser.app
```

- [ ] **Step 3.6: Commit**

```bash
git add Sources/NativeBrowser/Chromium/OSRRenderingView.swift \
        Sources/NativeBrowser/Chromium/CEFBridge.h \
        Sources/NativeBrowser/Chromium/CEFBridge.mm
git commit -m "OSR paint pipeline: page becomes visible

OnPaint copies the BGRA buffer into NSData synchronously before dispatch
(buffer is only valid for the duration of the callback), then delivers
to OSRRenderingView which builds a CGImage with byteOrder32Little +
premultipliedFirst and assigns it to layer.contents directly.

HiDPI is not yet correct; Retina text will look soft. Fixed in Task 4.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 4: HiDPI / Retina correctness

**Goal of this task:** Pixel-perfect rendering on Retina displays. Chromium gets told the real `device_scale_factor`, paints at 2× resolution, and we render the 2×-sized buffer back at logical (DIP) size by setting `layer.contentsScale`.

**Files:**
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.mm`
- Modify: `Sources/NativeBrowser/Chromium/OSRRenderingView.swift`

### Steps

- [ ] **Step 4.1: Have `GetViewRect` return real bounds**

In `CEFBridge.mm`, find the `GetViewRect` override added in Task 1.2 with the hardcoded `CefRect(0, 0, 1180, 694)`. Replace:

```cpp
    void GetViewRect(CefRefPtr<CefBrowser> browser, CefRect& rect) override {
        // Hardcoded for Task 1; replaced in Task 4 with view bounds.
        rect = CefRect(0, 0, 1180, 694);
    }
```

with:

```cpp
    void GetViewRect(CefRefPtr<CefBrowser> browser, CefRect& rect) override {
        // Logical (DIP) bounds — CEF multiplies by device_scale_factor from
        // GetScreenInfo to get the pixel buffer size for OnPaint.
        __block CefRect result = CefRect(0, 0, 800, 600);  // fallback
        dispatch_sync(dispatch_get_main_queue(), ^{
            if (!bridge_) {
                return;
            }
            NSView *view = bridge_.view;
            NSRect bounds = view.bounds;
            result = CefRect(0, 0,
                             MAX(1, static_cast<int>(NSWidth(bounds))),
                             MAX(1, static_cast<int>(NSHeight(bounds))));
        });
        rect = result;
    }
```

**Warning**: `GetViewRect` may be called from CEF's UI thread, not the main thread. The `dispatch_sync` to the main queue is required for safe `NSView` access. If `GetViewRect` is ever called *on* the main thread (rare but possible), `dispatch_sync` will deadlock. Guard against it:

```cpp
    void GetViewRect(CefRefPtr<CefBrowser> browser, CefRect& rect) override {
        __block CefRect result = CefRect(0, 0, 800, 600);
        dispatch_block_t fetch = ^{
            if (!bridge_) {
                return;
            }
            NSView *view = bridge_.view;
            NSRect bounds = view.bounds;
            result = CefRect(0, 0,
                             MAX(1, static_cast<int>(NSWidth(bounds))),
                             MAX(1, static_cast<int>(NSHeight(bounds))));
        };
        if ([NSThread isMainThread]) {
            fetch();
        } else {
            dispatch_sync(dispatch_get_main_queue(), fetch);
        }
        rect = result;
    }
```

- [ ] **Step 4.2: Implement `GetScreenInfo`**

In the same `NativeBrowserClient` class body (still in `CEFBridge.mm`), add a new override:

```cpp
    bool GetScreenInfo(CefRefPtr<CefBrowser> browser, CefScreenInfo& info) override {
        __block CGFloat scale = 1.0;
        __block CefRect bounds = CefRect(0, 0, 1920, 1080);
        dispatch_block_t fetch = ^{
            if (!bridge_) {
                return;
            }
            NSView *view = bridge_.view;
            NSWindow *window = view.window;
            if (window) {
                scale = window.backingScaleFactor;
            } else {
                scale = [NSScreen mainScreen].backingScaleFactor;
            }
            NSRect screenFrame = ([NSScreen mainScreen] ?: NSScreen.screens.firstObject).frame;
            bounds = CefRect(0, 0,
                             static_cast<int>(screenFrame.size.width),
                             static_cast<int>(screenFrame.size.height));
        };
        if ([NSThread isMainThread]) {
            fetch();
        } else {
            dispatch_sync(dispatch_get_main_queue(), fetch);
        }

        info.device_scale_factor = static_cast<float>(scale);
        info.depth = 24;
        info.depth_per_component = 8;
        info.is_monochrome = 0;
        info.rect = bounds;
        info.available_rect = bounds;
        return true;
    }
```

Add `#include` for `cef_screen_info.h` near the top of `CEFBridge.mm`:

```cpp
#include "include/internal/cef_types_wrappers.h"  // CefScreenInfo
```

(`CefScreenInfo` is typedef'd from `cef_screen_info_t` and exposed via the wrappers header. If that include path is wrong, look for `cef_screen_info.h` directly.)

- [ ] **Step 4.3: Match the layer's contentsScale to the screen**

In `OSRRenderingView.swift`, add to the class:

```swift
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 1.0
        layer?.contentsScale = scale
        // Tell the bridge so CEF can re-paint at the new scale.
        bridge?.didChangeBackingScale()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let scale = window?.backingScaleFactor ?? 1.0
        layer?.contentsScale = scale
        bridge?.containerViewDidMoveToWindow()
    }
```

Remove the previous standalone `viewDidMoveToWindow` from Task 2 — replace with the version above (it now also sets `contentsScale`).

- [ ] **Step 4.4: Add the bridge entry point for backing-scale changes**

In `CEFBridge.h`, append to `@interface CEFBrowserBridge`:

```objc
/// Invoked when the host window's backingScaleFactor changes (e.g. window
/// dragged to a different display). The bridge asks CEF to re-emit
/// GetScreenInfo by calling NotifyScreenInfoChanged.
- (void)didChangeBackingScale;
```

In `CEFBridge.mm`, add the implementation:

```objc
- (void)didChangeBackingScale {
    if (!_browser) {
        return;
    }
    _browser->GetHost()->NotifyScreenInfoChanged();
    _browser->GetHost()->WasResized();
}
```

- [ ] **Step 4.5: Build**

```bash
./scripts/build.sh --with-cef
```

Expected: `BUILD OK`. If `cef_screen_info.h` include is wrong, the linker error will point you at the right path under `Vendor/CEF/current/include/`.

- [ ] **Step 4.6: Visual smoke test on Retina**

```bash
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
"./Build/NativeBrowser.app/Contents/MacOS/NativeBrowser" > /tmp/native.out 2>&1 &
sleep 7
```

Switch to the window. Compare the text sharpness of `apple.com` with Safari's render of the same URL. Text should be crisp, not 2× upscaled / blurry. If it still looks blurry:

- Confirm `info.device_scale_factor` is being set to 2.0 (add temporary `NSLog` in `GetScreenInfo`)
- Confirm `layer.contentsScale` is also 2.0 (add a temp `print` in `viewDidChangeBackingProperties`)
- The OnPaint width/height should be roughly 2× the view bounds — verify by logging in OnPaint

Kill the app.

- [ ] **Step 4.7: Commit**

```bash
git add Sources/NativeBrowser/Chromium/CEFBridge.mm Sources/NativeBrowser/Chromium/CEFBridge.h \
        Sources/NativeBrowser/Chromium/OSRRenderingView.swift
git commit -m "OSR: HiDPI / Retina correctness via GetViewRect + GetScreenInfo

GetViewRect reports DIP size by reading the view bounds; GetScreenInfo
reports the window's backingScaleFactor so Chromium paints at the right
pixel density. The OSRRenderingView sets its layer.contentsScale to
match, so the painted CGImage is rendered at logical size rather than
2x. Backing-scale changes (multi-display moves) notify CEF via
NotifyScreenInfoChanged + WasResized.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 5: Resize support

**Goal of this task:** Dragging the window edges actually reflows the page. After this task, `WasResized` fires at the right times and `GetViewRect` reports current bounds.

**Files:**
- Modify: `Sources/NativeBrowser/Chromium/OSRRenderingView.swift`
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.h`
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.mm`

### Steps

- [ ] **Step 5.1: Notify bridge on view resize**

In `OSRRenderingView.swift`, add:

```swift
    override func setFrameSize(_ newSize: NSSize) {
        let oldSize = frame.size
        super.setFrameSize(newSize)
        if newSize != oldSize {
            bridge?.didResize()
        }
    }
```

- [ ] **Step 5.2: Declare and implement the bridge entry point**

In `CEFBridge.h`, append:

```objc
/// Invoked from OSRRenderingView when its frame size changes. The bridge
/// tells CEF the viewport changed; CEF then queries GetViewRect again and
/// schedules a new OnPaint.
- (void)didResize;
```

In `CEFBridge.mm`, add:

```objc
- (void)didResize {
    if (!_browser) {
        return;
    }
    _browser->GetHost()->WasResized();
}
```

- [ ] **Step 5.3: Build**

```bash
./scripts/build.sh --with-cef
```

Expected: `BUILD OK`.

- [ ] **Step 5.4: Manual smoke-test**

```bash
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
"./Build/NativeBrowser.app/Contents/MacOS/NativeBrowser" > /tmp/native.out 2>&1 &
sleep 6
```

In the running app:

1. Wait for `apple.com` to render
2. Drag the **right edge** of the window outward to widen it
3. The page should reflow: hero image gets wider, nav rearranges as needed
4. Drag back to narrow — page reflows back
5. Try **resizing very fast** — there may be transient blank frames between paints, that's acceptable

If the page does NOT reflow but the window does:
- Verify `setFrameSize` is being called (add a temporary print)
- Verify `WasResized` is being invoked (add `NSLog(@"WasResized");` in `didResize`)
- Check `GetViewRect` is now reading the *new* bounds (it should — it reads `_view.bounds` each call)

Kill app.

- [ ] **Step 5.5: Commit**

```bash
git add Sources/NativeBrowser/Chromium/CEFBridge.mm Sources/NativeBrowser/Chromium/CEFBridge.h \
        Sources/NativeBrowser/Chromium/OSRRenderingView.swift
git commit -m "OSR: window resize reflows the page

setFrameSize on OSRRenderingView calls back into the bridge, which calls
CefBrowserHost::WasResized. CEF then calls GetViewRect, picks up the
new bounds, and schedules paints at the new size.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 6: Mouse input — click, move, scroll

**Goal of this task:** Clicking a link navigates. Clicking a form field focuses it. Trackpad scroll scrolls the page. After this task, the page is *interactive* with the mouse.

**Files:**
- Modify: `Sources/NativeBrowser/Chromium/OSRRenderingView.swift`
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.h`
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.mm`

### Steps

- [ ] **Step 6.1: Declare mouse forwarding methods on the bridge**

In `CEFBridge.h`, append to `@interface CEFBrowserBridge`:

```objc
/// Mouse input forwarding. Coordinates are view-local in DIP (since the
/// view is flipped, the y axis already matches CEF's top-left origin).
- (void)sendMouseMoveTo:(CGPoint)point modifiers:(uint32_t)modifiers leaving:(BOOL)leaving;
- (void)sendMouseClickAt:(CGPoint)point
                  button:(int)button
                  isDown:(BOOL)isDown
              clickCount:(int)clickCount
               modifiers:(uint32_t)modifiers;
- (void)sendMouseWheelAt:(CGPoint)point deltaX:(int)deltaX deltaY:(int)deltaY;
```

Button values: `0 = left`, `1 = middle`, `2 = right` (matches `cef_mouse_button_type_t`).

- [ ] **Step 6.2: Implement mouse forwarding in the bridge**

In `CEFBridge.mm`, near the top with the other includes, add:

```cpp
#include "include/cef_browser.h"  // (already there)
```

(Verify it's already included; the host needs `CefBrowserHost::SendMouseClickEvent` etc.)

Add to `@implementation CEFBrowserBridge`:

```objc
- (void)sendMouseMoveTo:(CGPoint)point modifiers:(uint32_t)modifiers leaving:(BOOL)leaving {
    if (!_browser) { return; }
    CefMouseEvent ev;
    ev.x = static_cast<int>(point.x);
    ev.y = static_cast<int>(point.y);
    ev.modifiers = modifiers;
    _browser->GetHost()->SendMouseMoveEvent(ev, leaving ? true : false);
}

- (void)sendMouseClickAt:(CGPoint)point
                  button:(int)button
                  isDown:(BOOL)isDown
              clickCount:(int)clickCount
               modifiers:(uint32_t)modifiers {
    if (!_browser) { return; }
    CefMouseEvent ev;
    ev.x = static_cast<int>(point.x);
    ev.y = static_cast<int>(point.y);
    ev.modifiers = modifiers;
    cef_mouse_button_type_t cefButton = MBT_LEFT;
    if (button == 1) cefButton = MBT_MIDDLE;
    else if (button == 2) cefButton = MBT_RIGHT;
    _browser->GetHost()->SendMouseClickEvent(ev, cefButton, isDown ? false : true, clickCount);
}

- (void)sendMouseWheelAt:(CGPoint)point deltaX:(int)deltaX deltaY:(int)deltaY {
    if (!_browser) { return; }
    CefMouseEvent ev;
    ev.x = static_cast<int>(point.x);
    ev.y = static_cast<int>(point.y);
    _browser->GetHost()->SendMouseWheelEvent(ev, deltaX, deltaY);
}
```

Note on `SendMouseClickEvent`'s third argument: it is `mouseUp` — a `bool` that is `true` for mouse-up events and `false` for mouse-down. Our `isDown` parameter is the inverse; the `isDown ? false : true` mapping above is correct.

- [ ] **Step 6.3: Add NSEvent → modifier flag translation**

In `OSRRenderingView.swift`, add a private helper:

```swift
    /// CEF EVENTFLAG_* values from cef_types.h
    private struct CefEventFlags {
        static let capsLockOn: UInt32   = 1 << 0
        static let shiftDown: UInt32    = 1 << 1
        static let controlDown: UInt32  = 1 << 2
        static let altDown: UInt32      = 1 << 3
        static let leftMouseButton: UInt32  = 1 << 4
        static let middleMouseButton: UInt32 = 1 << 5
        static let rightMouseButton: UInt32 = 1 << 6
        static let commandDown: UInt32  = 1 << 7
        static let numLockOn: UInt32    = 1 << 8
        static let isKeyPad: UInt32     = 1 << 9
        static let isLeft: UInt32       = 1 << 10
        static let isRight: UInt32      = 1 << 11
    }

    private func cefModifiers(from event: NSEvent) -> UInt32 {
        var flags: UInt32 = 0
        let m = event.modifierFlags
        if m.contains(.capsLock) { flags |= CefEventFlags.capsLockOn }
        if m.contains(.shift)    { flags |= CefEventFlags.shiftDown }
        if m.contains(.control)  { flags |= CefEventFlags.controlDown }
        if m.contains(.option)   { flags |= CefEventFlags.altDown }
        if m.contains(.command)  { flags |= CefEventFlags.commandDown }
        let buttons = NSEvent.pressedMouseButtons
        if (buttons & 1)  != 0 { flags |= CefEventFlags.leftMouseButton }
        if (buttons & 2)  != 0 { flags |= CefEventFlags.rightMouseButton }
        if (buttons & 4)  != 0 { flags |= CefEventFlags.middleMouseButton }
        return flags
    }

    private func locationInFlippedView(_ event: NSEvent) -> CGPoint {
        // isFlipped == true on this view; convertPoint already gives us
        // top-left-origin coordinates that match CEF's expectations.
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: p.x, y: p.y)
    }
```

- [ ] **Step 6.4: Override mouse event methods**

Add these overrides to `OSRRenderingView`:

```swift
    override func mouseDown(with event: NSEvent) {
        let p = locationInFlippedView(event)
        bridge?.sendMouseClick(at: p, button: 0, isDown: true,
                               clickCount: Int32(event.clickCount),
                               modifiers: cefModifiers(from: event))
    }

    override func mouseUp(with event: NSEvent) {
        let p = locationInFlippedView(event)
        bridge?.sendMouseClick(at: p, button: 0, isDown: false,
                               clickCount: Int32(event.clickCount),
                               modifiers: cefModifiers(from: event))
    }

    override func rightMouseDown(with event: NSEvent) {
        let p = locationInFlippedView(event)
        bridge?.sendMouseClick(at: p, button: 2, isDown: true,
                               clickCount: Int32(event.clickCount),
                               modifiers: cefModifiers(from: event))
    }

    override func rightMouseUp(with event: NSEvent) {
        let p = locationInFlippedView(event)
        bridge?.sendMouseClick(at: p, button: 2, isDown: false,
                               clickCount: Int32(event.clickCount),
                               modifiers: cefModifiers(from: event))
    }

    override func otherMouseDown(with event: NSEvent) {
        let p = locationInFlippedView(event)
        bridge?.sendMouseClick(at: p, button: 1, isDown: true,
                               clickCount: Int32(event.clickCount),
                               modifiers: cefModifiers(from: event))
    }

    override func otherMouseUp(with event: NSEvent) {
        let p = locationInFlippedView(event)
        bridge?.sendMouseClick(at: p, button: 1, isDown: false,
                               clickCount: Int32(event.clickCount),
                               modifiers: cefModifiers(from: event))
    }

    override func mouseMoved(with event: NSEvent) {
        let p = locationInFlippedView(event)
        bridge?.sendMouseMove(to: p, modifiers: cefModifiers(from: event), leaving: false)
    }

    override func mouseDragged(with event: NSEvent) {
        let p = locationInFlippedView(event)
        bridge?.sendMouseMove(to: p, modifiers: cefModifiers(from: event), leaving: false)
    }

    override func mouseExited(with event: NSEvent) {
        let p = locationInFlippedView(event)
        bridge?.sendMouseMove(to: p, modifiers: cefModifiers(from: event), leaving: true)
    }

    override func scrollWheel(with event: NSEvent) {
        let p = locationInFlippedView(event)
        // macOS reports scroll deltas in points; CEF expects pixels-ish.
        // 40 is a typical line height factor used by cefclient's osr_window_mac.
        let scaleY: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 40.0
        let scaleX: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 40.0
        let deltaX = Int32(event.scrollingDeltaX * scaleX)
        let deltaY = Int32(event.scrollingDeltaY * scaleY)
        bridge?.sendMouseWheel(at: p, deltaX: deltaX, deltaY: deltaY)
    }
```

Swift sees the Obj-C selectors with their Swiftified names. The bridge's `-sendMouseMoveTo:modifiers:leaving:` becomes `sendMouseMove(to:modifiers:leaving:)`. Use that exact spelling. If Swift complains about not finding the method, check the `.h` selector name maps via `NS_SWIFT_NAME` if needed — but for these names the auto-mapping should work.

- [ ] **Step 6.5: Enable mouse-tracking so `mouseMoved` fires**

Add to `OSRRenderingView`:

```swift
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let opts: NSTrackingArea.Options = [
            .activeInKeyWindow,
            .mouseEnteredAndExited,
            .mouseMoved,
            .inVisibleRect,
        ]
        let area = NSTrackingArea(rect: .zero, options: opts, owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }
```

- [ ] **Step 6.6: Build**

```bash
./scripts/build.sh --with-cef
```

Expected: `BUILD OK`.

- [ ] **Step 6.7: Interactive smoke test**

```bash
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
"./Build/NativeBrowser.app/Contents/MacOS/NativeBrowser" > /tmp/native.out 2>&1 &
sleep 6
```

In the running app:

1. Hover over a link on `apple.com`. The link should highlight (CSS `:hover`) — proves `mouseMoved` is forwarding
2. Click a top-nav link (e.g. "Mac"). The page should navigate
3. Scroll with two-finger trackpad gesture. Page scrolls
4. Scroll with mouse wheel (if available). Page scrolls
5. Right-click anywhere. Nothing visible should happen yet (context menu is deferred), but you should not crash

If click misses links by a few pixels — check the coordinate flip. The view is `isFlipped = true` so `convert(event.locationInWindow, from: nil)` should be in top-left coords. If the click is way off, the y coord is flipped — re-read Step 6.3's `locationInFlippedView`.

Kill app.

- [ ] **Step 6.8: Commit**

```bash
git add Sources/NativeBrowser/Chromium/OSRRenderingView.swift \
        Sources/NativeBrowser/Chromium/CEFBridge.h \
        Sources/NativeBrowser/Chromium/CEFBridge.mm
git commit -m "OSR: mouse input forwarding (click, move, scroll)

NSEvent gets translated by OSRRenderingView into CefMouseEvent and
delivered to CefBrowserHost::SendMouseClickEvent / SendMouseMoveEvent /
SendMouseWheelEvent. Tracking area enables mouseMoved delivery. Modifier
flags map to the EVENTFLAG_* constants from cef_types.h. View is flipped
so view-local coordinates already match CEF's top-left origin.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 7: Keyboard input

**Goal of this task:** Typing into search boxes and form fields works. ASCII characters, arrow keys, return, delete, basic modifier combos. **Not in scope**: IME (Chinese / Japanese input methods) — deferred per spec.

**Files:**
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.h`
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.mm`
- Modify: `Sources/NativeBrowser/Chromium/OSRRenderingView.swift`

### Steps

- [ ] **Step 7.1: Declare key forwarding on bridge**

In `CEFBridge.h`, append:

```objc
/// Key event types matching cef_key_event_type_t.
typedef NS_ENUM(NSInteger, CEFKeyEventKind) {
    CEFKeyEventRawKeyDown = 0,
    CEFKeyEventKeyDown    = 1,
    CEFKeyEventKeyUp      = 2,
    CEFKeyEventChar       = 3,
};

/// Forward a key event to Chromium. `character` and `unmodifiedCharacter` are
/// the UTF-16 code units (16-bit) of the typed character; for non-printing
/// keys (arrows, delete) use 0. `nativeKeyCode` is NSEvent.keyCode.
- (void)sendKeyEvent:(CEFKeyEventKind)kind
           character:(uint16_t)character
unmodifiedCharacter:(uint16_t)unmodifiedCharacter
       nativeKeyCode:(int)nativeKeyCode
          windowsKeyCode:(int)windowsKeyCode
           modifiers:(uint32_t)modifiers
       isSystemKey:(BOOL)isSystemKey;
```

- [ ] **Step 7.2: Implement key forwarding**

In `CEFBridge.mm`, add to `@implementation CEFBrowserBridge`:

```objc
- (void)sendKeyEvent:(CEFKeyEventKind)kind
           character:(uint16_t)character
unmodifiedCharacter:(uint16_t)unmodifiedCharacter
       nativeKeyCode:(int)nativeKeyCode
      windowsKeyCode:(int)windowsKeyCode
           modifiers:(uint32_t)modifiers
       isSystemKey:(BOOL)isSystemKey {
    if (!_browser) { return; }
    CefKeyEvent ev;
    switch (kind) {
        case CEFKeyEventRawKeyDown: ev.type = KEYEVENT_RAWKEYDOWN; break;
        case CEFKeyEventKeyDown:    ev.type = KEYEVENT_KEYDOWN;    break;
        case CEFKeyEventKeyUp:      ev.type = KEYEVENT_KEYUP;      break;
        case CEFKeyEventChar:       ev.type = KEYEVENT_CHAR;       break;
    }
    ev.character = character;
    ev.unmodified_character = unmodifiedCharacter;
    ev.native_key_code = nativeKeyCode;
    ev.windows_key_code = windowsKeyCode;
    ev.modifiers = modifiers;
    ev.is_system_key = isSystemKey ? true : false;
    ev.focus_on_editable_field = false;
    _browser->GetHost()->SendKeyEvent(ev);
}
```

- [ ] **Step 7.3: Translate NSEvent → CEF key events in OSRRenderingView**

Add to `OSRRenderingView.swift`:

```swift
    /// NSEvent.keyCode → Chromium Windows VKEY_* lookup. Covers the common
    /// keys; everything else falls through with the raw native code (which
    /// Chromium often handles correctly via native_key_code anyway).
    /// Source of truth: ui/events/keycodes/keyboard_codes.h
    private func windowsKeyCode(from event: NSEvent) -> Int32 {
        // Common cases — adapted from cefclient's osr_window_mac.mm.
        switch event.keyCode {
        case 0x33: return 0x08    // VKEY_BACK (delete)
        case 0x30: return 0x09    // VKEY_TAB
        case 0x24: return 0x0D    // VKEY_RETURN
        case 0x35: return 0x1B    // VKEY_ESCAPE
        case 0x31: return 0x20    // VKEY_SPACE
        case 0x7E: return 0x26    // VKEY_UP
        case 0x7D: return 0x28    // VKEY_DOWN
        case 0x7B: return 0x25    // VKEY_LEFT
        case 0x7C: return 0x27    // VKEY_RIGHT
        case 0x75: return 0x2E    // VKEY_DELETE (forward-delete)
        case 0x73: return 0x24    // VKEY_HOME
        case 0x77: return 0x23    // VKEY_END
        case 0x74: return 0x21    // VKEY_PRIOR (page up)
        case 0x79: return 0x22    // VKEY_NEXT  (page down)
        default:
            // For printable characters, use the uppercase ASCII as the
            // Windows VKEY (matches Chromium's expectation for letters /
            // digits).
            if let s = event.charactersIgnoringModifiers, let scalar = s.unicodeScalars.first {
                let upper = Character(scalar).uppercased()
                if let upperScalar = upper.unicodeScalars.first, upperScalar.value < 0x80 {
                    return Int32(upperScalar.value)
                }
            }
            return Int32(event.keyCode)
        }
    }

    private func firstUTF16(_ s: String?) -> UInt16 {
        guard let s = s, !s.isEmpty else { return 0 }
        return s.utf16.first ?? 0
    }
```

Add the key event overrides:

```swift
    override func keyDown(with event: NSEvent) {
        let modifiers = cefModifiers(from: event)
        let wvk = windowsKeyCode(from: event)
        let ch = firstUTF16(event.characters)
        let unmodCh = firstUTF16(event.charactersIgnoringModifiers)
        let isSystem = event.modifierFlags.contains(.command)

        // 1. RAWKEYDOWN: the raw key press
        bridge?.sendKeyEvent(.rawKeyDown,
                             character: 0,
                             unmodifiedCharacter: 0,
                             nativeKeyCode: Int32(event.keyCode),
                             windowsKeyCode: wvk,
                             modifiers: modifiers,
                             isSystemKey: isSystem)

        // 2. CHAR: the actual typed character. Chromium expects this as a
        //    separate event for text-input purposes.
        if ch != 0 {
            bridge?.sendKeyEvent(.char,
                                 character: ch,
                                 unmodifiedCharacter: unmodCh,
                                 nativeKeyCode: Int32(event.keyCode),
                                 windowsKeyCode: wvk,
                                 modifiers: modifiers,
                                 isSystemKey: isSystem)
        }
    }

    override func keyUp(with event: NSEvent) {
        bridge?.sendKeyEvent(.keyUp,
                             character: 0,
                             unmodifiedCharacter: 0,
                             nativeKeyCode: Int32(event.keyCode),
                             windowsKeyCode: windowsKeyCode(from: event),
                             modifiers: cefModifiers(from: event),
                             isSystemKey: event.modifierFlags.contains(.command))
    }

    override func flagsChanged(with event: NSEvent) {
        // Modifier-only presses (Shift, Cmd, etc.). Pass as RAWKEYDOWN so
        // Chromium tracks modifier state. No CHAR event.
        bridge?.sendKeyEvent(.rawKeyDown,
                             character: 0,
                             unmodifiedCharacter: 0,
                             nativeKeyCode: Int32(event.keyCode),
                             windowsKeyCode: 0,
                             modifiers: cefModifiers(from: event),
                             isSystemKey: false)
    }
```

- [ ] **Step 7.4: Become first responder on click**

To receive key events, the view must be first responder. Add to `OSRRenderingView`:

```swift
    override func mouseDown(with event: NSEvent) {
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        let p = locationInFlippedView(event)
        bridge?.sendMouseClick(at: p, button: 0, isDown: true,
                               clickCount: Int32(event.clickCount),
                               modifiers: cefModifiers(from: event))
    }
```

(This replaces the `mouseDown` from Task 6.4 — same body except for the `makeFirstResponder` line.)

- [ ] **Step 7.5: Build**

```bash
./scripts/build.sh --with-cef
```

Expected: `BUILD OK`. The Obj-C `NS_ENUM` for `CEFKeyEventKind` is auto-imported by Swift as `CEFKeyEventKind.rawKeyDown` / `.keyDown` / `.keyUp` / `.char`. The exact spelling depends on the prefix-stripping Swift does. If Swift cannot find `.rawKeyDown`, try `.CEFKeyEventRawKeyDown` instead and accept the ugly name (this is `NS_ENUM` Swiftification working differently than expected on this codebase).

- [ ] **Step 7.6: Interactive smoke test**

```bash
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
"./Build/NativeBrowser.app/Contents/MacOS/NativeBrowser" > /tmp/native.out 2>&1 &
sleep 6
```

In the running app:

1. On `apple.com`, click the search icon (top right). Search field appears
2. Click in the search field → it should focus (caret blinks)
3. Type `iPhone 17`. Letters should appear as you type
4. Press Backspace. Last char deletes
5. Press Return / Enter. Search submits and navigates
6. On the results page, press the **down arrow key**. Page should scroll down (or focus may shift, depending)
7. Cmd+L in the search field — should select all (browser key handling vs page key handling — this may or may not work; not a goal-blocker)

If keys don't reach the page at all but mouse works:
- Verify `window?.makeFirstResponder(self)` is called on click — add a temp `print("became first responder \(window?.firstResponder)")`
- Verify `keyDown` is being called — add `NSLog(@"keyDown");`
- Verify `sendKeyEvent` is being invoked

If keys reach but garbled (e.g., always uppercase, or wrong character):
- Check the `character` vs `unmodified_character` mapping in `firstUTF16`

Kill the app.

- [ ] **Step 7.7: Commit**

```bash
git add Sources/NativeBrowser/Chromium/CEFBridge.h \
        Sources/NativeBrowser/Chromium/CEFBridge.mm \
        Sources/NativeBrowser/Chromium/OSRRenderingView.swift
git commit -m "OSR: keyboard input forwarding (RAWKEYDOWN + CHAR + KEYUP)

NSEvent.keyCode mapped to Chromium VKEY_* via a small switch table for
arrows / enter / delete / tab / escape, fallback to uppercase ASCII for
printables. keyDown emits both RAWKEYDOWN (for shortcut detection) and
CHAR (for text insertion) per Chromium's event model. View becomes first
responder on click so the focused web element actually receives input.

IME / Chinese input is deferred per spec.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 8: MVP acceptance + cleanup + tests

**Goal of this task:** Run the full MVP acceptance checklist from the spec. Add a unit test for the modifier-flag translator. Update `README.md` to reflect the OSR architecture. Final commit.

**Files:**
- Create: `Tests/NativeBrowserTests/OSRInputTranslationTests.swift`
- Modify: `scripts/test.sh` (register the new test)
- Modify: `README.md`

### Steps

- [ ] **Step 8.1: Add an input-translation unit test**

Create `Tests/NativeBrowserTests/OSRInputTranslationTests.swift`. Since the modifier translation lives on `OSRRenderingView` as a private method, expose it via an extension marked `internal` for testing:

First, in `OSRRenderingView.swift`, change the `private` on `cefModifiers` to `internal` for testability:

```swift
    // package-private for unit tests
    func cefModifiers_testHook(from event: NSEvent) -> UInt32 {
        cefModifiers(from: event)
    }
```

(Keep the original `private func cefModifiers(from:)`; just expose a test trampoline.)

Then create the test file:

```swift
import AppKit
import Foundation

struct OSRInputTranslationTests {
    static func main() {
        let view = OSRRenderingView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))

        // Build a synthetic NSEvent with Shift + Cmd modifiers.
        let evt = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.shift, .command],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "a",
            charactersIgnoringModifiers: "a",
            isARepeat: false,
            keyCode: 0
        )!

        let flags = view.cefModifiers_testHook(from: evt)

        let SHIFT_DOWN: UInt32 = 1 << 1
        let COMMAND_DOWN: UInt32 = 1 << 7
        let expected = SHIFT_DOWN | COMMAND_DOWN

        guard (flags & expected) == expected else {
            fputs("FAIL: expected SHIFT|COMMAND in modifiers, got 0x\(String(flags, radix: 16))\n", stderr)
            exit(1)
        }
        // Verify no spurious flags from this minimal event.
        let extraneous = flags & ~(expected | (1 << 0))  // allow CAPS_LOCK fluctuation
        guard extraneous == 0 || extraneous == (1 << 0) else {
            fputs("FAIL: unexpected extra modifiers 0x\(String(flags, radix: 16))\n", stderr)
            exit(1)
        }

        print("OSRInputTranslationTests passed")
    }
}
```

- [ ] **Step 8.2: Register the new test in the test runner**

Read `Tests/NativeBrowserTests/URLNormalizerTests.swift` and `BrowserStateTests.swift` to see how they're invoked. Most likely `scripts/test.sh` runs each `*.swift` file as a separate Swift program.

Open `scripts/test.sh` and check the pattern. If the script compiles every `Tests/NativeBrowserTests/*.swift` into one binary, no change is needed. If it explicitly lists test files, append:

```bash
"$ROOT_DIR/Tests/NativeBrowserTests/OSRInputTranslationTests.swift" \
```

Then check that the script calls `OSRInputTranslationTests.main()` from a top-level dispatcher; if not, you may need to add the call to wherever `URLNormalizerTests.main()` is called.

If your test scripts use `@main` per file, add `@main` annotation to the test struct.

- [ ] **Step 8.3: Run the tests**

```bash
./scripts/test.sh
```

Expected: all three test files print "passed":
```
URLNormalizerTests passed
BrowserStateTests passed
OSRInputTranslationTests passed
```

- [ ] **Step 8.4: Walk the MVP acceptance checklist manually**

```bash
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
./scripts/build.sh --with-cef >/tmp/build.log 2>&1 && echo "BUILD OK" || { tail -20 /tmp/build.log; exit 1; }
"./Build/NativeBrowser.app/Contents/MacOS/NativeBrowser" > /tmp/native.out 2>&1 &
sleep 7
```

Check each MVP criterion from the spec:

1. **App opens → `https://www.apple.com` renders** — visual check
2. **Mouse click on a link navigates** — click "Mac" in nav; URL bar should update
3. **Click in search box + keyboard input** — type into Apple's search; characters appear
4. **Trackpad scroll** — scroll the page; content moves
5. **Toolbar address bar accepting a new URL** — type `https://example.com` + Enter; navigates
6. **Back/Forward/Reload/Stop** — back to previous page; forward returns; reload re-fetches; stop during load works
7. **Tests pass** — already verified in Step 8.3
8. **`--with-cef` build produces working `.app`** — already verified

If any of 1–6 fails, do NOT proceed — debug and revisit the relevant task. Kill the app between attempts.

Final kill:
```bash
pkill -f NativeBrowser.app
```

- [ ] **Step 8.5: Update README**

Open `README.md` and replace the existing content with:

```markdown
# Native Browser

A lightweight macOS browser shell with Swift/AppKit chrome and Chromium
rendering through CEF 148 in off-screen-rendering (OSR) mode.

OSR architecture: CEF runs headless, painting into a host-provided BGRA
buffer; the Swift `OSRRenderingView` blits each buffer to a `CALayer` and
forwards NSEvents back to CEF via `CefBrowserHost::SendXxx`. See
`docs/superpowers/specs/2026-05-26-cef-osr-migration-design.md` for why.

## Build Without CEF

```bash
./scripts/test.sh
./scripts/build.sh
open Build/NativeBrowser.app
```

Empty browser host; toolbar only.

## Build With CEF

```bash
./scripts/bootstrap-cef.sh
./scripts/build.sh --with-cef
open Build/NativeBrowser.app
```

The first CEF setup downloads a ~700MB archive into `Vendor/CEF/`.

## MVP Acceptance Checks

- App opens and renders `https://www.apple.com`
- Mouse clicks navigate links and focus form fields
- Keyboard input enters text into focused fields
- Trackpad scroll scrolls the page
- Address bar URL submission navigates
- Back / Forward / Reload / Stop work

## Out-of-Scope (Deferred)

IME, clipboard, drag-and-drop, popup windows, context menus, pinch zoom,
Touch Bar, accelerated paint (OnAcceleratedPaint / IOSurface).
```

- [ ] **Step 8.6: Commit final**

```bash
git add Tests/NativeBrowserTests/OSRInputTranslationTests.swift \
        Sources/NativeBrowser/Chromium/OSRRenderingView.swift \
        scripts/test.sh \
        README.md
git commit -m "OSR MVP acceptance: tests, README, manual checklist green

Adds OSRInputTranslationTests covering NSEvent → CEF modifier-flag
mapping for Shift+Command. README updated to reflect the OSR architecture
and link to the design spec. All eight MVP acceptance criteria from the
spec verified manually.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Post-Plan Checklist

After all 8 tasks land:

- [ ] `git log --oneline` shows 8 new commits since `9843644` (the layer-backed defensive wiring commit)
- [ ] `./scripts/test.sh` exits 0
- [ ] `./scripts/build.sh --with-cef` produces a working `Build/NativeBrowser.app`
- [ ] `ps -ef | grep "NativeBrowser Helper"` while the app is running shows at least one `--type=renderer`
- [ ] Visiting `https://www.apple.com` shows the real page
- [ ] No regressions in the non-CEF (`./scripts/build.sh` without `--with-cef`) build

If all green: the OSR migration is done. Next planned project (out of this spec/plan's scope): IME support, then AI integration per `2026-05-25-swift-cef-browser-design.md`.
