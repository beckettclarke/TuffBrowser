import SwiftUI

/// A space's pinned list, or what's in one of its folders. A closed folder still shows the showing page's pinned tab, if
/// that's in it (`activeOnly`).
struct PinnedRows: View {
    @Environment(Browser.self) private var browser
    let items: [PinnedItem]
    let space: Space
    var depth = 0
    var activeOnly = false

    var body: some View {
        let active = browser.selectedSite(in: space.id)
        ForEach(items) { item in
            switch item {
            case .site(let site):
                if !activeOnly || site.id == active {
                    PinnedRow(site: site, space: space).padding(.leading, FolderRow.indent(depth))
                }
            case .folder(let folder):
                let holdsActive = active.map { id in folder.items.sites.contains { $0.id == id } } ?? false
                if !activeOnly || holdsActive {
                    FolderRow(folder: folder, space: space).padding(.leading, FolderRow.indent(depth))
                    let isOpen = folder.isOpen && !activeOnly
                    if isOpen || holdsActive {
                        AnyView(PinnedRows(items: folder.items, space: space, depth: depth + 1, activeOnly: !isOpen))
                    }
                    if isOpen, folder.items.isEmpty { EmptyFolderRow(folder: folder).padding(.leading, FolderRow.indent(depth + 1)) }
                }
            }
        }
    }
}

private struct EmptyFolderRow: View {
    @Environment(Browser.self) private var browser
    let folder: SavedFolder
    @State private var targeted = false

    var body: some View {
        Text("Empty folder")
            .font(.system(size: 13, weight: .medium))
            .opacity(targeted ? 0.8 : 0.4)
            .padding(.leading, 41)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .contentShape(Rectangle())
            .takesTabs { browser.drop($0, intoFolder: folder.id) } isTargeted: { targeted = $0 }
            .transition(.opacity)
    }
}

private struct FolderRow: View {
    @Environment(Browser.self) private var browser
    let folder: SavedFolder
    let space: Space
    @State private var targeted = false
    @State private var picksIcon = false

    static func indent(_ depth: Int) -> CGFloat { CGFloat(min(depth, 4)) * 18 }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let count = folder.items.sites.count
        Button(action: toggle) {
            HStack(spacing: 11) {
                FolderIcon(isOpen: folder.isOpen, size: 19, tint: folder.tint?.color, icon: folder.icon)
                    .frame(width: 20)
                Text(folder.name)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !folder.isOpen, count > 0 {
                    Text("\(count)")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .opacity(0.45)
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, 10)
            .padding(.trailing, 4)
            .frame(height: TabRow.height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contentShape(.hoverEffect, shape)
        .hoverEffect(.highlight)
        .overlay(shape.stroke(Color.primary.opacity(targeted ? 0.7 : 0), lineWidth: 2))
        .contentShape(.contextMenuPreview, shape)
        .contentShape(.dragPreview, shape)
        .contextMenu { menu }
        .popover(isPresented: $picksIcon) { FolderIconPicker(folder: folder).environment(browser) }
        .dragsTab(DraggedTab(id: folder.id))
        .takesTabs { browser.drop($0, intoFolder: folder.id) } isTargeted: { targeted = $0 }
        .accessibilityLabel("\(folder.name), folder")
        .accessibilityValue(folder.isOpen ? "Open" : count == 1 ? "Closed, 1 tab" : "Closed, \(count) tabs")
    }

    @ViewBuilder
    private var menu: some View {
        Button(folder.isOpen ? "Collapse" : "Expand", systemImage: folder.isOpen ? "chevron.up" : "chevron.down", action: toggle)
        Button("Rename…", systemImage: "pencil") { Task { await rename() } }
        Button("Change Icon…", systemImage: folder.icon ?? "sparkles") { picksIcon = true }
        Menu {
            Picker("Colour", selection: Binding { folder.tint?.name } set: { name in browser.updateFolder(folder.id) { $0.color = name } }) {
                Label("Default", systemImage: "circle.slash").tag(String?.none)
                ForEach(FolderLook.tints) { tint in
                    Label { Text(tint.label) } icon: { tint.picture() }.tag(String?.some(tint.name))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Label { Text("Colour") } icon: { folder.tint?.picture() ?? Image(systemName: "paintpalette") }
        }
        Section {
            let list = space.items.folder(around: folder.id)?.items ?? space.items
            Button("Move Up", systemImage: "arrow.up") { move(by: -1) }.disabled(list.first?.id == folder.id)
            Button("Move Down", systemImage: "arrow.down") { move(by: 1) }.disabled(list.last?.id == folder.id)
            if space.items.folders.count > 1 {
                Menu("Move to Folder", systemImage: "folder") { FolderChoices(of: folder.id) }
            }
            MoveOutItems(id: folder.id)
        }
        Section {
            Button("New Subfolder…", systemImage: "folder.badge.plus") { Task { await NewFolder.ask(browser, in: folder.id) } }
            Button("Remove Folder", systemImage: "folder.badge.minus") { browser.deleteFolder(folder.id, keepingTabs: true) }
            Button("Delete Folder and Tabs…", systemImage: "trash", role: .destructive) { Task { await delete() } }
        }
    }

    private func toggle() {
        Haptics.select()
        withAnimation(.snappy(duration: 0.25)) { browser.updateFolder(folder.id) { $0.isOpen.toggle() } }
    }

    private func move(by offset: Int) { withAnimation(.snappy(duration: 0.25)) { browser.shift(folder.id, by: offset) } }

    private func rename() async {
        let answer = await PromptPresenter.ask(Prompt(symbol: folder.icon ?? "folder.fill", title: "Rename Folder", confirmTitle: "Rename",
                                                      fields: [.init(placeholder: "Folder", text: folder.name)]))
        guard answer.confirmed, let name = answer.fields.first?.trimmed, !name.isEmpty else { return }
        browser.updateFolder(folder.id) { $0.name = name }
    }

    private func delete() async {
        let count = folder.items.sites.count
        if count > 0 {
            guard await PromptPresenter.present(Prompt(
                symbol: "trash.fill", title: "Delete “\(folder.name)”?",
                message: "The \(count == 1 ? "pinned tab" : "\(count) pinned tabs") in it will be deleted too. This can’t be undone.",
                confirmTitle: "Delete", destructive: true)) else { return }
        }
        browser.deleteFolder(folder.id, keepingTabs: false)
    }
}

/// Asks what a new folder is called, and makes it.
enum NewFolder {
    @MainActor
    static func ask(_ browser: Browser, in parent: UUID? = nil) async {
        let answer = await PromptPresenter.ask(Prompt(symbol: "folder.fill", title: parent == nil ? "New Folder" : "New Subfolder", confirmTitle: "Make Folder",
                                                      fields: [.init(placeholder: "Folder name")]))
        guard answer.confirmed else { return }
        withAnimation(.snappy(duration: 0.25)) { _ = browser.newFolder(named: answer.fields.first ?? "", in: parent) }
    }
}

/// The folders a pinned tab or folder could go in: those of its space it isn't in already.
struct FolderChoices: View {
    @Environment(Browser.self) private var browser
    let id: UUID

    init(of id: UUID) { self.id = id }

    var body: some View {
        let items = browser.space(with: id)?.items ?? [], parent = items.folder(around: id)
        let own = items.folders.first { $0.id == id }.map { Set([$0.id] + $0.items.folders.map(\.id)) } ?? []
        ForEach(items.folders.filter { $0.id != parent?.id && !own.contains($0.id) }) { folder in
            Button { withAnimation(.snappy(duration: 0.25)) { browser.move(id, intoFolder: folder.id) } } label: {
                Label { Text(items.path(to: folder)) } icon: {
                    folder.tint?.picture(folder.icon ?? "folder.fill") ?? Image(systemName: folder.icon ?? "folder")
                }
            }
        }
    }
}

/// Out of its folder, or to another space.
struct MoveOutItems: View {
    @Environment(Browser.self) private var browser
    let id: UUID

    var body: some View {
        let space = browser.space(with: id)
        if space?.items.folder(around: id) != nil {
            Button("Remove from Folder", systemImage: "folder.badge.minus") {
                withAnimation(.snappy(duration: 0.25)) { browser.takeOutOfFolder(id) }
            }
        }
        if let space, browser.spaces.count > 1 {
            Menu("Move to Space", systemImage: "square.stack") {
                ForEach(browser.spaces.filter { $0.id != space.id }) { other in
                    Button(other.name, systemImage: other.icon) { withAnimation(.snappy(duration: 0.25)) { browser.moveItem(id, toSpace: other.id) } }
                }
            }
        }
    }
}

private struct PinnedRow: View {
    @Environment(Browser.self) private var browser
    let site: SavedSite
    let space: Space

    var body: some View {
        let tab = browser.openTab(of: site, in: space.id)
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let selected = tab != nil && tab?.id == browser.selectedID(in: space.id), height = TabRow.height
        let left = tab.flatMap { browser.hasLeft(site, in: $0) ? $0 : nil }
        HStack(spacing: 0) {
            if let left {
                // Not on the page it was pinned on: the icon, cut off by a "/", goes back there, as on the desktop.
                Button {
                    Haptics.tap()
                    browser.goBack(to: site, in: left)
                } label: {
                    TabIcon(tab: left, size: 20)
                        .padding(.leading, 10)
                        .frame(width: 40, height: height, alignment: .leading)
                        .overlay(alignment: .trailing) { Text("/").font(.system(size: 16)).opacity(0.35) }
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScale())
                .help("Back to Pinned Page")
                .accessibilityLabel("Back to Pinned Page")
            }
            Button {
                Haptics.tap()
                browser.showFromShelf(site)
            } label: {
                HStack(spacing: 11) {
                    if left == nil {
                        if let tab { TabIcon(tab: tab, size: 20) } else { SiteIcon(url: site.url, size: 20) }
                    }
                    Text(site.name ?? left?.displayTitle ?? site.displayTitle)
                        .font(.system(size: 15, weight: .medium))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, left != nil ? 6 : 10)
                .frame(height: height)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let tab {
                Button {
                    Haptics.thud()
                    browser.close(tab)
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 11, weight: .bold))
                        .opacity(0.6)
                        .frame(width: 38, height: height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScale())
                .accessibilityLabel("Close \(site.displayTitle)")
            }
        }
        .background(Color.primary.opacity(selected ? 0.12 : 0), in: shape)
        .contentShape(.hoverEffect, shape)
        .hoverEffect(.highlight)
        .savedSite(site, in: .pinned, tab: tab, shape: shape)
    }
}
