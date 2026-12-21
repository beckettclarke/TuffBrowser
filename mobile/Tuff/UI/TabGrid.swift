import SwiftUI

/// The open tabs, as pictures in a grid. Spaces, pinned tabs and favourites come in step 3 of
/// mobile/PLAN.md.
struct TabGrid: View {
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss

    private let columns = [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(browser.tabs) { tab in
                        TabCard(tab: tab, selected: tab.id == browser.selectedID) {
                            Haptics.tap()
                            browser.select(tab)
                            dismiss()
                        } onClose: {
                            Haptics.thud()
                            withAnimation(.snappy) { browser.close(tab) }
                        }
                    }
                }
                .padding(16)
            }
            .overlay {
                if browser.tabs.isEmpty {
                    ContentUnavailableView("No Open Tabs", systemImage: "square.on.square",
                                           description: Text("Tap + to search or open a page."))
                }
            }
            .navigationTitle(browser.tabs.count == 1 ? "1 Tab" : "\(browser.tabs.count) Tabs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        Haptics.tap()
                        dismiss()
                        browser.openSearch()
                    } label: {
                        Label("New Tab", systemImage: "plus")
                    }
                }
            }
        }
    }
}

private struct TabCard: View {
    let tab: WebTab
    let selected: Bool
    let onOpen: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(.secondarySystemBackground))
                    .overlay(alignment: .top) {
                        if let snapshot = tab.snapshot {
                            Image(uiImage: snapshot).resizable().scaledToFill()
                        } else {
                            Image(systemName: "globe")
                                .font(.system(size: 30))
                                .foregroundStyle(.tertiary)
                                .frame(maxHeight: .infinity)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: selected ? 3 : 1)
                    }
                    .aspectRatio(0.72, contentMode: .fit)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .frame(width: 28, height: 28)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .padding(8)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close \(tab.displayTitle)")
            }
            Text(tab.displayTitle)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .accessibilityAddTraits(.isButton)
    }
}
