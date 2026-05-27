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
@end

NS_ASSUME_NONNULL_END
