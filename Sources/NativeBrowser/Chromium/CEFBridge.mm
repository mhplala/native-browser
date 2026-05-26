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
#include "include/cef_request_context.h"
#include "include/cef_request_handler.h"
#include "include/wrapper/cef_library_loader.h"

@class CEFBrowserBridge;

@interface CEFBrowserBridge ()
- (void)attachBrowser:(CefRefPtr<CefBrowser>)browser;
- (void)detachBrowser:(CefRefPtr<CefBrowser>)browser;
- (void)createBrowserIfReady;
- (void)resizeBrowser;
@end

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
    // First layout often produces the first non-trivial bounds; try creating
    // the browser now if we couldn't before. Also resize an existing one.
    [self.bridge createBrowserIfReady];
    [self.bridge resizeBrowser];
}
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
                                  public CefRequestHandler {
public:
    explicit NativeBrowserClient(CEFBrowserBridge *bridge) : bridge_(bridge) {}

    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
    CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
    CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }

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
    CEFContainerView *_view;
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

    _view = [[CEFContainerView alloc] initWithFrame:NSRectFromCGRect(CGRectMake(0, 0, 1, 1))];
    _view.bridge = self;
    _view.wantsLayer = YES;
    _view.autoresizesSubviews = YES;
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
    NSRect bounds = _view.bounds;
    int width = MAX(1, static_cast<int>(NSWidth(bounds)));
    int height = MAX(1, static_cast<int>(NSHeight(bounds)));
    windowInfo.SetAsChild((__bridge CefWindowHandle)_view, CefRect(0, 0, width, height));
    windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;

    CefBrowserSettings browserSettings;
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

    NSString *url = [_pendingURL copy];
    _pendingURL = nil;
    _creating = YES;
    [self createBrowserWithURL:url];
}

- (void)attachBrowser:(CefRefPtr<CefBrowser>)browser {
    _creating = NO;
    if (!_browser || !_browser->IsSame(browser)) {
        NativeBrowserCEFOpenBrowserCount += 1;
    }
    _browser = browser;
    [self resizeBrowser];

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
