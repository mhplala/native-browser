// Test-only stub for CEFBrowserBridge. The unit test for OSRRenderingView
// only exercises pure NSEvent-to-EVENTFLAG translation and never causes
// the view's optional bridge to be dereferenced (it's left nil). But the
// Swift module references CEFBrowserBridge as the type of an @objc weak
// property and via objc_msgSend call sites — the linker needs the class
// symbol to exist. This stub provides an empty implementation matching
// the public surface declared in CEFBridge.h, so the test binary links
// without pulling in the full CEF-dependent translation unit.

#import "../../Sources/NativeBrowser/Chromium/CEFBridge.h"

@implementation CEFApplicationBridge
+ (NSApplication *)sharedApplication { return NSApp; }
+ (BOOL)isVendorPrepared { return NO; }
+ (BOOL)start { return NO; }
+ (NSString *)lastErrorMessage { return @""; }
+ (void)runMessageLoop {}
+ (void)quitMessageLoop {}
+ (void)shutdown {}
@end

@implementation CEFBrowserBridge {
    NSView *_view;
}
@synthesize delegate = _delegate;

- (instancetype)initWithInitialURL:(NSString *)initialURL {
    self = [super init];
    if (self) {
        _view = [[NSView alloc] init];
    }
    return self;
}

- (NSView *)view { return _view; }
- (void)loadURL:(NSString *)url {}
- (void)goBack {}
- (void)goForward {}
- (void)reload {}
- (void)stopLoading {}
- (void)close {}
- (void)containerViewDidMoveToWindow {}
- (void)didChangeBackingScale {}
- (void)didResize {}
- (void)deliverPaintBuffer:(NSData *)payload width:(int)width height:(int)height {}
- (void)notifyFocusChanged:(BOOL)focused {}
- (void)sendMouseMoveTo:(CGPoint)point modifiers:(uint32_t)modifiers leaving:(BOOL)leaving {}
- (void)sendMouseClickAt:(CGPoint)point
                  button:(int)button
                  isDown:(BOOL)isDown
              clickCount:(int)clickCount
               modifiers:(uint32_t)modifiers {}
- (void)sendMouseWheelAt:(CGPoint)point deltaX:(int)deltaX deltaY:(int)deltaY {}
- (void)sendKeyEvent:(CEFKeyEventKind)kind
           character:(uint16_t)character
unmodifiedCharacter:(uint16_t)unmodifiedCharacter
       nativeKeyCode:(int)nativeKeyCode
      windowsKeyCode:(int)windowsKeyCode
           modifiers:(uint32_t)modifiers
         isSystemKey:(BOOL)isSystemKey {}
@end
