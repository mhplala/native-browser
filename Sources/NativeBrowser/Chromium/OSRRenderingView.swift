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

    /// Propagate focus to Chromium so the caret blinks in focused inputs.
    /// `SetFocus(true)` is called once at browser attach in CEFBridge, but
    /// any later focus shift (e.g. user clicks the address bar then clicks
    /// back into the page) leaves CEF stuck in `unfocused` without this.
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { bridge?.notifyFocusChanged(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { bridge?.notifyFocusChanged(false) }
        return ok
    }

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

    internal func cefModifiers(from event: NSEvent) -> UInt32 {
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
        let (dx, dy) = Self.cefWheelDelta(
            scrollingDeltaX: event.scrollingDeltaX,
            scrollingDeltaY: event.scrollingDeltaY,
            hasPreciseScrollingDeltas: event.hasPreciseScrollingDeltas
        )
        bridge?.sendMouseWheel(at: p, deltaX: dx, deltaY: dy)
    }

    /// macOS reports scroll deltas in points; CEF expects pixel-ish integer
    /// deltas. Precise (trackpad) deltas pass through 1:1; coarse (mouse
    /// wheel) deltas are multiplied by 40 to match cefclient's behavior.
    /// `nonisolated` so the unit test can pin the contract without
    /// constructing an NSEvent or hopping to the main actor.
    nonisolated static func cefWheelDelta(scrollingDeltaX: CGFloat,
                                          scrollingDeltaY: CGFloat,
                                          hasPreciseScrollingDeltas: Bool) -> (Int32, Int32) {
        let scale: CGFloat = hasPreciseScrollingDeltas ? 1.0 : 40.0
        return (Int32(scrollingDeltaX * scale), Int32(scrollingDeltaY * scale))
    }

    // MARK: - Keyboard input forwarding

    /// NSEvent.keyCode → Chromium Windows VKEY_*. Covers the common keys
    /// for MVP; everything else falls through to the raw native code
    /// (Chromium often handles it via native_key_code anyway).
    /// Reference: ui/events/keycodes/keyboard_codes.h.
    internal func windowsKeyCode(from event: NSEvent) -> Int32 {
        switch event.keyCode {
        case 0x33: return 0x08    // VKEY_BACK (delete/backspace)
        case 0x30: return 0x09    // VKEY_TAB
        case 0x24: return 0x0D    // VKEY_RETURN
        case 0x35: return 0x1B    // VKEY_ESCAPE
        case 0x31: return 0x20    // VKEY_SPACE
        case 0x7E: return 0x26    // VKEY_UP
        case 0x7D: return 0x28    // VKEY_DOWN
        case 0x7B: return 0x25    // VKEY_LEFT
        case 0x7C: return 0x27    // VKEY_RIGHT
        case 0x75: return 0x2E    // VKEY_DELETE (forward-delete)
        case 0x73: return 0x24    // VKEY_HOME
        case 0x77: return 0x23    // VKEY_END
        case 0x74: return 0x21    // VKEY_PRIOR (page up)
        case 0x79: return 0x22    // VKEY_NEXT (page down)
        default:
            // For printable characters, uppercase ASCII matches Chromium's
            // expectation for letters / digits.
            if let s = event.charactersIgnoringModifiers,
               let scalar = s.unicodeScalars.first {
                let upper = Character(scalar).uppercased()
                if let upperScalar = upper.unicodeScalars.first, upperScalar.value < 0x80 {
                    return Int32(upperScalar.value)
                }
            }
            return Int32(event.keyCode)
        }
    }

    private func firstUTF16(_ s: String?) -> UInt16 {
        guard let s, !s.isEmpty else { return 0 }
        return s.utf16.first ?? 0
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = cefModifiers(from: event)
        let wvk = windowsKeyCode(from: event)
        let ch = firstUTF16(event.characters)
        let unmodCh = firstUTF16(event.charactersIgnoringModifiers)

        // is_system_key is a Windows concept (Alt-key menu activation). On
        // macOS it is always false — see cefclient's osr_window_mac.mm. The
        // previous mapping of "Cmd held" to is_system_key=true confused
        // Chromium's shortcut handling and would mis-route Cmd+letter combos
        // once clipboard/IME lands.

        // RAWKEYDOWN first — needed for shortcut detection and focus moves.
        bridge?.sendKeyEvent(.rawKeyDown,
                             character: 0,
                             unmodifiedCharacter: 0,
                             nativeKeyCode: Int32(event.keyCode),
                             windowsKeyCode: wvk,
                             modifiers: modifiers,
                             isSystemKey: false)

        // CHAR follows for text-input commit. Skip if no printable char.
        if ch != 0 {
            bridge?.sendKeyEvent(.char,
                                 character: ch,
                                 unmodifiedCharacter: unmodCh,
                                 nativeKeyCode: Int32(event.keyCode),
                                 windowsKeyCode: wvk,
                                 modifiers: modifiers,
                                 isSystemKey: false)
        }
    }

    override func keyUp(with event: NSEvent) {
        bridge?.sendKeyEvent(.keyUp,
                             character: 0,
                             unmodifiedCharacter: 0,
                             nativeKeyCode: Int32(event.keyCode),
                             windowsKeyCode: windowsKeyCode(from: event),
                             modifiers: cefModifiers(from: event),
                             isSystemKey: false)
    }

    override func flagsChanged(with event: NSEvent) {
        // Modifier-only presses (Shift / Cmd / etc.). Send RAWKEYDOWN with
        // updated modifier mask so Chromium tracks state. No CHAR event.
        bridge?.sendKeyEvent(.rawKeyDown,
                             character: 0,
                             unmodifiedCharacter: 0,
                             nativeKeyCode: Int32(event.keyCode),
                             windowsKeyCode: 0,
                             modifiers: cefModifiers(from: event),
                             isSystemKey: false)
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
