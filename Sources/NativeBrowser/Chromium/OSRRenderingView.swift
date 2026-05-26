import AppKit

/// Hosts Chromium's off-screen-rendered output.
///
/// Layer-backed, flipped (matching CEF's top-left origin), accepts first
/// responder. Bridge calls `updatePaint(_:width:height:)` on every OnPaint;
/// the Data is wrapped in a CGImage and assigned to `layer.contents`.
/// Mouse / keyboard / scroll forwarding lives in later tasks.
@objc(OSRRenderingView)
@MainActor
final class OSRRenderingView: NSView, @preconcurrency OSRRenderingViewProtocol {
    @objc weak var bridge: CEFBrowserBridge?

    private static let sharedColorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let scale = window?.backingScaleFactor {
            layer?.contentsScale = scale
        }
        bridge?.containerViewDidMoveToWindow()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let oldSize = frame.size
        super.setFrameSize(newSize)
        if newSize != oldSize {
            bridge?.didResize()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let scale = window?.backingScaleFactor {
            layer?.contentsScale = scale
        }
        bridge?.didChangeBackingScale()
    }

    /// Invoked by the bridge on the main thread on every CEF OnPaint.
    @objc
    func updatePaint(_ data: Data, width: Int, height: Int) {
        guard width > 0, height > 0, data.count >= width * height * 4 else { return }
        // CEF's CefRenderHandler::OnPaint contract guarantees a tightly-packed
        // BGRA8 buffer with no row padding (stride == width * 4). If CEF ever
        // adopts dirty-rect partial updates with padding, this will need to
        // honor an explicit stride parameter.
        let bytesPerRow = width * 4
        guard let provider = CGDataProvider(data: data as CFData) else { return }
        let colorSpace = Self.sharedColorSpace
        // Chromium gives us BGRA8888 in memory order (B,G,R,A). On
        // little-endian ARM64 that is byteOrder32Little with premultipliedFirst.
        let bitmapInfo: CGBitmapInfo = [
            CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue),
            .byteOrder32Little,
        ]
        guard let cgImage = CGImage(
            width: width, height: height,
            bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) else { return }
        layer?.contents = cgImage
    }

    // MARK: - Mouse input forwarding

    /// CEF EVENTFLAG_* bitmap from cef_types.h.
    private enum CefEventFlags {
        static let capsLockOn: UInt32    = 1 << 0
        static let shiftDown: UInt32     = 1 << 1
        static let controlDown: UInt32   = 1 << 2
        static let altDown: UInt32       = 1 << 3
        static let leftMouseButton: UInt32   = 1 << 4
        static let middleMouseButton: UInt32 = 1 << 5
        static let rightMouseButton: UInt32  = 1 << 6
        static let commandDown: UInt32   = 1 << 7
        static let numLockOn: UInt32     = 1 << 8
        static let isKeyPad: UInt32      = 1 << 9
        static let isLeft: UInt32        = 1 << 10
        static let isRight: UInt32       = 1 << 11
    }

    fileprivate func cefModifiers(from event: NSEvent) -> UInt32 {
        var flags: UInt32 = 0
        let m = event.modifierFlags
        if m.contains(.capsLock) { flags |= CefEventFlags.capsLockOn }
        if m.contains(.shift)    { flags |= CefEventFlags.shiftDown }
        if m.contains(.control)  { flags |= CefEventFlags.controlDown }
        if m.contains(.option)   { flags |= CefEventFlags.altDown }
        if m.contains(.command)  { flags |= CefEventFlags.commandDown }
        let buttons = NSEvent.pressedMouseButtons
        if (buttons & 1) != 0 { flags |= CefEventFlags.leftMouseButton }
        if (buttons & 2) != 0 { flags |= CefEventFlags.rightMouseButton }
        if (buttons & 4) != 0 { flags |= CefEventFlags.middleMouseButton }
        return flags
    }

    private func locationInFlippedView(_ event: NSEvent) -> CGPoint {
        // isFlipped == true → convertPoint:fromView: gives top-left coords.
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: p.x, y: p.y)
    }

    override func mouseDown(with event: NSEvent) {
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        let p = locationInFlippedView(event)
        bridge?.sendMouseClick(at: p, button: 0, isDown: true,
                               clickCount: Int32(event.clickCount),
                               modifiers: cefModifiers(from: event))
    }

    override func mouseUp(with event: NSEvent) {
        let p = locationInFlippedView(event)
        bridge?.sendMouseClick(at: p, button: 0, isDown: false,
                               clickCount: Int32(event.clickCount),
                               modifiers: cefModifiers(from: event))
    }

    override func rightMouseDown(with event: NSEvent) {
        let p = locationInFlippedView(event)
        bridge?.sendMouseClick(at: p, button: 2, isDown: true,
                               clickCount: Int32(event.clickCount),
                               modifiers: cefModifiers(from: event))
    }

    override func rightMouseUp(with event: NSEvent) {
        let p = locationInFlippedView(event)
        bridge?.sendMouseClick(at: p, button: 2, isDown: false,
                               clickCount: Int32(event.clickCount),
                               modifiers: cefModifiers(from: event))
    }

    override func otherMouseDown(with event: NSEvent) {
        let p = locationInFlippedView(event)
        bridge?.sendMouseClick(at: p, button: 1, isDown: true,
                               clickCount: Int32(event.clickCount),
                               modifiers: cefModifiers(from: event))
    }

    override func otherMouseUp(with event: NSEvent) {
        let p = locationInFlippedView(event)
        bridge?.sendMouseClick(at: p, button: 1, isDown: false,
                               clickCount: Int32(event.clickCount),
                               modifiers: cefModifiers(from: event))
    }

    override func mouseMoved(with event: NSEvent) {
        let p = locationInFlippedView(event)
        bridge?.sendMouseMove(to: p, modifiers: cefModifiers(from: event), leaving: false)
    }

    override func mouseDragged(with event: NSEvent) {
        let p = locationInFlippedView(event)
        bridge?.sendMouseMove(to: p, modifiers: cefModifiers(from: event), leaving: false)
    }

    override func rightMouseDragged(with event: NSEvent) {
        let p = locationInFlippedView(event)
        bridge?.sendMouseMove(to: p, modifiers: cefModifiers(from: event), leaving: false)
    }

    override func otherMouseDragged(with event: NSEvent) {
        let p = locationInFlippedView(event)
        bridge?.sendMouseMove(to: p, modifiers: cefModifiers(from: event), leaving: false)
    }

    override func mouseExited(with event: NSEvent) {
        let p = locationInFlippedView(event)
        bridge?.sendMouseMove(to: p, modifiers: cefModifiers(from: event), leaving: true)
    }

    override func scrollWheel(with event: NSEvent) {
        let p = locationInFlippedView(event)
        // macOS reports deltas in points; CEF expects pixel-ish deltas.
        // The 40 multiplier for non-precise wheels matches cefclient.
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 40.0
        let deltaX = Int32(event.scrollingDeltaX * scale)
        let deltaY = Int32(event.scrollingDeltaY * scale)
        bridge?.sendMouseWheel(at: p, deltaX: deltaX, deltaY: deltaY)
    }

    // MARK: - Tracking area (for mouseMoved/mouseExited delivery)

    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let opts: NSTrackingArea.Options = [
            .activeInKeyWindow,
            .mouseEnteredAndExited,
            .mouseMoved,
            .inVisibleRect,
        ]
        let area = NSTrackingArea(rect: .zero, options: opts, owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }
}
