#pragma once

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@protocol CEFBrowserBridgeDelegate <NSObject>
- (void)browserBridgeDidCreateBrowser;
- (void)browserBridgeDidChangeTitle:(NSString *)title;
- (void)browserBridgeDidChangeURL:(NSString *)url;
- (void)browserBridgeDidChangeLoading:(BOOL)isLoading canGoBack:(BOOL)canGoBack canGoForward:(BOOL)canGoForward;
- (void)browserBridgeDidChangeLoadingProgress:(double)progress;
- (void)browserBridgeDidFailWithMessage:(NSString *)message failingURL:(NSString *)url;
- (void)browserBridgeDidChangeFaviconURL:(NSString *)faviconURL;
- (void)browserBridgeDidRequestNewTabWithURL:(NSString *)url;
@end

@protocol CEFBrowserBridgeHistorySink <NSObject>
- (void)recordVisit:(NSString *)url title:(NSString *)title;
@end

@interface CEFApplicationBridge : NSObject
+ (NSApplication *)sharedApplication;
+ (BOOL)isVendorPrepared;
+ (BOOL)start;
+ (NSString *)lastErrorMessage;
+ (void)runMessageLoop;
+ (void)quitMessageLoop;
+ (void)shutdown;

/// Issue a streaming POST using CEF's native network stack (chromium net,
/// shared with all page loads — automatic system-proxy + ATS-friendly TLS
/// + HTTP/2 + everything else chromium does for web requests).
///
/// Built for SSE / Chat Completions style endpoints where bytes trickle
/// in over a single long-lived response. `onChunk` fires (on main queue)
/// for every byte slice CEF receives; `onComplete` fires once at the
/// end (or on error, with the NSError populated).
+ (void)streamPOST:(NSString *)url
       bearerToken:(nullable NSString *)bearerToken
              body:(NSData *)body
           onChunk:(void (^)(NSData *chunk))onChunk
        onComplete:(void (^)(NSError * _Nullable error))onComplete;
@end

@interface CEFBrowserBridge : NSObject
@property (nonatomic, readonly) NSView *view;
@property (nonatomic, weak, nullable) id<CEFBrowserBridgeDelegate> delegate;

/// Cached during OnTitleChange dispatch, read when OnLoadEnd records the
/// visit. Empty string until the first title arrives.
@property (nonatomic, copy) NSString *lastKnownTitle;

/// Set by ChromiumBrowserHost on init. The bridge forwards visits here.
/// Nil means history recording is off.
@property (nonatomic, weak, nullable) id<CEFBrowserBridgeHistorySink> historySink;

/// Forward a successful main-frame load into HistoryStore. The bridge
/// reads -lastKnownTitle and the supplied URL.
- (void)recordHistoryForURL:(NSString *)url;

- (instancetype)initWithInitialURL:(NSString *)initialURL;
- (void)loadURL:(NSString *)url;
- (void)goBack;
- (void)goForward;
- (void)reload;
- (void)stopLoading;
- (void)close;

/// Called by BrowserContainerView when it is parented to a window. CEF's
/// SetAsChild needs the parent NSView to be in a real window, so we
/// defer createBrowser until then.
- (void)containerViewDidMoveToWindow;

/// Extract the current page's display text (post-render, no markup, what
/// CefFrame::GetText returns — equivalent to document.body.innerText but
/// skips invisible elements and respects whitespace collapse rules).
///
/// Async: CEF round-trips through the renderer process. Completion fires
/// on the main queue with the extracted text on success, or nil on any
/// failure path (no browser yet, no main frame, render process gone).
/// On a fresh app://newtab tab the text will be the rendered HTML text
/// of newtab.html — caller should treat very short text as "nothing
/// interesting to summarize".
- (void)extractPageTextWithCompletion:(void (^)(NSString * _Nullable text))completion;
@end

NS_ASSUME_NONNULL_END
