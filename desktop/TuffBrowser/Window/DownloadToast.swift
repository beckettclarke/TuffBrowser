import SwiftUI

/// A small card in the window's bottom corner, on the sidebar's side, that follows downloads while
/// the sidebar (and with it the downloads button) is hidden. It picks up every download that starts,
/// stays a few seconds after they have all ended, and its close button puts it away until the next
/// one starts, as does swiping it toward its edge (two fingers on a trackpad, or dragging it).
/// Clicking it opens the downloads page.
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
                DownloadToastCard(items: items, hovering: hovering, onRight: onRight) {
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
    @Environment(AppSettings.self) private var settings
    @Environment(\.accent) private var accent
    let items: [DownloadItem]
    let hovering: Bool
    /// Which corner it's in: swiping toward that edge puts it away.
    let onRight: Bool
    let dismiss: () -> Void
    @State private var swipe = ToastSwipe()

    /// +1 toward the right edge, -1 toward the left: the way a swipe puts the card away.
    private var edge: CGFloat { onRight ? 1 : -1 }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        HStack(spacing: 10) {
            ring
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                // The full line, or the shorter one when it doesn't fit. Not a ForEach over the lines: both
                // are the same when the server doesn't say the file's size, and ViewThatFits stops the app
                // over two children with one ID.
                ViewThatFits(in: .horizontal) {
                    Text(subtitles.first ?? "").fixedSize()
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
        // Where it sits before any swipe moves it (the window's content is this SwiftUI view, so
        // global is the window's, from the top left).
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { swipe.frame = $0 }
        // Follows the swipe toward its edge, and resists one the other way.
        .offset(x: swipe.distance * edge > 0 ? swipe.distance : swipe.distance / 4)
        .opacity(1 - min(0.6, max(0, swipe.distance * edge) / 300))
        .gesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .onChanged { swipe.distance = $0.translation.width }
                .onEnded { settle(predicted: $0.predictedEndTranslation.width) }
        )
        .onAppear {
            swipe.settle = { [self] predicted in settle(predicted: predicted) }
            swipe.start(in: state.window)
        }
        .onDisappear { swipe.stop() }
        .onTapGesture {
            dismiss()
            state.showDownloadsPage()
        }
        .help("Show Downloads")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Downloads"))
    }

    /// The end of a swipe: far or fast enough toward the edge, the card slides off and is
    /// dismissed; otherwise it springs back.
    private func settle(predicted: CGFloat) {
        guard predicted * edge > 90 || swipe.distance * edge > 60 else {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { swipe.distance = 0 }
            return
        }
        guard settings.animationsEnabled else { dismiss(); return }
        withAnimation(.easeOut(duration: 0.18)) {
            swipe.distance = edge * 380
        } completion: {
            dismiss()
        }
    }

    // MARK: What it says

    private var running: [DownloadItem] { items.filter { $0.state == .running } }
    private var finishedCount: Int { items.filter { $0.state == .finished }.count }
    private var failedCount: Int { items.count - running.count - finishedCount }
    /// Nothing went through: the subtitle is the reason it failed.
    private var failedOnly: Bool { running.isEmpty && finishedCount == 0 }

    /// Everything the card follows, finished ones counting as whole and those of unknown size left
    /// out. `nil` when no running one's size is known.
    private var fraction: Double? {
        guard running.contains(where: \.sizeKnown) else { return nil }
        let measured = items.filter { $0.state != .running || $0.sizeKnown }
        return measured.map { $0.state == .running ? $0.fraction : 1 }.reduce(0, +) / Double(measured.count)
    }

    private var title: String {
        if items.count == 1, let item = items.first { return item.filename }
        return running.isEmpty ? "\(items.count) downloads" : "Downloading \(items.count) files"
    }

    /// What goes under the title, the full line first and, if there is one, a shorter one after it.
    private var subtitles: [String] {
        if items.count == 1, let item = items.first {
            switch item.state {
            case .running:
                let rate = DownloadStats.rate(item)
                let progress = DownloadStats.progress(item)
                guard !rate.isEmpty else { return [progress] }
                let percent = item.sizeKnown ? "\(Int(item.fraction * 100))%" : progress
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
            if !ended, let fraction {
                Circle()
                    .trim(from: 0, to: max(0.04, fraction))
                    .stroke(accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.3), value: fraction)
            } else if !ended {
                LoadingSpinner(size: 28, lineWidth: 2)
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

/// A two-finger swipe across the download card. Trackpad scrolls go to whatever is under the
/// pointer, so a window-wide monitor watches for one that starts over the card and is mostly
/// sideways, moves the card with it, and keeps those events (and their momentum) from the page.
/// The monitor holds on to this until `stop()` has removed it.
@Observable
private final class ToastSwipe {
    /// How far the card has been swiped, in points (negative is left).
    var distance: CGFloat = 0
    /// The card's frame in the window, top-left origin: a swipe must start over it.
    @ObservationIgnored var frame: CGRect = .zero
    /// Called with where the swipe was heading when the fingers lift.
    @ObservationIgnored var settle: ((CGFloat) -> Void)?
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var tracking = Tracking.idle
    @ObservationIgnored private var lastStep: CGFloat = 0
    /// The card has gone, but the momentum of the swipe that sent it away is still arriving.
    @ObservationIgnored private var draining = false

    private enum Tracking { case idle, undecided, sideways, ignoring }

    func start(in window: NSWindow?) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [self, weak window] event in
            guard event.window === window else { return event }
            return handle(event) ? nil : event
        }
    }

    /// Stops watching: now, or once the swipe's momentum has run out (so it doesn't scroll the
    /// page the card was over).
    func stop() {
        guard monitor != nil else { return }
        settle = nil
        guard tracking == .sideways else { remove(); return }
        draining = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in remove() }
    }

    private func remove() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func startsOverCard(_ event: NSEvent) -> Bool {
        guard let height = event.window?.contentView?.bounds.height else { return false }
        let point = event.locationInWindow
        return frame.contains(CGPoint(x: point.x, y: height - point.y))
    }

    /// Whether the event was the card's.
    private func handle(_ event: NSEvent) -> Bool {
        // A mouse wheel has no phases: not a swipe.
        if event.phase.isEmpty {
            guard !event.momentumPhase.isEmpty, tracking == .sideways else { return false }
            // The momentum after a swipe of the card is the card's too.
            if draining, event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) { remove() }
            return true
        }
        if draining {
            // Fingers down again: a new gesture, for the page.
            remove()
            return false
        }
        if event.phase.contains(.mayBegin) { tracking = .idle }
        if event.phase.contains(.began) {
            tracking = startsOverCard(event) ? .undecided : .ignoring
            lastStep = 0
        }
        if tracking == .undecided, abs(event.scrollingDeltaX) + abs(event.scrollingDeltaY) > 0 {
            tracking = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? .sideways : .ignoring
        }
        guard tracking == .sideways else { return false }
        if event.phase.contains(.changed) {
            // With natural scrolling the deltas already follow the fingers.
            let dx = event.scrollingDeltaX * (event.isDirectionInvertedFromDevice ? 1 : -1)
            distance += dx
            lastStep = dx
        }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            settle?(distance + lastStep * 8)
        }
        return true
    }
}
