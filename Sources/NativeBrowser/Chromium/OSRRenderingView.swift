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
}
