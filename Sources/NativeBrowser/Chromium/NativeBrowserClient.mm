#import "NativeBrowserClient.h"
#import "CEFBridgeInternal.h"

#import <AppKit/AppKit.h>

NativeBrowserClient::NativeBrowserClient(CEFBrowserBridge *bridge) : bridge_(bridge) {}

// When OnBeforePopup returns false for NEW_POPUP / NEW_WINDOW, CEF spawns a
// popup browser that reuses the *parent's* CefClient — i.e. this very
// instance. Every callback below would otherwise fire against bridge_,
// which represents the parent tab; attachBrowser: would then overwrite the
// parent's CefBrowser with the popup and corrupt the tab. CEF's Chrome
// runtime fully owns the popup's NSWindow and lifecycle, so we just have
// to stay out of its way: short-circuit any callback originating from a
// popup browser.
static inline bool IsPopupBrowser(const CefRefPtr<CefBrowser>& browser) {
    return browser && browser->IsPopup();
}

void NativeBrowserClient::OnAfterCreated(CefRefPtr<CefBrowser> browser) {
    NSLog(@"NativeBrowserCEF OnAfterCreated id=%d popup=%d",
          browser ? browser->GetIdentifier() : -1,
          IsPopupBrowser(browser) ? 1 : 0);
    if (IsPopupBrowser(browser)) return;
    CefRefPtr<CefBrowser> browserCopy = browser;
    DispatchToBridge(^(CEFBrowserBridge *bridge) {
        [bridge attachBrowser:browserCopy];
        id<CEFBrowserBridgeDelegate> delegate = bridge.delegate;
        [delegate browserBridgeDidCreateBrowser];
    });
}

void NativeBrowserClient::OnBeforeClose(CefRefPtr<CefBrowser> browser) {
    NSLog(@"NativeBrowserCEF OnBeforeClose browserId=%d", browser ? browser->GetIdentifier() : -1);
    if (IsPopupBrowser(browser)) return;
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
    CefLifeSpanHandler::WindowOpenDisposition target_disposition,
    bool /*user_gesture*/,
    const CefPopupFeatures& /*popupFeatures*/,
    CefWindowInfo& /*windowInfo*/,
    CefRefPtr<CefClient>& /*client*/,
    CefBrowserSettings& /*settings*/,
    CefRefPtr<CefDictionaryValue>& /*extra_info*/,
    bool* /*no_javascript_access*/) {
    // Popups split into two families and we have to keep them apart:
    //
    //   * NEW_POPUP / NEW_WINDOW — `window.open(url, name, "width=...,height=...")`
    //     or shift-click. The page holds the returned WindowProxy and expects
    //     `window.opener` to be set in the child so the two sides can talk
    //     via postMessage. OAuth sign-in (Google, GitHub, Stripe Checkout,
    //     Slack auth, Apple ID…) is the canonical case. If we hijack these
    //     into a tab, the opener link is severed, `window.open()` returns
    //     null, and the callback never fires — sign-in hangs.
    //
    //     Return false with windowInfo untouched. parent_view stays NULL,
    //     so Chrome runtime opens the popup in its own top-level NSWindow
    //     with `window.opener` properly wired.
    //
    //   * NEW_FOREGROUND_TAB / NEW_BACKGROUND_TAB — `target="_blank"`,
    //     middle-click, Cmd+click. No opener relationship is expected.
    //     Route these to our own tab strip.
    //
    // NEW_PICTURE_IN_PICTURE is left to CEF as well (mirrors cefclient).
    switch (target_disposition) {
        case CEF_WOD_NEW_POPUP:
        case CEF_WOD_NEW_WINDOW:
        case CEF_WOD_NEW_PICTURE_IN_PICTURE:
            return false;  // let CEF create a real native popup browser
        default:
            break;
    }

    if (!target_url.empty()) {
        NSString *url = NSStringFromCefString(target_url);
        DispatchToBridge(^(CEFBrowserBridge *bridge) {
            id<CEFBrowserBridgeDelegate> delegate = bridge.delegate;
            [delegate browserBridgeDidRequestNewTabWithURL:url];
        });
    }
    return true;  // we routed it to a tab; cancel native popup creation
}

void NativeBrowserClient::OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString &title) {
    if (IsPopupBrowser(browser)) return;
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
    if (IsPopupBrowser(browser)) return;
    if (!frame || !frame->IsMain()) {
        return;
    }
    NSString *swiftURL = NSStringFromCefString(url);
    DispatchToBridge(^(CEFBrowserBridge *bridge) {
        id<CEFBrowserBridgeDelegate> delegate = bridge.delegate;
        [delegate browserBridgeDidChangeURL:swiftURL];
    });
}

void NativeBrowserClient::OnFaviconURLChange(CefRefPtr<CefBrowser> browser,
                                              const std::vector<CefString>& icon_urls) {
    if (IsPopupBrowser(browser)) return;
    if (icon_urls.empty()) return;
    NSString *urlStr = NSStringFromCefString(icon_urls.front());
    DispatchToBridge(^(CEFBrowserBridge *bridge) {
        id<CEFBrowserBridgeDelegate> delegate = bridge.delegate;
        [delegate browserBridgeDidChangeFaviconURL:urlStr];
    });
}

void NativeBrowserClient::OnLoadingStateChange(CefRefPtr<CefBrowser> browser,
                                               bool isLoading,
                                               bool canGoBack,
                                               bool canGoForward) {
    if (IsPopupBrowser(browser)) return;
    DispatchToBridge(^(CEFBrowserBridge *bridge) {
        id<CEFBrowserBridgeDelegate> delegate = bridge.delegate;
        [delegate browserBridgeDidChangeLoading:isLoading
                                      canGoBack:canGoBack
                                   canGoForward:canGoForward];
    });
}

void NativeBrowserClient::OnLoadingProgressChange(CefRefPtr<CefBrowser> browser, double progress) {
    if (IsPopupBrowser(browser)) return;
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
    if (IsPopupBrowser(browser)) return;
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
    if (IsPopupBrowser(browser)) return;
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
