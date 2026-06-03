import AppKit

/// Floating panel that displays a streaming LLM summary of the current page.
///
/// Lifecycle: built lazily on first Cmd+Shift+S; thereafter cleared and
/// re-populated for each new request. We deliberately use NSPanel (not
/// NSWindow) so:
///   • main browser window keeps focus (you can scroll the page while
///     the summary streams).
///   • the panel auto-hides when the app is backgrounded.
///   • we get the standard utility-window chrome (smaller title bar,
///     no full-screen button).
///
/// Position: top-right of the active browser window. We sit just inside
/// the window's right edge so the panel doesn't drift off-screen on
/// small displays.
@MainActor
final class SummaryPanel {

    /// Singleton — only one panel per app session. summarizeCurrentPage
    /// re-uses the same instance, swapping its content.
    static let shared = SummaryPanel()

    private var panel: NSPanel?
    private var textView: NSTextView?
    private var statusLabel: NSTextField?

    private init() {}

    // MARK: - Public API

    /// Reveal the panel and clear any previous content. Anchors to
    /// `anchor` window's right edge. Idempotent — calling again before
    /// the prior summary finishes just resets the content.
    func showAndReset(anchoredTo anchor: NSWindow?) {
        let p = ensurePanel()
        positionRelative(to: anchor)
        textView?.string = ""
        setStatus("提取页面内容…")
        p.orderFront(nil)
    }

    /// Append a streamed chunk of LLM output to the summary area. Caller
    /// is expected to send small fragments (a few chars to a sentence).
    /// We scroll-to-bottom after each append so the latest text stays in
    /// view, matching the streaming UX users expect from ChatGPT/Claude.
    func appendChunk(_ chunk: String) {
        guard let tv = textView else { return }
        let attr = NSAttributedString(
            string: chunk,
            attributes: [
                .font: NSFont.systemFont(ofSize: 14),
                .foregroundColor: NSColor.labelColor,
            ]
        )
        tv.textStorage?.append(attr)
        tv.scrollRangeToVisible(NSRange(location: tv.string.utf16.count, length: 0))
    }

    /// Replace the small status caption above the text area. Call with
    /// "" (or nil) to hide the caption row.
    func setStatus(_ status: String?) {
        statusLabel?.stringValue = status ?? ""
        statusLabel?.isHidden = (status ?? "").isEmpty
    }

    /// Force-hide the panel (Esc key, or when caller wants to dismiss).
    func hide() {
        panel?.orderOut(nil)
    }

    // MARK: - Lazy build

    private func ensurePanel() -> NSPanel {
        if let p = panel { return p }

        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 560),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .hudWindow, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.title = "Page Summary"
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        // utility + hud + nonactivating ⇒ panel never steals focus from the
        // browser window. Keyboard shortcuts still flow to the main window.
        p.hidesOnDeactivate = true
        p.titlebarAppearsTransparent = false

        // Status caption (small label above the text area)
        let status = NSTextField(labelWithString: "")
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.translatesAutoresizingMaskIntoConstraints = false
        status.lineBreakMode = .byTruncatingTail
        status.maximumNumberOfLines = 1
        statusLabel = status

        // Scrollable text area — read-only NSTextView with rich-text
        // streaming append. RTF off (we just inject NSAttributedString
        // chunks); no editor affordances.
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        let tv = NSTextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 8, height: 8)
        tv.font = .systemFont(ofSize: 14)
        tv.textColor = .labelColor
        tv.allowsUndo = false
        tv.autoresizingMask = [.width]
        scroll.documentView = tv
        textView = tv

        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(status)
        container.addSubview(scroll)
        NSLayoutConstraint.activate([
            status.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            status.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            status.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),

            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            scroll.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 6),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
        ])

        p.contentView = container
        panel = p
        return p
    }

    private func positionRelative(to anchor: NSWindow?) {
        guard let p = panel else { return }
        if let anchor {
            // Top-right inside the anchor window — 12pt inset from the
            // right edge, vertically centered-ish (just under the toolbar).
            let aFrame = anchor.frame
            let inset: CGFloat = 12
            let topOffset: CGFloat = 60
            let pSize = p.frame.size
            let x = aFrame.maxX - pSize.width - inset
            let y = aFrame.maxY - topOffset - pSize.height
            p.setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            p.center()
        }
    }
}
