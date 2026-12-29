import SwiftUI
import UniformTypeIdentifiers

private struct AccentKey: EnvironmentKey {
    static let defaultValue: Color = .accentColor
}

extension EnvironmentValues {
    /// The current space's accent colour, derived from its tint.
    var accent: Color {
        get { self[AccentKey.self] }
        set { self[AccentKey.self] = newValue }
    }
}

struct SidebarView: View {
    @Environment(BrowserState.self) private var state
    @Environment(AppSettings.self) private var settings

    /// The row can shrink during a drag (overflow, extension updates or sync).
    /// Never use the old slot if the button that occupied it has disappeared.
    static func dropIndices<ID: Equatable>(for id: ID, in ids: [ID], target: Int) -> (source: Int, destination: Int)? {
        guard let source = ids.firstIndex(of: id) else { return nil }
        return (source, max(0, min(ids.count - 1, target)))
    }

    var body: some View {
        // Settings → Mods → Media Player → Glass: the media card floats over the bottom of the
        // tab list, which scrolls under it (the list ends in room enough to clear it).
        let glassPlayer = settings.mods.mediaPlayerGlass
        VStack(spacing: 0) {
            TopControls()
            URLPill()
                .padding(.horizontal, 10)
            ExtensionBar()
            FavoritesGrid()
            SpacePager()
                .overlay(alignment: .bottom) {
                    if glassPlayer { MediaMiniPlayer() }
                }
            if !glassPlayer { MediaMiniPlayer() }
            BottomBar()
        }
        .background(WindowDragArea())
    }
}

// MARK: - Top row

struct TopControls: View {
    @Environment(BrowserState.self) private var state

    var body: some View {
        let tab = state.selectedTab
        HStack(spacing: 2) {
            // Room for the traffic lights, which the window controller centres in this row.
            Color.clear.frame(width: state.isFullscreen ? 4 : 74, height: 1)
            IconButton(
                symbol: AppSettings.shared.tabs.sidebarSide == .right ? "sidebar.right" : "sidebar.left",
                size: 14,
                help: MenuShortcuts.help("Hide Sidebar", #selector(AppDelegate.toggleSidebar(_:)))
            ) { state.toggleSidebar() }
            Spacer(minLength: 0)
            HistoryNavButton(forward: false, tab: tab)
            HistoryNavButton(forward: true, tab: tab)
            IconButton(
                symbol: (tab?.isLoading ?? false) ? "xmark" : "arrow.clockwise", size: 13, weight: .semibold,
                help: (tab?.isLoading ?? false) ? "Stop" : "Reload", disabled: tab == nil
            ) {
                if tab?.isLoading ?? false { tab?.stop() } else { tab?.reload() }
            }
            .contentTransition(.symbolEffect(.replace))
        }
        .padding(.horizontal, 8)
        .frame(height: BrowserWindowController.topBarHeight)
    }
}

// MARK: - URL pill

struct URLPill: View {
    @Environment(BrowserState.self) private var state
    @Environment(ExtensionManager.self) private var extensions
    @Environment(\.accent) private var accent
    var height: CGFloat = 36
    @State private var hovering = false

    var body: some View {
        @Bindable var state = state
        let tab = state.selectedTab
        let url = tab?.url
        HStack(spacing: 0) {
            if let url, tab?.isExtensionPage == true {
                HStack(spacing: 6) {
                    Image(systemName: "puzzlepiece.extension.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.45))
                    Text(extensions.displayName(forPage: url) ?? "Extension")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.92))
                        .lineLimit(1)
                }
            } else if let url, url.isFileURL {
                HStack(spacing: 6) {
                    Image(systemName: RenderedFileKind.of(localURL: url)?.symbolName ?? (VideoFormat.extensions.contains(url.pathExtension.lowercased()) ? "film" : "doc"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.45))
                    Text(url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            } else if let url, let host = url.host, !host.isEmpty {
                if tab?.isNotSecure == true {
                    NotSecureBadge(mixedContent: url.scheme?.lowercased() == "https")
                        .padding(.trailing, 6)
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }
                let parts = url.hostParts
                (Text(parts.prefix).foregroundStyle(.primary.opacity(0.45))
                    + Text(parts.domain).foregroundStyle(.primary.opacity(0.92)))
                    .font(.system(size: 13.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.head)
            } else {
                Text(tab?.showsNewTabPage ?? true ? "Search or enter address" : (url?.absoluteString ?? "New Tab"))
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.45))
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            let showButtons = hovering || state.pageMenuVisible
            HStack(spacing: 2) {
                if let tab, !tab.blockedPopups.isEmpty {
                    BlockedPopupsButton(tab: tab, side: height > 32 ? 24 : 22)
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }
                // Stays in the bar while reader mode is on, so it's plain how to leave it.
                if let tab, tab.reader != nil {
                    PillButton(
                        symbol: "doc.plaintext.fill", size: 11, side: height > 32 ? 24 : 22,
                        help: MenuShortcuts.help("Exit Reader Mode", #selector(AppDelegate.toggleReader(_:))), active: true
                    ) {
                        tab.closeReader()
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }
                if showButtons, url != nil {
                    PillButton(symbol: "link", size: 11, side: height > 32 ? 24 : 22, help: MenuShortcuts.help("Copy Link", #selector(AppDelegate.copyLink(_:)))) {
                        state.copyCurrentURL()
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }
                // The horizontal layout has no page menu here: its page actions are in the
                // toolbar's ⋯ menu and its extensions button follows the pinned extensions.
                if showButtons, tab != nil, state.tabLayout != .horizontal {
                    PillButton(
                        symbol: "slider.horizontal.3", size: 11.5, side: height > 32 ? 24 : 22,
                        help: "Page Menu", active: state.pageMenuVisible
                    ) {
                        state.pageMenuVisible.toggle()
                    }
                    .popover(isPresented: $state.pageMenuVisible, arrowEdge: .bottom) {
                        PageMenu(kind: .full)
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }
                // Bookmarks are part of the horizontal layout only (as in Chrome); the vertical
                // one keeps them out of sight.
                if state.tabLayout == .horizontal, state.canBookmarkCurrentPage {
                    let bookmarked = state.currentBookmark != nil
                    PillButton(
                        symbol: bookmarked ? "star.fill" : "star", size: 11.5, side: height > 32 ? 24 : 22,
                        help: MenuShortcuts.help(bookmarked ? "Edit Bookmark" : "Bookmark This Page", #selector(AppDelegate.bookmarkPage(_:))),
                        tint: bookmarked ? accent : nil
                    ) {
                        state.bookmarkCurrentPage()
                    }
                    .contentTransition(.symbolEffect(.replace))
                }
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: height)
        // Popups opened from the page menu (share, extensions) hang off the address bar.
        .background(AnchorView { PageMenu.anchor = $0 })
        .background(
            RoundedRectangle(cornerRadius: height * 0.3, style: .continuous)
                .fill(.primary.opacity(hovering ? 0.13 : 0.09))
        )
        .contentShape(RoundedRectangle(cornerRadius: height * 0.3, style: .continuous))
        .onTapGesture { state.openCommandBar(.editCurrent) }
        .tuffContextMenu { SidebarMenus.urlPill(url: url, state: state) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(url.map { "Address: \($0.absoluteString)" } ?? "Search or enter address")
        .accessibilityAddTraits(.isButton)
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.quick, value: url)
        .animation(Motion.quick, value: tab?.isNotSecure)
        .animation(Motion.quick, value: state.pageMenuVisible)
        .animation(Motion.quick, value: tab?.reader != nil)
        .animation(Motion.quick, value: tab?.blockedPopups.isEmpty)
        .help(MenuShortcuts.help("Search or enter address", #selector(AppDelegate.openLocation(_:))))
    }
}

/// A small button inside the address bar, with a soft square behind it on hover (and while
/// what it opens is showing).
struct PillButton: View {
    let symbol: String
    var size: CGFloat = 11
    var side: CGFloat = 22
    var help = ""
    var active = false
    /// Colours the symbol (a bookmarked page's star) instead of the usual grey.
    var tint: Color?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.primary.opacity(hovering || active ? 0.9 : 0.6)))
                .frame(width: side, height: side)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(.primary.opacity(active ? 0.16 : (hovering ? 0.11 : 0)))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(SquishButtonStyle())
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.quick, value: active)
        .help(help)
        .accessibilityLabel(Text(IconButton.accessibleName(help: help, symbol: symbol)))
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// Open padlock in front of the address when the connection isn't encrypted.
struct NotSecureBadge: View {
    var mixedContent = false

    var body: some View {
        Image(systemName: "lock.open.fill")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Color(red: 0.93, green: 0.36, blue: 0.30))
            .frame(width: 14, height: 14)
            .accessibilityLabel("Not Secure")
            .help(mixedContent
                ? "Not Secure — parts of this page load over an unencrypted connection"
                : "Not Secure — your connection to this site isn’t encrypted")
    }
}

// MARK: - Extension toolbar actions

struct ExtensionBar: View {
    @Environment(BrowserState.self) private var state
    @Environment(ExtensionManager.self) private var extensions
    /// The sidebar's width less the row's padding; nil until it has been measured.
    @State private var width: CGFloat?

    var body: some View {
        // Reading `revision` re-evaluates this view when icons / badges change.
        let _ = extensions.revision
        let _ = SidePanelManager.shared.revision
        // Extensions don't run in Incognito windows.
        // Unpinned ones live in the page menu instead.
        let actions = state.isPrivate ? [] : extensions.actions(for: state.selectedTab).filter(\.pinned)
        if !actions.isEmpty {
            // Measured on an empty view, so the width doesn't grow with the buttons.
            Color.clear
                .frame(height: 30)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 - 20 }
                .overlay(alignment: .leading) {
                    ExtensionActionRow(actions: actions, spacing: 4, width: width)
                        .padding(.horizontal, 10)
                }
            .padding(.top, 6)
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }
}

/// Pinned extension buttons in a row: click one to use it, click and drag sideways to reorder
/// them (the order is saved, and the sidebar and toolbar share it). Those that don't fit in
/// `width` (or past `maxSlots`) go behind an overflow button at the end.
struct ExtensionActionRow: View {
    @Environment(ExtensionManager.self) private var extensions
    @Environment(AppSettings.self) private var settings
    let actions: [ExtensionActionInfo]
    var spacing: CGFloat
    /// Room for the row, if limited; nil shows every button.
    var width: CGFloat? = nil
    var maxSlots: Int = .max
    /// The buttons sit on a background they share (the horizontal toolbar's bar), so they have
    /// none of their own until hovered.
    var grouped = false

    static let slotWidth: CGFloat = 28
    static let coordinateSpace = "tuff.extensionActionRow"

    @State private var draggingID: String?
    @State private var originIndex = 0
    @State private var targetIndex = 0
    @State private var dragTranslation: CGFloat = 0
    @State private var dragToken = 0

    private var step: CGFloat { Self.slotWidth + spacing }

    /// How many buttons fit, counting the overflow button.
    private var slots: Int {
        let fit = width.map { max(1, Int(($0 + spacing) / step)) } ?? .max
        return min(fit, maxSlots)
    }

    /// The buttons shown in the row; the rest are in the overflow menu.
    private var shown: [ExtensionActionInfo] {
        actions.count <= slots ? actions : Array(actions.prefix(slots - 1))
    }

    var body: some View {
        let shown = shown
        HStack(spacing: spacing) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, action in
                let isDragged = draggingID == action.id
                ExtensionActionButton(
                    action: action,
                    isDragged: isDragged,
                    idleFill: grouped ? 0 : 0.06,
                    xOffset: offset(for: index, isDragged: isDragged),
                    onDragChanged: { handleDragChanged(id: action.id, index: index, translation: $0) },
                    onDragEnded: { handleDragEnded(id: action.id, translation: $0) }
                )
                .zIndex(isDragged ? 1 : 0)
            }
            if shown.count < actions.count {
                ExtensionOverflowButton(actions: Array(actions.dropFirst(shown.count)), idleFill: grouped ? 0 : 0.06)
            }
        }
        .coordinateSpace(name: Self.coordinateSpace)
        .onDisappear {
            draggingID = nil
            dragTranslation = 0
        }
    }

    private func clampedTranslation(_ raw: CGFloat) -> CGFloat {
        let low = -CGFloat(originIndex) * step - 6
        let high = CGFloat(max(0, shown.count - 1 - originIndex)) * step + 6
        return max(low, min(high, raw))
    }

    private func offset(for index: Int, isDragged: Bool) -> CGFloat {
        guard draggingID != nil else { return 0 }
        if isDragged { return clampedTranslation(dragTranslation) }
        if originIndex < targetIndex, index > originIndex, index <= targetIndex { return -step }
        if originIndex > targetIndex, index >= targetIndex, index < originIndex { return step }
        return 0
    }

    private func handleDragChanged(id: String, index: Int, translation: CGSize) {
        let count = shown.count
        guard count > 1 else { return }
        if draggingID == nil {
            guard abs(translation.width) >= 4 else { return }
            dragToken += 1
            draggingID = id
            originIndex = shown.firstIndex(where: { $0.id == id }) ?? index
            targetIndex = originIndex
        }
        guard draggingID == id else { return }
        dragTranslation = translation.width
        let clamped = clampedTranslation(translation.width)
        let proposed = max(0, min(count - 1, originIndex + Int((clamped / step).rounded())))
        if proposed != targetIndex {
            withAnimation(settings.animationsEnabled ? Motion.snappy : nil) {
                targetIndex = proposed
            }
        }
    }

    /// Returns whether the gesture was a reorder (so the button shouldn't act on the click).
    private func handleDragEnded(id: String, translation: CGSize) -> Bool {
        guard draggingID == id else { return false }
        var ids = shown.map(\.id)
        guard let (source, destination) = SidebarView.dropIndices(for: id, in: ids, target: targetIndex) else {
            draggingID = nil
            dragTranslation = 0
            return true
        }
        let clamped = clampedTranslation(translation.width)
        let settleOffset = clamped - CGFloat(destination - source) * step

        if source != destination {
            // Save the new order without animation, keeping the dragged icon where it is on
            // screen, then spring what's left of the offset to zero.
            ids.insert(ids.remove(at: source), at: destination)
            extensions.reorderActions(ids)
            originIndex = destination
            targetIndex = destination
            dragTranslation = settleOffset
            let token = dragToken
            DispatchQueue.main.async {
                guard dragToken == token else { return }
                withAnimation(settings.animationsEnabled ? Motion.snappy : nil) {
                    draggingID = nil
                    dragTranslation = 0
                }
            }
        } else {
            withAnimation(settings.animationsEnabled ? Motion.snappy : nil) {
                draggingID = nil
                dragTranslation = 0
            }
        }
        return true
    }
}

/// The last button in a row of pinned extensions with more than fit: a menu of the others.
struct ExtensionOverflowButton: View {
    @Environment(BrowserState.self) private var state
    @Environment(ExtensionManager.self) private var extensions
    @Environment(\.accent) private var accent
    let actions: [ExtensionActionInfo]
    var idleFill = 0.06
    @State private var anchor = MenuAnchorBox()
    @State private var hovering = false

    var body: some View {
        let panelOpen = actions.contains(where: \.panelOpen)
        let badged = actions.contains { !$0.badge.isEmpty }
        Button {
            guard let view = anchor.view else { return }
            PageContextMenu.present(TuffMenuItem.menu(items(anchoredTo: view)), from: view, placement: .below, in: state)
        } label: {
            Image(systemName: "chevron.right.2")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.primary.opacity(hovering ? 0.9 : 0.65))
                .frame(width: ExtensionActionRow.slotWidth, height: 28)
                .overlay(alignment: .bottomTrailing) {
                    if badged {
                        Circle().fill(.red).frame(width: 6, height: 6).offset(x: -3, y: -3)
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(panelOpen ? AnyShapeStyle(accent.opacity(hovering ? 0.34 : 0.26)) : AnyShapeStyle(.primary.opacity(hovering ? 0.12 : idleFill)))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(SquishButtonStyle())
        .menuAnchor(anchor)
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .help(actions.count == 1 ? "1 more extension" : "\(actions.count) more extensions")
        .accessibilityLabel(Text("More extensions"))
    }

    private func items(anchoredTo view: NSView) -> [NSMenuItem] {
        actions.map { action in
            let title = action.badge.isEmpty ? action.name : "\(action.name)  (\(action.badge))"
            let item = TuffMenuItem(title, checked: action.panelOpen, enabled: action.enabled) {
                extensions.performAction(id: action.id, anchoredTo: view)
            }
            item.image = action.icon ?? NSImage(systemSymbolName: "puzzlepiece.extension.fill", accessibilityDescription: nil)
            item.contextMenu = { [state, extensions] in
                SidebarMenus.extensionAction(action, state: state, extensions: extensions)
            }
            return item
        }
    }
}

struct ExtensionActionButton: View {
    @Environment(BrowserState.self) private var state
    @Environment(ExtensionManager.self) private var extensions
    @Environment(\.accent) private var accent
    let action: ExtensionActionInfo
    var isDragged = false
    /// The background when it isn't hovered, dragged or showing a panel.
    var idleFill = 0.06
    var xOffset: CGFloat = 0
    var onDragChanged: (CGSize) -> Void = { _ in }
    /// Returns true when the gesture moved the button rather than clicking it.
    var onDragEnded: (CGSize) -> Bool = { _ in false }
    @State private var hovering = false
    @State private var pressed = false

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let icon = action.icon {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 16, height: 16)
                } else {
                    Image(systemName: "puzzlepiece.extension.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.primary.opacity(0.7))
                }
            }
            .frame(width: ExtensionActionRow.slotWidth, height: 28)
            .opacity(action.enabled ? 1 : 0.4)

            if !action.badge.isEmpty {
                Text(action.badge)
                    .font(.system(size: 8, weight: .bold, design: .rounded))
                    .foregroundStyle(action.badgeTextColor.map { Color(nsColor: $0) } ?? .white)
                    .padding(.horizontal, 3)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(action.badgeColor.map { Color(nsColor: $0) } ?? .red))
                    .offset(x: 2, y: 1)
            }
        }
        .overlay(alignment: .bottom) { if action.panelWorking { PanelWorkingDot() } }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(action.panelOpen
                    ? AnyShapeStyle(accent.opacity(hovering || isDragged ? 0.34 : 0.26))
                    : AnyShapeStyle(.primary.opacity(isDragged ? 0.16 : (hovering ? 0.12 : idleFill))))
        )
        .background(AnchorView { extensions.setAnchor($0, for: action.id) })
        .contentShape(Rectangle())
        .scaleEffect(isDragged ? 1.1 : (pressed ? 0.92 : 1))
        .animation(.spring(response: 0.22, dampingFraction: 0.6), value: pressed)
        .animation(Motion.quick, value: isDragged)
        .offset(x: xOffset)
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named(ExtensionActionRow.coordinateSpace))
                .onChanged { value in
                    if !pressed { pressed = true }
                    onDragChanged(value.translation)
                }
                .onEnded { value in
                    pressed = false
                    let moved = onDragEnded(value.translation)
                    // A plain click: act if released over (or near) the button.
                    if !moved, abs(value.translation.width) < 20, abs(value.translation.height) < 20 {
                        extensions.performAction(id: action.id)
                    }
                }
        )
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.quick, value: action.panelOpen)
        .help(action.name)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(action.badge.isEmpty ? action.name : "\(action.name), \(action.badge)"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { extensions.performAction(id: action.id) }
        .tuffContextMenu { SidebarMenus.extensionAction(action, state: state, extensions: extensions) }
    }
}

/// Hands the backing `NSView` to a callback, so AppKit popovers can be anchored to SwiftUI views.
struct AnchorView: NSViewRepresentable {
    let onResolve: (NSView) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { onResolve(view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        onResolve(nsView)
    }
}

// MARK: - Favourites grid

struct FavoritesGrid: View {
    @Environment(BrowserState.self) private var state

    /// Up to four favourites sit in one row. Past that they wrap into rows that stay as even
    /// as possible: 5–6 in threes, 7–8 in fours, and four across from then on.
    static func columnCount(for count: Int) -> Int {
        count <= 4 ? max(count, 1) : min(4, (count + 1) / 2)
    }

    var body: some View {
        let favorites = state.favorites
        let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: Self.columnCount(for: favorites.count))
        // Worked out once here and handed down: a tile that looked up the selected tab itself
        // would be re-evaluated whenever any tab list or selection changed.
        let selectedID = state.spaces.isEmpty ? nil : state.currentSpace.selectedTabID
        Group {
            if !favorites.isEmpty {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(favorites) { tab in
                        FavoriteTile(tab: tab, selected: tab.id == selectedID)
                            .onDrag {
                                state.beginSidebarDrag(tab: tab)
                                return NSItemProvider(object: tab.id.uuidString as NSString)
                            }
                            .modifier(TabDropTarget(tab: tab, section: .favorites, space: state.currentSpace, axis: .horizontal, cornerRadius: 12))
                            .transition(.scale(scale: 0.6).combined(with: .opacity))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .animation(Motion.snappy, value: columns.count)
            } else if state.draggingTab != nil {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.primary.opacity(0.25), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    .frame(height: 44)
                    .overlay(
                        Text(state.profiles.count > 1 ? "Drop here to favourite in \(state.currentProfile.name)" : "Drop here to favourite")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    )
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                    .onDrop(of: tabDropTypes, delegate: TabDropDelegate(target: nil, section: .favorites, space: state.currentSpace, state: state))
                    .transition(.opacity)
            }
        }
    }
}

struct FavoriteTile: View {
    @Environment(BrowserState.self) private var state
    @Environment(\.accent) private var accent
    let tab: Tab
    let selected: Bool
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        // Selected, the tile takes on its favicon's colours, as in Arc and Zen.
        let colors = selected ? FaviconColors.palette(for: tab.favicon) : nil
        Button {
            state.select(tab)
        } label: {
            ZStack {
                shape.fill(.primary.opacity(selected ? 0.14 : (hovering ? 0.13 : 0.08)))
                if let colors {
                    shape.fill(LinearGradient(colors: colors.map { Color(nsColor: $0).opacity(0.13) }, startPoint: .topLeading, endPoint: .bottomTrailing))
                    shape.strokeBorder(
                        LinearGradient(colors: colors.map { Color(nsColor: $0) }, startPoint: .topLeading, endPoint: .bottomTrailing),
                        lineWidth: 2
                    )
                } else {
                    // A favicon without colour (black, white, grey): a plain light outline.
                    shape.strokeBorder(.primary.opacity(selected ? 0.55 : 0), lineWidth: 1.5)
                }
                TabIcon(tab: tab, size: 18)
                    .opacity(tab.isAwake || selected ? 1 : 0.75)
            }
            .frame(height: 44)
            .contentShape(shape)
        }
        .buttonStyle(SquishButtonStyle(scale: 0.94))
        .onHover { hovering = $0 }
        // As with the rows: unloads the favourite (its "Unload Tab").
        .onMiddleClick { state.close(tab) }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.snappy, value: selected)
        .animation(Motion.quick, value: tab.favicon)
        .help(tab.displayTitle)
        .accessibilityLabel(Text(tab.accessibilityDescription))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .tuffContextMenu { SidebarMenus.tab(tab, section: .favorites, state: state) }
    }
}

/// Favicon, swapped for a spinning ring while the page loads, with a symbol fallback.
struct TabIcon: View {
    let tab: Tab
    var size: CGFloat = 16

    var body: some View {
        ZStack {
            if tab.isLoading {
                LoadingSpinner(size: size)
                    .transition(.opacity.combined(with: .scale(scale: 0.6)))
            } else if let icon = tab.favicon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
                    .transition(.opacity.combined(with: .scale(scale: 0.7)))
            } else {
                Image(systemName: tab.url == nil ? "plus.square.dashed" : "globe")
                    .font(.system(size: size * 0.86, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.55))
            }
        }
        .frame(width: size, height: size)
        .animation(Motion.quick, value: tab.favicon != nil)
        .animation(.easeOut(duration: 0.25), value: tab.isLoading)
    }
}

/// A ring animated by Core Animation, so loading tabs don't redraw SwiftUI at display refresh.
struct LoadingSpinner: View {
    @Environment(\.accent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var size: CGFloat = 16
    /// For standing in for a progress ring: a line of this width, right at the edge of `size`.
    var lineWidth: CGFloat?

    private struct Representable: NSViewRepresentable {
        let tint: NSColor
        let reduceMotion: Bool
        let size: CGFloat
        let lineWidth: CGFloat?

        final class SpinnerView: NSView {
            private let ring = CAShapeLayer()
            private let gradient = CAGradientLayer()
            var tint: NSColor = .controlAccentColor { didSet { updateColors() } }
            // Only a real change: starting the spin again on every update would make it stutter.
            var reduceMotion = false { didSet { if reduceMotion != oldValue { updateAnimation() } } }
            var ringSize: CGFloat = 16 { didSet { needsLayout = true } }
            var lineWidth: CGFloat? { didSet { needsLayout = true } }

            override init(frame frameRect: NSRect) {
                super.init(frame: frameRect)
                wantsLayer = true
                gradient.type = .conic
                gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
                gradient.endPoint = CGPoint(x: 0.5, y: 0)
                gradient.mask = ring
                ring.fillColor = nil
                ring.lineCap = .round
                ring.strokeStart = 0
                ring.strokeEnd = 0.8
                layer?.addSublayer(gradient)
                updateColors()
                updateAnimation()
            }

            required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

            override func layout() {
                super.layout()
                let inset = lineWidth == nil ? ringSize * 0.12 : 0
                let line = lineWidth ?? max(1.6, ringSize * 0.13)
                let rect = bounds.insetBy(dx: inset + line / 2, dy: inset + line / 2)
                gradient.frame = bounds
                ring.frame = bounds
                ring.path = CGPath(ellipseIn: rect, transform: nil)
                ring.lineWidth = line
            }

            private func updateColors() {
                let color = tint.usingColorSpace(.deviceRGB) ?? tint
                gradient.colors = [
                    color.withAlphaComponent(0).cgColor,
                    color.withAlphaComponent(0.45).cgColor,
                    color.cgColor,
                ]
                ring.strokeColor = NSColor.white.cgColor
            }

            private func updateAnimation() {
                ring.removeAnimation(forKey: "spin")
                gradient.removeAnimation(forKey: "spin")
                guard !reduceMotion else { return }
                let spin = CABasicAnimation(keyPath: "transform.rotation.z")
                spin.fromValue = 0
                spin.toValue = CGFloat.pi * 2
                spin.duration = 0.8
                spin.repeatCount = .infinity
                spin.isRemovedOnCompletion = false
                gradient.add(spin, forKey: "spin")
            }
        }

        func makeNSView(context: Context) -> SpinnerView {
            let view = SpinnerView(frame: NSRect(x: 0, y: 0, width: size, height: size))
            view.tint = tint
            view.reduceMotion = reduceMotion
            view.ringSize = size
            view.lineWidth = lineWidth
            return view
        }

        func updateNSView(_ view: SpinnerView, context: Context) {
            view.tint = tint
            view.reduceMotion = reduceMotion
            view.ringSize = size
            view.lineWidth = lineWidth
        }
    }

    var body: some View {
        Representable(tint: NSColor(accent), reduceMotion: reduceMotion, size: size, lineWidth: lineWidth)
            .frame(width: size, height: size)
            .allowsHitTesting(false)
    }
}

// MARK: - Space pager

struct SpacePager: View {
    @Environment(BrowserState.self) private var state
    /// The spaces a switch slides across, kept built until it has landed.
    @State private var travelled: ClosedRange<Int>?
    @State private var settle: DispatchWorkItem?

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let current = state.currentSpaceIndex
            // Only the pages on screen or next to it are built: the rest are empty placeholders
            // of the same width, so a switch doesn't lay out every space's tabs every frame.
            let built = (travelled ?? current...current).widened(by: 1)
            HStack(alignment: .top, spacing: 0) {
                ForEach(Array(state.spaces.enumerated()), id: \.element.id) { index, space in
                    Group {
                        if built.contains(index) {
                            SpacePage(space: space)
                        } else {
                            Color.clear
                        }
                    }
                    .frame(width: width)
                    // Neighbouring pages sit off to the side, over the web page. Clipping
                    // only hides them — they must also be barred from taking mouse events.
                    .allowsHitTesting(space === state.currentSpace)
                    .environment(\.contextMenusEnabled, space === state.currentSpace)
                }
            }
            .offset(x: -CGFloat(state.pagerPosition) * width)
            .frame(width: width, alignment: .leading)
        }
        .clipped()
        .contentShape(Rectangle())
        .padding(.top, 6)
        .onChange(of: state.currentSpaceIndex) { old, new in
            let span = min(old, new)...max(old, new)
            travelled = travelled.map { min($0.lowerBound, span.lowerBound)...max($0.upperBound, span.upperBound) } ?? span
            settle?.cancel()
            let work = DispatchWorkItem { travelled = nil }
            settle = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
        }
    }
}

private extension ClosedRange where Bound == Int {
    /// Widened by `margin` on both sides; callers only test membership.
    func widened(by margin: Int) -> ClosedRange<Int> { (lowerBound - margin)...(upperBound + margin) }
}

struct SpacePage: View {
    @Environment(BrowserState.self) private var state
    @Environment(AppSettings.self) private var settings
    let space: Space

    var body: some View {
        let unified = settings.tabs.unifiedTabArea
        // The selected row is worked out here, once, and handed to the rows. A row is selected
        // only while its space is the one showing.
        let selectedID = !state.spaces.isEmpty && state.currentSpace === space ? space.selectedTabID : nil
        // The other panes of a split showing with the selected tab.
        let partnerIDs = Set(space.split?.contains(selectedID) == true ? (space.split?.others(excluding: selectedID) ?? []) : [])
        VStack(spacing: 0) {
            SpaceHeader(space: space)

            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 2) {
                    if !unified {
                        let pinnedPair = SplitTabRow.Pair(in: space.pinned, split: space.split)
                        ForEach(space.pinnedItems) { item in
                            switch item {
                            case .tab(let tab):
                                if let pair = pinnedPair, tab === pair.first {
                                    SplitTabRow(pair: pair, section: .pinned, space: space, selectedID: selectedID)
                                } else if pinnedPair?.containsSecondary(tab) != true {
                                    SidebarTabRow(tab: tab, section: .pinned, selected: tab.id == selectedID, space: space, split: split(tab))
                                }
                            case .folder(let folder):
                                FolderSection(folder: folder, section: .pinned, space: space, selectedID: selectedID, partnerIDs: partnerIDs)
                                    .transition(.scale(scale: 0.92, anchor: .leading).combined(with: .opacity))
                            }
                        }
                        if !space.pinnedItems.isEmpty || state.draggingTab != nil {
                            PinDropZone(space: space, empty: space.pinnedItems.isEmpty)
                        }

                        TabsDivider(space: space)
                    }

                    NewTabRow()

                    let looseVisibleTabs = space.looseTabs.filter { !$0.isHidden }
                    let tabsPair = SplitTabRow.Pair(in: looseVisibleTabs, split: space.split)
                    ForEach(space.tabItems) { item in
                        switch item {
                        case .tab(let tab):
                            if !tab.isHidden {
                                // A split's tabs share one row, where the first of them is.
                                if let pair = tabsPair, tab === pair.first {
                                    SplitTabRow(pair: pair, section: .tabs, space: space, selectedID: selectedID)
                                } else if tabsPair?.containsSecondary(tab) != true {
                                    SidebarTabRow(tab: tab, section: .tabs, selected: tab.id == selectedID, space: space, split: split(tab))
                                }
                            }
                        case .folder(let folder):
                            FolderSection(folder: folder, section: .tabs, space: space, selectedID: selectedID, partnerIDs: partnerIDs)
                                .transition(.scale(scale: 0.92, anchor: .leading).combined(with: .opacity))
                        }
                    }

                    // Drop target for "move to the end of the list".
                    Color.clear
                        .frame(height: 60)
                        .contentShape(Rectangle())
                        .onDrop(of: tabDropTypes, delegate: TabDropDelegate(target: nil, section: .tabs, space: space, state: state))
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
        }
    }

    /// How a row shows its place in the space's split.
    private func split(_ tab: Tab) -> TabRow.SplitRole {
        guard let split = space.split, split.contains(tab.id) else { return .none }
        let selectedID = !state.spaces.isEmpty && state.currentSpace === space ? space.selectedTabID : nil
        return split.contains(selectedID) && selectedID != tab.id ? .showing : .paired
    }
}

/// A tab row in a space's list that can be dragged and dropped onto.
struct SidebarTabRow: View {
    @Environment(BrowserState.self) private var state
    let tab: Tab
    let section: TabSection
    let selected: Bool
    let space: Space
    var folder: Folder?
    var split: TabRow.SplitRole = .none

    var body: some View {
        TabRow(
            tab: tab, section: section, selected: selected,
            multiSelected: state.multiSelectedTabIDs.contains(tab.id), split: split
        )
            // A file being dragged in: where it would open, not open yet.
            .opacity(tab.isDropPreview ? 0.6 : 1)
            .onDrag {
                state.beginSidebarDrag(tab: tab)
                return NSItemProvider(object: tab.id.uuidString as NSString)
            }
            .modifier(TabDropTarget(tab: tab, section: section, space: space, folder: folder, axis: .vertical))
            .transition(
                .asymmetric(
                    insertion: .scale(scale: 0.92, anchor: .leading).combined(with: .opacity),
                    removal: .scale(scale: 0.9, anchor: .leading).combined(with: .opacity)
                )
            )
    }
}

/// A split's 2–4 tabs on one row, in the left-to-right order they sit on screen. Each segment
/// selects, closes, drags and right-clicks as its own tab; dragging one out leaves the split.
struct SplitTabRow: View {
    /// The tabs of a space's split when all of them are in the same list: `first` is the earliest
    /// in list order (where the row stands), `tabs` are in left-to-right screen order.
    struct Pair {
        let first: Tab
        let second: Tab
        let tabs: [Tab]
        private let secondaryIDs: Set<UUID>

        init?(in list: [Tab], split: SplitPair?) {
            guard let split, split.tabs.count >= 2 else { return nil }
            var found: [(index: Int, tab: Tab)] = []
            for id in split.tabs {
                guard let idx = list.firstIndex(where: { $0.id == id }) else { return nil }
                found.append((idx, list[idx]))
            }
            tabs = found.map(\.tab)
            let sorted = found.sorted { $0.index < $1.index }
            first = sorted[0].tab
            second = sorted[1].tab
            secondaryIDs = Set(sorted.dropFirst().map(\.tab.id))
        }

        func containsSecondary(_ tab: Tab) -> Bool { secondaryIDs.contains(tab.id) }
    }

    @Environment(BrowserState.self) private var state
    let pair: Pair
    let section: TabSection
    let space: Space
    var folder: Folder?
    /// The space's selected tab while it is the space showing.
    let selectedID: UUID?

    var body: some View {
        let showing = pair.tabs.contains { $0.id == selectedID }
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(spacing: 0) {
            ForEach(Array(pair.tabs.enumerated()), id: \.element.id) { index, tab in
                if index > 0 {
                    Rectangle()
                        .fill(.primary.opacity(0.14))
                        .frame(width: 1, height: 16)
                }
                SplitTabHalf(tab: tab, section: section, focused: selectedID == tab.id)
            }
        }
        .frame(height: AppSettings.shared.tabs.compactRows ? 30 : 36)
        .background(shape.fill(.primary.opacity(showing ? 0.08 : 0.04)))
        .overlay(shape.strokeBorder(.primary.opacity(0.06), lineWidth: 0.5).allowsHitTesting(false))
        .modifier(TabDropTarget(tab: pair.first, section: section, space: space, folder: folder, axis: .vertical, pairedWith: pair.second))
        .animation(Motion.quick, value: showing)
        .transition(
            .asymmetric(
                insertion: .scale(scale: 0.92, anchor: .leading).combined(with: .opacity),
                removal: .scale(scale: 0.9, anchor: .leading).combined(with: .opacity)
            )
        )
    }
}

/// One side of a `SplitTabRow`.
private struct SplitTabHalf: View {
    @Environment(BrowserState.self) private var state
    let tab: Tab
    let section: TabSection
    /// The side with the keyboard.
    let focused: Bool
    @State private var hovering = false

    var body: some View {
        let renaming = state.renamingTabID == tab.id
        HStack(spacing: 7) {
            TabIcon(tab: tab)
                .opacity(tab.isAwake || focused ? 1 : 0.7)
            if renaming {
                InlineRenameField(
                    initial: tab.displayTitle, placeholder: tab.pageTitle,
                    commit: { state.rename(tab, to: $0) },
                    cancel: { state.renamingTabID = nil }
                )
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(tab.displayTitle)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary.opacity(focused ? 0.96 : (tab.isAwake ? 0.82 : 0.6)))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .truncationMode(.tail)
            }
            if tab.cameraInUse || tab.microphoneInUse {
                CaptureIndicator(tab: tab, size: 18)
            }
            if tab.isMuted || tab.isPlayingAudio, !hovering {
                Image(systemName: tab.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.6))
                    .transition(.opacity)
            }
            if hovering, !renaming {
                Button {
                    state.close(tab)
                } label: {
                    Image(systemName: section == .tabs ? "xmark" : "minus")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.primary.opacity(0.7))
                        .frame(width: 18, height: 18)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(.primary.opacity(0.1)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(SquishButtonStyle())
                .help(section == .tabs ? "Close Tab" : "Unload Tab")
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            let fill = shape.fill(.primary.opacity(focused ? 0.14 : (hovering ? 0.07 : 0)))
            if focused { fill.shadow(color: .black.opacity(0.12), radius: 3, y: 1).padding(2) } else { fill.padding(2) }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard !renaming else { return }
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                state.renamingTabID = tab.id
            } else {
                state.select(tab)
            }
        }
        .onHover { over in
            hovering = over
            if over { tab.preloadSessionStateIfNeeded() }
        }
        .onMiddleClick { state.close(tab) }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.quick, value: focused)
        .help(tab.displayTitle)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(tab.accessibilityDescription))
        .accessibilityAddTraits(focused ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { state.select(tab) }
        .tuffContextMenu { SidebarMenus.tab(tab, section: section, state: state) }
        .onDrag {
            state.beginSidebarDrag(tab: tab)
            return NSItemProvider(object: tab.id.uuidString as NSString)
        }
    }
}

// MARK: - Folders

/// A folder of tabs (and nested subfolders): its header row, then its items, indented. A
/// collapsed folder still shows the tab that is open (including inside nested subfolders), as
/// Arc does, so the page on screen never vanishes from the list.
struct FolderSection: View {
    @Environment(BrowserState.self) private var state
    let folder: Folder
    var section: TabSection = .pinned
    let space: Space
    let selectedID: UUID?
    /// Other panes of a split showing with the selected tab.
    var partnerIDs: Set<UUID> = []
    var depth: Int = 0
    /// True when an enclosing ancestor folder is collapsed: only the active path is shown.
    var activeOnly: Bool = false

    static func indent(for depth: Int) -> CGFloat {
        guard depth > 0 else { return 0 }
        return 16 + CGFloat(min(depth - 1, 4)) * 14
    }

    var body: some View {
        let activeIDs = selectedID.map { partnerIDs.union([$0]) } ?? partnerIDs
        let showAll = folder.isOpen && !activeOnly
        let visibleDirectTabs = showAll
            ? folder.tabs.filter { !$0.isHidden }
            : folder.tabs.filter { activeIDs.contains($0.id) }
        let pair = SplitTabRow.Pair(in: visibleDirectTabs, split: space.split)
        VStack(spacing: 2) {
            FolderRow(folder: folder, space: space)
                .padding(.leading, Self.indent(for: depth))
            ForEach(folder.items) { item in
                switch item {
                case .tab(let tab):
                    let isVisible = showAll ? !tab.isHidden : activeIDs.contains(tab.id)
                    if isVisible {
                        if let pair, tab === pair.first {
                            SplitTabRow(pair: pair, section: section, space: space, folder: folder, selectedID: selectedID)
                                .padding(.leading, Self.indent(for: depth + 1))
                        } else if pair?.containsSecondary(tab) != true {
                            SidebarTabRow(
                                tab: tab, section: section, selected: tab.id == selectedID, space: space, folder: folder,
                                split: space.split?.contains(tab.id) == true ? (partnerIDs.contains(tab.id) ? .showing : .paired) : .none
                            )
                            .padding(.leading, Self.indent(for: depth + 1))
                        }
                    }
                case .folder(let sub):
                    if showAll || sub.containsAnyTab(in: activeIDs) {
                        FolderSection(
                            folder: sub, section: section, space: space, selectedID: selectedID,
                            partnerIDs: partnerIDs, depth: depth + 1, activeOnly: !showAll
                        )
                        .transition(.scale(scale: 0.92, anchor: .leading).combined(with: .opacity))
                    }
                }
            }
            if showAll, folder.isEmpty {
                Text(state.draggingTab == nil && state.draggingFolder == nil ? "Empty folder" : "Drop here to add")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.35))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, Self.indent(for: depth + 1) + 26)
                    .frame(height: 26)
                    .contentShape(Rectangle())
                    .onDrop(of: tabDropTypes, delegate: FolderDropDelegate(folder: folder, space: space, state: state, nestOnly: true))
                    .transition(.opacity)
            }
        }
    }
}

/// A text box that edits a name in place in the sidebar. Return or clicking away keeps what
/// was typed; Esc cancels.
struct InlineRenameField: View {
    let initial: String
    var placeholder = "Name"
    var size: CGFloat = 13.5
    var weight: Font.Weight = .medium
    let commit: (String) -> Void
    let cancel: () -> Void
    @State private var draft = ""
    @State private var finished = false
    @FocusState private var focused: Bool

    var body: some View {
        TextField(placeholder, text: $draft)
            .textFieldStyle(.plain)
            .font(.system(size: size, weight: weight))
            .focused($focused)
            .onSubmit { finish { commit(draft) } }
            .onExitCommand { finish(cancel) }
            .onAppear {
                draft = initial
                DispatchQueue.main.async { focused = true }
            }
            .onChange(of: focused) { _, isFocused in
                if !isFocused { finish { commit(draft) } }
            }
    }

    private func finish(_ action: () -> Void) {
        guard !finished else { return }
        finished = true
        action()
    }
}

struct FolderRow: View {
    @Environment(BrowserState.self) private var state
    @Environment(\.accent) private var accent
    let folder: Folder
    let space: Space
    @State private var hovering = false
    @State private var size: CGSize = .zero
    /// Timestamp of a single click that toggled the folder, so a second click of a double-click
    /// restores its open/closed state while starting the rename.
    @State private var firstClickTime: TimeInterval = 0

    var body: some View {
        let renaming = state.renamingFolderID == folder.id
        let editing = state.editingFolderIconID == folder.id
        let editingIcon = Binding<Bool>(
            get: { state.editingFolderIconID == folder.id },
            set: { state.editingFolderIconID = $0 ? folder.id : nil }
        )
        let dropTargeted = state.folderDropTargetID == folder.id
        let totalTabs = folder.allTabs.count
        HStack(spacing: 10) {
            FolderIcon(isOpen: folder.isOpen, size: 16, tint: folder.tintColor, icon: folder.icon)
            if renaming {
                InlineRenameField(
                    initial: folder.name, placeholder: "Folder name", weight: .semibold,
                    commit: { state.rename(folder, to: $0) },
                    cancel: { state.renamingFolderID = nil }
                )
            } else {
                Text(folder.name)
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
            if !folder.isOpen, totalTabs > 0, !renaming {
                Text("\(totalTabs)")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary.opacity(0.4))
                    .transition(.opacity)
            }
        }
        .foregroundStyle(.primary.opacity(0.82))
        .padding(.leading, 10)
        .padding(.trailing, 10)
        .frame(height: AppSettings.shared.tabs.compactRows ? 30 : 36)
        .background {
            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            if dropTargeted {
                shape.fill(accent.opacity(0.14))
                    .overlay(shape.strokeBorder(accent.opacity(0.85), lineWidth: 1.5))
            } else {
                shape.fill(.primary.opacity((hovering || editing) && !renaming ? 0.07 : 0))
            }
        }
        .contentShape(Rectangle())
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        .onTapGesture {
            guard !renaming else { return }
            let now = NSApp.currentEvent?.timestamp ?? ProcessInfo.processInfo.systemUptime
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                if now - firstClickTime <= NSEvent.doubleClickInterval {
                    firstClickTime = 0
                    state.toggle(folder)
                }
                state.renamingFolderID = folder.id
            } else {
                firstClickTime = now
                state.toggle(folder)
            }
        }
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.quick, value: dropTargeted)
        .animation(Motion.snappy, value: folder.isOpen)
        .help(folder.isOpen ? "Collapse Folder" : "Expand Folder")
        .popover(isPresented: editingIcon, arrowEdge: .trailing) {
            FolderIconPicker(folder: folder)
        }
        .onDrag {
            state.beginSidebarDrag(folder: folder)
            return NSItemProvider(object: folder.id.uuidString as NSString)
        }
        .onDrop(of: tabDropTypes, delegate: FolderDropDelegate(folder: folder, space: space, state: state, axis: .vertical, size: size))
        .tuffContextMenu { SidebarMenus.folder(folder, in: space, state: state) }
    }
}

/// Dragging over a folder's header (or empty-folder drop zone):
/// - Another folder dragged over the middle highlights this folder and nests inside on drop
///   (spring-opening if collapsed); dragged over the top/bottom edge reorders before/after it.
/// - One of this folder's own direct tabs dragged onto its header pulls it out just above the folder.
/// - A tab from elsewhere highlights the folder as a drop target and only adds it on drop;
///   hovering over a collapsed folder for a moment spring-opens it, and it closes again once the
///   drag moves away or ends.
struct FolderDropDelegate: DropDelegate {
    let folder: Folder
    let space: Space
    let state: BrowserState
    /// False for the horizontal strip's folder tile, which doesn't expand inline.
    var springOpen = true
    /// Axis and size of the folder header for edge-reorder vs middle-nest zones when dragging a folder.
    var axis: Axis? = nil
    var size: CGSize = .zero
    /// True for the "Empty folder" drop zone, which always nests into `folder`.
    var nestOnly = false

    private enum FolderZone { case before, after, nest }

    func validateDrop(info: DropInfo) -> Bool {
        if let dragged = state.draggingFolder {
            return !dragged.contains(folder: folder)
        }
        return state.draggingTab != nil || state.joinFileDrag(info) || state.isFileDrag(info)
    }

    private var folderSection: TabSection { space.isTabFolder(folder) ? .tabs : .pinned }

    private func folderZone(_ info: DropInfo, dragged: Folder) -> FolderZone {
        guard !nestOnly, let axis else { return .nest }
        let length = axis == .vertical ? size.height : size.width
        guard length > 0 else { return .nest }
        let fraction = (axis == .vertical ? info.location.y : info.location.x) / length
        // Dragging a direct child folder up onto its own parent's top edge pulls it out above the parent.
        if space.parentFolder(of: dragged) === folder {
            return fraction < 0.35 ? .before : .nest
        }
        if fraction < 0.25 { return .before }
        if fraction > 0.75, !folder.isOpen || axis == .horizontal { return .after }
        return .nest
    }

    private func updateFolderDrag(_ dragged: Folder, _ info: DropInfo) {
        guard !dragged.contains(folder: folder) else { return }
        let zone = folderZone(info, dragged: dragged)
        if zone == .nest {
            if space.parentFolder(of: dragged) !== folder {
                state.hoverFolderForDrop(folder, springDelay: springOpen ? 0.55 : nil)
            } else {
                state.leaveFolderForDrop(folder)
            }
            return
        }
        state.leaveFolderForDrop(folder)
        guard let loc = space.location(of: folder) else { return }
        let siblings: [UUID] = if let parent = loc.parent {
            parent.items.map(\.id)
        } else if loc.section == .pinned {
            space.pinnedItems.map(\.id)
        } else {
            space.tabItems.map(\.id)
        }
        var others = siblings.filter { $0 != dragged.id }
        guard let anchor = others.firstIndex(of: folder.id) else { return }
        let targetIndex = zone == .before ? anchor : anchor + 1
        others.insert(dragged.id, at: targetIndex)
        guard space.parentFolder(of: dragged) !== loc.parent || others != siblings else { return }
        state.move(dragged, into: loc.parent, in: space, section: loc.section, at: targetIndex)
    }

    func dropEntered(info: DropInfo) {
        state.noteDropActivity()
        if let dragged = state.draggingFolder {
            updateFolderDrag(dragged, info)
            return
        }
        guard let dragged = state.draggingTab else { return }
        if !nestOnly, folder.containsDirect(tab: dragged) {
            if let loc = space.location(of: folder) {
                state.move(dragged, to: loc.section, in: space, folder: loc.parent, at: loc.index)
            }
        } else {
            state.hoverFolderForDrop(folder, springDelay: springOpen ? 0.55 : nil)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        state.noteDropActivity()
        if let dragged = state.draggingFolder {
            updateFolderDrag(dragged, info)
            return DropProposal(operation: .move)
        }
        // Files dragged off the lists and back while still over this folder.
        if state.draggingTab == nil, state.joinFileDrag(info, whenReady: { dropEntered(info: info) }) {
            dropEntered(info: info)
        }
        return DropProposal(operation: state.draggingTab?.isDropPreview == true || state.isFileDrag(info) ? .copy : .move)
    }

    func dropExited(info: DropInfo) {
        state.leaveFolderForDrop(folder)
    }

    func performDrop(info: DropInfo) -> Bool {
        if let dragged = state.draggingFolder {
            if !dragged.contains(folder: folder),
               (nestOnly || state.folderDropTargetID == folder.id),
               space.parentFolder(of: dragged) !== folder {
                state.move(dragged, into: folder, in: space)
            }
            return endSidebarDrag(state)
        }
        if state.draggingTab == nil, state.isFileDrag(info),
           !state.joinFileDrag(info, dropping: true, whenReady: { _ = performDrop(info: info) }) {
            // The files are still being read; the drop runs again once they're in.
            return true
        }
        if state.incomingTab != nil {
            defer { endSidebarDrag(state) }
            return state.receiveTabDrop(to: folderSection, in: space, folder: folder)
        }
        if let dragged = state.draggingTab, !folder.containsDirect(tab: dragged) {
            let moving = state.draggedTabs(including: dragged)
            for item in moving {
                if state.spaces.contains(where: { $0.split?.contains(item.id) == true }) { state.leaveSplit(item) }
            }
            state.moveTabs(moving, to: folderSection, in: space, folder: folder)
            state.multiSelectedTabIDs.removeAll()
        }
        state.commitFileDrop()
        return endSidebarDrag(state)
    }
}

/// Clears what is being dragged once it is dropped or cancelled, and collapses any folders that
/// were spring-opened during the drag.
@discardableResult
func endSidebarDrag(_ state: BrowserState) -> Bool {
    if let tab = state.draggingTab, !tab.isDropPreview {
        for other in BrowserState.all where other !== state && other.draggingTab === tab {
            other.draggingTab = nil
            endSidebarDrag(other)
        }
    }
    state.cancelSpringOpen()
    state.stopDragCleanupWatch()
    state.closeSpringOpenedFolders()
    // Files still being previewed weren't dropped on a list (a drop there opens them first).
    state.discardFileDrop()
    withAnimation(Motion.quick) {
        state.draggingTab = nil
        state.draggingFolder = nil
        state.draggingBookmarkID = nil
        state.splitDropTargetID = nil
        state.folderDropTargetID = nil
    }
    MainActor.assumeIsolated { WindowMoveLock.shared.recheck() }
    return true
}

struct PinDropZone: View {
    @Environment(BrowserState.self) private var state
    let space: Space
    let empty: Bool

    var body: some View {
        Group {
            if empty {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(.primary.opacity(0.22), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    .frame(height: 34)
                    .overlay(
                        Text("Drop here to pin")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    )
                    .padding(.horizontal, 2)
            } else {
                Color.clear.frame(height: 6)
            }
        }
        .contentShape(Rectangle())
        .onDrop(of: tabDropTypes, delegate: TabDropDelegate(target: nil, section: .pinned, space: space, state: state))
    }
}

struct SpaceHeader: View {
    @Environment(BrowserState.self) private var state
    let space: Space
    @State private var hovering = false

    var body: some View {
        let editing = Binding<Bool>(
            get: { state.editingSpaceID == space.id },
            set: { state.editingSpaceID = $0 ? space.id : nil }
        )
        HStack(spacing: 9) {
            Image(systemName: space.icon)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 16)
            Text(space.name)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
            if state.profiles.count > 1 {
                let profile = state.profile(for: space)
                HStack(spacing: 3) {
                    Image(systemName: profile.icon).font(.system(size: 8.5, weight: .bold))
                    Text(profile.name).font(.system(size: 10.5, weight: .semibold)).lineLimit(1)
                }
                .padding(.horizontal, 6)
                .frame(height: 17)
                .background(Capsule().fill(.primary.opacity(0.08)))
                .help("Profile: \(profile.name)")
            }
            Spacer(minLength: 0)
            if hovering {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .bold))
                    .transition(.opacity)
            }
        }
        .foregroundStyle(.primary.opacity(0.55))
        .padding(.horizontal, 18)
        .frame(height: 32)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { state.editingSpaceID = space.id }
        .animation(Motion.quick, value: hovering)
        .popover(isPresented: editing, arrowEdge: .trailing) {
            SpaceEditor(space: space)
        }
        .tuffContextMenu { SidebarMenus.spaceHeader(space, state: state) }
    }
}

struct SpaceEditor: View {
    @Environment(BrowserState.self) private var state
    @Bindable var space: Space

    private let iconColumns = Array(repeating: GridItem(.fixed(30), spacing: 8), count: 6)

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            TextField("Space name", text: $space.name)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 14, weight: .medium))

            VStack(alignment: .leading, spacing: 6) {
                Text("Profile").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                SpaceProfilePicker(space: space)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Icon").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                LazyVGrid(columns: iconColumns, spacing: 6) {
                    ForEach(Space.icons, id: \.self) { icon in
                        Button {
                            withAnimation(Motion.snappy) { space.icon = icon }
                        } label: {
                            Image(systemName: icon)
                                .font(.system(size: 13, weight: .medium))
                                .frame(width: 30, height: 30)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(.primary.opacity(space.icon == icon ? 0.16 : 0.05))
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(SquishButtonStyle())
                    }
                }
            }

            SpaceColorPicker(hex: space.colorHex) { space.colorHex = $0 }

            HStack {
                Button("Delete Space…", role: .destructive) {
                    // Close the editor popover first, or it would sit on top of the card.
                    state.editingSpaceID = nil
                    state.confirmDelete(space)
                }
                .disabled(state.spaces.count < 2)
                Spacer()
                Button("Done") { state.editingSpaceID = nil }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 260)
        .onChange(of: space.name) { _, _ in state.scheduleSave() }
        .onChange(of: space.icon) { _, _ in state.scheduleSave() }
        .onChange(of: space.colorHex) { _, _ in state.scheduleSave() }
    }
}

// MARK: - Rows

/// The line between pinned tabs and the tab list. Hovering it shows "Clear", which closes the
/// tab list except the selected tab.
struct TabsDivider: View {
    @Environment(BrowserState.self) private var state
    let space: Space
    @State private var hovering = false
    @State private var hoveringButton = false

    var body: some View {
        let clearable = space.tabs.contains { $0.id != space.selectedTabID }
        HStack(spacing: 8) {
            Rectangle()
                .fill(.primary.opacity(0.1))
                .frame(height: 1)
            if hovering, clearable {
                Button {
                    state.clearTabs(in: space)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Clear")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(.primary.opacity(hoveringButton ? 0.85 : 0.45))
                    .contentShape(Rectangle())
                }
                .buttonStyle(SquishButtonStyle(scale: 0.94))
                .onHover { hoveringButton = $0 }
                .help("Close all tabs below except the current one")
                .transition(.opacity.combined(with: .move(edge: .trailing)))
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, hovering && clearable ? 4 : 12)
        .frame(height: 15)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.quick, value: hoveringButton)
    }
}

struct NewTabRow: View {
    @Environment(BrowserState.self) private var state
    @State private var hovering = false

    var body: some View {
        Button {
            state.openNewTab()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 16, height: 16)
                Text("New Tab")
                    .font(.system(size: 13.5, weight: .medium))
                Spacer(minLength: 0)
            }
            .foregroundStyle(.primary.opacity(hovering ? 0.8 : 0.5))
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.primary.opacity(hovering ? 0.07 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(SquishButtonStyle(scale: 0.98))
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
    }
}

struct TabRow: View {
    /// The "back to pinned page" section: as wide as the row's padding, icon and gap, so the icon
    /// stays where it was.
    static let homeSectionWidth: CGFloat = 36

    /// A row's part in its space's split view.
    enum SplitRole {
        case none
        /// One side of the space's split.
        case paired
        /// The other side of the split on screen now, beside the selected tab.
        case showing
    }

    @Environment(BrowserState.self) private var state
    @Environment(\.accent) private var accent
    let tab: Tab
    let section: TabSection
    let selected: Bool
    var multiSelected: Bool = false
    var split: SplitRole = .none
    @State private var hovering = false
    /// The mouse is over the "back to pinned page" icon.
    @State private var hoveringHome = false

    var body: some View {
        let renaming = state.renamingTabID == tab.id
        let away = section != .tabs && tab.isAwayFromHome
        HStack(spacing: 10) {
            if away {
                // Browsed away from the pinned page: the icon takes it back, as in Arc. It sits
                // in its own section of the row, cut off by a line, running to the row's edges.
                Button {
                    state.returnHome(tab)
                } label: {
                    TabIcon(tab: tab)
                        .frame(width: Self.homeSectionWidth)
                        .frame(maxHeight: .infinity)
                        .background(
                            UnevenRoundedRectangle(topLeadingRadius: 10, bottomLeadingRadius: 10, style: .continuous)
                                .fill(.primary.opacity(hoveringHome ? 0.1 : 0))
                        )
                        .overlay(alignment: .trailing) {
                            // A plain "/" between icon and title; hovered, it becomes the line
                            // that cuts the section off.
                            ZStack {
                                Text("/")
                                    .font(.system(size: 14, weight: .regular))
                                    .foregroundStyle(.primary.opacity(0.3))
                                    .fixedSize()
                                    .opacity(hoveringHome ? 0 : 1)
                                    .offset(x: 1)
                                Rectangle()
                                    .fill(.primary.opacity(0.2))
                                    .frame(width: 1)
                                    .frame(maxHeight: .infinity)
                                    .opacity(hoveringHome ? 1 : 0)
                            }
                            .frame(width: 1)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(HomeSectionButtonStyle())
                .onHover { hoveringHome = $0 }
                .help("Back to Pinned Page")
                // Cancel the row's leading padding so the section reaches its edge.
                .padding(.leading, -10)
                .transition(.opacity)
            } else {
                TabIcon(tab: tab)
                    .opacity(tab.isAwake || selected ? 1 : 0.7)
            }

            if renaming {
                InlineRenameField(
                    initial: tab.displayTitle, placeholder: tab.pageTitle,
                    commit: { state.rename(tab, to: $0) },
                    cancel: { state.renamingTabID = nil }
                )
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text(tab.displayTitle)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.primary.opacity(selected ? 0.96 : (tab.isAwake ? 0.82 : 0.6)))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if away, hoveringHome {
                        Text("Back to pinned URL")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.5))
                            .lineLimit(1)
                            .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .truncationMode(.tail)
            }

            if split != .none, !hovering {
                Image(systemName: "rectangle.split.2x1")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.primary.opacity(selected || split == .showing ? 0.65 : 0.4))
                    .frame(width: 20, height: 20)
                    .help("In Split View")
                    .transition(.scale.combined(with: .opacity))
            }

            if tab.isInPictureInPicture {
                Button {
                    tab.togglePictureInPicture()
                } label: {
                    Image(systemName: "pip.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.65))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SquishButtonStyle())
                .help("Exit Picture in Picture")
                .transition(.scale.combined(with: .opacity))
            }

            if tab.cameraInUse || tab.microphoneInUse {
                CaptureIndicator(tab: tab)
            }

            if tab.isPlayingAudio || tab.isMuted {
                Button {
                    tab.setMuted(!tab.isMuted)
                } label: {
                    Image(systemName: tab.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.65))
                        .symbolEffect(.variableColor.iterative, isActive: tab.isPlayingAudio && !tab.isMuted)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SquishButtonStyle())
                .help(tab.isMuted ? "Unmute" : "Mute")
                .transition(.scale.combined(with: .opacity))
            }

            if hovering || (AppSettings.shared.tabs.alwaysShowCloseButton && section == .tabs) {
                Button {
                    state.close(tab)
                } label: {
                    Image(systemName: section == .tabs ? "xmark" : "minus")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.primary.opacity(0.7))
                        .frame(width: 20, height: 20)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.primary.opacity(0.1)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(SquishButtonStyle())
                .help(section == .tabs ? "Close Tab" : "Unload Tab")
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .frame(height: AppSettings.shared.tabs.compactRows ? 30 : 36)
        .background {
            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            let fill = shape.fill(.primary.opacity(selected ? 0.15 : (multiSelected ? 0.12 : (split == .showing ? 0.09 : (hovering ? 0.07 : 0)))))
            if selected {
                fill.shadow(color: .black.opacity(0.12), radius: 3, y: 1)
            } else if multiSelected {
                fill.overlay(shape.strokeBorder(accent.opacity(0.55), lineWidth: 1))
            } else {
                fill
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard !renaming else { return }
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            if !flags.intersection([.command, .shift]).isEmpty {
                state.handleTabClick(tab, modifiers: flags)
            } else if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                state.renamingTabID = tab.id
            } else {
                state.select(tab)
            }
        }
        .onHover { over in
            hovering = over
            if over { tab.preloadSessionStateIfNeeded() }
        }
        .onMiddleClick { state.close(tab) }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.quick, value: selected)
        .animation(Motion.quick, value: split)
        .animation(Motion.snappy, value: tab.isPlayingAudio)
        .animation(Motion.snappy, value: tab.cameraInUse || tab.microphoneInUse)
        .animation(Motion.snappy, value: tab.isInPictureInPicture)
        .animation(Motion.quick, value: hoveringHome)
        .animation(Motion.snappy, value: away)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(tab.accessibilityDescription))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { state.select(tab) }
        .tuffContextMenu { SidebarMenus.tab(tab, section: section, state: state) }
    }
}

/// Darkens the "back to pinned page" section while it's pressed. (A squish would pull it away
/// from the row's edges.)
private struct HomeSectionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay(
                UnevenRoundedRectangle(topLeadingRadius: 10, bottomLeadingRadius: 10, style: .continuous)
                    .fill(.primary.opacity(configuration.isPressed ? 0.08 : 0))
                    .padding(.trailing, 1)
            )
            .animation(Motion.quick, value: configuration.isPressed)
    }
}

struct TabDropDelegate: DropDelegate {
    let target: Tab?
    let section: TabSection
    let space: Space
    /// Set when the target row is inside a folder.
    var folder: Folder? = nil
    let state: BrowserState
    /// The direction the row's list runs in. With it (and `size`), the row is cut in three: a
    /// tab dropped on the middle shows beside the row's tab in a split, and the ends place it
    /// before or after. Without it, a tab takes the row's place as soon as it is dragged over.
    var axis: Axis? = nil
    /// The row's size, for those zones.
    var size: CGSize = .zero
    /// The other tab of a split row (`SplitTabRow`, whose `target` is its first tab): dragging
    /// either of its own tabs over it does nothing, and it isn't paired with.
    var pairedWith: Tab? = nil

    private enum Zone { case before, after, split }

    /// Folders can be dropped in the pinned section (or the general tab area in unified mode),
    /// either at top level or inside another folder that isn't the dragged folder or a descendant.
    private var takesFolders: Bool {
        section == .pinned || (section == .tabs && AppSettings.shared.tabs.unifiedTabArea)
    }

    private func acceptsFolder(_ dragged: Folder) -> Bool {
        takesFolders && (folder.map { !dragged.contains(folder: $0) } ?? true)
    }

    func validateDrop(info: DropInfo) -> Bool {
        if let dragged = state.draggingFolder { return acceptsFolder(dragged) }
        return state.draggingTab != nil || state.joinFileDrag(info) || state.isFileDrag(info)
    }

    private func placeFolder(_ dragged: Folder, _ info: DropInfo) {
        guard acceptsFolder(dragged) else { return }
        let ids = listIDs
        guard let target else {
            if space.parentFolder(of: dragged) !== folder || ids.last != dragged.id {
                state.move(dragged, into: folder, in: space, section: section, at: nil)
            }
            return
        }
        let after: Bool
        if let axis {
            let length = axis == .vertical ? size.height : size.width
            after = length > 0 && (axis == .vertical ? info.location.y : info.location.x) >= length / 2
        } else {
            after = false
        }
        var others = ids.filter { $0 != dragged.id }
        let second = pairedWith.flatMap { p in others.contains(p.id) ? p : nil }
        let anchor = after ? (second ?? target) : target
        guard let i = others.firstIndex(of: anchor.id) else { return }
        let index = after ? i + 1 : i
        others.insert(dragged.id, at: index)
        guard space.parentFolder(of: dragged) !== folder || others != ids else { return }
        state.move(dragged, into: folder, in: space, section: section, at: index)
    }

    func dropEntered(info: DropInfo) {
        state.noteDropActivity()
        state.closeSpringOpenedFolders(except: folder?.id)
        if let dragged = state.draggingFolder {
            placeFolder(dragged, info)
            return
        }
        guard let dragged = state.draggingTab, dragged !== target, dragged !== pairedWith else { return }
        if zone(info) != nil {
            update(dragged, info)
            return
        }
        let ids = listIDs
        let index = target.flatMap { t in ids.firstIndex(of: t.id) } ?? ids.count
        // Dropping onto the end zone of the list the tab is already last in: nothing to do.
        if target == nil, ids.last == dragged.id { return }
        move(dragged, at: index)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        state.noteDropActivity()
        if let dragged = state.draggingFolder {
            placeFolder(dragged, info)
            return DropProposal(operation: .move)
        }
        // Files dragged off the lists and back while still over this row.
        if state.draggingTab == nil, state.isFileDrag(info) {
            if state.joinFileDrag(info, whenReady: { dropEntered(info: info) }) { dropEntered(info: info) }
            return DropProposal(operation: .copy)
        }
        if state.draggingFolder == nil, let dragged = state.draggingTab, dragged !== target, dragged !== pairedWith,
           zone(info) != nil {
            update(dragged, info)
        }
        return DropProposal(operation: state.draggingTab?.isDropPreview == true ? .copy : .move)
    }

    func dropExited(info: DropInfo) {
        if let target, state.splitDropTargetID == target.id { state.splitDropTargetID = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        if state.draggingTab == nil, state.isFileDrag(info) {
            let ready = { dropEntered(info: info); _ = performDrop(info: info) }
            guard state.joinFileDrag(info, dropping: true, whenReady: ready) else {
                // The files are still being read; the drop runs again once they're in.
                return true
            }
            dropEntered(info: info)
        }
        if state.incomingTab != nil {
            defer { endSidebarDrag(state) }
            let after = zone(info) == .after
            let anchor = after ? (pairedWith ?? target) : target
            let index = anchor.flatMap { listIDs.firstIndex(of: $0.id) }.map { $0 + (after ? 1 : 0) } ?? listIDs.count
            return state.receiveTabDrop(to: section, in: space, folder: folder, at: index)
        }
        let dragged = state.draggingTab
        // Dropped files open first, so a split can show them.
        state.commitFileDrop()
        if let target, let dragged, state.splitDropTargetID == target.id, zone(info) == .split {
            state.pair(dragged, with: target)
        }
        return endSidebarDrag(state)
    }

    /// The tabs and folders of the list the row is in, in order.
    private var listIDs: [UUID] {
        switch section {
        case .favorites: state.favorites.map(\.id)
        case .pinned: folder?.items.map(\.id) ?? space.pinnedItems.map(\.id)
        case .tabs: folder?.items.map(\.id) ?? space.tabItems.map(\.id)
        }
    }

    private func zone(_ info: DropInfo) -> Zone? {
        guard target != nil, let axis else { return nil }
        let length = axis == .vertical ? size.height : size.width
        guard length > 0 else { return nil }
        let fraction = (axis == .vertical ? info.location.y : info.location.x) / length
        if fraction > 0.3, fraction < 0.7, pairedWith == nil, let dragged = state.draggingTab, let target,
           state.canPair(dragged, with: target) {
            return .split
        }
        return fraction < 0.5 ? .before : .after
    }

    /// Outlines the row for a split, or puts the dragged tab just before or after it.
    private func update(_ dragged: Tab, _ info: DropInfo) {
        // Another of the files being dragged in: they move as one.
        guard let target, !target.isDropPreview, let zone = zone(info) else { return }
        if zone == .split {
            if state.splitDropTargetID != target.id { state.splitDropTargetID = target.id }
            return
        }
        if state.splitDropTargetID == target.id { state.splitDropTargetID = nil }
        let ids = listIDs
        var others = ids.filter { $0 != dragged.id }
        // A split row stands for both its tabs: "after" goes past the second.
        let second = pairedWith.flatMap { p in others.contains(p.id) ? p : nil }
        let anchor = zone == .before ? target : (second ?? target)
        guard let i = others.firstIndex(of: anchor.id) else { return }
        let index = zone == .before ? i : i + 1
        others.insert(dragged.id, at: index)
        // Already there: moving it again would only shuffle the rows under the pointer.
        guard others != ids else { return }
        move(dragged, at: index)
    }

    private func move(_ dragged: Tab, at index: Int) {
        guard state.incomingTab == nil else { return }
        if dragged.isDropPreview {
            state.placeFileDrop(dragged, at: index, among: listIDs, to: section, in: space, folder: folder)
            return
        }
        let moving = state.multiSelectedTabs(including: dragged)
        for item in moving {
            if state.spaces.contains(where: { $0.split?.contains(item.id) == true }) { state.leaveSplit(item) }
        }
        state.moveTabs(moving, to: section, in: space, folder: folder, at: index)
    }
}

/// Makes a tab row a drop target that knows its own size, so a tab dropped on its middle can
/// pair with it in a split (see `TabDropDelegate`), and outlines it while that would happen.
struct TabDropTarget: ViewModifier {
    @Environment(BrowserState.self) private var state
    @Environment(\.accent) private var accent
    let tab: Tab
    let section: TabSection
    let space: Space
    var folder: Folder? = nil
    let axis: Axis
    var cornerRadius: CGFloat = 10
    var pairedWith: Tab? = nil
    @State private var size: CGSize = .zero

    func body(content: Content) -> some View {
        Group {
            if state.draggingTab != nil {
                let outlined = state.splitDropTargetID == tab.id
                content
                    .overlay {
                        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        shape.fill(accent.opacity(outlined ? 0.14 : 0))
                            .overlay(shape.strokeBorder(accent.opacity(outlined ? 0.9 : 0), lineWidth: 2))
                            .overlay(alignment: axis == .vertical ? .trailing : .topTrailing) {
                                if outlined {
                                    Image(systemName: "rectangle.split.2x1.fill")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(accent)
                                        .padding(axis == .vertical ? 8 : 4)
                                        .transition(.scale.combined(with: .opacity))
                                }
                            }
                            .allowsHitTesting(false)
                            .animation(Motion.quick, value: outlined)
                    }
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            } else {
                content
            }
        }
        .onDrop(of: tabDropTypes, delegate: TabDropDelegate(
            target: tab, section: section, space: space, folder: folder, state: state,
            axis: axis, size: size, pairedWith: pairedWith
        ))
    }
}

// MARK: - Bottom bar

struct BottomBar: View {
    static let height: CGFloat = 40

    @Environment(BrowserState.self) private var state
    @Environment(DownloadManager.self) private var downloads
    @Environment(\.accent) private var accent
    @State private var addAnchor = MenuAnchorBox()

    var body: some View {
        @Bindable var state = state
        HStack(spacing: 0) {
            DownloadsButton()
                .popover(isPresented: $state.downloadsVisible, arrowEdge: .top) {
                    DownloadsPopover()
                }

            if state.isPrivate {
                Spacer(minLength: 4)
                IncognitoBadge()
                Spacer(minLength: 4)
            } else {
                // Takes whatever room the two buttons leave, so many spaces shrink or scroll
                // instead of pushing the buttons out of the bar.
                SpaceSwitcherBar()
                    .padding(.horizontal, 4)
            }

            IconButton(symbol: "plus", size: 14, weight: .semibold, help: "New Space, Settings…") {
                if let view = addAnchor.view {
                    PageContextMenu.present(
                        TuffMenuItem.menu(SidebarMenus.addMenu(state: state)),
                        from: view, placement: .above, in: state
                    )
                }
            }
            .menuAnchor(addAnchor)
        }
        .padding(.horizontal, 10)
        .frame(height: Self.height)
    }
}

/// The soft rounded square behind an icon button on hover, for controls (like a `Menu`) that
/// can't be an `IconButton`.
struct HoverPlate: ViewModifier {
    var cornerRadius: CGFloat = 8
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .foregroundStyle(.primary.opacity(hovering ? 0.95 : 0.62))
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.primary.opacity(hovering ? 0.1 : 0))
            )
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

/// The row of space icons in the bottom bar: click to switch, click and drag horizontally to
/// reorder spaces. It fills the room between the Downloads and + buttons; when the spaces
/// don't fit there, the row scrolls sideways, keeping the current space in view.
struct SpaceSwitcherBar: View {
    @Environment(BrowserState.self) private var state
    @Environment(AppSettings.self) private var settings

    static let slotWidth: CGFloat = 30
    static let spacing: CGFloat = 2
    static let step: CGFloat = slotWidth + spacing
    static let coordinateSpace = "tuff.spaceSwitcher"

    @State private var available: CGFloat = 0
    @State private var draggingID: UUID?
    @State private var originIndex = 0
    @State private var targetIndex = 0
    @State private var dragTranslation: CGFloat = 0
    @State private var dragToken = 0

    private var step: CGFloat { Self.step }

    private var overflows: Bool {
        let count = CGFloat(state.spaces.count)
        return available > 0 && count * step - Self.spacing > available + 0.5
    }

    var body: some View {
        // Always a scroll view: it takes exactly the width it's offered, whatever the row's size,
        // so `available` is the room between the buttons (measuring the row itself would report
        // the row's own width and never see it overflow). The row is centred when it fits.
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                row
                    .frame(minWidth: available)
            }
            .scrollIndicators(.never)
            .scrollDisabled(!overflows)
            .fixedSize(horizontal: false, vertical: true)
            .mask {
                if overflows { EdgeFade() } else { Rectangle() }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
            .onAppear { reveal(state.currentSpaceIndex, proxy: proxy, animated: false) }
            .onChange(of: state.currentSpaceIndex) { _, index in
                reveal(index, proxy: proxy, animated: true)
            }
            .onChange(of: overflows) { _, _ in
                reveal(state.currentSpaceIndex, proxy: proxy, animated: false)
            }
        }
    }

    private var row: some View {
        let count = state.spaces.count
        return HStack(spacing: Self.spacing) {
            ForEach(Array(state.spaces.enumerated()), id: \.element.id) { index, space in
                let isDragged = draggingID == space.id
                SpaceSwitcherButton(
                    space: space,
                    index: index,
                    isDragged: isDragged,
                    xOffset: offset(for: index, isDragged: isDragged, count: count),
                    onDragChanged: { translation in
                        handleDragChanged(space: space, index: index, translation: translation)
                    },
                    onDragEnded: { translation in
                        handleDragEnded(space: space, index: index, translation: translation)
                    }
                )
                .zIndex(isDragged ? 1 : 0)
                .id(space.id)
            }
        }
        .coordinateSpace(name: Self.coordinateSpace)
        .onDisappear {
            draggingID = nil
            dragTranslation = 0
        }
    }

    private func reveal(_ index: Int, proxy: ScrollViewProxy, animated: Bool) {
        guard state.spaces.indices.contains(index) else { return }
        let id = state.spaces[index].id
        if animated, settings.animationsEnabled {
            withAnimation(Motion.snappy) { proxy.scrollTo(id, anchor: .center) }
        } else {
            proxy.scrollTo(id, anchor: .center)
        }
    }

    private func clampedTranslation(_ raw: CGFloat, count: Int) -> CGFloat {
        let low = -CGFloat(originIndex) * step - 6
        let high = CGFloat(max(0, count - 1 - originIndex)) * step + 6
        return max(low, min(high, raw))
    }

    private func offset(for index: Int, isDragged: Bool, count: Int) -> CGFloat {
        guard draggingID != nil else { return 0 }
        if isDragged { return clampedTranslation(dragTranslation, count: count) }
        if originIndex < targetIndex, index > originIndex, index <= targetIndex { return -step }
        if originIndex > targetIndex, index >= targetIndex, index < originIndex { return step }
        return 0
    }

    private func handleDragChanged(space: Space, index: Int, translation: CGSize) {
        let count = state.spaces.count
        guard count > 1 else { return }
        if draggingID == nil {
            guard abs(translation.width) >= 4 else { return }
            dragToken += 1
            draggingID = space.id
            originIndex = state.spaces.firstIndex(where: { $0.id == space.id }) ?? index
            targetIndex = originIndex
        }
        guard draggingID == space.id else { return }
        dragTranslation = translation.width
        let clamped = clampedTranslation(translation.width, count: count)
        let proposed = max(0, min(count - 1, originIndex + Int((clamped / Self.step).rounded())))
        if proposed != targetIndex {
            withAnimation(settings.animationsEnabled ? Motion.snappy : nil) {
                targetIndex = proposed
            }
        }
    }

    private func handleDragEnded(space: Space, index: Int, translation: CGSize) {
        guard draggingID == space.id else {
            // Normal click without dragging: switch spaces if released near the button.
            if abs(translation.width) < 30, abs(translation.height) < 30 {
                state.switchSpace(to: index)
            }
            return
        }
        let ids = state.spaces.map(\.id)
        guard let (currentSource, destination) = SidebarView.dropIndices(for: space.id, in: ids, target: targetIndex) else {
            draggingID = nil
            dragTranslation = 0
            return
        }
        let clamped = clampedTranslation(translation.width, count: ids.count)
        let settleOffset = clamped - CGFloat(destination - currentSource) * Self.step

        if currentSource != destination {
            // Commit the new order without animation while keeping the dragged icon at its exact
            // on-screen position, then spring the remaining sub-slot offset to zero.
            state.moveSpace(from: currentSource, to: destination, animated: false)
            originIndex = destination
            targetIndex = destination
            dragTranslation = settleOffset
            let token = dragToken
            DispatchQueue.main.async {
                guard dragToken == token else { return }
                withAnimation(settings.animationsEnabled ? Motion.snappy : nil) {
                    draggingID = nil
                    dragTranslation = 0
                }
            }
        } else {
            withAnimation(settings.animationsEnabled ? Motion.snappy : nil) {
                draggingID = nil
                dragTranslation = 0
            }
        }
    }
}

/// A mask that fades the left and right ends of a sideways-scrolling row, so icons cut off at
/// the edge read as "more this way".
private struct EdgeFade: View {
    var width: CGFloat = 10

    var body: some View {
        HStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                .frame(width: width)
            Rectangle().fill(.black)
            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: width)
        }
    }
}

/// One space icon in the bottom bar, with a soft rounded background on hover.
struct SpaceSwitcherButton: View {
    @Environment(BrowserState.self) private var state
    let space: Space
    let index: Int
    var isDragged = false
    var xOffset: CGFloat = 0
    var onDragChanged: (CGSize) -> Void = { _ in }
    var onDragEnded: (CGSize) -> Void = { _ in }
    @State private var hovering = false
    @State private var pressed = false

    var body: some View {
        let active = index == state.currentSpaceIndex
        Image(systemName: space.icon)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.primary.opacity(isDragged ? 0.98 : (active || hovering ? 0.95 : 0.4)))
            .scaleEffect(isDragged ? 1.12 : (pressed ? 0.92 : (active ? 1.08 : 1)))
            .frame(width: SpaceSwitcherBar.slotWidth, height: 28)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(.primary.opacity(isDragged ? 0.14 : (hovering ? 0.1 : 0)))
            )
            .contentShape(Rectangle())
            .animation(Motion.quick, value: hovering)
            .animation(Motion.snappy, value: active)
            .animation(.spring(response: 0.22, dampingFraction: 0.6), value: pressed)
            .animation(Motion.quick, value: isDragged)
            .offset(x: xOffset)
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named(SpaceSwitcherBar.coordinateSpace))
                    .onChanged { value in
                        if !pressed { pressed = true }
                        onDragChanged(value.translation)
                    }
                    .onEnded { value in
                        pressed = false
                        onDragEnded(value.translation)
                    }
            )
            .onHover { hovering = $0 }
            .help(MenuShortcuts.help(space.name, #selector(AppDelegate.selectSpaceByNumber(_:)), tag: index + 1))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(space.name))
            .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { state.switchSpace(to: index) }
            .tuffContextMenu { SidebarMenus.spaceSwitcher(space, index: index, state: state) }
    }
}

struct DownloadsButton: View {
    @Environment(BrowserState.self) private var state
    @Environment(DownloadManager.self) private var downloads
    @Environment(\.accent) private var accent
    @State private var bounce = false

    var body: some View {
        let active = downloads.activeCount(isPrivate: state.isPrivate) > 0
        let fraction = downloads.overallFraction(isPrivate: state.isPrivate)
        ZStack {
            IconButton(symbol: "arrow.down.to.line", size: 13, weight: .semibold, help: "Downloads") {
                state.downloadsVisible.toggle()
            }
            if active, let fraction {
                Circle()
                    .trim(from: 0, to: max(0.04, fraction))
                    .stroke(accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 24, height: 24)
                    .animation(.easeOut(duration: 0.3), value: fraction)
                    .allowsHitTesting(false)
            } else if active {
                LoadingSpinner(size: 26, lineWidth: 2)
            }
        }
        .scaleEffect(bounce ? 1.22 : 1)
        .onChange(of: downloads.pulse(isPrivate: state.isPrivate)) { _, _ in
            withAnimation(.spring(response: 0.22, dampingFraction: 0.45)) { bounce = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.6)) { bounce = false }
            }
        }
    }
}

struct DownloadsPopover: View {
    @Environment(BrowserState.self) private var state
    @Environment(DownloadManager.self) private var downloads
    @State private var listHeight: CGFloat = 0

    var body: some View {
        // A normal window lists its own downloads; an Incognito window only Incognito ones.
        let items = downloads.items(isPrivate: state.isPrivate)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Downloads").font(.system(size: 13, weight: .semibold))
                if downloads.activeCount(isPrivate: state.isPrivate) > 0, let speed = downloads.totalBytesPerSecond(isPrivate: state.isPrivate) {
                    Text(DownloadStats.speed(speed))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
                Spacer()
                if items.contains(where: { $0.state != .running }) {
                    Button("Clear") { withAnimation(Motion.snappy) { downloads.clearFinished(isPrivate: state.isPrivate) } }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                // The full page: torrents, details, settings.
                Button("Show All") {
                    state.downloadsVisible = false
                    state.showDownloadsPage()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            if items.isEmpty {
                Text("Nothing downloaded yet")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(items) { item in
                            DownloadRow(item: item)
                        }
                    }
                    .padding(6)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                }
                // An exact height, not just a max: with only `maxHeight` the popover keeps the size
                // it opened at, so rows added while it's open get cut off.
                .frame(height: min(max(listHeight, 1), 280))
            }
        }
        .frame(width: 320)
    }
}

/// Text for the sizes, speeds and times shown in the downloads list.
enum DownloadStats {
    private static let bytes: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    private static let duration: DateComponentsFormatter = {
        let f = DateComponentsFormatter()
        f.unitsStyle = .abbreviated
        f.allowedUnits = [.hour, .minute, .second]
        f.maximumUnitCount = 2
        return f
    }()

    static func size(_ count: Int64) -> String { bytes.string(fromByteCount: max(0, count)) }

    static func speed(_ bytesPerSecond: Double) -> String { "\(size(Int64(bytesPerSecond)))/s" }

    static func time(_ seconds: TimeInterval) -> String {
        duration.string(from: max(1, seconds.rounded())) ?? ""
    }

    /// "12.3 MB of 45.6 MB", or just what's arrived when the server didn't say how big it is.
    static func progress(_ item: DownloadItem) -> String {
        item.totalBytes > 0
            ? "\(size(item.bytesReceived)) of \(size(item.totalBytes))"
            : size(item.bytesReceived)
    }

    /// "2.1 MB/s · 15s left". Empty until the first speed sample is in.
    static func rate(_ item: DownloadItem) -> String {
        guard let speed = item.bytesPerSecond else { return "" }
        guard speed >= 1 else { return "Stalled" }
        var parts = [self.speed(speed)]
        if item.totalBytes > 0 {
            parts.append("\(time(Double(item.totalBytes - item.bytesReceived) / speed)) left")
        }
        return parts.joined(separator: " · ")
    }

    /// "45.6 MB · 12s · 3.8 MB/s" for a finished download.
    static func summary(_ item: DownloadItem) -> String {
        var parts = [size(item.totalBytes)]
        if let end = item.finishedAt {
            let elapsed = end.timeIntervalSince(item.startedAt)
            parts.append(time(elapsed))
            if elapsed > 0.5, item.totalBytes > 0 {
                parts.append(speed(Double(item.totalBytes) / elapsed))
            }
        }
        return parts.joined(separator: " · ")
    }
}

struct DownloadRow: View {
    @Environment(DownloadManager.self) private var downloads
    let item: DownloadItem

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if item.state == .running, !item.sizeKnown {
                    LoadingSpinner(size: 18)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.filename)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                switch item.state {
                case .running:
                    // Without a size there's nothing to measure against: the icon spins instead.
                    if item.sizeKnown {
                        ProgressView(value: item.fraction)
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                    }
                    HStack(spacing: 6) {
                        Text(DownloadStats.progress(item))
                        Spacer(minLength: 0)
                        Text(DownloadStats.rate(item))
                    }
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                case .finished:
                    Text(DownloadStats.summary(item))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                case .failed(let reason):
                    Text(reason).font(.system(size: 11)).foregroundStyle(.red).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            switch item.state {
            case .running:
                IconButton(symbol: "xmark", size: 10, side: 22, help: "Stop") { downloads.cancel(item) }
            case .finished:
                IconButton(symbol: "magnifyingglass", size: 11, side: 22, help: "Show in Finder") { downloads.reveal(item) }
            case .failed:
                if downloads.canRetry(item) {
                    IconButton(
                        symbol: "arrow.clockwise", size: 11, side: 22,
                        help: item.resumeData != nil ? "Resume" : "Try Again"
                    ) { downloads.retry(item) }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            if item.state == .finished, let url = item.destination { NSWorkspace.shared.open(url) }
        }
    }

    private var icon: String {
        switch item.state {
        case .running: "arrow.down.circle"
        case .finished: "doc.fill"
        case .failed: "exclamationmark.triangle"
        }
    }
}
