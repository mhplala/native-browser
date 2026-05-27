import AppKit

@MainActor
final class SuggestionsPopover: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    var onSelect: ((Suggestion) -> Void)?

    private(set) var results: [Suggestion] = []
    private var selectedIndex: Int? = nil

    private let panel: NSPanel
    private let tableView: NSTableView
    private let scrollView: NSScrollView

    override init() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 1),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.hasShadow = true
        panel.backgroundColor = .clear
        panel.isOpaque = false

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.borderType = .noBorder

        let table = NSTableView()
        table.headerView = nil
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .regular
        table.allowsEmptySelection = true
        table.gridStyleMask = []
        table.rowHeight = 34

        let col = NSTableColumn(identifier: .init("suggestion"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        scroll.documentView = table

        // (target/action set below in init after super.init so self is valid)

        // Rounded corner container view
        let bg = NSVisualEffectView()
        bg.material = .menu
        bg.blendingMode = .behindWindow
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 10
        bg.layer?.masksToBounds = true
        bg.addSubview(scroll)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: bg.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: bg.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: bg.topAnchor, constant: 4),
            scroll.bottomAnchor.constraint(equalTo: bg.bottomAnchor, constant: -4),
        ])
        panel.contentView = bg

        self.panel = panel
        self.tableView = table
        self.scrollView = scroll
        super.init()
        table.dataSource = self
        table.delegate = self
        // Single click on a row commits the suggestion.
        table.target = self
        table.action = #selector(rowClicked)
    }

    @objc private func rowClicked() {
        let idx = tableView.selectedRow
        guard idx >= 0, idx < results.count else { return }
        let s = results[idx]
        selectedIndex = idx
        onSelect?(s)
        close()
    }

    func show(results: [Suggestion], anchorBelow field: NSView) {
        self.results = results
        if results.isEmpty {
            close()
            return
        }
        if let prev = selectedIndex, prev >= results.count {
            selectedIndex = nil
        }
        tableView.reloadData()

        guard let fieldWindow = field.window else { return }
        let fieldRect = field.convert(field.bounds, to: nil)
        let screenRect = fieldWindow.convertToScreen(fieldRect)
        let height = CGFloat(min(results.count, 8)) * tableView.rowHeight + 8
        let popoverFrame = NSRect(
            x: screenRect.origin.x,
            y: screenRect.origin.y - height - 4,
            width: screenRect.width,
            height: height
        )
        panel.setFrame(popoverFrame, display: true)
        if !panel.isVisible {
            fieldWindow.addChildWindow(panel, ordered: .above)
        }
    }

    func close() {
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        selectedIndex = nil
    }

    var selected: Suggestion? {
        selectedIndex.flatMap { idx in results.indices.contains(idx) ? results[idx] : nil }
    }

    func selectNext() {
        guard !results.isEmpty else { return }
        let i = selectedIndex.map { min($0 + 1, results.count - 1) } ?? 0
        selectedIndex = i
        tableView.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
        tableView.scrollRowToVisible(i)
    }

    func selectPrevious() {
        guard !results.isEmpty else { return }
        let i = selectedIndex.map { max($0 - 1, 0) } ?? (results.count - 1)
        selectedIndex = i
        tableView.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
        tableView.scrollRowToVisible(i)
    }

    // MARK: - NSTableViewDataSource

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    // MARK: - NSTableViewDelegate

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cellId = NSUserInterfaceItemIdentifier("suggestion-cell")
        let view = (tableView.makeView(withIdentifier: cellId, owner: self) as? SuggestionRowView)
            ?? SuggestionRowView()
        view.identifier = cellId
        view.configure(with: results[row])
        return view
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let idx = tableView.selectedRow
        selectedIndex = idx >= 0 ? idx : nil
    }
}

private final class SuggestionRowView: NSTableCellView {
    private let icon = NSTextField(labelWithString: "")
    private let label = NSTextField(labelWithString: "")
    private let kindLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        icon.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        kindLabel.translatesAutoresizingMaskIntoConstraints = false
        icon.font = .systemFont(ofSize: 12)
        label.font = .systemFont(ofSize: 13)
        label.lineBreakMode = .byTruncatingTail
        kindLabel.font = .systemFont(ofSize: 11)
        kindLabel.textColor = .secondaryLabelColor
        addSubview(icon)
        addSubview(label)
        addSubview(kindLabel)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: kindLabel.leadingAnchor, constant: -8),
            kindLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            kindLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { nil }

    func configure(with s: Suggestion) {
        switch s.kind {
        case .history:
            icon.stringValue = "🌐"
            kindLabel.stringValue = "history"
        case .search:
            icon.stringValue = "🔍"
            kindLabel.stringValue = "search"
        }
        label.stringValue = s.displayText
    }
}
