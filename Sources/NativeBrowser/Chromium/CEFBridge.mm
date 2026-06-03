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
#include "include/cef_request.h"
#include "include/cef_string_visitor.h"
#include "include/cef_urlrequest.h"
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

// Streaming POST client that bridges CefURLRequestClient byte callbacks
// into Obj-C blocks. Used by SummaryService (and any other Swift code
// that wants chromium's net stack — with system proxy + TLS — for a
// long-lived SSE-style request). Lives as long as CEF's CefRefPtr
// holds it (i.e. until the request completes).
class StreamingURLClient : public CefURLRequestClient {
 public:
    StreamingURLClient(void (^onChunk)(NSData *),
                       void (^onComplete)(NSError * _Nullable))
        : on_chunk_([onChunk copy]),
          on_complete_([onComplete copy]) {}

    void OnRequestComplete(CefRefPtr<CefURLRequest> request) override {
        const auto status = request->GetRequestStatus();
        NSError *error = nil;
        if (status != UR_SUCCESS) {
            CefURLRequest::ErrorCode ec = request->GetRequestError();
            error = [NSError errorWithDomain:@"NativeBrowser.CEFURLRequest"
                                        code:static_cast<NSInteger>(ec)
                                    userInfo:@{NSLocalizedDescriptionKey:
                                        [NSString stringWithFormat:@"CEF URL request failed (status=%d ec=%d)",
                                                                   static_cast<int>(status),
                                                                   static_cast<int>(ec)]}];
        }
        void (^cb)(NSError * _Nullable) = on_complete_;
        dispatch_async(dispatch_get_main_queue(), ^{ cb(error); });
    }

    void OnUploadProgress(CefRefPtr<CefURLRequest>, int64_t, int64_t) override {}
    void OnDownloadProgress(CefRefPtr<CefURLRequest>, int64_t, int64_t) override {}

    void OnDownloadData(CefRefPtr<CefURLRequest> /*request*/,
                        const void *data,
                        size_t data_length) override {
        if (data_length == 0 || data == nullptr) return;
        NSData *chunk = [NSData dataWithBytes:data length:data_length];
        void (^cb)(NSData *) = on_chunk_;
        dispatch_async(dispatch_get_main_queue(), ^{ cb(chunk); });
    }

    bool GetAuthCredentials(bool /*isProxy*/,
                            const CefString& /*host*/,
                            int /*port*/,
                            const CefString& /*realm*/,
                            const CefString& /*scheme*/,
                            CefRefPtr<CefAuthCallback> /*callback*/) override {
        return false;
    }

 private:
    void (^on_chunk_)(NSData *);
    void (^on_complete_)(NSError * _Nullable);
    IMPLEMENT_REFCOUNTING(StreamingURLClient);
    DISALLOW_COPY_AND_ASSIGN(StreamingURLClient);
};

// CefStringVisitor adapter that hands back a captured Obj-C completion
// block. CEF will keep us alive through CefRefPtr until Visit() fires
// (exactly once, on a CEF thread — we trampoline to the main queue so
// callers don't have to think about thread context).
class TextVisitor : public CefStringVisitor {
 public:
    explicit TextVisitor(void (^completion)(NSString * _Nullable))
        : completion_([completion copy]) {}

    void Visit(const CefString& string) override {
        NSString *text = NSStringFromCefString(string);
        // Block copy retains; explicit local ref keeps ARC happy when
        // we hand it to dispatch_async out of a C++ method.
        void (^cb)(NSString * _Nullable) = completion_;
        dispatch_async(dispatch_get_main_queue(), ^{
            cb(text);
        });
    }

 private:
    void (^completion_)(NSString * _Nullable);
    IMPLEMENT_REFCOUNTING(TextVisitor);
    DISALLOW_COPY_AND_ASSIGN(TextVisitor);
};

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

        // (Historical note: --disable-gpu + --disable-gpu-compositing used
        // to be appended here as a workaround for OSR mode, which had no
        // compositor target to bind to. We migrated to child-window mode
        // on 2026-05-27 — Chromium creates its own NSView subview and uses
        // the native macOS compositor with display vsync, so the GPU
        // process and GPU compositor are required for HW-accelerated CSS,
        // canvas, video and WebGL. Leaving the flags off restores 60/120Hz
        // animations.)

        // Password / credential storage backend. We used to pass
        // --use-mock-keychain (cefclient's test default) to avoid keychain
        // prompts on launch, but that backend lives in process memory only
        // and breaks anything that touches stored credentials:
        //   * Saved passwords / autofill — never persist.
        //   * WebAuthn platform authenticator (Touch ID + iCloud Passkeys)
        //     — Chromium probes Keychain availability during init and
        //     falls back to "no platform authenticator" when it sees the
        //     mock backend.
        //   * Cookie / OSCrypt encryption — the in-memory key is reset
        //     each launch, so encrypted cookies effectively don't persist.
        //
        // `--password-store=basic` keeps the saved-passwords table in our
        // own profile file, encrypted with a process-derived key. macOS
        // Keychain is still consulted by AuthenticationServices for
        // platform-authenticator passkeys; that flow is independent and
        // doesn't trigger the cookie-key prompt. First launch may produce
        // one Keychain access prompt for the OSCrypt master key; once the
        // app is properly signed the entry is bound to our signature and
        // subsequent launches are silent.
        if (process_type.empty() && !command_line->HasSwitch("password-store")) {
            command_line->AppendSwitchWithValue("password-store", "basic");
        }

        // Optionally force chromium net stack through a fixed HTTP proxy.
        // Default: empty → chromium reads macOS system proxy settings
        // normally. Set this if you're behind a firewall where chromium's
        // built-in PAC resolver doesn't pick the right route for some
        // domains (e.g. GFW SNI-reset for .cc TLDs on PRC-IDC IPs even
        // though they resolve as "national"; pinning to a local Clash /
        // Surge / V2Ray HTTP listener forces every request to CONNECT
        // through that proxy and let it apply its own rules).
        //
        // Configure once via:
        //   defaults write app.steve.nativebrowser ChromiumProxy 'http://127.0.0.1:7897'
        NSString *proxyURL = [[NSUserDefaults standardUserDefaults] stringForKey:@"ChromiumProxy"];
        if (proxyURL.length > 0 && !command_line->HasSwitch("proxy-server")) {
            command_line->AppendSwitchWithValue("proxy-server", StdStringFromNSString(proxyURL));
            // localhost / .lan / 169.254 (link-local) must stay direct so
            // app:// scheme + dev servers + AirPlay style discovery work.
            command_line->AppendSwitchWithValue(
                "proxy-bypass-list",
                "<local>;localhost;127.0.0.1;169.254.0.0/16");
        }
    }

    void OnRegisterCustomSchemes(CefRawPtr<CefSchemeRegistrar> registrar) override {
        registrar->AddCustomScheme(
            "app",
            CEF_SCHEME_OPTION_STANDARD |
            CEF_SCHEME_OPTION_SECURE |
            CEF_SCHEME_OPTION_CORS_ENABLED |
            // Without FETCH_ENABLED, Chromium blocks fetch() requests to
            // this scheme at the JS layer — the request never reaches our
            // scheme handler. Symptom: app://newtab/bookmarks.json returns
            // a TypeError before the handler logs anything.
            CEF_SCHEME_OPTION_FETCH_ENABLED);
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

    // CEF 148 requires cache_path to live under root_cache_path. If only
    // cache_path is set and root_cache_path is empty, CEF silently falls
    // back to in-memory storage — cookies, localStorage and login state
    // all evaporate on restart. Set both, with cache_path nested inside.
    NSURL *rootURL = [appSupportURL URLByAppendingPathComponent:@"NativeBrowser" isDirectory:YES];
    if (!EnsureDirectory(rootURL, @"Unable to create CEF root cache directory")) {
        NativeBrowserCEFLibraryLoader.reset();
        return NO;
    }
    NSURL *cacheURL = [rootURL URLByAppendingPathComponent:@"CEFCache" isDirectory:YES];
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
    // Child-window mode (CEF default — no windowless flag needed): CEF
    // creates a native NSView subview inside our BrowserContainerView and
    // Chromium handles rendering / input / focus directly. See
    // docs/superpowers/specs/2026-05-27-child-window-osr-migration-design.md.
    settings.log_severity = LOGSEVERITY_WARNING;
    // Leave browser_subprocess_path empty so CEF uses its built-in default
    // ("Contents/Frameworks/<App> Helper.app/Contents/MacOS/<App> Helper").
    // Explicit paths break the renderer-type fallback in CEF 148.
    SetCEFString(&settings.root_cache_path, rootURL.path);
    SetCEFString(&settings.cache_path, cacheURL.path);
    // By default CEF only persists cookies that have an explicit expiry —
    // "session cookies" (used by most login flows) are dropped on restart,
    // which manifests as users having to log in to every site every time
    // they relaunch. Persist them too. CEF stores them encrypted on disk
    // and clears them only when an actual browser session truly ends.
    settings.persist_session_cookies = true;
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

+ (void)streamPOST:(NSString *)url
       bearerToken:(NSString *)bearerToken
              body:(NSData *)body
           onChunk:(void (^)(NSData *))onChunk
        onComplete:(void (^)(NSError * _Nullable))onComplete {
    if (!NativeBrowserCEFStarted) {
        NSError *err = [NSError errorWithDomain:@"NativeBrowser.CEFURLRequest"
                                           code:-1
                                       userInfo:@{NSLocalizedDescriptionKey: @"CEF not started"}];
        if (onComplete) {
            dispatch_async(dispatch_get_main_queue(), ^{ onComplete(err); });
        }
        return;
    }

    CefRefPtr<CefRequest> request = CefRequest::Create();
    CefString cefURL;
    cefURL.FromString(StdStringFromNSString(url));
    request->SetURL(cefURL);
    request->SetMethod(CefString("POST"));

    CefRequest::HeaderMap headers;
    headers.insert({CefString("Content-Type"), CefString("application/json")});
    headers.insert({CefString("Accept"), CefString("text/event-stream")});
    if (bearerToken.length > 0) {
        const std::string auth = std::string("Bearer ") + StdStringFromNSString(bearerToken);
        headers.insert({CefString("Authorization"), CefString(auth)});
    }
    request->SetHeaderMap(headers);

    if (body.length > 0) {
        CefRefPtr<CefPostData> postData = CefPostData::Create();
        CefRefPtr<CefPostDataElement> element = CefPostDataElement::Create();
        element->SetToBytes(body.length, body.bytes);
        postData->AddElement(element);
        request->SetPostData(postData);
    }

    // Tell chromium net to give us *all* response bytes via OnDownloadData
    // (not the default "skip download body" behavior some flags imply).
    request->SetFlags(UR_FLAG_ALLOW_STORED_CREDENTIALS);

    CefRefPtr<StreamingURLClient> client =
        new StreamingURLClient(onChunk, onComplete);
    // nullptr request_context → default. Default context has the system
    // proxy + cookies + cache, same as a normal page load.
    CefURLRequest::Create(request, client, nullptr);
}

@end

@implementation CEFBrowserBridge {
    // Child-window mode: BrowserContainerView hosts CEF's native NSView
    // subview. Typed as plain NSView here so this translation unit doesn't
    // import Swift generated headers; BrowserContainerView is set on _view
    // by -initWithInitialURL: below.
    NSView *_view;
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

    Class containerClass = NSClassFromString(@"BrowserContainerView");
    NSAssert(containerClass != Nil, @"BrowserContainerView Obj-C class not found — did @objc(BrowserContainerView) get dropped?");
    NSView *container = [[containerClass alloc] initWithFrame:NSMakeRect(0, 0, 1180, 694)];
    [container setValue:self forKey:@"bridge"];
    container.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _view = container;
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
    // Child-window mode: CEF creates a native NSView subview inside our
    // BrowserContainerView and Chromium handles all rendering / input /
    // focus directly. Eliminates the OSR pipeline (which capped at
    // ~30-50fps on complex pages). See
    // docs/superpowers/specs/2026-05-27-child-window-osr-migration-design.md.
    NSRect bounds = _view.bounds;
    CefRect cefBounds(0, 0,
                      static_cast<int>(NSWidth(bounds)),
                      static_cast<int>(NSHeight(bounds)));
    windowInfo.SetAsChild((__bridge CefWindowHandle)_view, cefBounds);

    CefBrowserSettings browserSettings;
    // No windowless_frame_rate — Chromium uses display vsync natively.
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

    // Child-window mode needs the parent view inside a real NSWindow before
    // CreateBrowser — that's what gives Chromium an NSView handle (and GPU
    // surface) to attach its child to. The bounds we pass at creation also
    // matter (a 0-height container leaves the CEF subview misplaced —
    // see the layout()-forces-bounds workaround in BrowserContainerView).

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

    // Child-window mode: WasResized / WasHidden / SetFocus are handled by
    // Chromium internally through its native NSView subview. No bridge
    // plumbing needed.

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

- (void)extractPageTextWithCompletion:(void (^)(NSString * _Nullable))completion {
    if (!completion) return;

    // Snapshot guards. CefFrame::GetText is renderer-async, but the
    // browser/frame pointers we feed it must be valid right now.
    if (!_browser) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
        return;
    }
    CefRefPtr<CefFrame> frame = _browser->GetMainFrame();
    if (!frame) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
        return;
    }

    // CefRefPtr<TextVisitor> binds the lifetime — visitor stays alive
    // until CEF's internal Visit dispatch fires (then refcount drops
    // and dealloc happens automatically). Completion block is copied
    // by the visitor ctor.
    CefRefPtr<TextVisitor> visitor = new TextVisitor(completion);
    frame->GetText(visitor);
}

@end
