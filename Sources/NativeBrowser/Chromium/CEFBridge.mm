#import "CEFBridge.h"

#include <algorithm>
#include <memory>
#include <string>

#include <crt_externs.h>

#include "include/cef_application_mac.h"
#include "include/cef_app.h"
#include "include/cef_browser.h"
#include "include/cef_browser_process_handler.h"
#include "include/cef_client.h"
#include "include/cef_command_line.h"
#include "include/cef_load_handler.h"
#include "include/cef_render_handler.h"
#include "include/cef_request_context.h"
#include "include/cef_request_handler.h"
#include "include/internal/cef_types_wrappers.h"
#include "include/wrapper/cef_library_loader.h"

@class CEFBrowserBridge;

@interface CEFBrowserBridge ()
- (void)attachBrowser:(CefRefPtr<CefBrowser>)browser;
- (void)detachBrowser:(CefRefPtr<CefBrowser>)browser;
- (void)createBrowserIfReady;
- (void)resizeBrowser;
@end

static NSString *NativeBrowserCEFLastError = @"";
static BOOL NativeBrowserCEFStarted = NO;
static BOOL NativeBrowserCEFContextReady = NO;
static NSUInteger NativeBrowserCEFOpenBrowserCount = 0;
static NSHashTable<CEFBrowserBridge *> *NativeBrowserCEFDeferredBrowserBridges = nil;
static std::unique_ptr<CefScopedLibraryLoader> NativeBrowserCEFLibraryLoader;

static std::string StdStringFromNSString(NSString *string) {
    const char *utf8 = [string UTF8String];
    return utf8 == nullptr ? std::string() : std::string(utf8);
}

static NSString *NSStringFromCefString(const CefString &string) {
    std::string value = string.ToString();
    NSString *result = [[NSString alloc] initWithBytes:value.data()
                                                length:value.length()
                                              encoding:NSUTF8StringEncoding];
    return result ?: @"";
}

static void SetCEFString(cef_string_t *target, NSString *value) {
    CefString(target).FromString(StdStringFromNSString(value));
}

static void SetLastError(NSString *message) {
    NativeBrowserCEFLastError = [message copy];
}

static void DispatchToMain(dispatch_block_t block) {
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

static NSHashTable<CEFBrowserBridge *> *DeferredBrowserBridges(void) {
    if (NativeBrowserCEFDeferredBrowserBridges == nil) {
        NativeBrowserCEFDeferredBrowserBridges = [NSHashTable weakObjectsHashTable];
    }
    return NativeBrowserCEFDeferredBrowserBridges;
}

static void NotifyCEFContextReady(void) {
    NSLog(@"NativeBrowserCEF context initialized");
    NativeBrowserCEFContextReady = YES;

    NSArray<CEFBrowserBridge *> *bridges = [DeferredBrowserBridges().allObjects copy];
    [DeferredBrowserBridges() removeAllObjects];

    for (CEFBrowserBridge *bridge in bridges) {
        [bridge createBrowserIfReady];
    }
}

static void ScheduleMessageLoopWork(int64_t delayMilliseconds) {
    int64_t clampedDelay = std::max<int64_t>(delayMilliseconds, 0);
    dispatch_time_t when = dispatch_time(DISPATCH_TIME_NOW, clampedDelay * NSEC_PER_MSEC);
    dispatch_after(when, dispatch_get_main_queue(), ^{
        if (NativeBrowserCEFStarted) {
            CefDoMessageLoopWork();
        }
    });
}

static NSString *NativeBrowserFrameworksPath(void) {
    NSString *frameworksPath = [[NSBundle mainBundle] privateFrameworksPath];
    if (frameworksPath.length > 0) {
        return frameworksPath;
    }

    return [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"Contents/Frameworks"];
}

static NSString *NativeBrowserHelperExecutablePath(void) {
    return [[NativeBrowserFrameworksPath()
        stringByAppendingPathComponent:@"NativeBrowser Helper.app/Contents/MacOS"]
        stringByAppendingPathComponent:@"NativeBrowser Helper"];
}

static BOOL EnsureDirectory(NSURL *url, NSString *errorPrefix) {
    NSError *error = nil;
    if ([[NSFileManager defaultManager] createDirectoryAtURL:url
                                 withIntermediateDirectories:YES
                                                  attributes:nil
                                                       error:&error]) {
        return YES;
    }

    SetLastError([NSString stringWithFormat:@"%@: %@", errorPrefix, error.localizedDescription]);
    return NO;
}

@interface NativeBrowserApplication : NSApplication <CefAppProtocol> {
@private
    BOOL handlingSendEvent_;
}
@end

@implementation NativeBrowserApplication
- (BOOL)isHandlingSendEvent {
    return handlingSendEvent_;
}

- (void)setHandlingSendEvent:(BOOL)handlingSendEvent {
    handlingSendEvent_ = handlingSendEvent;
}

- (void)sendEvent:(NSEvent *)event {
    CefScopedSendingEvent sendingEventScoper;
    [super sendEvent:event];
}
@end

class NativeBrowserCEFApp final : public CefApp {
public:
    NativeBrowserCEFApp() = default;

    CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return browser_process_handler_; }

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

private:
    class BrowserProcessHandler final : public CefBrowserProcessHandler {
    public:
        BrowserProcessHandler() = default;

        void OnScheduleMessagePumpWork(int64_t delay_ms) override {
            ScheduleMessageLoopWork(delay_ms);
        }

        void OnContextInitialized() override {
            DispatchToMain(^{
                NotifyCEFContextReady();
            });
        }

    private:
        IMPLEMENT_REFCOUNTING(BrowserProcessHandler);
    };

    CefRefPtr<BrowserProcessHandler> browser_process_handler_ = new BrowserProcessHandler();

    IMPLEMENT_REFCOUNTING(NativeBrowserCEFApp);
};

static CefRefPtr<NativeBrowserCEFApp> NativeBrowserCEFAppInstance;

class NativeBrowserClient final : public CefClient,
                                  public CefLifeSpanHandler,
                                  public CefLoadHandler,
                                  public CefDisplayHandler,
                                  public CefRequestHandler,
                                  public CefRenderHandler {
public:
    explicit NativeBrowserClient(CEFBrowserBridge *bridge) : bridge_(bridge) {}

    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
    CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
    CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
    CefRefPtr<CefRenderHandler> GetRenderHandler() override { return this; }

    // CefRenderHandler overrides — full OSR pipeline.
    bool GetRootScreenRect(CefRefPtr<CefBrowser> browser, CefRect& rect) override {
        __block CefRect result = CefRect(0, 0, 1920, 1080);
        __weak CEFBrowserBridge *weakBridge = bridge_;
        dispatch_block_t fetch = ^{
            CEFBrowserBridge *bridge = weakBridge;
            NSScreen *screen = bridge.view.window.screen ?: [NSScreen mainScreen];
            NSRect frame = screen.frame;
            result = CefRect(static_cast<int>(frame.origin.x),
                             static_cast<int>(frame.origin.y),
                             static_cast<int>(frame.size.width),
                             static_cast<int>(frame.size.height));
        };
        if ([NSThread isMainThread]) { fetch(); }
        else { dispatch_sync(dispatch_get_main_queue(), fetch); }
        rect = result;
        return true;
    }

    void GetViewRect(CefRefPtr<CefBrowser> browser, CefRect& rect) override {
        __block CefRect result = CefRect(0, 0, 1180, 694);
        __weak CEFBrowserBridge *weakBridge = bridge_;
        dispatch_block_t fetch = ^{
            CEFBrowserBridge *bridge = weakBridge;
            if (!bridge) { return; }
            NSView *view = bridge.view;
            NSRect bounds = view.bounds;
            int w = static_cast<int>(NSWidth(bounds));
            int h = static_cast<int>(NSHeight(bounds));
            if (w < 1 || h < 1) {
                NSLog(@"NativeBrowserCEF GetViewRect: clamping degenerate view bounds %dx%d to 1x1 — "
                      @"this is the symptom that broke SetAsChild-era renderer spawn", w, h);
                w = MAX(1, w);
                h = MAX(1, h);
            }
            result = CefRect(0, 0, w, h);
        };
        if ([NSThread isMainThread]) { fetch(); }
        else { dispatch_sync(dispatch_get_main_queue(), fetch); }
        rect = result;
    }

    bool GetScreenPoint(CefRefPtr<CefBrowser> browser,
                        int viewX,
                        int viewY,
                        int& screenX,
                        int& screenY) override {
        __block int outX = viewX, outY = viewY;
        __weak CEFBrowserBridge *weakBridge = bridge_;
        dispatch_block_t fetch = ^{
            CEFBrowserBridge *bridge = weakBridge;
            if (!bridge) { return; }
            NSView *view = bridge.view;
            NSWindow *window = view.window;
            if (!window) { return; }
            // CEF reports view-local coords in DIP, top-left origin.
            // OSRRenderingView.isFlipped == true, so the view's local coord
            // system is already top-left — no pre-flip needed.
            NSPoint viewPt = NSMakePoint(viewX, viewY);
            NSPoint windowPt = [view convertPoint:viewPt toView:nil];
            NSRect screenRect = [window convertRectToScreen:NSMakeRect(windowPt.x, windowPt.y, 0, 0)];
            // macOS screen coords are bottom-left origin; CEF expects top-left.
            NSScreen *screen = window.screen ?: [NSScreen mainScreen];
            outX = static_cast<int>(screenRect.origin.x);
            outY = static_cast<int>(NSMaxY(screen.frame) - screenRect.origin.y);
        };
        if ([NSThread isMainThread]) { fetch(); }
        else { dispatch_sync(dispatch_get_main_queue(), fetch); }
        screenX = outX;
        screenY = outY;
        return true;
    }

    bool GetScreenInfo(CefRefPtr<CefBrowser> browser, CefScreenInfo& info) override {
        __block CGFloat scale = 1.0;
        __block CefRect bounds = CefRect(0, 0, 1920, 1080);
        __weak CEFBrowserBridge *weakBridge = bridge_;
        dispatch_block_t fetch = ^{
            CEFBrowserBridge *bridge = weakBridge;
            NSScreen *screen = nil;
            if (bridge) {
                NSView *view = bridge.view;
                screen = view.window.screen;
                scale = view.window.backingScaleFactor;
            }
            if (!screen) { screen = [NSScreen mainScreen]; }
            if (scale <= 0) { scale = screen.backingScaleFactor; }
            NSRect frame = screen.frame;
            bounds = CefRect(static_cast<int>(frame.origin.x),
                             static_cast<int>(frame.origin.y),
                             static_cast<int>(frame.size.width),
                             static_cast<int>(frame.size.height));
        };
        if ([NSThread isMainThread]) { fetch(); }
        else { dispatch_sync(dispatch_get_main_queue(), fetch); }
        info.device_scale_factor = static_cast<float>(scale);
        info.depth = 24;
        info.depth_per_component = 8;
        info.is_monochrome = 0;
        info.rect = bounds;
        info.available_rect = bounds;
        return true;
    }

    void OnPopupShow(CefRefPtr<CefBrowser> browser, bool show) override {
        // No-op for MVP; DOM popups (<select> dropdowns etc.) deferred.
    }

    void OnPopupSize(CefRefPtr<CefBrowser> browser, const CefRect& rect) override {
        // No-op for MVP.
    }

    void OnPaint(CefRefPtr<CefBrowser> browser,
                 PaintElementType type,
                 const RectList& dirtyRects,
                 const void* buffer,
                 int width,
                 int height) override {
        if (type != PET_VIEW) {
            return;  // PET_POPUP deferred
        }
        // Chromium owns `buffer` only for the duration of this call. Copy
        // synchronously, then dispatch the copy to Swift.
        NSUInteger bytes = (NSUInteger)width * (NSUInteger)height * 4;
        NSData *payload = [NSData dataWithBytes:buffer length:bytes];
        int w = width, h = height;
        DispatchToBridge(^(CEFBrowserBridge *bridge) {
            [bridge deliverPaintBuffer:payload width:w height:h];
        });
    }

    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        NSLog(@"NativeBrowserCEF OnAfterCreated");
        CefRefPtr<CefBrowser> browserCopy = browser;
        DispatchToBridge(^(CEFBrowserBridge *bridge) {
            [bridge attachBrowser:browserCopy];
            id<CEFBrowserBridgeDelegate> delegate = bridge.delegate;
            [delegate browserBridgeDidCreateBrowser];
        });
    }

    void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
        CefRefPtr<CefBrowser> browserCopy = browser;
        DispatchToBridge(^(CEFBrowserBridge *bridge) {
            [bridge detachBrowser:browserCopy];
        });
    }

    void OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString &title) override {
        NSString *swiftTitle = NSStringFromCefString(title);
        DispatchToBridge(^(CEFBrowserBridge *bridge) {
            id<CEFBrowserBridgeDelegate> delegate = bridge.delegate;
            [delegate browserBridgeDidChangeTitle:swiftTitle];
        });
    }

    void OnAddressChange(CefRefPtr<CefBrowser> browser,
                         CefRefPtr<CefFrame> frame,
                         const CefString &url) override {
        if (!frame || !frame->IsMain()) {
            return;
        }

        NSString *swiftURL = NSStringFromCefString(url);
        DispatchToBridge(^(CEFBrowserBridge *bridge) {
            id<CEFBrowserBridgeDelegate> delegate = bridge.delegate;
            [delegate browserBridgeDidChangeURL:swiftURL];
        });
    }

    void OnLoadingStateChange(CefRefPtr<CefBrowser> browser,
                              bool isLoading,
                              bool canGoBack,
                              bool canGoForward) override {
        DispatchToBridge(^(CEFBrowserBridge *bridge) {
            id<CEFBrowserBridgeDelegate> delegate = bridge.delegate;
            [delegate browserBridgeDidChangeLoading:isLoading
                                          canGoBack:canGoBack
                                       canGoForward:canGoForward];
        });
    }

    void OnLoadingProgressChange(CefRefPtr<CefBrowser> browser, double progress) override {
        DispatchToBridge(^(CEFBrowserBridge *bridge) {
            id<CEFBrowserBridgeDelegate> delegate = bridge.delegate;
            [delegate browserBridgeDidChangeLoadingProgress:progress];
        });
    }

    void OnLoadError(CefRefPtr<CefBrowser> browser,
                     CefRefPtr<CefFrame> frame,
                     ErrorCode errorCode,
                     const CefString &errorText,
                     const CefString &failedUrl) override {
        if (errorCode == ERR_ABORTED || !frame || !frame->IsMain()) {
            return;
        }

        NSString *messageText = NSStringFromCefString(errorText);
        NSString *message = messageText.length > 0
            ? [NSString stringWithFormat:@"%@ (%d)", messageText, static_cast<int>(errorCode)]
            : [NSString stringWithFormat:@"Page load failed (%d)", static_cast<int>(errorCode)];
        NSString *url = NSStringFromCefString(failedUrl);

        DispatchToBridge(^(CEFBrowserBridge *bridge) {
            id<CEFBrowserBridgeDelegate> delegate = bridge.delegate;
            [delegate browserBridgeDidFailWithMessage:message failingURL:url];
        });
    }

    void Detach() { bridge_ = nil; }

private:
    void DispatchToBridge(void (^block)(CEFBrowserBridge *bridge)) {
        __weak CEFBrowserBridge *weakBridge = bridge_;
        DispatchToMain(^{
            CEFBrowserBridge *bridge = weakBridge;
            if (bridge == nil) {
                return;
            }
            block(bridge);
        });
    }

    __weak CEFBrowserBridge *bridge_;

    IMPLEMENT_REFCOUNTING(NativeBrowserClient);
};

@implementation CEFApplicationBridge

+ (NSApplication *)sharedApplication {
    [NativeBrowserApplication sharedApplication];
    return NSApp;
}

+ (BOOL)isVendorPrepared {
    NSString *frameworkPath = [NativeBrowserFrameworksPath()
        stringByAppendingPathComponent:@"Chromium Embedded Framework.framework"];
    NSString *helperPath = NativeBrowserHelperExecutablePath();
    NSFileManager *fileManager = [NSFileManager defaultManager];

    return [fileManager fileExistsAtPath:frameworkPath] && [fileManager isExecutableFileAtPath:helperPath];
}

+ (BOOL)start {
    if (NativeBrowserCEFStarted) {
        return YES;
    }

    if (![self isVendorPrepared]) {
        SetLastError(@"CEF runtime is not bundled with the application.");
        return NO;
    }

    NativeBrowserCEFLibraryLoader = std::make_unique<CefScopedLibraryLoader>();
    if (!NativeBrowserCEFLibraryLoader->LoadInMain()) {
        NativeBrowserCEFLibraryLoader.reset();
        SetLastError(@"Unable to load Chromium Embedded Framework in the main process.");
        return NO;
    }

    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSError *directoryError = nil;
    NSURL *appSupportURL = [fileManager URLForDirectory:NSApplicationSupportDirectory
                                               inDomain:NSUserDomainMask
                                      appropriateForURL:nil
                                                 create:YES
                                                  error:&directoryError];
    if (appSupportURL == nil) {
        NativeBrowserCEFLibraryLoader.reset();
        SetLastError([NSString stringWithFormat:@"Unable to locate Application Support: %@",
                                                directoryError.localizedDescription]);
        return NO;
    }

    NSURL *cacheURL = [[appSupportURL URLByAppendingPathComponent:@"NativeBrowser" isDirectory:YES]
        URLByAppendingPathComponent:@"CEFCache" isDirectory:YES];
    if (!EnsureDirectory(cacheURL, @"Unable to create CEF cache directory")) {
        NativeBrowserCEFLibraryLoader.reset();
        return NO;
    }

    NSURL *logsURL = [fileManager URLForDirectory:NSLibraryDirectory
                                         inDomain:NSUserDomainMask
                                appropriateForURL:nil
                                           create:YES
                                            error:&directoryError];
    if (logsURL == nil) {
        NativeBrowserCEFLibraryLoader.reset();
        SetLastError([NSString stringWithFormat:@"Unable to locate Library directory: %@",
                                                directoryError.localizedDescription]);
        return NO;
    }
    logsURL = [[logsURL URLByAppendingPathComponent:@"Logs" isDirectory:YES]
        URLByAppendingPathComponent:@"NativeBrowser" isDirectory:YES];
    if (!EnsureDirectory(logsURL, @"Unable to create CEF log directory")) {
        NativeBrowserCEFLibraryLoader.reset();
        return NO;
    }

    CefSettings settings;
    settings.no_sandbox = true;
    // Internal CEF-driven message loop: CefRunMessageLoop() will host both
    // CEF and AppKit pumping. External pumping appears to leave the renderer
    // launcher task indefinitely deferred on macOS in CEF 148.
    settings.external_message_pump = false;
    // OSR mode: Chromium will paint into a host-provided buffer rather than
    // composing into an NSView, which is the only viable path on macOS for a
    // Swift/AppKit host (cross-process NSView embedding is forbidden — see
    // docs/superpowers/specs/2026-05-26-cef-osr-migration-design.md).
    settings.windowless_rendering_enabled = true;
    settings.log_severity = LOGSEVERITY_WARNING;
    // Leave browser_subprocess_path empty so CEF uses its built-in default
    // ("Contents/Frameworks/<App> Helper.app/Contents/MacOS/<App> Helper").
    // Explicit paths break the renderer-type fallback in CEF 148.
    SetCEFString(&settings.cache_path, cacheURL.path);
    SetCEFString(&settings.log_file, [logsURL.path stringByAppendingPathComponent:@"cef.log"]);
    SetCEFString(&settings.locale, @"en-US");

    int argc = *_NSGetArgc();
    char **argv = *_NSGetArgv();
    CefMainArgs mainArgs(argc, argv);
    NativeBrowserCEFAppInstance = new NativeBrowserCEFApp();
    NativeBrowserCEFContextReady = NO;

    if (!CefInitialize(mainArgs, settings, NativeBrowserCEFAppInstance, nullptr)) {
        NativeBrowserCEFAppInstance = nullptr;
        NativeBrowserCEFLibraryLoader.reset();
        SetLastError(@"CEF initialization failed.");
        return NO;
    }

    NativeBrowserCEFStarted = YES;
    SetLastError(@"");
    return YES;
}

+ (NSString *)lastErrorMessage {
    return NativeBrowserCEFLastError ?: @"";
}

+ (void)runMessageLoop {
    if (!NativeBrowserCEFStarted) {
        return;
    }
    CefRunMessageLoop();
}

+ (void)quitMessageLoop {
    if (!NativeBrowserCEFStarted) {
        return;
    }
    CefQuitMessageLoop();
}

+ (void)shutdown {
    if (!NativeBrowserCEFStarted) {
        return;
    }

    NativeBrowserCEFStarted = NO;
    NativeBrowserCEFContextReady = NO;
    [DeferredBrowserBridges() removeAllObjects];
    CefShutdown();
    NativeBrowserCEFAppInstance = nullptr;
    NativeBrowserCEFLibraryLoader.reset();
}

@end

@implementation CEFBrowserBridge {
    // Runtime class is OSRRenderingView (Swift). Typed through the Obj-C
    // OSRRenderingViewProtocol so this translation unit doesn't need to
    // import the generated Swift header but still gets a stable contract.
    NSView<OSRRenderingViewProtocol> *_view;
    CefRefPtr<NativeBrowserClient> _client;
    CefRefPtr<CefBrowser> _browser;
    NSString *_pendingURL;
    BOOL _creating;
    BOOL _closing;
}

- (instancetype)initWithInitialURL:(NSString *)initialURL {
    self = [super init];
    if (self == nil) {
        return nil;
    }

    Class osrViewClass = NSClassFromString(@"OSRRenderingView");
    NSAssert(osrViewClass != Nil, @"OSRRenderingView Obj-C class not found — did @objc(OSRRenderingView) get dropped?");
    _view = [[osrViewClass alloc] initWithFrame:NSMakeRect(0, 0, 1180, 694)];
    _view.bridge = self;
    _view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _client = new NativeBrowserClient(self);
    _pendingURL = [initialURL copy];

    [self createBrowserIfReady];
    return self;
}

- (void)dealloc {
    [self close];
}

- (NSView *)view {
    return _view;
}

- (void)createBrowserWithURL:(NSString *)url {
    CefWindowInfo windowInfo;
    // OSR: CEF paints into a buffer we receive via OnPaint. Pass our host
    // NSView as parent_view — cefclient's browser_window_osr_mac.mm:1462
    // does this even in OSR mode (the view is the focus / screen-positioning
    // anchor for Chromium). Passing nullptr causes the renderer subprocess
    // never to spawn. SetAsWindowless implicitly sets runtime_style to Alloy.
    windowInfo.SetAsWindowless((__bridge CefWindowHandle)_view);

    CefBrowserSettings browserSettings;
    // Match ProMotion 120Hz. CEF defaults to 30 fps for OSR; the user-
    // visible symptom of leaving it there is choppy scroll on
    // ProMotion-capable displays. CALayer compositing on macOS will
    // present at the panel's actual refresh rate up to this ceiling.
    browserSettings.windowless_frame_rate = 120;
    CefString cefURL;
    cefURL.FromString(StdStringFromNSString(url));
    NSLog(@"NativeBrowserCEF CreateBrowser requested for %@", url);
    // Pass an explicit request context (cefclient uses the root window's
    // context; we use the process-global one). Combined with the bridge
    // now exposing GetRequestHandler, this gives the content layer the
    // network/policy plumbing it needs to spawn the renderer subprocess.
    CefRefPtr<CefRequestContext> requestContext = CefRequestContext::GetGlobalContext();
    if (!CefBrowserHost::CreateBrowser(windowInfo, _client, cefURL, browserSettings, nullptr, requestContext)) {
        NSLog(@"NativeBrowserCEF CreateBrowser returned false");
        _creating = NO;
        id<CEFBrowserBridgeDelegate> delegate = self.delegate;
        [delegate browserBridgeDidFailWithMessage:@"Chromium browser creation failed." failingURL:url];
    }
}

- (void)createBrowserIfReady {
    if (_browser || _creating || _closing || _view.window == nil || _pendingURL.length == 0) {
        return;
    }

    if (!NativeBrowserCEFContextReady) {
        NSLog(@"NativeBrowserCEF deferring browser until context is ready");
        [DeferredBrowserBridges() addObject:self];
        return;
    }

    // OSR doesn't need a sized parent view at creation; CefRenderHandler
    // reports the viewport via GetViewRect on demand. We still need the view
    // to be inside a window so the eventual paint has something to draw on.

    NSString *url = [_pendingURL copy];
    _pendingURL = nil;
    _creating = YES;
    [self createBrowserWithURL:url];
}

- (void)attachBrowser:(CefRefPtr<CefBrowser>)browser {
    NSAssert(_browser == nullptr || _browser->IsSame(browser),
             @"attachBrowser called twice with a different CefBrowser");
    _creating = NO;
    if (!_browser || !_browser->IsSame(browser)) {
        NativeBrowserCEFOpenBrowserCount += 1;
    }
    _browser = browser;
    [self resizeBrowser];

    // OSR: resizeBrowser short-circuits because GetWindowHandle() is null
    // (CEF does not allocate a window-system view in windowless mode).
    // Drive the first frame explicitly.
    if (_browser) {
        _browser->GetHost()->WasResized();
        _browser->GetHost()->WasHidden(false);
        _browser->GetHost()->SetFocus(true);
    }

    if (_closing && _browser) {
        _browser->GetHost()->CloseBrowser(true);
        return;
    }

    if (_pendingURL.length > 0) {
        NSString *url = [_pendingURL copy];
        _pendingURL = nil;
        [self loadURL:url];
    }
}

- (void)containerViewDidMoveToWindow {
    [self createBrowserIfReady];
}

- (void)didChangeBackingScale {
    if (!_browser) { return; }
    _browser->GetHost()->NotifyScreenInfoChanged();
    _browser->GetHost()->WasResized();
}

- (void)didResize {
    if (!_browser) {
        return;
    }
    _browser->GetHost()->WasResized();
}

- (void)deliverPaintBuffer:(NSData *)payload width:(int)width height:(int)height {
    if (payload.length == 0 || width <= 0 || height <= 0) {
        return;
    }
    NSUInteger expected = (NSUInteger)width * (NSUInteger)height * 4;
    if (payload.length < expected) {
        NSLog(@"NativeBrowserCEF deliverPaintBuffer: truncated payload (%lu < %lu) for %dx%d",
              (unsigned long)payload.length, (unsigned long)expected, width, height);
        return;
    }
    __strong NSView<OSRRenderingViewProtocol> *viewLocal = _view;
    if ([NSThread isMainThread]) {
        [viewLocal updatePaint:payload width:width height:height];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [viewLocal updatePaint:payload width:width height:height];
        });
    }
}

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
    // SendMouseClickEvent's 3rd arg is `mouseUp` — inverse of our `isDown`.
    _browser->GetHost()->SendMouseClickEvent(ev, cefButton, isDown ? false : true, clickCount);
}

- (void)sendMouseWheelAt:(CGPoint)point deltaX:(int)deltaX deltaY:(int)deltaY {
    if (!_browser) { return; }
    CefMouseEvent ev;
    ev.x = static_cast<int>(point.x);
    ev.y = static_cast<int>(point.y);
    _browser->GetHost()->SendMouseWheelEvent(ev, deltaX, deltaY);
}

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

- (void)detachBrowser:(CefRefPtr<CefBrowser>)browser {
    if (_browser && _browser->IsSame(browser)) {
        _browser = nullptr;
        _pendingURL = nil;
        _creating = NO;
        if (NativeBrowserCEFOpenBrowserCount > 0) {
            NativeBrowserCEFOpenBrowserCount -= 1;
        }

        if (_client) {
            _client->Detach();
            _client = nullptr;
        }
    }
}

- (void)resizeBrowser {
    if (!_browser) {
        return;
    }

    CefWindowHandle windowHandle = _browser->GetHost()->GetWindowHandle();
    if (windowHandle == nullptr) {
        return;
    }

    NSView *browserView = (__bridge NSView *)windowHandle;
    if (browserView.superview == _view) {
        browserView.frame = _view.bounds;
        browserView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    }

    _browser->GetHost()->WasResized();
}

- (void)loadURL:(NSString *)url {
    if (!_browser) {
        _pendingURL = [url copy];
        [self createBrowserIfReady];
        return;
    }

    CefRefPtr<CefFrame> frame = _browser->GetMainFrame();
    if (!frame) {
        _pendingURL = [url copy];
        return;
    }

    CefString cefURL;
    cefURL.FromString(StdStringFromNSString(url));
    frame->LoadURL(cefURL);
}

- (void)goBack {
    if (_browser && _browser->CanGoBack()) {
        _browser->GoBack();
    }
}

- (void)goForward {
    if (_browser && _browser->CanGoForward()) {
        _browser->GoForward();
    }
}

- (void)reload {
    if (_browser) {
        _browser->Reload();
    }
}

- (void)stopLoading {
    if (_browser) {
        _browser->StopLoad();
    }
}

- (void)close {
    _closing = YES;

    if (_browser) {
        _browser->GetHost()->CloseBrowser(true);
    }
}

@end
