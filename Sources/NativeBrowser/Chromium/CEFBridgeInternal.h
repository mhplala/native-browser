// Internal header shared between CEFBridge.mm and NativeBrowserClient.mm.
//
// NOT exposed to Swift through the bridging header. Holds:
//
// - inline C++ helpers (string conversion, main-thread dispatch) that both
//   translation units need;
// - the private @interface extension on CEFBrowserBridge declaring methods
//   that the CefClient callbacks reach into.
//
// Importing this from anywhere outside Sources/NativeBrowser/Chromium/ is
// a layering violation.

#pragma once

#import "CEFBridge.h"

#include "include/cef_browser.h"
#include "include/internal/cef_string.h"

@interface CEFBrowserBridge ()
- (void)attachBrowser:(CefRefPtr<CefBrowser>)browser;
- (void)detachBrowser:(CefRefPtr<CefBrowser>)browser;
- (void)createBrowserIfReady;
@end

/// Run `block` on the main thread, synchronously if we are already there
/// and asynchronously otherwise.
static inline void NativeBrowserDispatchToMain(dispatch_block_t block) {
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

/// Convert a CEF UTF-16/UTF-8 string into an NSString. Returns an empty
/// NSString rather than nil so call sites can skip nil-guards.
static inline NSString *NSStringFromCefString(const CefString &string) {
    std::string value = string.ToString();
    NSString *result = [[NSString alloc] initWithBytes:value.data()
                                                length:value.length()
                                              encoding:NSUTF8StringEncoding];
    return result ?: @"";
}
