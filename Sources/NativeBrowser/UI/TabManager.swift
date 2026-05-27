import AppKit

struct TabItem: Identifiable {
    let id: UUID
    let browserHost: any BrowserHosting
    var state: BrowserState
    var favicon: NSImage?
    var faviconURL: String?
    /// Whether the address bar is currently expanded for this tab.
    /// New tabs start expanded so the user can type a URL immediately.
    var isAddressExpanded: Bool = true
    /// Tracks the loading state from the previous update, used to detect
    /// the loading→loaded transition for auto-collapse.
    var wasLoading: Bool = false
}

@MainActor
final class TabManager {
    private(set) var tabs: [TabItem] = []
    private(set) var activeIndex: Int = 0

    var activeTab: TabItem { tabs[activeIndex] }

    var onTabsChanged: (() -> Void)?
    var onActiveTabChanged: (() -> Void)?
    var onTabStateChanged: ((UUID) -> Void)?

    private let factory: @MainActor (String) -> any BrowserHosting

    init(browserHostFactory: @MainActor @escaping (String) -> any BrowserHosting) {
        self.factory = browserHostFactory
        createTab(url: "app://newtab")
    }

    @discardableResult
    func createTab(url: String = "app://newtab", expanded: Bool = true) -> UUID {
        let host = factory(url)
        var item = TabItem(id: UUID(), browserHost: host, state: host.currentState)
        // Caller decides initial expand state. User-initiated (+, Cmd+T,
        // active-pill click) want the address bar open and focused. Link-
        // opened (target="_blank") tabs already have a URL loading, so
        // there's nothing for the user to type — start collapsed.
        item.isAddressExpanded = expanded
        let id = item.id
        host.stateDidChange = { [weak self] state in
            self?.updateState(state, for: id)
        }
        // Wire favicon updates (no-op on EmptyBrowserHost)
        host.faviconDidUpdate = { [weak self] image, url in
            self?.updateFavicon(image, url: url, for: id)
        }
        // Route popup/target="_blank" to a new tab, collapsed.
        host.openInNewTab = { [weak self] url in
            self?.createTab(url: url, expanded: false)
        }
        tabs.append(item)
        activateInternal(index: tabs.count - 1)
        onTabsChanged?()
        return id
    }

    func activateTab(id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        activateInternal(index: idx)
    }

    func closeTab(id: UUID) {
        guard tabs.count > 1,
              let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let wasActiveID = tabs[activeIndex].id
        tabs[idx].browserHost.close()
        tabs.remove(at: idx)
        // After removal, indices >= idx have shifted left by 1.
        if idx < activeIndex {
            activeIndex -= 1
        } else if idx == activeIndex {
            // Closed the active tab — pick the one now at its slot, or the last
            if activeIndex >= tabs.count { activeIndex = tabs.count - 1 }
        }
        onTabsChanged?()
        // Only fire active-tab-changed if the active tab's identity actually changed.
        if tabs[activeIndex].id != wasActiveID {
            onActiveTabChanged?()
        }
    }

    func updateState(_ state: BrowserState, for id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[idx].wasLoading = tabs[idx].state.isLoading   // snapshot before overwrite
        tabs[idx].state = state
        onTabStateChanged?(id)
    }

    func setAddressExpanded(_ expanded: Bool, for id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[idx].isAddressExpanded = expanded
        onTabStateChanged?(id)
    }

    func updateFavicon(_ image: NSImage?, url: String, for id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[idx].favicon = image
        tabs[idx].faviconURL = url
        onTabStateChanged?(id)
    }

    private func activateInternal(index: Int) {
        let changed = activeIndex != index
        activeIndex = index
        if changed { onActiveTabChanged?() }
    }
}
