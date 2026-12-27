import AppKit
import SwiftUI
import WebKit

/// An `NSMenuItem` carrying a Swift closure, optional SF Symbol, symbol tint, and destructive
/// style — usable in both `PageContextMenu` and a native `NSMenu` when "Native right-click menu"
/// is on.
final class TuffMenuItem: NSMenuItem {
    var handler: (() -> Void)?
    var symbolName: String?
    var symbolTint: Color?
    var isDestructive = false
    /// What right-clicking (or Control-clicking) this row in Tuff's card shows, in place of the
    /// card (e.g. an extension's own menu in the overflow menu of pinned extensions).
    var contextMenu: (@MainActor () -> [NSMenuItem])?

    convenience init(
        _ title: String,
        symbol: String? = nil,
        tint: Color? = nil,
        keyEquivalent: String = "",
        modifiers: NSEvent.ModifierFlags = [],
        checked: Bool = false,
        enabled: Bool = true,
        destructive: Bool = false,
        action: (() -> Void)? = nil
    ) {
        self.init(title: title, action: action != nil ? #selector(invoke) : nil, keyEquivalent: keyEquivalent)
        self.keyEquivalentModifierMask = modifiers
        self.handler = action
        self.symbolName = symbol
        self.symbolTint = tint
        self.isDestructive = destructive
        self.state = checked ? .on : .off
        self.isEnabled = enabled
        if action != nil { self.target = self }
        self.image = Self.nativeImage(symbol: symbol, tint: tint, destructive: destructive, description: title)
    }

    convenience init(
        submenu title: String,
        symbol: String? = nil,
        tint: Color? = nil,
        enabled: Bool = true,
        items: [NSMenuItem]
    ) {
        self.init(title: title, action: nil, keyEquivalent: "")
        self.symbolName = symbol
        self.symbolTint = tint
        self.isEnabled = enabled
        let sub = NSMenu(title: title)
        sub.autoenablesItems = false
        items.forEach(sub.addItem)
        self.submenu = sub
        self.image = Self.nativeImage(symbol: symbol, tint: tint, destructive: false, description: title)
    }

    static func menu(_ items: [NSMenuItem]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        items.forEach(menu.addItem)
        return menu
    }

    private static func nativeImage(symbol: String?, tint: Color?, destructive: Bool, description: String) -> NSImage? {
        guard let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: description) else { return nil }
        if let tint {
            return img.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [NSColor(tint)]))
        }
        if destructive {
            return img.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.systemRed]))
        }
        return img
    }

    @objc private func invoke() {
        handler?()
    }
}

/// A right-click or dropdown menu drawn as Tuff's own card (the strip's dropdown style), for web
/// pages (when Settings › General › "Native right-click menu" is off) and sidebar / chrome menus.
///
/// For web pages, WebKit still builds the menu: `TuffWebView.proposedMenu` moves its items (with
/// Tuff's and extensions' additions) into `items` and tells WebKit to show no menu of its own.
/// The items keep their own targets and actions, so Copy Image, Look Up, Services, an extension's
/// items and the rest run exactly as they would from the native menu. Submenus open beside
/// their row, as a menu's do.
@Observable
final class PageContextMenu {
    enum Placement {
        /// Opens at a point (right-click): right & below, flipping to stay in the window.
        case point
        /// Opens above an anchor button (e.g. bottom-bar `+`), trailing-aligned with it.
        case above
        /// Opens below an anchor button (e.g. a tab-row or panel button), leading-aligned.
        case below
    }

    /// Holds the items taken from WebKit's menu or built by Tuff.
    let items: NSMenu
    /// The click point (zero-sized) or anchor button's frame, in window points from the top left.
    let anchor: CGRect
    /// Where the right click was (or the anchor's top-left corner), in window points.
    var point: CGPoint { anchor.origin }
    /// How the root card sits relative to `anchor`.
    let placement: Placement
    /// Whether the card opens left of the pointer, for want of room on the right.
    let opensLeft: Bool
    /// Whether to collapse navigation/editing items into top icon rows (web page menus only).
    let groupIcons: Bool
    /// Whether level 0 uses the fixed page-menu width (web page menus) or sizes to its rows.
    let fixedWidth: Bool
    /// The items whose submenus are open, outermost first: level n + 1 is `path[n].submenu`.
    private(set) var path: [NSMenuItem] = []
    /// The lit row of each level (an index into its `entries`), by pointer or keyboard.
    private(set) var highlights: [Int: Int] = [:]
    /// Where the row of each open submenu is, in the layer, so its card can sit beside it.
    private(set) var parentRowFrames: [Int: CGRect] = [:]
    /// Where every row is, by level and index, in the layer.
    @ObservationIgnored private var rowFrames: [Int: [Int: CGRect]] = [:]
    /// Where each level's card is, in the layer: a click inside any of them isn't outside.
    @ObservationIgnored var cardFrames: [Int: CGRect] = [:]
    /// Runs once the card has gone (the extensions' `menus.onHidden`).
    @ObservationIgnored var onClose: (() -> Void)?
    /// The window it's open in.
    @ObservationIgnored weak var state: BrowserState?
    /// Bumped by each hover, so a submenu opened or closed after a pause skips stale ones.
    @ObservationIgnored private var hoverToken = 0
    /// The pointer's last few positions over the cards, in the layer, newest last.
    @ObservationIgnored private var trail: [CGPoint] = []

    /// Which icon of an icon row (`Entry.icons`) is lit, by level.
    private(set) var iconHighlights: [Int: Int] = [:]

    enum Entry {
        case item(NSMenuItem)
        /// Related items that explain themselves (Back, Forward, Reload; Cut, Copy, Paste), as
        /// one row of icons at the top.
        case icons([NSMenuItem])
        case header(String)
        case divider
    }

    init(
        items: NSMenu,
        anchor: CGRect,
        placement: Placement = .point,
        areaWidth: CGFloat,
        state: BrowserState,
        groupIcons: Bool = true,
        fixedWidth: Bool = true
    ) {
        self.items = items
        self.anchor = anchor
        self.placement = placement
        self.groupIcons = groupIcons
        self.fixedWidth = fixedWidth
        self.state = state
        let cardWidth = fixedWidth ? PageContextMenuCard.width : Self.measureWidth(of: items, level: 0, groupIcons: groupIcons)
        self.opensLeft = anchor.minX + cardWidth + 8 > areaWidth
    }

    convenience init(items: NSMenu, point: CGPoint, areaWidth: CGFloat, state: BrowserState) {
        self.init(items: items, anchor: CGRect(origin: point, size: .zero), placement: .point, areaWidth: areaWidth, state: state)
    }

    /// Anchor point for the card's scale-in animation.
    var scaleAnchor: UnitPoint {
        switch placement {
        case .point, .below: opensLeft ? .topTrailing : .topLeading
        case .above: anchor.maxX - width(of: items, level: 0) < 8 ? .bottomLeading : .bottomTrailing
        }
    }

    /// Shows `menu` at `point` (window top-left coordinates), either as Tuff's card or as a
    /// native `NSMenu` when "Native right-click menu" is on.
    static func present(
        _ menu: NSMenu,
        at point: CGPoint,
        in state: BrowserState,
        nativeAllowed: Bool = true
    ) {
        guard let window = state.window, let contentView = window.contentView else { return }
        guard menu.items.contains(where: { !$0.isSeparatorItem && !$0.isHidden }) else { return }
        if nativeAllowed, AppSettings.shared.behavior.nativeContextMenu {
            state.pageContextMenu?.close()
            let appKitPoint = NSPoint(x: point.x, y: contentView.bounds.height - point.y)
            DispatchQueue.main.async {
                menu.popUp(positioning: nil, at: appKitPoint, in: contentView)
            }
            return
        }
        state.pageContextMenu?.close()
        state.pageContextMenu = PageContextMenu(
            items: menu,
            anchor: CGRect(origin: point, size: .zero),
            placement: .point,
            areaWidth: contentView.bounds.width,
            state: state,
            groupIcons: false,
            fixedWidth: false
        )
    }

    /// Shows `menu` anchored above or below `anchorView` (e.g. a sidebar button), always as Tuff's
    /// custom card.
    static func present(
        _ menu: NSMenu,
        from anchorView: NSView,
        placement: Placement,
        in state: BrowserState
    ) {
        guard let window = anchorView.window ?? state.window, let contentView = window.contentView else { return }
        guard menu.items.contains(where: { !$0.isSeparatorItem && !$0.isHidden }) else { return }
        let frameInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let topLeftRect = CGRect(
            x: frameInWindow.minX,
            y: contentView.bounds.height - frameInWindow.maxY,
            width: frameInWindow.width,
            height: frameInWindow.height
        )
        state.pageContextMenu?.close()
        state.pageContextMenu = PageContextMenu(
            items: menu,
            anchor: topLeftRect,
            placement: placement,
            areaWidth: contentView.bounds.width,
            state: state,
            groupIcons: false,
            fixedWidth: false
        )
    }

    /// The deepest open level, where the arrow keys act.
    var activeLevel: Int { path.count }

    func menu(at level: Int) -> NSMenu? {
        level == 0 ? items : (path.indices.contains(level - 1) ? path[level - 1].submenu : nil)
    }

    /// The rows of a level: hidden and alternate items left out, groups of related ones as rows
    /// of icons at the top (when `groupIcons` is true), dividers only between rows.
    func entries(at level: Int) -> [Entry] {
        guard let menu = menu(at: level) else { return [] }
        return entries(of: menu)
    }

    /// The rows of `menu`, which a card keeps while it fades out after its level has closed.
    func entries(of menu: NSMenu) -> [Entry] {
        Self.buildEntries(for: menu, groupIcons: groupIcons)
    }

    private static func buildEntries(for menu: NSMenu, groupIcons: Bool) -> [Entry] {
        let shown = menu.items.filter { $0.isSeparatorItem || !($0.isHidden || $0.isAlternate || $0.view != nil) }
        var grouped = Set<ObjectIdentifier>()
        var iconRows: [Entry] = []
        if groupIcons {
            for group in Self.iconGroups {
                let members = shown.filter { item in Self.iconKey(of: item).map(group.contains) ?? false }
                guard members.count >= 2 else { continue }
                members.forEach { grouped.insert(ObjectIdentifier($0)) }
                iconRows.append(.icons(members))
            }
        }
        var result = iconRows
        if !iconRows.isEmpty { result.append(.divider) }
        for item in shown where !grouped.contains(ObjectIdentifier(item)) {
            if item.isSeparatorItem {
                result.append(.divider)
            } else if item.isSectionHeader {
                result.append(.divider)
                result.append(.header(Self.title(of: item)))
            } else {
                result.append(.item(item))
            }
        }
        // Dividers only between rows, one at a time.
        var cleaned: [Entry] = []
        for entry in result {
            if case .divider = entry {
                guard let last = cleaned.last else { continue }
                if case .divider = last { continue }
            }
            cleaned.append(entry)
        }
        while let last = cleaned.last, case .divider = last { cleaned.removeLast() }
        return cleaned
    }

    /// Items that go in a row of icons together, when two or more of a group are there.
    static let iconGroups: [[String]] = [["GoBack", "GoForward", "Reload", "Stop"], ["Cut", "Copy", "Paste"]]

    /// The name `iconGroups` knows an item by (WebKit's identifier, or for an item without one,
    /// its title).
    static func iconKey(of item: NSMenuItem) -> String? {
        let id = item.identifier?.rawValue ?? ""
        if id.hasPrefix("WKMenuItemIdentifier") { return String(id.dropFirst("WKMenuItemIdentifier".count)) }
        return switch item.title {
        case "Back": "GoBack"
        case "Forward": "GoForward"
        case "Reload": "Reload"
        case "Stop": "Stop"
        case "Cut", "Copy", "Paste": item.title
        default: nil
        }
    }

    static func iconSymbol(for item: NSMenuItem) -> String {
        switch iconKey(of: item) {
        case "GoBack": "arrow.left"
        case "GoForward": "arrow.right"
        case "Reload": "arrow.clockwise"
        case "Stop": "xmark"
        case "Cut": "scissors"
        case "Copy": "doc.on.doc"
        case "Paste": "doc.on.clipboard"
        default: symbol(for: item) ?? "circle"
        }
    }

    /// Whether any row of a level has an icon; when none do, rows leave no room for one.
    func showsIcons(of menu: NSMenu) -> Bool {
        entries(of: menu).contains { entry in
            if case .item(let item) = entry { Self.symbol(for: item) != nil || item.image != nil } else { false }
        }
    }

    /// How wide a level's card is: fixed width for web page root menus, otherwise sized to fit
    /// its rows cleanly.
    func width(of menu: NSMenu, level: Int) -> CGFloat {
        if level == 0, fixedWidth { return PageContextMenuCard.width }
        return Self.measureWidth(of: menu, level: level, groupIcons: groupIcons)
    }

    private static func measureWidth(of menu: NSMenu, level: Int, groupIcons: Bool) -> CGFloat {
        let full = PageContextMenuCard.width
        let rows = buildEntries(for: menu, groupIcons: groupIcons)
        let font = NSFont.systemFont(ofSize: 13)
        let shortcutFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let icons = rows.contains { entry in
            if case .item(let item) = entry { symbol(for: item) != nil || item.image != nil } else { false }
        }
        var widest: CGFloat = 0
        for entry in rows {
            switch entry {
            case .item(let item):
                var row = (title(of: item) as NSString).size(withAttributes: [.font: font]).width
                if icons { row += 18 + 9 }
                if let shortcut = shortcut(for: item) {
                    row += 8 + (shortcut as NSString).size(withAttributes: [.font: shortcutFont]).width
                }
                if item.state == .on { row += 9 + 11 }
                if item.hasSubmenu { row += 9 + 8 }
                widest = max(widest, row)
            case .icons(let items):
                widest = max(widest, CGFloat(items.count) * 40)
            case .header(let title):
                widest = max(widest, (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold)]).width)
            case .divider:
                break
            }
        }
        // Rows' own padding (9 each side), the card's (5 each side), and room to breathe.
        let minWidth: CGFloat = level == 0 ? 188 : 150
        return min(full, max(minWidth, ceil(widest + 18 + 10 + 24)))
    }

    /// Whether a row can be picked: an enabled item, or a row of icons with one enabled.
    static func isSelectable(_ entry: Entry) -> Bool {
        switch entry {
        case .item(let item): isEnabled(item)
        case .icons(let items): items.contains(where: isEnabled)
        default: false
        }
    }

    /// Whether `item`'s submenu is the one open from `level`.
    func isOpen(_ item: NSMenuItem, at level: Int) -> Bool {
        path.indices.contains(level) && path[level] === item
    }

    static func title(of item: NSMenuItem) -> String {
        let title = item.attributedTitle?.string ?? item.title
        return title.isEmpty ? item.title : title
    }

    static func isEnabled(_ item: NSMenuItem) -> Bool {
        item.isEnabled && (item.action != nil || item.hasSubmenu)
    }

    // MARK: Actions

    func choose(_ item: NSMenuItem, at level: Int) {
        guard Self.isEnabled(item) else { return }
        // A split row (Download Image) does its own thing; its submenu opens on hover or →.
        if item.hasSubmenu, !(item is SplitMenuItem) {
            hoverToken += 1
            open(item, at: level)
            return
        }
        let menu = item.menu
        close()
        // After the card has gone, as a menu would.
        DispatchQueue.main.async {
            if let custom = item as? TuffMenuItem {
                custom.handler?()
            } else if let menu, let index = menu.items.firstIndex(of: item) {
                menu.performActionForItem(at: index)
            } else if let action = item.action {
                NSApp.sendAction(action, to: item.target, from: item)
            }
        }
    }

    /// Opens `item`'s submenu beside its row, closing any deeper ones.
    func open(_ item: NSMenuItem, at level: Int) {
        guard let submenu = item.submenu, Self.isEnabled(item), !isOpen(item, at: level) else { return }
        // Some (Services, Share) fill themselves in as they open.
        submenu.delegate?.menuNeedsUpdate?(submenu)
        submenu.update()
        closeSubmenus(deeperThan: level)
        let index = entries(at: level).firstIndex { if case .item(let row) = $0 { row === item } else { false } }
        path.append(item)
        if let index, let frame = rowFrames[level]?[index] { parentRowFrames[level] = frame }
    }

    func closeSubmenus(deeperThan level: Int) {
        guard path.count > level else { return }
        path.removeSubrange(level...)
        highlights = highlights.filter { $0.key <= level }
        parentRowFrames = parentRowFrames.filter { $0.key < level }
        rowFrames = rowFrames.filter { $0.key <= level }
        cardFrames = cardFrames.filter { $0.key <= level }
    }

    /// A right click at `point` (in the layer) inside a card. Returns whether a row there had a
    /// menu of its own, which then opens at `windowPoint` (window top-left coordinates).
    @MainActor
    func secondaryClick(at point: CGPoint, windowPoint: CGPoint) -> Bool {
        for (level, frames) in rowFrames {
            guard let index = frames.first(where: { $0.value.contains(point) })?.key else { continue }
            let entries = entries(at: level)
            guard entries.indices.contains(index), case .item(let item) = entries[index],
                  let custom = item as? TuffMenuItem, let build = custom.contextMenu, let state else { return false }
            let items = build()
            guard !items.isEmpty else { return false }
            PageContextMenu.present(TuffMenuItem.menu(items), at: windowPoint, in: state, nativeAllowed: false)
            return true
        }
        return false
    }

    func rowMoved(_ item: NSMenuItem, index: Int, at level: Int, to frame: CGRect) {
        rowFrames[level, default: [:]][index] = frame
        if isOpen(item, at: level), parentRowFrames[level] != frame { parentRowFrames[level] = frame }
    }

    /// The pointer is over a row. As in a native menu, an open submenu closes at once, unless
    /// the pointer is on its way into it (crossing rows to get there), and a row's own submenu
    /// opens after a moment.
    func hover(_ item: NSMenuItem, index: Int, at level: Int) {
        // A closed submenu's card, still fading out.
        guard level <= path.count else { return }
        highlights[level] = index
        hoverToken += 1
        let token = hoverToken
        if isOpen(item, at: level) { return }
        let opens = item.hasSubmenu && Self.isEnabled(item)
        let apply = { [weak self] in
            guard let self, self.hoverToken == token else { return }
            if opens { self.open(item, at: level) } else { self.closeSubmenus(deeperThan: level) }
        }
        if path.count > level, headingIntoSubmenu(from: level) {
            // Wait while it keeps heading there; if it stops short, this row wins.
            var last = trail.last
            func settle() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    guard let self, self.hoverToken == token else { return }
                    if self.trail.last != last, self.path.count > level, self.headingIntoSubmenu(from: level) {
                        last = self.trail.last
                        settle()
                    } else {
                        apply()
                    }
                }
            }
            settle()
            return
        }
        closeSubmenus(deeperThan: level)
        if opens { DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: apply) }
    }

    /// The pointer moved over a card (in the layer).
    func pointerMoved(to point: CGPoint) {
        guard trail.last != point else { return }
        trail.append(point)
        if trail.count > 6 { trail.removeFirst(trail.count - 6) }
    }

    /// Whether the pointer is on its way into the submenu open from `level`: inside the triangle
    /// from where it was a few moves ago to the near corners of that submenu's card.
    private func headingIntoSubmenu(from level: Int) -> Bool {
        guard let card = cardFrames[level + 1], let current = trail.last, trail.count >= 2 else { return false }
        let origin = trail[max(0, trail.count - 4)]
        let edgeX = card.midX < current.x ? card.maxX : card.minX
        let top = CGPoint(x: edgeX, y: card.minY - 4)
        let bottom = CGPoint(x: edgeX, y: card.maxY + 4)
        func side(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
            (p.x - b.x) * (a.y - b.y) - (a.x - b.x) * (p.y - b.y)
        }
        let d1 = side(current, origin, top), d2 = side(current, top, bottom), d3 = side(current, bottom, origin)
        let negative = d1 < 0 || d2 < 0 || d3 < 0
        let positive = d1 > 0 || d2 > 0 || d3 > 0
        return !(negative && positive)
    }

    func unhover(index: Int, at level: Int) {
        if highlights[level] == index { highlights[level] = nil }
    }

    /// The pointer is over one icon of a row of them.
    func hoverIcon(_ item: NSMenuItem, icon: Int, index: Int, at level: Int) {
        guard level <= path.count else { return }
        iconHighlights[level] = icon
        hover(item, index: index, at: level)
    }

    func unhoverIcon(_ icon: Int, index: Int, at level: Int) {
        if highlights[level] == index, iconHighlights[level] == icon { highlights[level] = nil }
    }

    /// The pointer reached a submenu's card: whatever it crossed on the way doesn't count.
    func enteredCard(at level: Int) {
        guard level > 0, path.indices.contains(level - 1) else { return }
        hoverToken += 1
        let parent = path[level - 1]
        highlights[level - 1] = entries(at: level - 1).firstIndex { if case .item(let item) = $0 { item === parent } else { false } }
    }

    func close() {
        guard let state, state.pageContextMenu === self else { return }
        state.pageContextMenu = nil
        onClose?()
        onClose = nil
    }

    /// Arrow keys, Return, Escape. Returns whether the key was used.
    func handleKey(_ event: NSEvent) -> Bool {
        let level = activeLevel
        let rows = entries(at: level)
        let selectable = rows.indices.filter { Self.isSelectable(rows[$0]) }
        let highlighted = highlights[level].flatMap { rows.indices.contains($0) ? $0 : nil }
        // On a row of icons, ← and → step through its enabled icons.
        var icons: [NSMenuItem] = []
        if let highlighted, case .icons(let row) = rows[highlighted] { icons = row }
        let enabledIcons = icons.indices.filter { Self.isEnabled(icons[$0]) }
        let icon = iconHighlights[level] ?? enabledIcons.first
        switch event.keyCode {
        case 53: // Escape
            close()
        case 125, 126: // Down, Up
            guard !selectable.isEmpty else { return true }
            let next = event.keyCode == 125
                ? highlighted.flatMap { now in selectable.first { $0 > now } } ?? selectable.first
                : highlighted.flatMap { now in selectable.last { $0 < now } } ?? selectable.last
            highlights[level] = next
            if let next, case .icons(let row) = rows[next] { iconHighlights[level] = row.indices.first { Self.isEnabled(row[$0]) } }
        case 124: // Right
            if !icons.isEmpty {
                if let icon, let later = enabledIcons.first(where: { $0 > icon }) { iconHighlights[level] = later }
            } else if let index = highlighted, case .item(let item) = rows[index], item.hasSubmenu {
                hoverToken += 1
                open(item, at: level)
                highlightFirst(at: level + 1)
            }
        case 123: // Left
            if !icons.isEmpty, let icon, let earlier = enabledIcons.last(where: { $0 < icon }) {
                iconHighlights[level] = earlier
            } else if level > 0 {
                closeSubmenus(deeperThan: level - 1)
            }
        case 36, 76, 49: // Return, Enter, Space
            if let index = highlighted {
                switch rows[index] {
                case .item(let item):
                    choose(item, at: level)
                    if item.hasSubmenu, !(item is SplitMenuItem) { highlightFirst(at: level + 1) }
                case .icons(let row):
                    if let icon, row.indices.contains(icon) { choose(row[icon], at: level) }
                default:
                    break
                }
            }
        default:
            return false
        }
        return true
    }

    private func highlightFirst(at level: Int) {
        let rows = entries(at: level)
        highlights[level] = rows.indices.first { Self.isSelectable(rows[$0]) }
        if let first = highlights[level], case .icons(let row) = rows[first] {
            iconHighlights[level] = row.indices.first { Self.isEnabled(row[$0]) }
        }
    }

    // MARK: Icons

    /// SF Symbols for Tuff's custom items and WebKit's items (which carry no images of their own).
    static func symbol(for item: NSMenuItem) -> String? {
        if let custom = item as? TuffMenuItem { return custom.symbolName }
        let id = item.identifier?.rawValue ?? ""
        let symbol: String? = switch id.replacingOccurrences(of: "WKMenuItemIdentifier", with: "") {
        case "OpenLink": "arrow.up.right.square"
        case "OpenLinkInNewWindow", "OpenFrameInNewWindow": "plus.square.on.square"
        case "DownloadLinkedFile", "DownloadImage", "DownloadMedia": "arrow.down.circle"
        case "CopyLink", "CopyMediaLink", "CopyLinkWithHighlight", "CopyLinkToHighlight": "link"
        case "OpenImageInNewWindow": "photo"
        case "CopyImage": "photo.on.rectangle"
        case "CopySubject", "CopyCroppedImage", "CopySubjectImage": "person.crop.rectangle"
        case "OpenMediaInNewWindow": "play.rectangle"
        case "Copy": "doc.on.doc"
        case "Cut": "scissors"
        case "Paste": "doc.on.clipboard"
        case "SearchWeb": "magnifyingglass"
        case "LookUp": "character.book.closed"
        case "Translate": "translate"
        case "GoBack": "chevron.backward"
        case "GoForward": "chevron.forward"
        case "Reload": "arrow.clockwise"
        case "Stop": "xmark"
        case "InspectElement": "hammer"
        case "ShareMenu": "square.and.arrow.up"
        case "SpeechMenu": "waveform"
        case "SpellingMenu": "textformat.abc"
        case "FontMenu": "textformat"
        case "SubstitutionsMenu": "quote.opening"
        case "TransformationsMenu": "textformat.size"
        case "ToggleFullScreen", "ToggleEnhancedFullScreen": "arrow.up.left.and.arrow.down.right"
        case "ShowHideMediaControls", "ShowHideMediaStats": "slider.horizontal.below.rectangle"
        case "PlayPause": "playpause"
        case "Mute": "speaker.slash"
        case "Loop": "repeat"
        case "PlayAllAnimations", "PlayAnimation": "play"
        case "PauseAllAnimations", "PauseAnimation": "pause"
        case "AddHighlightToCurrentQuickNote", "AddHighlightToNewQuickNote": "note.text.badge.plus"
        case "RevealImage": "info.circle"
        // Newer than some Macs Tuff runs on.
        case "WritingTools": writingToolsSymbol
        default: nil
        }
        if let symbol { return symbol }
        return switch title(of: item) {
        case "Save Image As…", "Save Linked File As…": "square.and.arrow.down"
        case "Open Link in Split View": "rectangle.split.2x1"
        case "Open Link in Peek": "eye"
        case "Open Link in Tuff": "arrow.up.forward.square"
        case "Open Link in New Window": "macwindow.badge.plus"
        case "Open Link in Incognito Window": "eyeglasses"
        case "Open Link in Space": "square.stack"
        case "Copy Clean Link": "sparkles"
        case "Copy Image Address": "link"
        case "Cut": "scissors"
        case "Substitutions": "quote.opening"
        case "Transformations": "textformat.size"
        case "Font": "textformat"
        case "Paragraph Direction": "text.alignleft"
        case "Selection Direction": "arrow.left.arrow.right"
        case "Services": "gearshape"
        case "Speech": "waveform"
        case "Share", "Share…": "square.and.arrow.up"
        case "Inspect Element": "hammer"
        default: nil
        }
    }

    private static let writingToolsSymbol: String? =
        NSImage(systemSymbolName: "apple.writing.tools", accessibilityDescription: nil) == nil ? nil : "apple.writing.tools"

    /// The item's shortcut, like a menu writes it ("⇧⌘C").
    static func shortcut(for item: NSMenuItem) -> String? {
        let key = item.keyEquivalent
        guard !key.isEmpty else { return nil }
        let flags = item.keyEquivalentModifierMask
        var text = ""
        if flags.contains(.control) { text += "⌃" }
        if flags.contains(.option) { text += "⌥" }
        if flags.contains(.shift) || (key.count == 1 && key != key.lowercased()) { text += "⇧" }
        if flags.contains(.command) { text += "⌘" }
        let named: [String: String] = ["\r": "↩", "\u{1b}": "⎋", "\t": "⇥", " ": "Space", "\u{8}": "⌫", "\u{7f}": "⌫"]
        return text + (named[key] ?? key.uppercased())
    }
}

/// A row that does its own action when clicked and opens its submenu on hover or →, like
/// "Download Image" (as it is; other formats in the submenu).
final class SplitMenuItem: NSMenuItem {}

// MARK: - Layer

/// Draws the open `PageContextMenu` over the window: its card at the right click, and each open
/// submenu's card beside its row.
struct PageContextMenuLayer: View {
    @Environment(BrowserState.self) private var state
    @Environment(AppSettings.self) private var settings

    static let space = "tuff.pageContextMenu"

    var body: some View {
        let animate = settings.animationsEnabled
        ZStack(alignment: .topLeading) {
            if let menu = state.pageContextMenu {
                PageContextMenuStack(menu: menu, animate: animate)
                    .id(ObjectIdentifier(menu))
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.97, anchor: menu.scaleAnchor)
                            .combined(with: .opacity)
                            .animation(animate ? .easeOut(duration: 0.12) : nil),
                        removal: .opacity.animation(animate ? .easeOut(duration: 0.1) : nil)
                    ))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .coordinateSpace(name: Self.space)
        .onChange(of: state.selectedTab?.id) { state.pageContextMenu?.close() }
        .onChange(of: state.currentSpaceIndex) { state.pageContextMenu?.close() }
        .onDisappear { state.pageContextMenu?.close() }
    }
}

private struct PageContextMenuStack: View {
    let menu: PageContextMenu
    let animate: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            MenuPlacement(anchor: menu.anchor, beside: false, placement: menu.placement) {
                PageContextMenuCard(menu: menu, source: menu.items, level: 0)
            }
            ForEach(Array(menu.path.enumerated()), id: \.element) { index, item in
                if let row = menu.parentRowFrames[index], let submenu = item.submenu {
                    MenuPlacement(anchor: row, beside: true) {
                        PageContextMenuCard(menu: menu, source: submenu, level: index + 1)
                    }
                    .transition(.opacity.animation(animate ? .easeOut(duration: 0.1) : nil))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(PageContextMenuDismissal(menu: menu))
    }
}

/// Places a card in one pass, from its own size: at `anchor`'s corner (a right click), above or
/// below a button, or beside a submenu's row, flipped or nudged to stay in the window.
private struct MenuPlacement: Layout {
    let anchor: CGRect
    let beside: Bool
    var placement: PageContextMenu.Placement = .point

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let card = subviews.first else { return }
        let margin: CGFloat = 8
        let size = card.sizeThatFits(ProposedViewSize(width: nil, height: max(120, bounds.height - margin * 2)))
        let anchor = anchor.offsetBy(dx: bounds.minX, dy: bounds.minY)
        var x: CGFloat
        var y: CGFloat
        if beside {
            // The card's edge is 5 points out from its rows; 2 more leaves a hairline gap.
            x = anchor.maxX + 7
            if x + size.width > bounds.maxX - margin { x = anchor.minX - 7 - size.width }
            y = anchor.minY - 5
        } else {
            switch placement {
            case .point:
                x = anchor.minX
                if x + size.width > bounds.maxX - margin { x = anchor.minX - size.width }
                y = anchor.minY
            case .above:
                x = anchor.maxX - size.width
                if x + size.width > bounds.maxX - margin { x = bounds.maxX - margin - size.width }
                y = anchor.minY - 6 - size.height
                if y < bounds.minY + margin { y = anchor.maxY + 6 }
            case .below:
                x = anchor.minX
                if x + size.width > bounds.maxX - margin { x = anchor.maxX - size.width }
                y = anchor.maxY + 6
                if y + size.height > bounds.maxY - margin { y = anchor.minY - 6 - size.height }
            }
        }
        x = max(bounds.minX + margin, x)
        if y + size.height > bounds.maxY - margin { y = bounds.maxY - margin - size.height }
        y = max(bounds.minY + margin, y)
        card.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
    }
}

// MARK: - Card

struct PageContextMenuCard: View {
    let menu: PageContextMenu
    /// The items this card shows. Held here, not looked up from `menu.path`, so a submenu's card
    /// keeps its rows (and size) while it fades out after the pointer has left it.
    let source: NSMenu
    let level: Int

    static let width: CGFloat = 268

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        // The rows as they are when they fit; scrolling only when they don't.
        ViewThatFits(in: .vertical) {
            rows
            ScrollView(.vertical) { rows }
                .scrollIndicators(.never)
        }
        .frame(width: menu.width(of: source, level: level))
        .background(shape.fill(.regularMaterial))
        .overlay(shape.strokeBorder(.primary.opacity(0.14), lineWidth: 0.5))
        .clipShape(shape)
        .modifier(CardShadow(cornerRadius: 12, opacity: 0.32, radius: 16, y: 6, hollow: true))
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PageContextMenuLayer.space)) } action: { frame in
            // A closed submenu's card, still fading out, no longer counts as part of the menu.
            guard level <= menu.path.count else { return }
            menu.cardFrames[level] = frame
        }
        .onHover { inside in
            if inside { menu.enteredCard(at: level) }
        }
        .onContinuousHover(coordinateSpace: .named(PageContextMenuLayer.space)) { phase in
            if case .active(let point) = phase { menu.pointerMoved(to: point) }
        }
    }

    private var rows: some View {
        VStack(spacing: 2) {
            PageContextMenuRows(menu: menu, source: source, level: level)
        }
        .padding(5)
    }
}

private struct PageContextMenuRows: View {
    let menu: PageContextMenu
    let source: NSMenu
    let level: Int

    var body: some View {
        let entries = menu.entries(of: source)
        let highlighted = menu.highlights[level]
        let showsIcons = menu.showsIcons(of: source)
        ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
            switch entry {
            case .divider:
                StripMenuDivider()
            case .icons(let items):
                PageContextMenuIconRow(
                    items: items, lit: highlighted == index ? menu.iconHighlights[level] : nil,
                    hover: { icon, inside in
                        if inside { menu.hoverIcon(items[icon], icon: icon, index: index, at: level) } else { menu.unhoverIcon(icon, index: index, at: level) }
                    },
                    choose: { menu.choose($0, at: level) }
                )
            case .header(let title):
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 9)
                    .padding(.top, 2)
            case .item(let item):
                let custom = item as? TuffMenuItem
                PageContextMenuRow(
                    title: PageContextMenu.title(of: item),
                    symbol: PageContextMenu.symbol(for: item),
                    symbolTint: custom?.symbolTint,
                    image: item.image,
                    showsIcon: showsIcons,
                    shortcut: PageContextMenu.shortcut(for: item),
                    checked: item.state == .on,
                    disabled: !PageContextMenu.isEnabled(item),
                    destructive: custom?.isDestructive ?? false,
                    disclosure: item.hasSubmenu,
                    lit: highlighted == index || menu.isOpen(item, at: level),
                    hover: { inside in
                        if inside { menu.hover(item, index: index, at: level) } else { menu.unhover(index: index, at: level) }
                    }
                ) {
                    menu.choose(item, at: level)
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PageContextMenuLayer.space)) } action: { frame in
                    menu.rowMoved(item, index: index, at: level, to: frame)
                }
            }
        }
    }
}

/// Related items as a row of icons (Back, Forward, Reload), each with its title as a tooltip.
private struct PageContextMenuIconRow: View {
    let items: [NSMenuItem]
    /// The lit icon, if this row is lit.
    let lit: Int?
    let hover: (Int, Bool) -> Void
    let choose: (NSMenuItem) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                let enabled = PageContextMenu.isEnabled(item)
                Button { choose(item) } label: {
                    Image(systemName: PageContextMenu.iconSymbol(for: item))
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.8))
                        .frame(maxWidth: .infinity)
                        .frame(height: 32)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(.primary.opacity(lit == index && enabled ? 0.09 : 0))
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
                .opacity(enabled ? 1 : 0.38)
                .help(PageContextMenu.title(of: item))
                .accessibilityLabel(PageContextMenu.title(of: item))
                .onHover { hover(index, $0) }
            }
        }
    }
}

/// A row in the strip's menu style (`StripMenuRow`), lit by the menu so the pointer and the
/// arrow keys light the same one.
private struct PageContextMenuRow: View {
    @Environment(\.accent) private var accent
    let title: String
    var symbol: String?
    var symbolTint: Color?
    var image: NSImage?
    /// False when no row of the card has an icon: then none leaves room for one.
    var showsIcon = true
    var shortcut: String?
    var checked = false
    var disabled = false
    var destructive = false
    var disclosure = false
    let lit: Bool
    var hover: (Bool) -> Void = { _ in }
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                if showsIcon { icon }

                Text(title)
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 11.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                }
                if checked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(accent)
                }
                if disclosure {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                }
            }
            .foregroundStyle(destructive ? Color.red : .primary)
            .padding(.horizontal, 9)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(.primary.opacity(lit && !disabled ? 0.09 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.38 : 1)
        .onHover(perform: hover)
    }

    private var icon: some View {
        Group {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
            } else if let image {
                Image(nsImage: image)
                    .resizable()
                    .renderingMode(image.isTemplate ? .template : .original)
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 16, height: 16)
            } else {
                Color.clear
            }
        }
        .foregroundStyle(destructive ? AnyShapeStyle(Color.red) : (symbolTint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.primary.opacity(0.75))))
        .frame(width: 18, height: 18)
    }
}

// MARK: - Dismissal

/// Closes the menu on a click or scroll outside its cards, Escape, or the window losing focus,
/// and gives it the arrow keys and Return. A right click elsewhere closes it and goes through,
/// so the next menu opens there.
private struct PageContextMenuDismissal: NSViewRepresentable {
    let menu: PageContextMenu

    func makeNSView(context: Context) -> DismissalView {
        let view = DismissalView()
        view.card = menu
        return view
    }

    func updateNSView(_ view: DismissalView, context: Context) {
        view.card = menu
    }

    final class DismissalView: NSView {
        weak var card: PageContextMenu?
        private var monitor: Any?
        private var observers: [NSObjectProtocol] = []

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
            ) { [weak self] event in
                guard let self, let menu = self.card else { return event }
                if event.type == .keyDown {
                    guard event.window === self.window || event.window == nil else { return event }
                    return menu.handleKey(event) ? nil : event
                }
                guard event.window === self.window else {
                    menu.close()
                    return event
                }
                let location = self.convert(event.locationInWindow, from: nil)
                let point = CGPoint(x: location.x, y: self.bounds.height - location.y)
                if menu.cardFrames.values.contains(where: { $0.contains(point) }) {
                    let secondary = event.type == .rightMouseDown || (event.type == .leftMouseDown
                        && event.modifierFlags.intersection([.control, .command, .option, .shift]) == .control)
                    if secondary, let contentView = self.window?.contentView {
                        let windowPoint = CGPoint(x: event.locationInWindow.x, y: contentView.bounds.height - event.locationInWindow.y)
                        let handled = MainActor.assumeIsolated { menu.secondaryClick(at: point, windowPoint: windowPoint) }
                        if handled { return nil }
                    }
                    return event
                }
                menu.close()
                // A click outside only closes the menu, as with a native one; a right click or
                // a scroll goes on to the page.
                return event.type == .leftMouseDown || event.type == .otherMouseDown ? nil : event
            }
            let center = NotificationCenter.default
            for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
                observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    self?.card?.close()
                })
            }
            observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.card?.close()
            })
        }

        private func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
        }

        deinit { stop() }
    }
}

// MARK: - Right-click routing for SwiftUI views

private struct ContextMenusEnabledKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// Disabled on off-screen neighbouring spaces in `SpacePager` so their rows can't catch
    /// right-clicks over the page.
    var contextMenusEnabled: Bool {
        get { self[ContextMenusEnabledKey.self] }
        set { self[ContextMenusEnabledKey.self] = newValue }
    }
}

extension View {
    /// Attaches a right-click (and Control-click) menu shown with `PageContextMenu`, or a native
    /// `NSMenu` when Settings › General › "Native right-click menu" is on.
    func tuffContextMenu(_ build: @escaping @MainActor () -> [NSMenuItem]) -> some View {
        modifier(TuffContextMenuModifier(build: build))
    }

    /// Captures the view's backing `NSView` in `box` without mutating SwiftUI state, so a button
    /// can anchor `PageContextMenu.present(_:from:placement:in:)`.
    func menuAnchor(_ box: MenuAnchorBox) -> some View {
        background(MenuAnchorView(box: box))
    }
}

final class MenuAnchorBox {
    weak var view: NSView?
}

private struct MenuAnchorView: NSViewRepresentable {
    let box: MenuAnchorBox

    final class View: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> View {
        let view = View()
        box.view = view
        return view
    }

    func updateNSView(_ view: View, context: Context) {
        box.view = view
    }
}

private struct TuffContextMenuModifier: ViewModifier {
    @Environment(BrowserState.self) private var state
    @Environment(\.contextMenusEnabled) private var enabled
    let build: @MainActor () -> [NSMenuItem]
    @State private var target = ContextMenuTarget()

    func body(content: Content) -> some View {
        content
            .background(ContextMenuAnchor(target: target, state: state, enabled: enabled, build: build))
            .onHover { target.hovered = $0 }
            .onAppear { ContextMenuRouter.shared.add(target) }
            .onDisappear {
                target.hovered = false
                ContextMenuRouter.shared.remove(target)
            }
    }
}

@MainActor
private final class ContextMenuTarget {
    var build: (@MainActor () -> [NSMenuItem])?
    weak var state: BrowserState?
    weak var anchor: NSView?
    var enabled = true
    var hovered = false

    var area: CGFloat {
        guard let bounds = anchor?.bounds else { return .infinity }
        return bounds.width * bounds.height
    }

    func contains(_ event: NSEvent) -> Bool {
        guard enabled, let anchor, let window = anchor.window, let state else { return false }
        guard !anchor.isHiddenOrHasHiddenAncestor, anchor.alphaValue > 0.01 else { return false }
        guard state.prompt == nil, state.commandBar == nil, state.screenshot == nil,
              state.isPrivate || !Onboarding.shared.isShowing else { return false }
        guard let inWindow = point(of: event) else { return false }
        guard anchor.bounds.intersection(anchor.visibleRect).contains(anchor.convert(inWindow, from: nil)) else {
            return false
        }
        guard let root = window.contentView?.superview ?? window.contentView,
              let hit = root.hitTest(root.convert(inWindow, from: nil)) else { return false }
        // Never steal right-clicks that belong to a web view.
        if Self.isInWebView(hit) { return false }
        // Inside a scroll view, the hit must also be in that scroll view (not a view over it).
        if let scrollView = anchor.enclosingScrollView,
           !(hit === scrollView || hit.isDescendant(of: scrollView)) {
            return false
        }
        return true
    }

    func topLeftPoint(for event: NSEvent) -> CGPoint? {
        guard let window = anchor?.window, let contentView = window.contentView,
              let inWindow = point(of: event) else { return nil }
        return CGPoint(x: inWindow.x, y: contentView.bounds.height - inWindow.y)
    }

    private func point(of event: NSEvent) -> NSPoint? {
        guard let window = anchor?.window else { return nil }
        if let eventWindow = event.window { return eventWindow === window ? event.locationInWindow : nil }
        return window.convertPoint(fromScreen: event.locationInWindow)
    }

    private static func isInWebView(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let v = current {
            if v is WKWebView { return true }
            current = v.superview
        }
        return false
    }
}

private struct ContextMenuAnchor: NSViewRepresentable {
    let target: ContextMenuTarget
    let state: BrowserState
    let enabled: Bool
    let build: @MainActor () -> [NSMenuItem]

    final class AnchorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        update(view)
        return view
    }

    func updateNSView(_ view: AnchorView, context: Context) {
        update(view)
    }

    private func update(_ view: AnchorView) {
        target.anchor = view
        target.state = state
        target.enabled = enabled
        target.build = build
    }
}

/// Routes right-clicks and Control-clicks on `.tuffContextMenu` views to `PageContextMenu`
/// (or a native `NSMenu` when "Native right-click menu" is on).
@MainActor
private final class ContextMenuRouter {
    static let shared = ContextMenuRouter()
    private struct Entry { weak var target: ContextMenuTarget? }
    private var targets: [ObjectIdentifier: Entry] = [:]
    private var monitor: Any?

    func add(_ target: ContextMenuTarget) {
        targets[ObjectIdentifier(target)] = Entry(target: target)
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return consumed ? nil : event
        }
    }

    func remove(_ target: ContextMenuTarget) {
        targets.removeValue(forKey: ObjectIdentifier(target))
    }

    /// Returns whether the event was consumed (swallowed).
    private func handle(_ event: NSEvent) -> Bool {
        let isRightClick = event.type == .rightMouseDown
        let isControlClick = event.type == .leftMouseDown
            && event.modifierFlags.intersection([.control, .command, .option, .shift]) == .control
        guard isRightClick || isControlClick else { return false }

        var live: [ContextMenuTarget] = []
        var stale: [ObjectIdentifier] = []
        for (key, entry) in targets {
            if let target = entry.target {
                if target.contains(event) { live.append(target) }
            } else {
                stale.append(key)
            }
        }
        for key in stale { targets.removeValue(forKey: key) }
        guard !live.isEmpty else { return false }

        // Pick the innermost target (smallest area; break ties by hover state).
        guard let winner = live.min(by: { a, b in
            if abs(a.area - b.area) > 1 { return a.area < b.area }
            return a.hovered && !b.hovered
        }), let state = winner.state, let point = winner.topLeftPoint(for: event) else {
            return false
        }

        // Don't steal right-clicks landing inside an already-open context menu card.
        if let open = state.pageContextMenu, open.cardFrames.values.contains(where: { $0.contains(point) }) {
            return false
        }

        guard let items = winner.build?(), !items.isEmpty else { return false }
        PageContextMenu.present(TuffMenuItem.menu(items), at: point, in: state)
        return true
    }
}
