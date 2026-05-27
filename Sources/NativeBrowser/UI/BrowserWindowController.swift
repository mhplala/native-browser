import AppKit

@MainActor
final class BrowserWindowController: NSWindowController, NSToolbarDelegate {
    private let browserHost: BrowserHosting
    private let suggestionsService: SuggestionsService?
    private var suggestionsPopover: SuggestionsPopover?
    private let toolbarIdentifier = NSToolbar.Identifier("NativeBrowserMainToolbar")

    private enum Item {
        static let back     = NSToolbarItem.Identifier("back")
        static let forward  = NSToolbarItem.Identifier("forward")
        static let reload   = NSToolbarItem.Identifier("reload")
        static let address  = NSToolbarItem.Identifier("address")
        static let newTab   = NSToolbarItem.Identifier("newtab")
        static let menu     = NSToolbarItem.Identifier("menu")
    }

    private var backButton: NSButton!
    private var forwardButton: NSButton!
    private var reloadButton: NSButton!
    private var addressField: AddressBarField!
    private var newTabButton: NSButton!
    private var menuButton: NSButton!
    private var keyMonitor: Any?

    init(browserHost: BrowserHosting, suggestionsService: SuggestionsService?) {
        self.browserHost = browserHost
        self.suggestionsService = suggestionsService
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 760, height: 480)
        window.title = "Native Browser"
        if #available(macOS 11.0, *) {
            window.toolbarStyle = .unifiedCompact
        }
        window.center()
        super.init(window: window)
        configureToolbar()
        configureContent()
        bindBrowser()
    }

    required init?(coder: NSCoder) { nil }

    override func windowDidLoad() {
        super.windowDidLoad()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.modifierFlags.contains(.command),
               event.charactersIgnoringModifiers?.lowercased() == "l" {
                self?.addressField?.focusForEditing()
                return nil  // consume
            }
            return event
        }
    }

    override func close() {
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        browserHost.close()
        super.close()
    }

    // MARK: - Toolbar setup

    private func configureToolbar() {
        let toolbar = NSToolbar(identifier: toolbarIdentifier)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.showsBaselineSeparator = false
        window?.toolbar = toolbar
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Item.back, Item.forward, Item.reload, Item.address, Item.newTab, Item.menu]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar,
                 itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch itemIdentifier {
        case Item.back:    return makeButtonItem(id: itemIdentifier, symbol: "chevron.backward", action: #selector(goBack), keep: &backButton)
        case Item.forward: return makeButtonItem(id: itemIdentifier, symbol: "chevron.forward", action: #selector(goForward), keep: &forwardButton)
        case Item.reload:  return makeButtonItem(id: itemIdentifier, symbol: "arrow.clockwise", action: #selector(reloadOrStop), keep: &reloadButton)
        case Item.address: return makeAddressItem()
        case Item.newTab:  return makeButtonItem(id: itemIdentifier, symbol: "plus", action: #selector(openNewTabPage), keep: &newTabButton)
        case Item.menu:    return makeButtonItem(id: itemIdentifier, symbol: "ellipsis", action: #selector(showMenu(_:)), keep: &menuButton)
        default:           return nil
        }
    }

    private func makeButtonItem(id: NSToolbarItem.Identifier, symbol: String, action: Selector, keep button: inout NSButton!) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        let b = NSButton(image: img ?? NSImage(), target: self, action: action)
        b.bezelStyle = .accessoryBarAction
        b.isBordered = false
        b.imagePosition = .imageOnly
        button = b
        item.view = b
        return item
    }

    private func makeAddressItem() -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: Item.address)
        let field = AddressBarField()
        field.onSubmit = { [weak self] text in
            guard let url = URLNormalizer.normalize(text) else { return }
            self?.browserHost.load(url)
        }
        if let svc = suggestionsService {
            let popover = SuggestionsPopover()
            popover.onSelect = { [weak self] s in
                self?.browserHost.load(s.navigationURL)
            }
            field.suggestionsService = svc
            field.popover = popover
            suggestionsPopover = popover
        }
        addressField = field
        item.view = field
        item.minSize = NSSize(width: 200, height: 24)
        item.maxSize = NSSize(width: 5000, height: 24)
        return item
    }

    // MARK: - Content

    private func configureContent() {
        guard let contentView = window?.contentView else { return }
        contentView.wantsLayer = true
        browserHost.view.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(browserHost.view)
        NSLayoutConstraint.activate([
            browserHost.view.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            browserHost.view.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            browserHost.view.topAnchor.constraint(equalTo: contentView.topAnchor),
            browserHost.view.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])
    }

    private func bindBrowser() {
        browserHost.stateDidChange = { [weak self] state in self?.apply(state) }
        apply(browserHost.currentState)
    }

    private func apply(_ state: BrowserState) {
        window?.title = state.title.isEmpty ? "Native Browser" : state.title
        backButton?.isEnabled = state.canGoBack
        forwardButton?.isEnabled = state.canGoForward
        let stopName = "xmark"
        let reloadName = "arrow.clockwise"
        let img = NSImage(systemSymbolName: state.isLoading ? stopName : reloadName, accessibilityDescription: nil)
        reloadButton?.image = img
        if addressField?.currentEditor() == nil {
            addressField?.stringValue = state.displayURL
        }
    }

    // MARK: - Toolbar actions

    @objc private func goBack() { browserHost.goBack() }
    @objc private func goForward() { browserHost.goForward() }
    @objc private func reloadOrStop() {
        if browserHost.currentState.isLoading {
            browserHost.stopLoading()
        } else {
            browserHost.reload()
        }
    }
    @objc private func openNewTabPage() { browserHost.load("app://newtab") }
    @objc private func showMenu(_ sender: NSButton) {
        let menu = NSMenu()
        menu.addItem(withTitle: "About NativeBrowser", action: #selector(showAbout), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Quit NativeBrowser", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }
    @objc private func showAbout() {
        let alert = NSAlert()
        alert.messageText = "NativeBrowser"
        alert.informativeText = "Chromium via CEF in OSR mode. Swift/AppKit chrome."
        alert.alertStyle = .informational
        alert.runModal()
    }
}
