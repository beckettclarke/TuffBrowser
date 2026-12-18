import AppKit

/// Right-clicking Tuff's Dock icon: New Tab, New Incognito Window, the spaces (choosing one
/// switches to it) and recently closed tabs. Made each time the Dock asks, from the main window's
/// state, so it works with no window open; Incognito's tabs are never listed. Web apps have no
/// tabs or spaces, so they keep the Dock's own menu.
final class DockMenu: NSObject {
    static let shared = DockMenu()

    static let closedLimit = 8

    @MainActor
    func make() -> NSMenu? {
        guard !WebAppMode.isActive, let app = AppDelegate.shared else { return nil }
        let state = app.mainState
        let menu = NSMenu()

        func item(_ title: String, _ action: Selector, _ symbol: String? = nil, _ object: Any? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = object
            if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            return item
        }

        menu.addItem(item("New Tab", #selector(newTab(_:)), "plus"))
        menu.addItem(item("New Window", #selector(newWindow(_:)), "macwindow.badge.plus"))
        menu.addItem(item("New Incognito Window", #selector(newIncognitoWindow(_:)), "eyeglasses"))

        if !state.spaces.isEmpty {
            menu.addItem(.separator())
            let showProfiles = state.profiles.count > 1
            for (index, space) in state.spaces.enumerated() {
                let title = showProfiles ? "\(space.name) · \(state.profile(for: space).name)" : space.name
                let entry = item(title, #selector(switchSpace(_:)), space.icon, space.id)
                entry.state = index == state.currentSpaceIndex ? .on : .off
                menu.addItem(entry)
            }
        }

        let closed = state.recentlyClosedForMenu(limit: Self.closedLimit)
        if !closed.isEmpty {
            menu.addItem(.separator())
            let submenu = NSMenu(title: "Recently Closed")
            for entry in closed {
                let text = entry.title.trimmed.isEmpty ? entry.url.displayHost : entry.title.trimmed
                let row = item(text.count > 50 ? String(text.prefix(47)) + "…" : text, #selector(reopen(_:)), nil, entry.id)
                if let icon = FaviconStore.shared.cachedIcon(for: entry.url)?.copy() as? NSImage {
                    icon.size = NSSize(width: 16, height: 16)
                    row.image = icon
                }
                submenu.addItem(row)
            }
            let holder = NSMenuItem(title: "Recently Closed", action: nil, keyEquivalent: "")
            holder.submenu = submenu
            menu.addItem(holder)
        }
        return menu
    }

    /// The main window, in front (it is made again if it was closed).
    @MainActor
    private func mainWindow() -> BrowserState? {
        guard let app = AppDelegate.shared else { return nil }
        app.showMainWindow()
        NSApp.activate()
        return app.mainState
    }

    @objc private func newTab(_ sender: NSMenuItem) {
        MainActor.assumeIsolated { mainWindow()?.openNewTab() }
    }

    @objc private func newWindow(_ sender: NSMenuItem) {
        MainActor.assumeIsolated { AppDelegate.shared?.newWindow(sender) }
    }

    @objc private func newIncognitoWindow(_ sender: NSMenuItem) {
        MainActor.assumeIsolated {
            NSApp.activate()
            _ = AppDelegate.shared?.openIncognitoWindow()
        }
    }

    @objc private func switchSpace(_ sender: NSMenuItem) {
        MainActor.assumeIsolated {
            guard let id = sender.representedObject as? UUID, let state = mainWindow(),
                  let index = state.spaces.firstIndex(where: { $0.id == id }) else { return }
            state.switchSpace(to: index)
        }
    }

    @objc private func reopen(_ sender: NSMenuItem) {
        MainActor.assumeIsolated {
            guard let id = sender.representedObject as? String, let state = mainWindow() else { return }
            _ = state.restoreSession(id: id)
        }
    }
}
