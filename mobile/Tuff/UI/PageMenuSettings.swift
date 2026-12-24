import SwiftUI

/// Settings → Appearance → Page Menu: which tiles it has, in what order, and what's under them.
struct PageMenuSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        let shown = settings.menuTiles, others = PageAction.forMenu.filter { !shown.contains($0) }
        List {
            Section {
                ForEach(shown) { row($0) }
                    .onMove { settings.menuTiles.move(fromOffsets: $0, toOffset: $1) }
                    .onDelete { settings.menuTiles.remove(atOffsets: $0) }
            } header: { Text("Tiles") } footer: { Text("Up to \(PageAction.mostTiles).") }
            if !others.isEmpty {
                Section("More Tiles") {
                    ForEach(others) { action in
                        Button {
                            Haptics.select()
                            withAnimation { settings.menuTiles.append(action) }
                        } label: {
                            HStack {
                                row(action)
                                Spacer()
                                Image(systemName: "plus.circle.fill").foregroundStyle(.green)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(shown.count >= PageAction.mostTiles)
                        .opacity(shown.count >= PageAction.mostTiles ? 0.4 : 1)
                        .accessibilityLabel("Add \(action.title)")
                    }
                }
            }
            Section {
                Toggle("Site Options", isOn: $settings.menuShowsSiteOptions)
                Toggle("Shortcuts", isOn: $settings.menuShowsShortcuts)
            } footer: {
                Text("Site Options are the desktop version, zoom and blocking for this site. Shortcuts are Passwords, Downloads, Bookmarks, History, Archived Tabs and Settings, which are also under ••• in the tab view.")
            }
            Section {
                Button("Reset Page Menu") {
                    Haptics.thud()
                    withAnimation {
                        settings.menuTiles = PageAction.standardTiles
                        settings.menuShowsSiteOptions = true
                        settings.menuShowsShortcuts = true
                    }
                }
                .disabled(shown == PageAction.standardTiles && settings.menuShowsSiteOptions && settings.menuShowsShortcuts)
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Page Menu")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ action: PageAction) -> some View {
        Label { Text(action.title) } icon: { Image(systemName: action.symbol).foregroundStyle(.primary) }
    }
}
