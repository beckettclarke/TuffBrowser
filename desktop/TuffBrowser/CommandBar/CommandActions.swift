import AppKit

/// Something the command bar can do rather than open: a menu command ("Enter Reader Mode",
/// "Clear History…"), a space to switch to, or a Settings page or setting.
struct CommandAction: Equatable {
    let id: String
    let title: String
    let subtitle: String
    let symbol: String
    /// The menu shortcut, as key caps ("⌥⌘R"), shown in the row as a `KeyHint`.
    let shortcut: String?
    /// Other words it is found by, besides its title.
    var terms: String = ""
    let run: @MainActor () -> Void

    static func == (a: CommandAction, b: CommandAction) -> Bool { a.id == b.id }
}

@MainActor
enum CommandActions {
    /// Every action available right now. Built when the command bar opens: menu items are
    /// validated against the current tab, so a disabled command (Back with no history) is left
    /// out and a toggle has its current name ("Exit Reader Mode").
    static func all(state: BrowserState) -> [CommandAction] {
        var actions: [CommandAction] = []
        if let menu = NSApp.mainMenu {
            for top in menu.items {
                guard let submenu = top.submenu else { continue }
                collect(submenu, menuTitle: top.title, into: &actions)
            }
        }
        for (index, space) in state.spaces.enumerated() where index != state.currentSpaceIndex {
            let profile = state.profiles.count > 1 ? " · " + state.profile(for: space).name : ""
            actions.append(CommandAction(
                id: "space:" + space.id.uuidString, title: space.name, subtitle: "Switch to Space" + profile,
                symbol: space.icon, shortcut: index < 9 ? "⌃\(index + 1)" : nil, terms: "space",
                run: { [weak state] in state?.switchSpace(to: index) }
            ))
        }
        for tab in SettingsTab.allCases {
            actions.append(CommandAction(
                id: "settings:" + tab.rawValue, title: tab.label, subtitle: "Settings", symbol: tab.symbol,
                shortcut: nil, terms: "settings " + tab.keywords,
                run: { AppDelegate.shared?.showSettings(tab: tab) }
            ))
        }
        return actions
    }

    /// The actions a query names, best first. "settings: passwords" (or "settings passwords")
    /// looks only in Settings, down to single settings; otherwise a query has to start a word of
    /// an action's name ("reader", "new spa", "clear hist").
    static func matches(_ query: String, in actions: [CommandAction], limit: Int) -> [CommandAction] {
        let trimmed = query.trimmed
        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("settings"), lowered.count > "settings".count,
           let next = lowered.dropFirst("settings".count).first, next == ":" || next == " " {
            let rest = String(trimmed.dropFirst("settings".count + 1)).trimmed
            return settingsMatches(rest, in: actions, limit: limit)
        }
        let words = words(of: trimmed)
        guard let first = words.first, first.count >= 2 || words.count > 1 else { return [] }
        let whole = words.joined(separator: " ")
        let scored: [(action: CommandAction, score: Int, index: Int)] = actions.enumerated().compactMap { index, action in
            let titleWords = self.words(of: action.title)
            let all = titleWords + self.words(of: action.terms)
            guard words.allSatisfy({ word in all.contains { $0.hasPrefix(word) } }) else { return nil }
            let title = titleWords.joined(separator: " ")
            let score = title == whole ? 0 : title.hasPrefix(whole) ? 1
                : words.allSatisfy({ word in titleWords.contains { $0.hasPrefix(word) } }) ? 2 : 3
            // A single short word ("ne", "sp") only finds names it starts, not every word in them.
            if words.count == 1, first.count < 3, score > 1 { return nil }
            return (action, score, index)
        }
        return scored.sorted { ($0.score, $0.index) < ($1.score, $1.index) }.prefix(limit).map(\.action)
    }

    /// Whether an action should come before the search row: it is named exactly, or the
    /// query asked for Settings.
    static func isExact(_ action: CommandAction, for query: String) -> Bool {
        let lowered = query.trimmed.lowercased()
        if lowered.hasPrefix("settings:") { return true }
        return words(of: action.title).joined(separator: " ") == words(of: query).joined(separator: " ")
    }

    private static func settingsMatches(_ query: String, in actions: [CommandAction], limit: Int) -> [CommandAction] {
        let pages = actions.filter { $0.id.hasPrefix("settings:") }
        guard !query.isEmpty else {
            return [CommandAction(
                id: "settings:", title: "Settings", subtitle: "Tuff", symbol: "gearshape.fill", shortcut: "⌘,",
                run: { AppDelegate.shared?.showSettings() }
            )] + Array(pages.prefix(max(0, limit - 1)))
        }
        let named = SettingsSearch.pages(for: query)
        var result = named.compactMap { tab in pages.first { $0.id == "settings:" + tab.rawValue } }
        for entry in SettingsSearch.results(for: query) where result.count < limit {
            result.append(CommandAction(
                id: "setting:" + entry.id, title: entry.title, subtitle: "Settings › " + entry.location,
                symbol: entry.tab.symbol, shortcut: nil,
                run: { AppDelegate.shared?.showSettings(tab: entry.tab, anchor: entry.anchor) }
            ))
        }
        return Array(result.prefix(limit))
    }

    private static func collect(_ menu: NSMenu, menuTitle: String, into actions: inout [CommandAction]) {
        for item in menu.items where !item.isSeparatorItem && !item.isHidden {
            if let submenu = item.submenu {
                if submenu !== NSApp.servicesMenu { collect(submenu, menuTitle: menuTitle, into: &actions) }
                continue
            }
            // Numbered items (Tab 1…, Space 1…) and the pages History and Bookmarks list
            // are found as tabs, spaces, history and bookmarks instead, and the Window menu's list
            // of windows isn't commands. Items with no target are
            // text commands (Copy, Select All) for whatever field has focus, which is this one.
            guard let action = item.action, let target = item.target, item.tag == 0,
                  item.representedObject == nil, !(target is NSWindow), !skipped.contains(action) else { continue }
            if let validator = target as? NSMenuItemValidation, !validator.validateMenuItem(item) { continue }
            let title = item.title.replacingOccurrences(of: "…", with: "")
            guard !title.isEmpty, !actions.contains(where: { $0.title == title }) else { continue }
            actions.append(CommandAction(
                id: "menu:\(menuTitle)/\(item.title)", title: title, subtitle: menuTitle,
                symbol: symbol(forMenu: menuTitle), shortcut: item.keyEquivalent.isEmpty ? nil : item.shortcutCaps.joined(),
                terms: terms[action] ?? "",
                run: { [weak item] in
                    guard let item, let action = item.action else { return }
                    NSApp.sendAction(action, to: item.target, from: item)
                }
            ))
        }
    }

    /// Commands that only open the command bar again.
    private static let skipped: Set<Selector> = [
        #selector(AppDelegate.newTab(_:)), #selector(AppDelegate.openLocation(_:)),
    ]

    /// Words people might type for a command that its title doesn't have.
    private static let terms: [Selector: String] = [
        #selector(AppDelegate.toggleReader(_:)): "reader article",
        #selector(AppDelegate.toggleSplit(_:)): "split side by side",
        #selector(AppDelegate.showInspector(_:)): "devtools developer tools inspect console",
        #selector(AppDelegate.takeScreenshot(_:)): "capture",
        #selector(AppDelegate.togglePictureInPicture(_:)): "pip video",
        #selector(AppDelegate.showDownloads(_:)): "downloads",
        #selector(AppDelegate.clearHistory(_:)): "delete forget browsing data",
        #selector(AppDelegate.toggleMute(_:)): "unmute sound audio",
        #selector(AppDelegate.togglePin(_:)): "unpin",
    ]

    private static func symbol(forMenu title: String) -> String {
        switch title {
        case "File": "doc"
        case "Edit": "pencil"
        case "View": "eye"
        case "History": "clock.arrow.circlepath"
        case "Bookmarks": "star"
        case "Tabs": "rectangle.on.rectangle"
        case "Spaces": "square.stack.3d.up"
        case "Window": "macwindow"
        case "Help": "questionmark.circle"
        default: "command"
        }
    }

    private static func words(of text: String) -> [String] {
        text.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }
}

extension NSMenuItem {
    /// The item's shortcut as key caps: ["⌥", "⌘", "R"].
    var shortcutCaps: [String] {
        var caps: [String] = []
        let m = keyEquivalentModifierMask
        if m.contains(.control) { caps.append("⌃") }
        if m.contains(.option) { caps.append("⌥") }
        if m.contains(.shift) { caps.append("⇧") }
        if m.contains(.command) { caps.append("⌘") }
        caps.append(Self.keyName(keyEquivalent))
        return caps
    }

    private static func keyName(_ key: String) -> String {
        guard let scalar = key.unicodeScalars.first else { return key }
        switch Int(scalar.value) {
        case NSUpArrowFunctionKey: return "↑"
        case NSDownArrowFunctionKey: return "↓"
        case NSLeftArrowFunctionKey: return "←"
        case NSRightArrowFunctionKey: return "→"
        case 0x09: return "⇥"
        case 0x0D: return "↩"
        case 0x1B: return "⎋"
        case 0x20: return "Space"
        default: return key.uppercased()
        }
    }
}
