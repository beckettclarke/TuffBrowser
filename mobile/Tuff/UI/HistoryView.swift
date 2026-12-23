import SwiftUI

/// The pages visited on the showing space's profile, latest first, by day.
struct HistoryView: View {
    @Environment(Browser.self) private var browser
    /// Closes the sheet this is in, once a page is picked.
    let done: () -> Void
    @State private var query = ""
    @State private var entries: [HistoryEntry] = []
    @State private var total = 0
    @State private var limit = pageSize

    private static let pageSize = 200

    var body: some View {
        List {
            if query.trimmed.isEmpty, !devices.isEmpty {
                Section("Tabs from Other Devices") {
                    ForEach(devices) { device in
                        NavigationLink { DeviceTabs(id: device.id, done: done).environment(browser) } label: {
                            LabeledContent { Text(device.tabs.count, format: .number) } label: { Label(device.name, systemImage: device.symbol) }
                        }
                    }
                }
            }
            ForEach(days, id: \.day) { day, entries in
                Section(Self.title(day)) {
                    ForEach(entries, id: \.url) { row($0) }
                        .onDelete { offsets in
                            Haptics.thud()
                            HistoryStore.shared.delete(offsets.map { entries[$0].url }, profileID: profileID)
                            load()
                            browser.historyChanged()
                        }
                }
            }
            if total > entries.count {
                Button("Show More") { limit += Self.pageSize; load() }
            }
        }
        .overlay {
            if entries.isEmpty, devices.isEmpty || !query.trimmed.isEmpty {
                Text(query.trimmed.isEmpty ? "No history" : "Nothing found").foregroundStyle(.secondary)
            }
        }
        .searchable(text: $query)
        .navigationTitle("History")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: query) {
            if !query.isEmpty { try? await Task.sleep(for: .seconds(0.15)) }
            guard !Task.isCancelled else { return }
            limit = Self.pageSize
            load()
        }
    }

    private var devices: [SyncDevice] {
        Sync.isSignedIn && Sync.lead.isEnabled(.tabs) ? Sync.devices.filter { !$0.tabs.isEmpty } : []
    }

    private var profileID: UUID { browser.space.profileID }

    private func load() {
        (entries, total) = HistoryStore.shared.browse(HistoryStore.Filter(query: query.trimmed), offset: 0, limit: limit, profileID: profileID)
    }

    /// Already in order, so the days are runs of them.
    private var days: [(day: Date, entries: [HistoryEntry])] {
        var days: [(day: Date, entries: [HistoryEntry])] = []
        for entry in entries {
            let day = Calendar.current.startOfDay(for: entry.lastVisit)
            if days.last?.day == day { days[days.count - 1].entries.append(entry) } else { days.append((day, [entry])) }
        }
        return days
    }

    private static func title(_ day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return "Today" }
        if Calendar.current.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).month(.wide).day())
    }

    private func row(_ entry: HistoryEntry) -> some View {
        Button {
            Haptics.tap()
            done()
            browser.showPage(entry.url)
        } label: {
            HStack(spacing: 12) {
                SiteIcon(url: entry.url, size: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title.isEmpty ? entry.url.displayHost : entry.title).font(.system(size: 16, weight: .medium)).lineLimit(1)
                    Text("\(entry.url.displayHost) · \(entry.lastVisit, format: .dateTime.hour().minute())")
                        .font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
