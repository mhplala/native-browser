#pragma once

#import <Cocoa/Cocoa.h>

#import "OSRRenderingViewProtocol.h"

NS_ASSUME_NONNULL_BEGIN

/// Key event types matching cef_key_event_type_t from cef_types.h.
typedef NS_ENUM(NSInteger, CEFKeyEventKind) {
    CEFKeyEventRawKeyDown = 0,
    CEFKeyEventKeyDown    = 1,
    CEFKeyEventKeyUp      = 2,
    CEFKeyEventChar       = 3,
};

@protocol CEFBrowserBridgeDelegate <NSObject>
- (void)browserBridgeDidCreateBrowser;
- (void)browserBridgeDidChangeTitle:(NSString *)title;
- (void)browserBridgeDidChangeURL:(NSString *)url;
- (void)browserBridgeDidChangeLoading:(BOOL)isLoading canGoBack:(BOOL)canGoBack canGoForward:(BOOL)canGoForward;
- (void)browserBridgeDidChangeLoadingProgress:(double)progress;
- (void)browserBridgeDidFailWithMessage:(NSString *)message failingURL:(NSString *)url;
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

/// Notify Chromium that the windowless browser's focus state changed —
/// driven by OSRRenderingView.becomeFirstResponder / resignFirstResponder
/// and by window key-state transitions. Without this, the caret in a
/// focused <input> never blinks because Chromium's RenderWidgetHost
/// stays in its initial "unfocused" state after the address bar steals
/// first responder once.
- (void)notifyFocusChanged:(BOOL)focused;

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

/// Forward a key event to Chromium. `character` and `unmodifiedCharacter`
/// are UTF-16 code units for the typed character (0 for non-printable
/// keys like arrows or delete). `nativeKeyCode` is NSEvent.keyCode.
/// `windowsKeyCode` is Chromium's Windows-style VKEY_*.
- (void)sendKeyEvent:(CEFKeyEventKind)kind
           character:(uint16_t)character
unmodifiedCharacter:(uint16_t)unmodifiedCharacter
       nativeKeyCode:(int)nativeKeyCode
      windowsKeyCode:(int)windowsKeyCode
           modifiers:(uint32_t)modifiers
         isSystemKey:(BOOL)isSystemKey;
@end

NS_ASSUME_NONNULL_END
