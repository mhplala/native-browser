#import "NativeBrowserClient.h"
#import "CEFBridgeInternal.h"

#import <AppKit/AppKit.h>

NativeBrowserClient::NativeBrowserClient(CEFBrowserBridge *bridge) : bridge_(bridge) {}

bool NativeBrowserClient::GetRootScreenRect(CefRefPtr<CefBrowser> browser, CefRect& rect) {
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

void NativeBrowserClient::GetViewRect(CefRefPtr<CefBrowser> browser, CefRect& rect) {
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

bool NativeBrowserClient::GetScreenPoint(CefRefPtr<CefBrowser> browser,
                                         int viewX,
                                         int viewY,
                                         int& screenX,
                                         int& screenY) {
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

bool NativeBrowserClient::GetScreenInfo(CefRefPtr<CefBrowser> browser, CefScreenInfo& info) {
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

void NativeBrowserClient::OnPopupShow(CefRefPtr<CefBrowser> browser, bool show) {
    // No-op for MVP; DOM popups (<select> dropdowns etc.) deferred.
}

void NativeBrowserClient::OnPopupSize(CefRefPtr<CefBrowser> browser, const CefRect& rect) {
    // No-op for MVP.
}

void NativeBrowserClient::OnPaint(CefRefPtr<CefBrowser> browser,
                                  PaintElementType type,
                                  const RectList& dirtyRects,
                                  const void* buffer,
                                  int width,
                                  int height) {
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

void NativeBrowserClient::OnAfterCreated(CefRefPtr<CefBrowser> browser) {
    NSLog(@"NativeBrowserCEF OnAfterCreated");
    CefRefPtr<CefBrowser> browserCopy = browser;
    DispatchToBridge(^(CEFBrowserBridge *bridge) {
        [bridge attachBrowser:browserCopy];
        id<CEFBrowserBridgeDelegate> delegate = bridge.delegate;
        [delegate browserBridgeDidCreateBrowser];
    });
}

void NativeBrowserClient::OnBeforeClose(CefRefPtr<CefBrowser> browser) {
    CefRefPtr<CefBrowser> browserCopy = browser;
    DispatchToBridge(^(CEFBrowserBridge *bridge) {
        [bridge detachBrowser:browserCopy];
    });
}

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

void NativeBrowserClient::OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString &title) {
    NSString *swiftTitle = NSStringFromCefString(title);
    DispatchToBridge(^(CEFBrowserBridge *bridge) {
        bridge.lastKnownTitle = swiftTitle ?: @"";
        id<CEFBrowserBridgeDelegate> delegate = bridge.delegate;
        [delegate browserBridgeDidChangeTitle:swiftTitle];
    });
}

void NativeBrowserClient::OnAddressChange(CefRefPtr<CefBrowser> browser,
                                          CefRefPtr<CefFrame> frame,
                                          const CefString &url) {
    if (!frame || !frame->IsMain()) {
        return;
    }
    NSString *swiftURL = NSStringFromCefString(url);
    DispatchToBridge(^(CEFBrowserBridge *bridge) {
        id<CEFBrowserBridgeDelegate> delegate = bridge.delegate;
        [delegate browserBridgeDidChangeURL:swiftURL];
    });
}

void NativeBrowserClient::OnLoadingStateChange(CefRefPtr<CefBrowser> browser,
                                               bool isLoading,
                                               bool canGoBack,
                                               bool canGoForward) {
    DispatchToBridge(^(CEFBrowserBridge *bridge) {
        id<CEFBrowserBridgeDelegate> delegate = bridge.delegate;
        [delegate browserBridgeDidChangeLoading:isLoading
                                      canGoBack:canGoBack
                                   canGoForward:canGoForward];
    });
}

void NativeBrowserClient::OnLoadingProgressChange(CefRefPtr<CefBrowser> browser, double progress) {
    DispatchToBridge(^(CEFBrowserBridge *bridge) {
        id<CEFBrowserBridgeDelegate> delegate = bridge.delegate;
        [delegate browserBridgeDidChangeLoadingProgress:progress];
    });
}

void NativeBrowserClient::OnLoadError(CefRefPtr<CefBrowser> browser,
                                      CefRefPtr<CefFrame> frame,
                                      ErrorCode errorCode,
                                      const CefString &errorText,
                                      const CefString &failedUrl) {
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

void NativeBrowserClient::OnLoadEnd(CefRefPtr<CefBrowser> browser,
                                    CefRefPtr<CefFrame> frame,
                                    int httpStatusCode) {
    if (!frame || !frame->IsMain()) return;
    if (httpStatusCode < 200 || httpStatusCode >= 400) return;
    NSString *url = NSStringFromCefString(frame->GetURL());
    if (![url hasPrefix:@"http://"] && ![url hasPrefix:@"https://"]) return;
    DispatchToBridge(^(CEFBrowserBridge *bridge) {
        [bridge recordHistoryForURL:url];
    });
}

void NativeBrowserClient::Detach() {
    bridge_ = nil;
}

void NativeBrowserClient::DispatchToBridge(void (^block)(CEFBrowserBridge *bridge)) {
    __weak CEFBrowserBridge *weakBridge = bridge_;
    NativeBrowserDispatchToMain(^{
        CEFBrowserBridge *bridge = weakBridge;
        if (bridge == nil) {
            return;
        }
        block(bridge);
    });
}
