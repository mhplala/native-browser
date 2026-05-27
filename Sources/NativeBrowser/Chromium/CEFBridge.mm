#import "CEFBridge.h"
#import "CEFBridgeInternal.h"
#import "NativeBrowserClient.h"
#import "AppSchemeHandler.h"

#include <algorithm>
#include <memory>
#include <string>

#include <crt_externs.h>

#include "include/cef_application_mac.h"
#include "include/cef_app.h"
#include "include/cef_browser.h"
#include "include/cef_browser_process_handler.h"
#include "include/cef_command_line.h"
#include "include/cef_request_context.h"
#include "include/wrapper/cef_library_loader.h"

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

static void SetCEFString(cef_string_t *target, NSString *value) {
    CefString(target).FromString(StdStringFromNSString(value));
}

static void SetLastError(NSString *message) {
    NativeBrowserCEFLastError = [message copy];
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

        // Chromium otherwise tries to read/write OS Keychain entries for
        // cookie / OSCrypt encryption keys, which prompts the user on
        // every launch. The mock keychain lives in memory only — fine for
        // a single-instance browser without password sync. Matches cefclient
        // tests/shared/browser/client_app_browser.cc.
#if defined(OS_MAC) || 1   // OS_MAC isn't visible at compile time on this
                           // wrapper-only build; we know we're on macOS.
        if (process_type.empty() && !command_line->HasSwitch("use-mock-keychain")) {
            command_line->AppendSwitch("use-mock-keychain");
        }
#endif
    }

    void OnRegisterCustomSchemes(CefRawPtr<CefSchemeRegistrar> registrar) override {
        registrar->AddCustomScheme(
            "app",
            CEF_SCHEME_OPTION_STANDARD |
            CEF_SCHEME_OPTION_SECURE |
            CEF_SCHEME_OPTION_CORS_ENABLED);
    }

private:
    class BrowserProcessHandler final : public CefBrowserProcessHandler {
    public:
        BrowserProcessHandler() = default;

        void OnScheduleMessagePumpWork(int64_t delay_ms) override {
            ScheduleMessageLoopWork(delay_ms);
        }

        void OnContextInitialized() override {
            CefRegisterSchemeHandlerFactory("app", "" /*domain*/, new AppSchemeHandlerFactory());
            NativeBrowserDispatchToMain(^{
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

- (void)recordHistoryForURL:(NSString *)url {
    NSString *title = self.lastKnownTitle ?: @"";
    [self.historySink recordVisit:url title:title];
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

    // Drive the first frame. In OSR there is no host NSView to keep in sync
    // (GetWindowHandle is null in windowless mode), so the only thing we
    // need to do after attach is announce visibility + focus + initial size.
    _browser->GetHost()->WasResized();
    _browser->GetHost()->WasHidden(false);
    _browser->GetHost()->SetFocus(true);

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

- (void)notifyFocusChanged:(BOOL)focused {
    if (!_browser) { return; }
    // Chromium's RenderWidgetHost drives the input caret's blink-on/off
    // animation from this signal. Without it, focusing an <input> after
    // the page has lost focus once (e.g. user clicked the address bar)
    // leaves the caret invisible even though typing still works.
    _browser->GetHost()->SetFocus(focused ? true : false);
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
