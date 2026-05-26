#pragma once

#import <Cocoa/Cocoa.h>

#import "OSRRenderingViewProtocol.h"

NS_ASSUME_NONNULL_BEGIN

@protocol CEFBrowserBridgeDelegate <NSObject>
- (void)browserBridgeDidCreateBrowser;
- (void)browserBridgeDidChangeTitle:(NSString *)title;
- (void)browserBridgeDidChangeURL:(NSString *)url;
- (void)browserBridgeDidChangeLoading:(BOOL)isLoading canGoBack:(BOOL)canGoBack canGoForward:(BOOL)canGoForward;
- (void)browserBridgeDidChangeLoadingProgress:(double)progress;
- (void)browserBridgeDidFailWithMessage:(NSString *)message failingURL:(NSString *)url;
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

- (instancetype)initWithInitialURL:(NSString *)initialURL;
- (void)loadURL:(NSString *)url;
- (void)goBack;
- (void)goForward;
- (void)reload;
- (void)stopLoading;
- (void)close;

/// Called by the OSRRenderingView when it is parented to a window. Used by
/// the bridge to spawn the browser once the view is in the hierarchy.
- (void)containerViewDidMoveToWindow;

/// Backing-scale change notification (multi-display moves, etc.) — bridge
/// asks CEF to re-emit GetScreenInfo and re-paint.
- (void)didChangeBackingScale;

/// Invoked from OSRRenderingView when its frame size changes. The bridge
/// asks CEF to re-query GetViewRect and schedule a new OnPaint at the new
/// dimensions.
- (void)didResize;

/// Invoked from CefRenderHandler::OnPaint on the main thread. The bridge
/// hands the payload off to the OSRRenderingView for blitting.
- (void)deliverPaintBuffer:(NSData *)payload width:(int)width height:(int)height;

/// Mouse input forwarding. Coordinates are view-local in DIP. The
/// OSRRenderingView is flipped (top-left origin), matching CEF.
/// `button` values: 0 = left, 1 = middle, 2 = right
/// (`cef_mouse_button_type_t`).
- (void)sendMouseMoveTo:(CGPoint)point modifiers:(uint32_t)modifiers leaving:(BOOL)leaving;
- (void)sendMouseClickAt:(CGPoint)point
                  button:(int)button
                  isDown:(BOOL)isDown
              clickCount:(int)clickCount
               modifiers:(uint32_t)modifiers;
- (void)sendMouseWheelAt:(CGPoint)point deltaX:(int)deltaX deltaY:(int)deltaY;
@end

NS_ASSUME_NONNULL_END
