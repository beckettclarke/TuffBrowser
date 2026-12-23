import SwiftUI

/// The bookmarks of the showing space's profile: a folder's, or those not in one.
struct BookmarksView: View {
    @Environment(Browser.self) private var browser
    var folder: UUID?
    /// Closes the sheet this is in, once a page is picked.
    let done: () -> Void
    @State private var query = ""

    private var store: BookmarkStore { .shared }
    private var profile: UUID { browser.space.profileID }

    private var items: [Bookmark] {
        guard let folder else { return store.items(for: profile) }
        return store.bookmark(withID: folder, profile: profile)?.children ?? []
    }

    var body: some View {
        let words = query.trimmed
        let found = words.isEmpty ? items : store.search(words, limit: 100, profile: profile)
        List {
            ForEach(found) { row($0) }
                .onDelete { offsets in Task { await delete(offsets.map { found[$0] }) } }
                .onMove(perform: words.isEmpty ? { from, to in move(from, to) } : nil)
        }
        .overlay {
            if found.isEmpty {
                Text(!words.isEmpty ? "Nothing found" : folder == nil ? "No bookmarks" : "Nothing in this folder").foregroundStyle(.secondary)
            }
        }
        .searchable(text: $query, prompt: "Search All Bookmarks")
        .navigationTitle(folder.flatMap { store.bookmark(withID: $0, profile: profile)?.displayTitle } ?? "Bookmarks")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Button("New Folder", systemImage: "folder.badge.plus") { Task { await makeFolder() } }
                Spacer()
                EditButton().disabled(items.isEmpty)
            }
        }
    }

    @ViewBuilder
    private func row(_ item: Bookmark) -> some View {
        if item.isSeparator {
            Divider().padding(.vertical, 2).accessibilityHidden(true)
        } else if let url = item.url {
            Button {
                Haptics.tap()
                done()
                browser.showPage(url)
            } label: {
                HStack(spacing: 12) {
                    SiteIcon(url: url, size: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.displayTitle).font(.system(size: 16, weight: .medium)).lineLimit(1)
                        Text(url.displayHost).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button("Open in Background", systemImage: "plus.square.on.square") { browser.takeIn(url) }
                Button("Copy Link", systemImage: "link") { UIPasteboard.general.url = url }
                edit(item)
                Section { Button("Delete", systemImage: "trash", role: .destructive) { Task { await delete([item]) } } }
            }
        } else {
            NavigationLink(value: SettingsPage.bookmarks(item.id)) {
                Label(item.displayTitle, systemImage: "folder.fill")
            }
            .contextMenu {
                edit(item)
                Section { Button("Delete", systemImage: "trash", role: .destructive) { Task { await delete([item]) } } }
            }
        }
    }

    private func edit(_ item: Bookmark) -> some View {
        Button("Edit…", systemImage: "pencil") { browser.settingsPath.append(.bookmark(item.id)) }
    }

    private func move(_ offsets: IndexSet, _ to: Int) {
        // One at a time is all the list can drag; the store takes the place it has once it's out of the way.
        for from in offsets { store.move(items[from].id, into: folder, at: from < to ? to - 1 : to, profile: profile) }
    }

    private func delete(_ found: [Bookmark]) async {
        let pages = found.filter(\.isFolder).flatMap(\.pages).count
        if pages > 0 {
            guard await PromptPresenter.present(Prompt(
                symbol: "trash.fill", title: "Delete “\(found.first { $0.isFolder }?.displayTitle ?? "")”?",
                message: "The \(pages == 1 ? "bookmark" : "\(pages) bookmarks") in it will be deleted too. This can’t be undone.",
                confirmTitle: "Delete", destructive: true)) else { return }
        }
        Haptics.thud()
        for item in found { store.remove(item.id, profile: profile) }
    }

    private func makeFolder() async {
        let answer = await PromptPresenter.ask(Prompt(symbol: "folder.fill", title: "New Folder", confirmTitle: "Make Folder",
                                                      fields: [.init(placeholder: "Folder name")]))
        guard answer.confirmed, let name = answer.fields.first?.trimmed, !name.isEmpty else { return }
        store.addFolder(named: name, profile: profile, into: folder)
    }
}

/// A bookmark's name, address and folder. What's typed is kept as the page is left.
struct BookmarkEditor: View {
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss
    let id: UUID
    @State private var title = ""
    @State private var address = ""
    @State private var loaded = false

    private var store: BookmarkStore { .shared }
    private var profile: UUID { browser.space.profileID }

    var body: some View {
        let item = store.bookmark(withID: id, profile: profile)
        Form {
            Section {
                TextField("Name", text: $title)
                if item?.isFolder == false {
                    TextField("Address", text: $address)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }
            Section {
                Picker("Folder", selection: Binding {
                    store.location(of: id, profile: profile)?.folder
                } set: { store.move(id, into: $0, at: nil, profile: profile) }) {
                    Text("Bookmarks").tag(UUID?.none)
                    ForEach(folders, id: \.id) { folder in
                        Text(String(repeating: "   ", count: folder.depth + 1) + folder.name).tag(Optional(folder.id))
                    }
                }
                .pickerStyle(.navigationLink)
            }
            if item?.isFolder == false {
                Section {
                    Button("Delete Bookmark", role: .destructive) {
                        Haptics.thud()
                        dismiss()
                        store.remove(id, profile: profile)
                    }
                }
            }
        }
        .navigationTitle(item?.isFolder == true ? "Edit Folder" : "Edit Bookmark")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard !loaded, let item else { return }
            loaded = true
            title = item.title
            address = item.url?.absoluteString ?? ""
        }
        .onDisappear(perform: save)
    }

    private func save() {
        guard loaded, let item = store.bookmark(withID: id, profile: profile) else { return }
        let name = title.trimmed
        // An address that isn't one is left as it was.
        let url = item.url.map { old in AddressResolver.resolve(address, allowingScripts: true) { _ in old } }
        let new = item.isFolder && name.isEmpty ? item.title : name
        guard new != item.title || url != item.url else { return }
        store.update(id, title: new, url: url, profile: profile)
    }

    /// Everywhere it can go: not into itself.
    private var folders: [(id: UUID, name: String, depth: Int)] {
        func list(_ items: [Bookmark], _ depth: Int) -> [(id: UUID, name: String, depth: Int)] {
            items.filter { $0.isFolder && $0.id != id }.flatMap { [($0.id, $0.displayTitle, depth)] + list($0.children, depth + 1) }
        }
        return list(store.items(for: profile), 0)
    }
}
