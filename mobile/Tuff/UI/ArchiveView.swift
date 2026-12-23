import SwiftUI

/// The tabs closed for being left unviewed, latest first, and how long that takes.
struct ArchiveView: View {
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let found = found
        NavigationStack {
            List {
                Section {
                    Picker("Archive tabs after", selection: Bindable(browser.settings).archiveAfterHours) {
                        ForEach(AppSettings.archiveChoices, id: \.self) { Text(Self.label($0)).tag($0) }
                    }
                } footer: {
                    Text("Tabs you haven’t viewed for this long come here, for 30 days. Pinned tabs and favourites stay open.")
                }
                Section {
                    ForEach(found) { row($0) }
                        .onDelete { offsets in
                            Haptics.thud()
                            browser.forget(offsets.map { found[$0] })
                        }
                }
            }
            .overlay {
                if found.isEmpty {
                    Text(query.trimmed.isEmpty ? "No archived tabs" : "Nothing found")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.secondary)
                        .allowsHitTesting(false)
                }
            }
            .searchable(text: $query)
            .navigationTitle("Archived Tabs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Clear", role: .destructive) { Task { await clear() } }
                        .disabled(browser.archivedTabs.isEmpty)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", role: .confirm) { dismiss() }
                }
            }
        }
    }

    private var found: [ArchivedTab] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        return browser.archivedTabs.reversed().filter { tab in
            let text = (tab.title + " " + tab.url.absoluteString).lowercased()
            return words.allSatisfy { text.contains($0) }
        }
    }

    private func row(_ tab: ArchivedTab) -> some View {
        Button {
            Haptics.tap()
            dismiss()
            browser.restore(tab)
        } label: {
            HStack(spacing: 12) {
                SiteIcon(url: tab.url, size: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(tab.title.isEmpty ? tab.url.displayHost : tab.title)
                        .font(.system(size: 16, weight: .medium))
                        .lineLimit(1)
                    Text("\(tab.url.displayHost) · \(tab.archivedAt, format: .relative(presentation: .named))")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func clear() async {
        guard await PromptPresenter.present(Prompt(symbol: "archivebox.fill", title: "Clear the archive?",
                                                   message: "The archived tabs are forgotten. This can’t be undone.",
                                                   confirmTitle: "Clear", destructive: true)) else { return }
        browser.forget(browser.archivedTabs)
    }

    static func label(_ hours: Int) -> String {
        switch hours {
        case 0: "Never"
        case 24: "1 day"
        case ..<24: "\(hours) hours"
        default: "\(hours / 24) days"
        }
    }
}
