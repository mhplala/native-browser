#pragma once

#import <AppKit/AppKit.h>

@class CEFBrowserBridge;

NS_ASSUME_NONNULL_BEGIN

/// Obj-C-facing surface of the Swift OSRRenderingView. Exists so CEFBridge.mm
/// can drive the view via a stable contract instead of NSClassFromString /
/// NSInvocation reflection.
@protocol OSRRenderingViewProtocol <NSObject>
@property (nonatomic, weak, nullable) CEFBrowserBridge *bridge;
- (void)updatePaint:(NSData *)data width:(NSInteger)width height:(NSInteger)height;
@end

NS_ASSUME_NONNULL_END
