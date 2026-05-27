import AppKit

@MainActor
final class BrowserWindowController: NSWindowController, NSToolbarDelegate {

    // MARK: - Dependencies
    private let tabManager: TabManager
    private let suggestionsService: SuggestionsService?

    // MARK: - Static toolbar item identifiers
    private enum Item {
        static let back    = NSToolbarItem.Identifier("back")
        static let forward = NSToolbarItem.Identifier("forward")
        static let reload  = NSToolbarItem.Identifier("reload")
        static let address = NSToolbarItem.Identifier("address")
        static let newTab  = NSToolbarItem.Identifier("newtab")
        static let menu    = NSToolbarItem.Identifier("menu")
    }
    private let toolbarIdentifier = NSToolbar.Identifier("NativeBrowserMainToolbar")

    // MARK: - Cached toolbar item references
    private var backItem: NSToolbarItem?
    private var forwardItem: NSToolbarItem?
    private var reloadItem: NSToolbarItem?
    private var addressItem: AddressToolbarItem!

    // MARK: - View management
    /// Maps tab ID → BrowserContainerView so we can show/hide on tab switch.
    private var tabViews: [UUID: NSView] = [:]

    // MARK: - Misc
    private var keyMonitor: Any?
    private var suggestionsPopover: SuggestionsPopover?

    // MARK: - Init

    init(tabManager: TabManager, suggestionsService: SuggestionsService?) {
        self.tabManager = tabManager
        self.suggestionsService = suggestionsService

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 760, height: 480)
        window.title = "Native Browser"
        if #available(macOS 11.0, *) { window.toolbarStyle = .unified }
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.center()

        super.init(window: window)
        configureToolbar()
        configureContent()
        bindTabManager()
    }

    required init?(coder: NSCoder) { nil }

    override func windowDidLoad() {
        super.windowDidLoad()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyDown(event)
        }
    }

    override func close() {
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        for tab in tabManager.tabs { tab.browserHost.close() }
        super.close()
    }

    // MARK: - Keyboard shortcuts

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard event.modifierFlags.contains(.command) else { return event }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "l":
            addressItem?.focusForEditing()
            return nil
        case "t":
            tabManager.createTab(url: "app://newtab")
            addressItem?.focusForEditing()
            return nil
        case "w":
            tabManager.closeTab(id: tabManager.activeTab.id)
            return nil
        default:
            if let chars = event.charactersIgnoringModifiers,
               let digit = chars.first?.wholeNumberValue,
               digit >= 1 && digit <= 9 {
                let idx = digit - 1
                if idx < tabManager.tabs.count {
                    tabManager.activateTab(id: tabManager.tabs[idx].id)
                }
                return nil
            }
            return event
        }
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

    // Layout: [←][→][↻]  flex  [pills…][address]  flex  [+][⋯]
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Item.back, Item.forward, Item.reload,
         .flexibleSpace,
         Item.address,
         .flexibleSpace,
         Item.newTab, Item.menu]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        var ids: [NSToolbarItem.Identifier] = [
            .flexibleSpace,
            Item.back, Item.forward, Item.reload,
            Item.address, Item.newTab, Item.menu
        ]
        for tab in tabManager.tabs where tab.id != tabManager.activeTab.id {
            ids.append(pillIdentifier(for: tab.id))
        }
        return ids
    }

    func toolbar(_ toolbar: NSToolbar,
                 itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if itemIdentifier.rawValue.hasPrefix("tab-") {
            let uuidStr = String(itemIdentifier.rawValue.dropFirst(4))
            guard let uuid = UUID(uuidString: uuidStr),
                  let tab = tabManager.tabs.first(where: { $0.id == uuid }) else { return nil }
            let item = TabPillItem(itemIdentifier: itemIdentifier, tab: tab)
            item.onActivate = { [weak self] in self?.tabManager.activateTab(id: uuid) }
            item.onClose    = { [weak self] in self?.tabManager.closeTab(id: uuid) }
            return item
        }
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
                                  label: "New Tab", action: #selector(openNewTab))
        case Item.menu:
            return makeMenuItem()
        default:
            return nil
        }
    }

    // MARK: - Toolbar item factories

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
        item.isBordered = true
        return item
    }

    private func makeMenuItem() -> NSToolbarItem {
        let menu = NSMenu()
        menu.addItem(withTitle: "About NativeBrowser", action: #selector(showAbout), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Quit NativeBrowser",
                     action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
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
        let item = AddressToolbarItem(itemIdentifier: Item.address)
        item.label = "Address"
        item.toolTip = "Search or enter URL"
        item.onSubmit = { [weak self] text in
            guard let url = URLNormalizer.normalize(text) else { return }
            self?.tabManager.activeTab.browserHost.load(url)
        }
        if let svc = suggestionsService {
            let popover = SuggestionsPopover()
            popover.onSelect = { [weak self] s in
                self?.tabManager.activeTab.browserHost.load(s.navigationURL)
            }
            item.suggestionsService = svc
            item.popover = popover
            suggestionsPopover = popover
        }
        addressItem = item
        return item
    }

    // MARK: - Content layout

    private func configureContent() {
        guard let contentView = window?.contentView else { return }
        contentView.wantsLayer = true
        for tab in tabManager.tabs {
            addTabView(tab.browserHost.view, id: tab.id,
                       isActive: tab.id == tabManager.activeTab.id)
        }
    }

    private func addTabView(_ view: NSView, id: UUID, isActive: Bool) {
        guard let window, let contentView = window.contentView else { return }
        view.translatesAutoresizingMaskIntoConstraints = false
        view.isHidden = !isActive
        contentView.addSubview(view)
        tabViews[id] = view

        let topAnchor: NSLayoutYAxisAnchor =
            (window.contentLayoutGuide as? NSLayoutGuide)?.topAnchor ?? contentView.topAnchor
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])
    }

    // MARK: - TabManager binding

    private func bindTabManager() {
        tabManager.onTabsChanged     = { [weak self] in self?.handleTabsChanged() }
        tabManager.onActiveTabChanged = { [weak self] in self?.handleActiveTabChanged() }
        tabManager.onTabStateChanged  = { [weak self] id in self?.handleTabStateChanged(id: id) }
        apply(tabManager.activeTab.state)
    }

    private func handleTabsChanged() {
        let existingIDs = Set(tabViews.keys)
        for tab in tabManager.tabs where !existingIDs.contains(tab.id) {
            addTabView(tab.browserHost.view, id: tab.id,
                       isActive: tab.id == tabManager.activeTab.id)
        }
        let liveIDs = Set(tabManager.tabs.map { $0.id })
        for (id, view) in tabViews where !liveIDs.contains(id) {
            view.removeFromSuperview()
            tabViews.removeValue(forKey: id)
        }
        syncTabViewVisibility()
        reconcileToolbar()
    }

    private func handleActiveTabChanged() {
        syncTabViewVisibility()
        apply(tabManager.activeTab.state)
        reconcileToolbar()
    }

    private func handleTabStateChanged(id: UUID) {
        if id == tabManager.activeTab.id {
            apply(tabManager.activeTab.state)
        } else {
            guard let toolbar = window?.toolbar else { return }
            let pillID = pillIdentifier(for: id)
            if let item = toolbar.items.first(where: { $0.itemIdentifier == pillID }) as? TabPillItem,
               let tab = tabManager.tabs.first(where: { $0.id == id }) {
                item.configure(with: tab)
            }
        }
    }

    // MARK: - Helpers

    private func syncTabViewVisibility() {
        let activeID = tabManager.activeTab.id
        for (id, view) in tabViews { view.isHidden = (id != activeID) }
    }

    private func reconcileToolbar() {
        guard let toolbar = window?.toolbar else { return }
        // Remove all existing tab pill items
        let toRemove = toolbar.items.indices.filter {
            toolbar.items[$0].itemIdentifier.rawValue.hasPrefix("tab-")
        }.reversed()
        for i in toRemove { toolbar.removeItem(at: i) }
        // Re-insert inactive tabs immediately before address bar
        let inactive = tabManager.tabs.filter { $0.id != tabManager.activeTab.id }
        guard var idx = toolbar.items.firstIndex(where: { $0.itemIdentifier == Item.address }) else { return }
        for tab in inactive {
            toolbar.insertItem(withItemIdentifier: pillIdentifier(for: tab.id), at: idx)
            idx += 1
        }
    }

    private func pillIdentifier(for tabID: UUID) -> NSToolbarItem.Identifier {
        NSToolbarItem.Identifier("tab-\(tabID.uuidString)")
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

    @objc private func goBack()       { tabManager.activeTab.browserHost.goBack() }
    @objc private func goForward()    { tabManager.activeTab.browserHost.goForward() }
    @objc private func reloadOrStop() {
        if tabManager.activeTab.state.isLoading {
            tabManager.activeTab.browserHost.stopLoading()
        } else {
            tabManager.activeTab.browserHost.reload()
        }
    }
    @objc private func openNewTab() {
        tabManager.createTab(url: "app://newtab")
        addressItem?.focusForEditing()
    }
    @objc private func showAbout() {
        let a = NSAlert()
        a.messageText = "NativeBrowser"
        a.informativeText = "Chromium via CEF in child-window mode. Swift/AppKit chrome."
        a.alertStyle = .informational
        a.runModal()
    }
}
