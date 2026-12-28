import AppKit
import SwiftUI

/// Builders for sidebar, tab-strip, and toolbar menus. Each returns `TuffMenuItem`s so the same
/// definition renders in Tuff's custom `PageContextMenu` card and (when "Native right-click menu"
/// is enabled) in a native `NSMenu`.
@MainActor
enum SidebarMenus {

    // MARK: - Tabs

    static func tab(_ tab: Tab, section: TabSection, state: BrowserState) -> [NSMenuItem] {
        let targets = state.multiSelectedTabs(including: tab)
        if targets.count > 1 {
            return bulkTab(targets, anchor: tab, section: section, state: state)
        }
        return singleTab(tab, section: section, state: state)
    }

    private static func bulkTab(_ targets: [Tab], anchor tab: Tab, section: TabSection, state: BrowserState) -> [NSMenuItem] {
        let countLabel = "\(targets.count) Tabs"
        var items: [NSMenuItem] = []

        let unified = AppSettings.shared.tabs.unifiedTabArea
        if section == .tabs {
            if !unified {
                items.append(TuffMenuItem("Pin \(countLabel)", symbol: "pin") {
                    state.moveTabs(targets, to: .pinned)
                })
            }
            items.append(TuffMenuItem("Add \(countLabel) to Favourites", symbol: "star") {
                state.moveTabs(targets, to: .favorites)
            })
        } else if section == .pinned {
            items.append(TuffMenuItem("Unpin \(countLabel)", symbol: "pin.slash") {
                state.moveTabs(targets, to: .tabs)
            })
            items.append(TuffMenuItem("Add \(countLabel) to Favourites", symbol: "star") {
                state.moveTabs(targets, to: .favorites)
            })
        } else {
            items.append(TuffMenuItem("Remove \(countLabel) from Favourites", symbol: "star.slash") {
                state.moveTabs(targets, to: .tabs, in: state.currentSpace)
            })
        }

        if section != .favorites, let space = state.space(containing: tab) {
            if state.spaces.count > 1 {
                let spaceItems = state.spaces.compactMap { other -> NSMenuItem? in
                    guard other !== space else { return nil }
                    return TuffMenuItem(other.name, symbol: other.icon) {
                        state.moveTabs(targets, to: section, in: other)
                        state.multiSelectedTabIDs.removeAll()
                    }
                }
                if !spaceItems.isEmpty {
                    items.append(TuffMenuItem(submenu: "Move \(countLabel) to Space", symbol: "square.stack", items: spaceItems))
                }
            }

            let availableFolders = space.folders.filter { folder in
                targets.contains { target in !folder.containsDirect(tab: target) }
            }
            var folderItems: [NSMenuItem] = availableFolders.map { folder in
                let folderSection: TabSection = space.isTabFolder(folder) ? .tabs : .pinned
                return TuffMenuItem(space.folderPathLabel(for: folder), symbol: folder.icon ?? "folder.fill", tint: folder.tintColor) {
                    state.moveTabs(targets, to: folderSection, in: space, folder: folder)
                    state.multiSelectedTabIDs.removeAll()
                }
            }
            if !folderItems.isEmpty { folderItems.append(.separator()) }
            folderItems.append(TuffMenuItem("New Folder", symbol: "folder.badge.plus") {
                state.addFolder(in: space, with: targets)
            })
            items.append(TuffMenuItem(submenu: "Add \(countLabel) to Folder", symbol: "folder", items: folderItems))
        }

        items.append(.separator())
        items.append(TuffMenuItem("Reload \(countLabel)", symbol: "arrow.clockwise") {
            targets.forEach { $0.reload() }
        })
        let allMuted = targets.allSatisfy(\.isMuted)
        items.append(TuffMenuItem(
            allMuted ? "Unmute \(countLabel)" : "Mute \(countLabel)",
            symbol: allMuted ? "speaker.wave.2" : "speaker.slash"
        ) {
            targets.forEach { $0.setMuted(!allMuted) }
        })

        items.append(.separator())
        items.append(TuffMenuItem(
            section == .tabs ? "Close \(countLabel)" : "Unload \(countLabel)",
            symbol: section == .tabs ? "xmark" : "minus.circle"
        ) {
            state.closeTabs(targets)
        })
        if section != .tabs {
            items.append(TuffMenuItem("Delete \(countLabel)", symbol: "trash") {
                state.deleteTabs(targets)
            })
        }
        return items
    }

    private static func singleTab(_ tab: Tab, section: TabSection, state: BrowserState) -> [NSMenuItem] {
        var items: [NSMenuItem] = []

        let unified = AppSettings.shared.tabs.unifiedTabArea
        if section == .tabs {
            if !unified {
                items.append(TuffMenuItem("Pin Tab", symbol: "pin") { state.move(tab, to: .pinned) })
            }
            items.append(TuffMenuItem("Add to Favourites", symbol: "star") { state.move(tab, to: .favorites) })
        } else if section == .pinned {
            items.append(TuffMenuItem("Unpin Tab", symbol: "pin.slash") { state.move(tab, to: .tabs) })
            items.append(TuffMenuItem("Add to Favourites", symbol: "star") { state.move(tab, to: .favorites) })
        } else {
            items.append(TuffMenuItem("Remove from Favourites", symbol: "star.slash") {
                state.move(tab, to: .tabs, in: state.currentSpace)
            })
        }

        if section != .favorites, let space = state.space(containing: tab) {
            let current = space.folder(containing: tab)
            var folderItems: [NSMenuItem] = space.folders.compactMap { folder in
                guard folder !== current else { return nil }
                let folderSection: TabSection = space.isTabFolder(folder) ? .tabs : .pinned
                return TuffMenuItem(space.folderPathLabel(for: folder), symbol: folder.icon ?? "folder.fill", tint: folder.tintColor) {
                    state.move(tab, to: folderSection, in: space, folder: folder)
                }
            }
            if !folderItems.isEmpty { folderItems.append(.separator()) }
            folderItems.append(TuffMenuItem("New Folder", symbol: "folder.badge.plus") {
                state.addFolder(in: space, with: tab)
            })
            items.append(TuffMenuItem(submenu: "Add to Folder", symbol: "folder", items: folderItems))

            if let current {
                let parent = space.parentFolder(of: current)
                let targetSection: TabSection = space.isTabFolder(current) ? .tabs : .pinned
                let afterIndex: Int? = if let parent {
                    parent.itemIndex(of: current.id).map { $0 + 1 }
                } else if space.isTabFolder(current) {
                    space.tabIndex(of: current.id).map { $0 + 1 }
                } else {
                    nil
                }
                items.append(TuffMenuItem("Remove from Folder", symbol: "folder.badge.minus") {
                    state.move(tab, to: targetSection, in: space, folder: parent, at: afterIndex)
                })
            }

            if state.spaces.count > 1 {
                let spaceItems = state.spaces.compactMap { other -> NSMenuItem? in
                    guard other !== space else { return nil }
                    return TuffMenuItem(other.name, symbol: other.icon) {
                        // A tab in a folder lands loose in the other space's pinned section.
                        state.move(tab, to: section, in: other)
                    }
                }
                if !spaceItems.isEmpty {
                    items.append(TuffMenuItem(submenu: "Move to Space", symbol: "square.stack", items: spaceItems))
                }
            }
        }

        if section != .tabs, tab.isAwayFromHome {
            items.append(TuffMenuItem("Back to Pinned Page", symbol: "arrow.uturn.backward") {
                state.returnHome(tab)
            })
            items.append(TuffMenuItem("Pin Current Page Instead", symbol: "pin.fill") {
                tab.homeURL = tab.url
                state.scheduleSave()
            })
        }

        items.append(.separator())

        if let split = state.visibleSplit, split.contains(tab.id) {
            if split.tabs.count > 2 {
                items.append(TuffMenuItem("Remove from Split View", symbol: "rectangle.badge.minus") {
                    state.leaveSplit(tab)
                })
            }
            items.append(TuffMenuItem("Close Split View", symbol: "rectangle") { state.closeSplit() })
            items.append(TuffMenuItem(
                split.tabs.count > 2 ? "Rotate Split Panes" : "Swap Split Sides",
                symbol: "arrow.left.arrow.right"
            ) {
                state.swapSplitSides()
            })
        } else if state.canSplit(with: tab) {
            items.append(TuffMenuItem(
                state.visibleSplit?.canAddPane == true ? "Add to Split View" : "Open in Split View",
                symbol: "rectangle.split.2x1"
            ) {
                state.split(with: tab)
            })
        }

        items.append(.separator())

        items.append(TuffMenuItem("Rename…", symbol: "pencil") { state.renamingTabID = tab.id })
        if tab.customTitle != nil {
            items.append(TuffMenuItem("Use Page Title", symbol: "arrow.uturn.left") { state.rename(tab, to: "") })
        }
        items.append(TuffMenuItem("Reload", symbol: "arrow.clockwise", enabled: tab.url != nil) { tab.reload() })
        items.append(TuffMenuItem("Duplicate", symbol: "plus.square.on.square", enabled: tab.url != nil) {
            state.duplicate(tab)
        })
        items.append(TuffMenuItem("Copy Link", symbol: "link", enabled: tab.url != nil) {
            guard let url = tab.url else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
            state.show(Toast(symbol: "link", text: "Copied link"))
        })

        if let url = tab.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
           !Sync.sendTargets.isEmpty {
            let targets = Sync.sendTargets.map { target in
                TuffMenuItem(target.name, symbol: target.symbol) {
                    Sync.send(url, title: tab.displayTitle, to: target)
                }
            }
            items.append(TuffMenuItem(submenu: "Send to Device", symbol: "paperplane", items: targets))
        }

        items.append(TuffMenuItem(
            tab.isMuted ? "Unmute" : "Mute",
            symbol: tab.isMuted ? "speaker.wave.2" : "speaker.slash"
        ) {
            tab.setMuted(!tab.isMuted)
        })
        if tab.cameraInUse || tab.microphoneInUse {
            items.append(TuffMenuItem("Stop Camera and Microphone", symbol: "video.slash") {
                tab.stopCapture()
            })
        }
        if tab.isInPictureInPicture {
            items.append(TuffMenuItem("Exit Picture in Picture", symbol: "pip.exit") {
                tab.togglePictureInPicture()
            })
        } else if tab.isAwake {
            items.append(TuffMenuItem("Picture in Picture", symbol: "pip.enter") {
                tab.togglePictureInPicture { outcome in
                    if outcome == .none {
                        state.show(Toast(symbol: "pip", text: "No video to play in Picture in Picture"))
                    }
                }
            })
        }
        if tab.isAwake, !state.isOnScreen(tab) {
            items.append(TuffMenuItem("Unload to Save Memory", symbol: "moon.zzz") { state.unload(tab) })
        }

        items.append(.separator())
        items.append(TuffMenuItem(
            section == .tabs ? "Close Tab" : "Unload Tab",
            symbol: section == .tabs ? "xmark" : "minus.circle"
        ) {
            state.close(tab)
        })
        if section != .tabs {
            items.append(TuffMenuItem(section == .favorites ? "Delete Favourite" : "Delete Pinned Tab", symbol: "trash") {
                state.deleteTabs([tab])
            })
        }
        if section == .tabs {
            items.append(TuffMenuItem("Close Tabs Below", symbol: "arrow.down.to.line") {
                guard let space = state.space(containing: tab),
                      let index = space.tabs.firstIndex(where: { $0 === tab }) else { return }
                space.tabs.suffix(from: index + 1).forEach { state.close($0) }
            })
            items.append(TuffMenuItem(
                "Close Other Tabs",
                symbol: "xmark.square",
                enabled: (state.space(containing: tab)?.tabs.count ?? 0) >= 2
            ) {
                // The space's other regular tabs; pinned tabs and favourites stay.
                guard let space = state.space(containing: tab) else { return }
                if space.selectedTabID != tab.id { state.select(tab) }
                space.tabs.filter { $0 !== tab }.forEach { state.close($0) }
            })
            if state.space(containing: tab) === state.currentSpace {
                items.append(TuffMenuItem(
                    "Close Duplicate Tabs",
                    symbol: "square.on.square",
                    enabled: !state.duplicateTabsToClose().isEmpty
                ) {
                    state.closeDuplicateTabs()
                })
            }
        }
        return items
    }

    // MARK: - Folders

    static func folder(_ folder: Folder, in space: Space, state: BrowserState) -> [NSMenuItem] {
        var items: [NSMenuItem] = [
            TuffMenuItem(
                folder.isOpen ? "Collapse" : "Expand",
                symbol: folder.isOpen ? "chevron.up" : "chevron.down"
            ) {
                state.toggle(folder)
            },
            TuffMenuItem("Rename…", symbol: "pencil") { state.renamingFolderID = folder.id },
            TuffMenuItem(
                "Change Icon…",
                symbol: folder.icon ?? "sparkles",
                tint: folder.icon != nil ? folder.tintColor : nil
            ) {
                state.editingFolderIconID = folder.id
            },
        ]

        var colorItems: [NSMenuItem] = [
            TuffMenuItem("Default", symbol: "circle.slash", checked: folder.color == nil) {
                state.setColor(nil, for: folder)
            },
            .separator(),
        ]
        for option in Folder.colorOptions {
            colorItems.append(TuffMenuItem(
                option.label,
                symbol: "circle.fill",
                tint: option.color,
                checked: folder.color == option.name
            ) {
                state.setColor(option.name, for: folder)
            })
        }
        items.append(TuffMenuItem(
            submenu: "Color",
            symbol: folder.tintColor == nil ? "paintpalette" : "circle.fill",
            tint: folder.tintColor,
            items: colorItems
        ))

        let horizontal = state.tabLayout == .horizontal
        let loc = space.location(of: folder)
        let inTabs = loc?.section == .tabs
        let parent = loc?.parent
        let list = parent?.items ?? (inTabs ? space.tabItems : space.pinnedItems)
        items.append(.separator())
        items.append(TuffMenuItem(
            horizontal ? "Move Left" : "Move Up",
            symbol: horizontal ? "arrow.left" : "arrow.up",
            enabled: list.first?.id != folder.id
        ) {
            state.move(folder, by: -1)
        })
        items.append(TuffMenuItem(
            horizontal ? "Move Right" : "Move Down",
            symbol: horizontal ? "arrow.right" : "arrow.down",
            enabled: list.last?.id != folder.id
        ) {
            state.move(folder, by: 1)
        })

        let destinationFolders = space.folders.filter { candidate in
            !folder.contains(folder: candidate) && candidate !== parent
        }
        if !destinationFolders.isEmpty {
            let folderTargets: [NSMenuItem] = destinationFolders.map { target in
                TuffMenuItem(space.folderPathLabel(for: target), symbol: target.icon ?? "folder.fill", tint: target.tintColor) {
                    state.move(folder, into: target, in: space)
                }
            }
            items.append(TuffMenuItem(submenu: "Move to Folder", symbol: "folder", items: folderTargets))
        }
        if let parent {
            let grandparent = space.parentFolder(of: parent)
            let afterIndex: Int? = if let grandparent {
                grandparent.itemIndex(of: parent.id).map { $0 + 1 }
            } else if inTabs {
                space.tabIndex(of: parent.id).map { $0 + 1 }
            } else {
                space.pinnedIndex(of: parent.id).map { $0 + 1 }
            }
            items.append(TuffMenuItem("Remove from Folder", symbol: "folder.badge.minus") {
                state.move(folder, into: grandparent, in: space, section: inTabs ? .tabs : .pinned, at: afterIndex)
            })
        }

        if state.spaces.count > 1 {
            let spaceItems = state.spaces.compactMap { other -> NSMenuItem? in
                guard other !== space else { return nil }
                return TuffMenuItem(other.name, symbol: other.icon) {
                    state.move(folder, toSpace: other)
                }
            }
            if !spaceItems.isEmpty {
                items.append(TuffMenuItem(submenu: "Move to Space", symbol: "square.stack", items: spaceItems))
            }
        }

        items.append(.separator())
        items.append(TuffMenuItem("New Subfolder", symbol: "folder.badge.plus") { state.addFolder(in: space, into: folder) })
        if inTabs, !folder.allTabs.isEmpty {
            items.append(TuffMenuItem("Close Tabs in Folder", symbol: "xmark.square", destructive: true) {
                state.closeTabs(in: folder)
            })
        }
        items.append(TuffMenuItem(inTabs ? "Ungroup Folder" : "Delete Folder", symbol: inTabs ? "rectangle.stack.badge.minus" : "trash", destructive: !inTabs) {
            state.delete(folder)
        })
        return items
    }

    // MARK: - Spaces

    static func spaceHeader(_ space: Space, state: BrowserState) -> [NSMenuItem] {
        var profileItems: [NSMenuItem] = state.profiles.map { profile in
            TuffMenuItem(profile.name, symbol: profile.icon, checked: space.profileID == profile.id) {
                state.setProfile(profile, for: space)
            }
        }
        profileItems.append(.separator())
        profileItems.append(TuffMenuItem("New Profile…", symbol: "plus") {
            state.setProfile(state.addProfile(), for: space)
            state.editingSpaceID = space.id
        })

        return [
            TuffMenuItem("Edit Space…", symbol: "pencil") { state.editingSpaceID = space.id },
            TuffMenuItem("New Space", symbol: "square.stack") { state.addSpace() },
            TuffMenuItem("New Folder", symbol: "folder.badge.plus") { state.addFolder(in: space) },
            TuffMenuItem(submenu: "Profile", symbol: "person.crop.circle", items: profileItems),
            .separator(),
            TuffMenuItem("Delete Space…", symbol: "trash", enabled: state.spaces.count >= 2, destructive: true) {
                state.confirmDelete(space)
            },
        ]
    }

    static func spaceSwitcher(_ space: Space, index: Int, state: BrowserState) -> [NSMenuItem] {
        [
            TuffMenuItem("Edit Space…", symbol: "pencil") {
                state.switchSpace(to: index)
                state.editingSpaceID = space.id
            },
            TuffMenuItem("Delete Space…", symbol: "trash", enabled: state.spaces.count >= 2, destructive: true) {
                state.confirmDelete(space)
            },
        ]
    }

    // MARK: - Bottom bar "+" menu

    static func addMenu(state: BrowserState) -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        if !state.isPrivate {
            items.append(TuffMenuItem("New Space", symbol: "square.stack", keyEquivalent: "n", modifiers: [.control, .command]) {
                state.addSpace()
            })
        }
        items.append(TuffMenuItem("New Folder", symbol: "folder.badge.plus", keyEquivalent: "n", modifiers: [.option, .command]) {
            state.addFolder()
        })
        items.append(TuffMenuItem("New Tab", symbol: "plus", keyEquivalent: "t", modifiers: [.command]) {
            state.openNewTab()
        })
        items.append(TuffMenuItem("New Window", symbol: "macwindow.badge.plus") {
            AppDelegate.shared?.newWindow(nil)
        })
        items.append(TuffMenuItem("New Incognito Window", symbol: "eyeglasses", keyEquivalent: "n", modifiers: [.shift, .command]) {
            AppDelegate.shared?.openIncognitoWindow()
        })
        items.append(.separator())
        if !state.isPrivate {
            items.append(TuffMenuItem("Extensions…", symbol: "puzzlepiece.extension") {
                AppDelegate.shared?.showSettings(tab: .extensions)
            })
        }
        items.append(TuffMenuItem("Settings…", symbol: "gearshape", keyEquivalent: ",", modifiers: [.command]) {
            AppDelegate.shared?.showSettings()
        })
        return items
    }

    // MARK: - Address bar

    static func urlPill(url: URL?, state: BrowserState) -> [NSMenuItem] {
        let canPaste = state.pasteAndGoText != nil
        return [
            TuffMenuItem("Paste and Go", symbol: "doc.on.clipboard", enabled: canPaste) {
                state.pasteAndGo()
            },
            TuffMenuItem("Paste and Go in New Tab", symbol: "plus.square.on.square", enabled: canPaste) {
                state.pasteAndGo(inNewTab: true)
            },
            .separator(),
            TuffMenuItem("Copy Link", symbol: "link", enabled: url != nil) {
                state.copyCurrentURL()
            },
            TuffMenuItem("Edit Address", symbol: "pencil") {
                state.openCommandBar(.editCurrent)
            },
        ]
    }

    // MARK: - Extensions

    static func extensionAction(_ action: ExtensionActionInfo, state: BrowserState, extensions: ExtensionManager) -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        if action.hasPanel {
            items.append(TuffMenuItem(
                action.panelOpen ? "Close Side Panel" : "Open Side Panel",
                symbol: "sidebar.right"
            ) {
                SidePanelManager.shared.toggle(action.id)
            })
            if SidePanelManager.shared.page(of: action.id) != nil, SidePanelManager.shared.keepsWorking(action.id) {
                items.append(TuffMenuItem("Quit Side Panel", symbol: "stop.circle") { SidePanelManager.shared.quit(action.id) })
            }
            items.append(.separator())
        }
        if extensions.hasOptions(id: action.id) {
            items.append(TuffMenuItem("Options…", symbol: "slider.horizontal.3") {
                extensions.openOptions(id: action.id)
            })
        }

        let record = extensions.records.first { $0.id == action.id }
        if let record, let siteAccess = siteAccess(record, tab: state.selectedTab, extensions: extensions) {
            items.append(siteAccess)
        }
        let links = record.map { extensions.liveLinks($0) } ?? []
        var useInItems: [NSMenuItem] = [
            TuffMenuItem("All Spaces", symbol: "square.grid.2x2", checked: links.isEmpty) {
                if !links.isEmpty { extensions.setLinks(nil, id: action.id) }
            },
            NSMenuItem.sectionHeader(title: "Profiles"),
        ]
        for profile in state.profiles {
            useInItems.append(TuffMenuItem(profile.name, symbol: profile.icon, checked: links.contains(profile.id)) {
                extensions.toggleLink(profile.id, id: action.id)
            })
        }
        useInItems.append(NSMenuItem.sectionHeader(title: "Spaces"))
        for space in state.spaces {
            useInItems.append(TuffMenuItem(space.name, symbol: space.icon, checked: links.contains(space.id)) {
                extensions.toggleLink(space.id, id: action.id)
            })
        }
        items.append(TuffMenuItem(submenu: "Use In", symbol: "square.stack", items: useInItems))

        items.append(TuffMenuItem("Unpin", symbol: "pin.slash") {
            withAnimation(Motion.snappy) { extensions.setPinned(false, id: action.id) }
        })
        items.append(TuffMenuItem("Manage Extensions…", symbol: "puzzlepiece.extension") {
            AppDelegate.shared?.showSettings(tab: .extensions)
        })
        items.append(.separator())
        items.append(TuffMenuItem("Remove “\(action.name)”", symbol: "trash", destructive: true) {
            extensions.uninstall(id: action.id)
        })
        return items
    }

    /// Chrome's "This can read and change site data", for the selected tab's site: only when the
    /// extension asks for that site.
    private static func siteAccess(_ record: ExtensionRecord, tab: Tab?, extensions: ExtensionManager) -> NSMenuItem? {
        guard let url = tab?.webView?.url ?? tab?.url, ExtensionClickAccess.sitePattern(for: url) != nil,
              let host = url.host(percentEncoded: false), !host.isEmpty,
              let webExtension = extensions.contexts[record.id]?.webExtension,
              ExtensionClickAccess.asksFor(url, in: webExtension) else { return nil }
        let id = record.id
        let site = SiteAccess.sitePattern(for: host)
        let onSite = record.access == .specific && (record.allowedSites ?? []).contains(site)
        let items = [
            TuffMenuItem("When You Click It", symbol: "cursorarrow.click", checked: record.access == .onClick || (record.access == .specific && !onSite)) {
                extensions.changeAccess(id: id) { record in
                    var sites = record.allowedSites ?? []
                    sites.removeAll { $0 == site }
                    record.allowedSites = sites.isEmpty ? nil : sites
                    record.siteAccess = record.access == .specific && !sites.isEmpty ? .specific : .onClick
                }
            },
            TuffMenuItem("On \(host)", symbol: "globe", checked: onSite) {
                extensions.changeAccess(id: id) { record in
                    var sites = record.access == .all ? [] : record.allowedSites ?? []
                    if !sites.contains(site) { sites.append(site) }
                    record.allowedSites = sites
                    record.siteAccess = .specific
                }
            },
            TuffMenuItem("On All Sites", symbol: "network", checked: record.access == .all) {
                extensions.changeAccess(id: id) { $0.siteAccess = nil }
            },
        ]
        return TuffMenuItem(submenu: "Site Access", symbol: "hand.raised", items: items)
    }

    // MARK: - Capture indicator & Side panel

    static func capture(tab: Tab) -> [NSMenuItem] {
        let muted = tab.captureMuted
        let what = tab.cameraInUse && tab.microphoneInUse ? "camera and microphone" : (tab.cameraInUse ? "camera" : "microphone")
        return [
            TuffMenuItem(
                muted ? "Resume \(what.capitalizedFirst)" : "Pause \(what.capitalizedFirst)",
                symbol: muted ? "play" : "pause"
            ) {
                tab.setCaptureMuted(!muted)
            },
            TuffMenuItem("Stop Using \(what.capitalizedFirst)", symbol: "xmark.circle", destructive: true) {
                tab.stopCapture()
            },
        ]
    }

    static func sidePanel(id: String, extensions: ExtensionManager) -> [NSMenuItem] {
        let panels = SidePanelManager.shared
        var items: [NSMenuItem] = []
        let others = panels.panelExtensionIDs.filter { $0 != id }
        if !others.isEmpty {
            items.append(NSMenuItem.sectionHeader(title: "Switch To"))
            for other in others {
                items.append(TuffMenuItem(panels.title(for: other), symbol: "sidebar.right") {
                    panels.open(other)
                })
            }
            items.append(.separator())
        }
        items.append(TuffMenuItem("Reload Panel", symbol: "arrow.clockwise") { panels.reload() })
        if panels.keepsWorking(id) {
            items.append(TuffMenuItem("Quit Panel", symbol: "stop.circle") { panels.quit(id) })
        }
        items.append(TuffMenuItem("Keep Working When Closed", symbol: "moon.zzz", checked: panels.keepsWorking(id)) {
            panels.setKeepsWorking(!panels.keepsWorking(id), id: id)
        })
        if extensions.hasOptions(id: id) {
            items.append(TuffMenuItem("Extension Options…", symbol: "slider.horizontal.3") {
                extensions.openOptions(id: id)
            })
        }
        return items
    }

    // MARK: - Bookmarks bar

    static func bookmarksBar(state: BrowserState) -> [NSMenuItem] {
        [
            TuffMenuItem("New Folder…", symbol: "folder.badge.plus") {
                Task { @MainActor in await state.addBookmarkFolder() }
            },
            .separator(),
            TuffMenuItem("Hide Bookmarks Bar", symbol: "eye.slash") {
                state.toggleBookmarksBar()
            },
        ]
    }

    static func bookmarkSeparator(_ bookmark: Bookmark, state: BrowserState) -> [NSMenuItem] {
        [
            TuffMenuItem("Delete Separator", symbol: "trash", destructive: true) {
                Task { @MainActor in await state.delete(bookmark) }
            },
        ]
    }

    static func bookmark(_ bookmark: Bookmark, index: Int, state: BrowserState) -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        if bookmark.isFolder {
            items.append(TuffMenuItem("Open All in New Tabs", symbol: "plus.square.on.square", enabled: !bookmark.pages.isEmpty) {
                state.openAll(in: bookmark)
            })
            items.append(.separator())
            items.append(TuffMenuItem("Rename…", symbol: "pencil") {
                Task { @MainActor in await state.edit(bookmark) }
            })
            items.append(TuffMenuItem("Delete Folder", symbol: "trash", destructive: true) {
                Task { @MainActor in await state.delete(bookmark) }
            })
        } else {
            items.append(TuffMenuItem("Open in New Tab", symbol: "arrow.up.right.square") {
                state.open(bookmark, inNewTab: true)
            })
            if let url = bookmark.url, state.selectedTab != nil {
                items.append(TuffMenuItem("Open in Split View", symbol: "rectangle.split.2x1") {
                    state.open(url: url, mode: .splitTab)
                })
            }
            items.append(.separator())
            items.append(TuffMenuItem("Edit…", symbol: "pencil") {
                Task { @MainActor in await state.edit(bookmark) }
            })
            items.append(TuffMenuItem("Copy Link", symbol: "link", enabled: bookmark.url != nil) {
                guard let url = bookmark.url else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
            })
            items.append(TuffMenuItem("Delete", symbol: "trash", destructive: true) {
                Task { @MainActor in await state.delete(bookmark) }
            })
        }
        items.append(.separator())
        items.append(TuffMenuItem("New Folder…", symbol: "folder.badge.plus") {
            Task { @MainActor in await state.addBookmarkFolder(at: index + 1) }
        })
        items.append(TuffMenuItem("Hide Bookmarks Bar", symbol: "eye.slash") {
            state.toggleBookmarksBar()
        })
        return items
    }
}
