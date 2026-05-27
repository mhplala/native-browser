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

    private var backItem: NSToolbarItem?
    private var forwardItem: NSToolbarItem?
    private var reloadItem: NSToolbarItem?
    private var addressItem: AddressToolbarItem!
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
            window.toolbarStyle = .unified
        }
        // Hide the title text so a stale page title doesn't sit above the
        // address bar. Make the titlebar transparent too so the toolbar
        // doesn't paint its own opaque material — without this, the address
        // bar's pill backdrop blends into the toolbar and disappears.
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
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
                self?.addressItem?.focusForEditing()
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
        // Kill the hairline under the toolbar — on Tahoe the unified
        // titlebar already provides enough separation via its glass
        // material; the baseline divider just looks like a stray rule.
        toolbar.showsBaselineSeparator = false
        window?.toolbar = toolbar
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        // Bookend with .flexibleSpace so the row floats centered around
        // the address bar.
        [.flexibleSpace, Item.back, Item.forward, Item.reload,
         Item.address, Item.newTab, Item.menu, .flexibleSpace]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Item.back, Item.forward, Item.reload,
         Item.address, Item.newTab, Item.menu]
    }

    func toolbar(_ toolbar: NSToolbar,
                 itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch itemIdentifier {
        case Item.back:
            backItem = makeNativeItem(id: itemIdentifier, symbol: "chevron.backward",
                                      label: "Back", action: #selector(goBack))
            return backItem
        case Item.forward:
            forwardItem = makeNativeItem(id: itemIdentifier, symbol: "chevron.forward",
                                         label: "Forward", action: #selector(goForward))
            return forwardItem
        case Item.reload:
            reloadItem = makeNativeItem(id: itemIdentifier, symbol: "arrow.clockwise",
                                        label: "Reload", action: #selector(reloadOrStop))
            return reloadItem
        case Item.address:
            return makeAddressItem()
        case Item.newTab:
            return makeNativeItem(id: itemIdentifier, symbol: "plus",
                                  label: "New Tab", action: #selector(openNewTabPage))
        case Item.menu:
            return makeMenuItem()
        default:
            return nil
        }
    }

    /// Native Tahoe-styled toolbar item: just provide image + action, the
    /// toolbar renders the pill / glass / hover / press itself. The trick
    /// is `isBordered = true` plus NO custom view — let NSToolbarItem own
    /// the chrome.
    private func makeNativeItem(id: NSToolbarItem.Identifier,
                                symbol: String,
                                label: String,
                                action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.label = label
        item.toolTip = label
        item.target = self
        item.action = action
        item.isBordered = true   // ← Tahoe native pill chrome
        return item
    }

    private func makeMenuItem() -> NSToolbarItem {
        // NSMenuToolbarItem gets the same Tahoe pill chrome and shows a
        // dropdown menu natively on click.
        let menu = NSMenu()
        menu.addItem(withTitle: "About NativeBrowser", action: #selector(showAbout), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Quit NativeBrowser", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let item = NSMenuToolbarItem(itemIdentifier: Item.menu)
        item.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "Menu")
        item.label = "Menu"
        item.toolTip = "Menu"
        item.menu = menu
        item.showsIndicator = false
        item.isBordered = true
        return item
    }

    private func makeAddressItem() -> NSToolbarItem {
        // NSSearchToolbarItem inherits the same native Tahoe pill chrome
        // as the bordered button items (back/forward/reload/new tab/menu).
        // A plain NSToolbarItem with a custom view cannot get that chrome —
        // setting `view` opts the item out of AppKit-drawn chrome entirely.
        let item = AddressToolbarItem(itemIdentifier: Item.address)
        item.label = "Address"
        item.toolTip = "Search or enter URL"
        item.onSubmit = { [weak self] text in
            guard let url = URLNormalizer.normalize(text) else { return }
            self?.browserHost.load(url)
        }
        if let svc = suggestionsService {
            let popover = SuggestionsPopover()
            popover.onSelect = { [weak self] s in
                self?.browserHost.load(s.navigationURL)
            }
            item.suggestionsService = svc
            item.popover = popover
            suggestionsPopover = popover
        }
        addressItem = item
        return item
    }

    // MARK: - Content

    private func configureContent() {
        guard let window = window, let contentView = window.contentView else { return }
        contentView.wantsLayer = true
        browserHost.view.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(browserHost.view)

        // Anchor the OSR view's top to the window's `contentLayoutGuide` —
        // the safe-area guide AppKit provides whenever `fullSizeContentView`
        // is set, marking the rect *below* the toolbar/titlebar.
        //
        // We previously extended the view to `contentView.topAnchor` (full
        // window, behind the toolbar) and injected CSS padding-top into
        // every page to recover the safe area at the html level. That gave
        // Safari-style "scroll-through" but broke any page using
        // `position: fixed` — banners, sticky headers, modals all anchored
        // to viewport y=0, which sat *behind* the toolbar. CSS padding-top
        // on <html> does NOT move fixed-positioned elements because they
        // are positioned relative to the viewport, not the html box.
        //
        // The proper Safari-style fix needs Chromium-level browser-controls
        // support (the mobile address-bar hide/show machinery) which CEF
        // does not expose. Until that lands, accept an opaque-ish toolbar
        // in exchange for layout correctness on every site.
        let topAnchor: NSLayoutYAxisAnchor =
            (window.contentLayoutGuide as? NSLayoutGuide)?.topAnchor ?? contentView.topAnchor

        NSLayoutConstraint.activate([
            browserHost.view.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            browserHost.view.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            browserHost.view.topAnchor.constraint(equalTo: topAnchor),
            browserHost.view.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])
    }

    private func bindBrowser() {
        browserHost.stateDidChange = { [weak self] state in self?.apply(state) }
        apply(browserHost.currentState)
    }

    private func apply(_ state: BrowserState) {
        window?.title = state.title.isEmpty ? "Native Browser" : state.title
        backItem?.isEnabled = state.canGoBack
        forwardItem?.isEnabled = state.canGoForward
        let symbol = state.isLoading ? "xmark" : "arrow.clockwise"
        reloadItem?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Reload")
        if addressItem?.currentEditor() == nil {
            addressItem?.stringValue = state.displayURL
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
    @objc private func showAbout() {
        let alert = NSAlert()
        alert.messageText = "NativeBrowser"
        alert.informativeText = "Chromium via CEF in OSR mode. Swift/AppKit chrome."
        alert.alertStyle = .informational
        alert.runModal()
    }
}
