import SwiftUI

/// A small card in the window's bottom corner, on the sidebar's side, that follows downloads while
/// the sidebar (and with it the downloads button) is hidden. It picks up every download that starts,
/// stays a few seconds after they have all ended, and its close button puts it away until the next
/// one starts. Clicking it opens the downloads page.
struct DownloadToast: View {
    @Environment(BrowserState.self) private var state
    @Environment(DownloadManager.self) private var downloads
    @Environment(AppSettings.self) private var settings
    let inset: CGFloat
    /// The downloads the card is following, oldest first.
    @State private var following: [UUID] = []
    @State private var hovering = false

    /// How long the card stays once everything it follows has ended.
    private static let linger: Duration = .seconds(5)

    var body: some View {
        // Only `state` of each item is read here, so progress redraws the card and not this.
        let mine = downloads.items(isPrivate: state.isPrivate)
        let running = mine.filter { $0.state == .running }.map(\.id)
        let items = following.compactMap { id in mine.first { $0.id == id } }
        let allEnded = !items.isEmpty && !items.contains { $0.state == .running }
        let show = !items.isEmpty && !state.downloadsButtonShowing
        let onRight = settings.tabs.sidebarSide == .right

        ZStack {
            if show {
                DownloadToastCard(items: items, hovering: hovering) {
                    following.removeAll()
                }
                .onHover { hovering = $0 }
                .transition(
                    .opacity
                        .combined(with: .offset(y: 14))
                        .combined(with: .scale(scale: 0.96, anchor: onRight ? .bottomTrailing : .bottomLeading))
                )
            }
        }
        .padding(inset + 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: onRight ? .bottomTrailing : .bottomLeading)
        .animation(settings.animationsEnabled ? Motion.snappy : nil, value: show)
        .animation(settings.animationsEnabled ? Motion.snappy : nil, value: items.count)
        .onAppear { following = running }
        .onChange(of: running) { _, now in
            let new = now.filter { !following.contains($0) }
            if !new.isEmpty { following.append(contentsOf: new) }
        }
        // Once everything has ended, goes away after a moment (not while the pointer is on it).
        .task(id: allEnded && !hovering) {
            guard allEnded, !hovering else { return }
            try? await Task.sleep(for: Self.linger)
            guard !Task.isCancelled else { return }
            following.removeAll()
        }
    }
}

private struct DownloadToastCard: View {
    @Environment(BrowserState.self) private var state
    @Environment(DownloadManager.self) private var downloads
    @Environment(\.accent) private var accent
    let items: [DownloadItem]
    let hovering: Bool
    let dismiss: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        HStack(spacing: 10) {
            ring
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                // The full line, or a shorter one when it doesn't fit.
                ViewThatFits(in: .horizontal) {
                    ForEach(subtitles, id: \.self) { line in
                        Text(line).fixedSize()
                    }
                    Text(subtitles.last ?? "").lineLimit(1)
                }
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(failedOnly ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            }
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                if items.count == 1, let item = items.first, item.state == .finished {
                    IconButton(symbol: "magnifyingglass", size: 11, side: 24, help: "Show in Finder") {
                        downloads.reveal(item)
                    }
                }
                IconButton(symbol: "xmark", size: 10, weight: .semibold, side: 24, help: "Dismiss", action: dismiss)
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .padding(.vertical, 8)
        .frame(width: 290)
        .background {
            shape.fill(Color(nsColor: state.settledTint))
            shape.fill(.primary.opacity(hovering ? 0.05 : 0))
        }
        .overlay(shape.strokeBorder(.primary.opacity(0.12), lineWidth: 1))
        .modifier(CardShadow(cornerRadius: 12, opacity: 0.28, radius: 14, y: 4))
        .contentShape(shape)
        .onTapGesture {
            dismiss()
            state.showDownloadsPage()
        }
        .help("Show Downloads")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Downloads"))
    }

    // MARK: What it says

    private var running: [DownloadItem] { items.filter { $0.state == .running } }
    private var finishedCount: Int { items.filter { $0.state == .finished }.count }
    private var failedCount: Int { items.count - running.count - finishedCount }
    /// Nothing went through: the subtitle is the reason it failed.
    private var failedOnly: Bool { running.isEmpty && finishedCount == 0 }

    /// Everything the card follows, finished ones counting as whole.
    private var fraction: Double {
        guard !items.isEmpty else { return 0 }
        return items.map { $0.state == .running ? $0.fraction : 1 }.reduce(0, +) / Double(items.count)
    }

    private var title: String {
        if items.count == 1, let item = items.first { return item.filename }
        return running.isEmpty ? "\(items.count) downloads" : "Downloading \(items.count) files"
    }

    /// What goes under the title, longest first: the card shows the first that fits.
    private var subtitles: [String] {
        if items.count == 1, let item = items.first {
            switch item.state {
            case .running:
                let rate = DownloadStats.rate(item)
                let progress = DownloadStats.progress(item)
                guard !rate.isEmpty else { return [progress] }
                let percent = item.totalBytes > 0 ? "\(Int(item.fraction * 100))%" : progress
                return ["\(progress) · \(rate)", "\(percent) · \(rate)"]
            case .finished: return [DownloadStats.summary(item)]
            case .failed(let reason): return [reason]
            }
        }
        return [summary]
    }

    private var summary: String {
        var parts: [String] = []
        if !running.isEmpty {
            parts.append("\(finishedCount) of \(items.count) done")
            let speeds = running.compactMap(\.bytesPerSecond)
            if !speeds.isEmpty { parts.append(DownloadStats.speed(speeds.reduce(0, +))) }
        } else {
            parts.append(finishedCount == items.count ? "All done" : "\(finishedCount) done")
        }
        if failedCount > 0 { parts.append("\(failedCount) failed") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var ring: some View {
        let ended = running.isEmpty
        ZStack {
            Circle()
                .stroke(.primary.opacity(0.12), lineWidth: 2)
            if !ended {
                Circle()
                    .trim(from: 0, to: max(0.04, fraction))
                    .stroke(accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.3), value: fraction)
            }
            Image(systemName: ended ? (failedOnly ? "exclamationmark" : "checkmark") : "arrow.down")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(ended && !failedOnly ? accent : .primary.opacity(0.7))
                .contentTransition(.symbolEffect(.replace))
        }
        .frame(width: 26, height: 26)
        .padding(2)
    }
}
