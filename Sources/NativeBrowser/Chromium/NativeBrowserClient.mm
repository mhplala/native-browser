#import "NativeBrowserClient.h"
#import "CEFBridgeInternal.h"

#import <AppKit/AppKit.h>

NativeBrowserClient::NativeBrowserClient(CEFBrowserBridge *bridge) : bridge_(bridge) {}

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

void NativeBrowserClient::OnFaviconURLChange(CefRefPtr<CefBrowser> browser,
                                              const std::vector<CefString>& icon_urls) {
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
