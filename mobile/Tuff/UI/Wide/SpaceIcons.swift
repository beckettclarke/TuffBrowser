import SwiftUI

/// Along the bottom of the sidebar: the spaces as their icons, which scroll when there are many, between ⋯ and +,
/// which stay put. The showing one's name is over its tabs (`SpaceHeader`).
struct SpaceIcons: View {
    @Environment(Browser.self) private var browser

    private static let fade: CGFloat = 12

    var body: some View {
        HStack(spacing: 0) {
            MoreButton()
            GeometryReader { geometry in
                ScrollViewReader { scroller in
                    ScrollView(.horizontal) {
                        HStack(spacing: 2) {
                            ForEach(browser.spaces) { SpaceIcon(space: $0, shown: $0.id == browser.shownID).id($0.id) }
                            incognito.id(Browser.incognitoID)
                        }
                        .padding(.horizontal, Self.fade)
                        .frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
                        .animation(.snappy(duration: 0.26), value: browser.shownID)
                        .animation(.snappy(duration: 0.26), value: browser.spaces.map(\.id))
                    }
                    .scrollIndicators(.hidden)
                    .scrollEdgeEffectHidden()
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .onChange(of: browser.shownID, initial: true) { _, id in withAnimation(.snappy(duration: 0.26)) { scroller.scrollTo(id) } }
                }
            }
            .mask {
                // They go under the buttons at the ends, not up against them.
                HStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: Self.fade)
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: Self.fade)
                }
            }
            AddButton()
        }
        .padding(.horizontal, 8)
        .frame(height: 46)
    }

    private var incognito: some View {
        let on = browser.isIncognito
        return Button {
            Haptics.select()
            browser.setIncognito(true)
        } label: { SpaceIcon.label(on ? "sunglasses.fill" : "sunglasses", shown: on) }
            .buttonStyle(PressScale())
            .contextMenu { if on { IncognitoMenu().environment(browser) } }
            .accessibilityLabel("Incognito")
            .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Tapping one goes to it. Dragging moves it along the row, and tabs dropped on it go there.
private struct SpaceIcon: View {
    @Environment(Browser.self) private var browser
    let space: Space
    let shown: Bool
    @State private var targeted = false

    var body: some View {
        Button {
            Haptics.select()
            browser.switchSpace(to: space.id)
        } label: { Self.label(space.icon, shown: shown) }
            .buttonStyle(PressScale())
            .overlay { Circle().strokeBorder(Color.primary.opacity(targeted ? 0.7 : 0), lineWidth: 2) }
            .contentShape(.contextMenuPreview, Circle())
            .contentShape(.dragPreview, Circle())
            .contextMenu { SpaceMenu(space: space).environment(browser) }
            .dragsTab(DraggedTab(id: space.id))
            .takesTabs { browser.drop($0, onSpace: space.id) } isTargeted: { targeted = $0 }
            .accessibilityLabel("\(space.name), space")
            .accessibilityAddTraits(shown ? .isSelected : [])
    }

    static func label(_ symbol: String, shown: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .semibold))
            .opacity(shown ? 1 : 0.55)
            .frame(width: 36, height: 36)
            .background(Color.primary.opacity(shown ? 0.14 : 0), in: Circle())
            .contentShape(.hoverEffect, Circle())
            .contentShape(Circle())
            .hoverEffect(.highlight)
    }
}

/// What can be made, as the desktop's + has it.
private struct AddButton: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        Menu {
            Button("New Space…", systemImage: "square.stack") { browser.startSpace() }
            if !browser.isIncognito {
                Button("New Folder…", systemImage: "folder.badge.plus") { Task { await NewFolder.ask(browser) } }
            }
            Button("New Tab", systemImage: "plus") { browser.openSearch() }
            Button("New Incognito Tab", systemImage: "sunglasses") { AppCommand.newIncognitoTab.run(in: browser) }
            Section {
                Button("Settings", systemImage: "gearshape") { browser.showsSettings = true }
            }
        } label: { ChromeIcon(symbol: "plus") }
            .menuOrder(.fixed)
            .buttonStyle(PressScale())
            .accessibilityLabel("New")
    }
}

/// The space's name over its pinned tabs. Tapping it opens what can be done with the space.
struct SpaceHeader: View {
    @Environment(Browser.self) private var browser
    /// Nil for the private tabs.
    let space: Space?

    var body: some View {
        Menu {
            if let space { menu(space) } else { IncognitoMenu() }
        } label: {
            HStack(spacing: 11) {
                Image(systemName: space?.icon ?? "sunglasses.fill").font(.system(size: 13, weight: .semibold)).frame(width: 20)
                Text(space?.name ?? "Incognito").font(.system(size: 14, weight: .semibold)).lineLimit(1)
                if let space, browser.profiles.count > 1, let profile = browser.profiles.first(where: { $0.id == space.profileID }) {
                    HStack(spacing: 4) {
                        Image(systemName: profile.icon ?? "person.fill").font(.system(size: 9, weight: .bold))
                        Text(profile.name).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 19)
                    .background(Color.primary.opacity(0.1), in: Capsule())
                }
                Spacer(minLength: 0)
                Image(systemName: "ellipsis").font(.system(size: 13, weight: .bold)).opacity(0.6)
            }
            .foregroundStyle(Color.primary.opacity(0.6))
            .padding(.horizontal, 10)
            .frame(height: 34)
            .contentShape(.hoverEffect, TabRow.shape)
            .contentShape(Rectangle())
            .hoverEffect(.highlight)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .accessibilityLabel("\(space?.name ?? "Incognito"), current space")
    }

    @ViewBuilder
    private func menu(_ space: Space) -> some View {
        Button("Edit Space…", systemImage: "pencil") { browser.editedSpace = SpaceDraft(space: space, isNew: false) }
        Button("New Space…", systemImage: "square.stack") { browser.startSpace() }
        Button("New Folder…", systemImage: "folder.badge.plus") { Task { await NewFolder.ask(browser) } }
        if browser.profiles.count > 1 {
            Menu("Profile", systemImage: "person.crop.circle") {
                Picker("Profile", selection: Binding { space.profileID } set: { id in
                    var changed = space
                    changed.profileID = id
                    browser.save(SpaceDraft(space: changed, isNew: false))
                }) {
                    ForEach(browser.profiles) { Label($0.name, systemImage: $0.icon ?? "person.fill").tag($0.id) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        }
        Button("Archived Tabs…", systemImage: "archivebox") { browser.showsArchive = true }
        if browser.spaces.count > 1 {
            Section {
                Button("Delete Space…", systemImage: "trash", role: .destructive) { Task { await browser.askToDeleteSpace(space.id) } }
            }
        }
    }
}
