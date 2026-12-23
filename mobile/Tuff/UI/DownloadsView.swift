import QuickLook
import SwiftUI

/// What Tuff has downloaded and is downloading.
struct DownloadsView: View {
    @Bindable var settings: AppSettings
    private let downloads = Downloads.shared
    @State private var opened: URL?

    var body: some View {
        List {
            if !downloads.items.isEmpty {
                Section {
                    ForEach(downloads.items) { item in
                        DownloadRow(item: item) { open(item) }
                            .swipeActions {
                                Button("Delete", systemImage: "trash", role: .destructive) { Task { await delete(item) } }
                            }
                            .contextMenu { menu(item) }
                    }
                } footer: { Text("Files are in Tuff’s folder in the Files app.") }
            }
            Section {
                Picker("Connections", selection: $settings.downloadConnections) {
                    ForEach([1, 4, 8, 16], id: \.self) { Text($0, format: .number).tag($0) }
                }
            } footer: { Text("Big files arrive faster over several connections, where a site allows them.") }
        }
        .overlay {
            if downloads.items.isEmpty { Text("Nothing downloaded yet").foregroundStyle(.secondary) }
        }
        .animation(.default, value: downloads.items.map(\.id))
        .toolbar {
            if downloads.items.contains(where: { $0.state == .finished }) {
                ToolbarItem { Button("Clear List") {
                    Haptics.tap()
                    downloads.clearFinished()
                } }
            }
        }
        .quickLookPreview($opened)
        .navigationTitle("Downloads")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func open(_ item: Download) {
        Haptics.tap()
        switch item.state {
        case .running: downloads.pause(item)
        case .paused, .failed: downloads.resume(item)
        case .finished:
            guard FileManager.default.fileExists(atPath: item.file.path) else {
                Browser.main?.tell("questionmark.folder", "\(item.name) has been moved or deleted")
                return
            }
            opened = item.file
        }
    }

    @ViewBuilder
    private func menu(_ item: Download) -> some View {
        if item.state == .finished {
            ShareLink(item: item.file)
            if let folder = URL(string: "shareddocuments://" + Downloads.folder.path(percentEncoded: true)) {
                Button("Show in Files", systemImage: "folder") { UIApplication.shared.open(folder) }
            }
            Button("Take off the List", systemImage: "list.bullet.indent") { downloads.remove(item, deletingFile: false) }
        }
        if let url = item.url {
            Button("Copy Link", systemImage: "link") {
                Haptics.success()
                UIPasteboard.general.url = url
            }
        }
        Button("Delete", systemImage: "trash", role: .destructive) { Task { await delete(item) } }
    }

    private func delete(_ item: Download) async {
        if item.state == .finished, FileManager.default.fileExists(atPath: item.file.path) {
            guard await PromptPresenter.present(Prompt(
                symbol: "trash.fill", title: "Delete “\(item.name)”?", message: "The file goes from this device too. This can’t be undone.",
                confirmTitle: "Delete", destructive: true)) else { return }
        }
        Haptics.thud()
        downloads.remove(item, deletingFile: true)
    }
}

private struct DownloadRow: View {
    let item: Download
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 13) {
                Image(systemName: Self.symbol(item.category))
                    .font(.system(size: 19))
                    .foregroundStyle(.secondary)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.name).lineLimit(1).truncationMode(.middle)
                    if item.isUnfinished, let fraction = item.fraction {
                        ProgressView(value: fraction).tint(item.state == .running ? .accentColor : .gray)
                    }
                    Text(detail).font(.footnote).monospacedDigit().foregroundStyle(.secondary)
                        .lineLimit(item.state == .running ? 1 : 2)
                        .minimumScaleFactor(item.state == .running ? 0.8 : 1)
                }
                Spacer(minLength: 0)
                if item.isUnfinished {
                    Image(systemName: item.state == .running ? "pause.circle" : item.state == .paused ? "play.circle" : "arrow.clockwise.circle")
                        .font(.system(size: 24))
                        .foregroundStyle(Color.accentColor)
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(hint)
    }

    private var hint: String {
        switch item.state {
        case .running: "Pauses it"
        case .paused: "Goes on with it"
        case .failed: "Tries again"
        case .finished: "Opens it"
        }
    }

    private var detail: String {
        let size = Self.bytes(item.received), whole = item.total > 0 ? "\(size) of \(Self.bytes(item.total))" : size
        switch item.state {
        case .finished: return [size, item.url?.scheme?.hasPrefix("http") == true ? item.url?.displayHost : nil, item.started.formatted(.relative(presentation: .named))].compactMap { $0 }.joined(separator: " · ")
        case .paused: return "Paused · \(whole)"
        case .failed(let why): return why
        case .running:
            guard item.bytesPerSecond > 0 else { return whole }
            var parts = [whole, "\(Self.bytes(Int64(item.bytesPerSecond)))/s"]
            if item.total > item.received {
                let left = Duration.seconds(Double(item.total - item.received) / item.bytesPerSecond)
                parts.append("\(left.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 1))) left")
            }
            return parts.joined(separator: " · ")
        }
    }

    private static func bytes(_ count: Int64) -> String { count.formatted(.byteCount(style: .file)) }

    private static func symbol(_ category: String) -> String {
        switch category {
        case "video": "film"
        case "audio": "music.note"
        case "image": "photo"
        case "archive": "doc.zipper"
        case "app": "app.dashed"
        case "document": "doc.text"
        default: "doc"
        }
    }
}
