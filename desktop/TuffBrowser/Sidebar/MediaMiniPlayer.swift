import SwiftUI
import WebKit

/// Compact sidebar card showing media playing in a background tab: click it to go to the tab; hover
/// it for play / pause, previous / next and mute, without switching away from what you're reading. When the page says what's
/// playing (its Media Session), the card shows the cover, the song and the artist instead of the
/// tab's title and site.
struct MediaMiniPlayer: View {
    @Environment(BrowserState.self) private var state
    @Environment(\.accent) private var accent
    @State private var hovering = false
    @State private var nowPlaying = NowPlayingReader()

    var body: some View {
        if let tab = activeBackgroundMediaTab {
            let info = nowPlaying.tabID == tab.id ? nowPlaying.info : nil
            let controls = nowPlaying.tabID == tab.id ? nowPlaying.controls : MediaControls()
            VStack(spacing: 4) {
                HStack(spacing: 8) {
                    Button {
                        state.select(tab)
                    } label: {
                        HStack(spacing: 8) {
                            if let info {
                                NowPlayingArtwork(tab: tab, image: nowPlaying.artwork)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(info.title)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(.primary.opacity(0.92))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    if let subtitle = info.subtitle {
                                        Text(subtitle)
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.primary.opacity(0.5))
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                    }
                                }
                            } else {
                                TabIcon(tab: tab, size: 16)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(tab.displayTitle)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(.primary.opacity(0.92))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Text(tab.url?.displayHost ?? "Playing")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.primary.opacity(0.5))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                            }
                            Spacer(minLength: 2)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Switch to \(tab.displayTitle)")

                    // Everything you can press shows on hover, so nothing moves under the pointer.
                    if hovering {
                        HStack(spacing: 0) {
                            IconButton(
                                symbol: tab.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                size: 11, side: 24,
                                help: tab.isMuted ? "Unmute" : "Mute"
                            ) {
                                tab.setMuted(!tab.isMuted)
                            }
                            if !tab.isPlayingAudio {
                                IconButton(symbol: "xmark", size: 9, weight: .bold, side: 24, help: "Dismiss") {
                                    state.pausedMediaTabID = nil
                                }
                            }
                        }
                        .transition(.opacity)
                    }
                }
                if hovering {
                    MediaControlsRow(reader: nowPlaying, tab: tab, controls: controls) {
                        togglePlayback(in: tab)
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            // The progress line covers the bottom 2 points, so leave room for it.
            .padding(.bottom, 10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.primary.opacity(hovering ? 0.12 : 0.08))
            )
            .overlay(alignment: .bottom) {
                MediaProgressLine(reader: nowPlaying, tabID: tab.id)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(accent.opacity(tab.isPlayingAudio ? 0.35 : 0.12), lineWidth: 0.5)
            )
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
            .onHover { hovering = $0 }
            .animation(Motion.snappy, value: hovering)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .task(id: tab.id) { await nowPlaying.follow(tab) }
        }
    }

    private var activeBackgroundMediaTab: Tab? {
        let selected = state.selectedTab
        if let playing = state.allTabs.first(where: { $0 !== selected && $0.isPlayingAudio }) {
            return playing
        }
        if let pausedID = state.pausedMediaTabID,
           let tab = state.allTabs.first(where: { $0.id == pausedID && $0 !== selected && $0.isAwake }) {
            return tab
        }
        return nil
    }

    private func togglePlayback(in tab: Tab) {
        guard let webView = tab.webView else { return }
        if tab.isPlayingAudio {
            state.pausedMediaTabID = tab.id
        }
        let js = """
        (() => {
            const media = Array.from(document.querySelectorAll('video, audio'));
            const playing = media.filter(m => !m.paused && !m.ended);
            if (playing.length) {
                playing.forEach(m => { m.dataset.__tuffPaused = '1'; m.pause(); });
                return 'paused';
            }
            const resumable = media.filter(m => m.dataset.__tuffPaused === '1');
            const targets = resumable.length ? resumable : media.slice(0, 1);
            targets.forEach(m => { delete m.dataset.__tuffPaused; m.play().catch(() => {}); });
            return 'playing';
        })()
        """
        let frame = tab.mediaFrame
        webView.evaluateJavaScript(js, in: frame, in: WebEngine.scriptWorld) { _ in }
    }
}

// MARK: - Now playing

/// What the page says is playing, from its Media Session (`navigator.mediaSession.metadata`):
/// Spotify, YouTube Music, SoundCloud and most players set it for the lock screen and media keys.
struct NowPlayingInfo: Equatable, Decodable {
    struct Artwork: Equatable, Decodable {
        let src: String
        let sizes: String

        /// The larger side of the biggest size listed, or nil when the page gave none.
        var pixels: Int? {
            sizes.split(separator: " ")
                .compactMap { $0.lowercased().split(separator: "x").first.flatMap { Int($0) } }
                .max()
        }
    }

    let title: String
    let artist: String
    let album: String
    let artwork: [Artwork]

    var subtitle: String? {
        let text = artist.isEmpty ? album : artist
        return text.isEmpty ? nil : text
    }

    /// The smallest picture that still fills the tile on a Retina screen (or the biggest there is).
    var bestArtworkURL: URL? {
        let wanted = 96
        let usable = artwork.compactMap { art -> (URL, Int?)? in
            guard let url = URL(string: art.src), ["http", "https", "data"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            return (url, art.pixels)
        }
        let big = usable.filter { ($0.1 ?? 0) >= wanted }.min { ($0.1 ?? 0) < ($1.1 ?? 0) }
        return (big ?? usable.max { ($0.1 ?? 0) < ($1.1 ?? 0) })?.0
    }
}

/// The previous / next buttons the card can offer for what's playing: the page's own track
/// buttons when it has them (Spotify, YouTube Music), else 10-second skips.
struct MediaControls: Equatable {
    enum Control: Equatable {
        case action(String, seconds: Double)
        case skip(Double)

        /// The Media Session action to ask the page for, if any.
        var action: String? { if case .action(let name, _) = self { name } else { nil } }
        /// How far to move the `<audio>` / `<video>` itself when the page has no handler.
        var seconds: Double {
            switch self {
            case .action(_, let seconds), .skip(let seconds): seconds
            }
        }
    }

    var previous: Control?
    var next: Control?

    init() {}

    init(actions: Set<String>, seekable: Bool) {
        if actions.contains("previoustrack") { previous = .action("previoustrack", seconds: 0) }
        else if actions.contains("seekbackward") { previous = .action("seekbackward", seconds: -10) }
        else if seekable { previous = .skip(-10) }
        if actions.contains("nexttrack") { next = .action("nexttrack", seconds: 0) }
        else if actions.contains("seekforward") { next = .action("seekforward", seconds: 10) }
        else if seekable { next = .skip(10) }
    }

    var isEmpty: Bool { previous == nil && next == nil }
}

/// How far through the song or video the page is.
struct MediaProgress: Equatable {
    let elapsed: Double
    let duration: Double

    var fraction: Double { duration > 0 ? min(max(elapsed / duration, 0), 1) : 0 }
}

/// Keeps the mini player's song, artist, cover and position up to date while it's on screen.
/// Asks the page once a second while it plays (every few seconds while paused), so it costs
/// nothing while no background tab has media.
@MainActor @Observable
final class NowPlayingReader {
    private(set) var tabID: UUID?
    private(set) var info: NowPlayingInfo?
    private(set) var artwork: NSImage?
    /// Read only by `MediaProgressLine` and `MediaControlsRow`, so the card itself doesn't redraw every second.
    private(set) var progress: MediaProgress?
    private(set) var controls = MediaControls()
    @ObservationIgnored private var artworkURL: URL?
    /// The frame the page's player answered from (nil: the main frame).
    @ObservationIgnored private var playerFrame: WKFrameInfo?

    private struct Snapshot: Decodable {
        struct Position: Decodable {
            let duration: Double
            let position: Double
            /// Milliseconds since the page reported `position`.
            let age: Double
        }

        let metadata: NowPlayingInfo?
        let progress: Position?
        /// The Media Session actions the page handles (`nexttrack`, `seekbackward`…).
        let actions: [String]
        /// Whether there's an `<audio>` / `<video>` in the document to skip through.
        let seekable: Bool
    }

    /// Runs in the page's world: the position the page last gave `setPositionState` lives there
    /// (`MediaSessionHook`). Without one, the playing `<audio>` / `<video>` says where it is.
    private static let script = """
    (() => {
        const s = navigator.mediaSession, m = s && s.metadata;
        const metadata = m && m.title ? {
            title: String(m.title), artist: String(m.artist || ''), album: String(m.album || ''),
            artwork: Array.from(m.artwork || []).map(a => ({ src: String(a.src || ''), sizes: String(a.sizes || '') }))
        } : null;
        const hook = s && typeof s['\(MediaSessionHook.key)'] === 'function' ? s['\(MediaSessionHook.key)']() : null;
        let progress = hook && hook.progress;
        const media = Array.from(document.querySelectorAll('video, audio')).filter(e => isFinite(e.duration) && e.duration > 0);
        const element = media.find(e => !e.paused && !e.ended) || media.find(e => e.currentTime > 0);
        if (!progress && element) progress = { duration: element.duration, position: element.currentTime, age: 0 };
        return JSON.stringify({ metadata, progress, actions: hook ? hook.actions : [], seekable: !!element });
    })()
    """

    func follow(_ tab: Tab) async {
        if tabID != tab.id {
            tabID = tab.id
            info = nil
            artwork = nil
            artworkURL = nil
            progress = nil
            controls = MediaControls()
            playerFrame = nil
        }
        while !Task.isCancelled {
            await refresh(from: tab)
            try? await Task.sleep(for: .seconds(tab.isPlayingAudio ? 1 : 3))
        }
    }

    private func refresh(from tab: Tab) async {
        guard let webView = tab.webView else { return }
        var frames: [WKFrameInfo?] = [nil]
        if let frame = tab.mediaFrame, !frame.isMainFrame { frames.append(frame) }
        var found: Snapshot?
        var foundFrame: WKFrameInfo?
        for frame in frames {
            if let read = await Self.read(webView, frame: frame),
               read.metadata != nil || read.progress != nil || !read.actions.isEmpty {
                found = read
                foundFrame = frame
                break
            }
        }
        guard !Task.isCancelled, tabID == tab.id else { return }
        playerFrame = foundFrame
        if found?.metadata != info { info = found?.metadata }
        let available = found.map { MediaControls(actions: Set($0.actions), seekable: $0.seekable) } ?? MediaControls()
        if available != controls { controls = available }
        let position = found?.progress.map { p in
            MediaProgress(elapsed: p.position + (tab.isPlayingAudio ? p.age / 1000 : 0), duration: p.duration)
        }
        if position != progress { progress = position }
        let url = info?.bestArtworkURL
        guard url != artworkURL else { return }
        artworkURL = url
        artwork = nil
        guard let url else { return }
        let image = await ArtworkCache.image(for: url)
        if artworkURL == url { artwork = image }
    }

    /// Presses previous / next (or skips 10 seconds), then reads the page again so the new song shows.
    func perform(_ control: MediaControls.Control, in tab: Tab) {
        guard let webView = tab.webView, tabID == tab.id else { return }
        let body = """
        const s = navigator.mediaSession, run = s && s['\(MediaSessionHook.key)'];
        if (action && typeof run === 'function' && run.call(s, action)) return true;
        if (!delta) return false;
        const media = Array.from(document.querySelectorAll('video, audio')).filter(e => isFinite(e.duration) && e.duration > 0);
        const e = media.find(e => !e.paused && !e.ended) || media.find(e => e.currentTime > 0) || media[0];
        if (!e) return false;
        e.currentTime = Math.min(Math.max(e.currentTime + delta, 0), e.duration);
        return true;
        """
        let arguments: [String: Any] = ["action": control.action ?? "", "delta": control.seconds]
        webView.callAsyncJavaScript(body, arguments: arguments, in: playerFrame, in: .page) { [weak self, weak tab] _ in
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                guard let self, let tab, self.tabID == tab.id else { return }
                await self.refresh(from: tab)
            }
        }
    }

    private static func read(_ webView: WKWebView, frame: WKFrameInfo?) async -> Snapshot? {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(script, in: frame, in: .page) { result in
                guard case .success(let value) = result, let json = value as? String,
                      let snapshot = try? JSONDecoder().decode(Snapshot.self, from: Data(json.utf8)) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: snapshot)
            }
        }
    }
}

/// Shown while the pointer is over the card: previous, play / pause and next (or 10-second skips)
/// between the time played and the time left.
private struct MediaControlsRow: View {
    let reader: NowPlayingReader
    let tab: Tab
    let controls: MediaControls
    let togglePlayback: () -> Void

    var body: some View {
        let progress = reader.tabID == tab.id ? reader.progress : nil
        HStack(spacing: 0) {
            Text(progress.map { Self.time($0.elapsed) } ?? "")
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                button(controls.previous, forward: false)
                IconButton(
                    symbol: tab.isPlayingAudio ? "pause.fill" : "play.fill",
                    size: 15, side: 30,
                    help: tab.isPlayingAudio ? "Pause" : "Play",
                    action: togglePlayback
                )
                button(controls.next, forward: true)
            }
            Text(progress.map { "-" + Self.time(max($0.duration - $0.elapsed, 0)) } ?? "")
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(.system(size: 10).monospacedDigit())
        .foregroundStyle(.primary.opacity(0.5))
        .padding(.bottom, 2)
    }

    private func button(_ control: MediaControls.Control?, forward: Bool) -> some View {
        let symbol: String
        let help: String
        switch control?.action {
        case "previoustrack": (symbol, help) = ("backward.fill", "Previous")
        case "nexttrack": (symbol, help) = ("forward.fill", "Next")
        default:
            (symbol, help) = forward ? ("goforward.10", "Forward 10 Seconds") : ("gobackward.10", "Back 10 Seconds")
        }
        return IconButton(symbol: symbol, size: 12, side: 26, help: help, disabled: control == nil) {
            if let control { reader.perform(control, in: tab) }
        }
    }

    private static func time(_ seconds: Double) -> String {
        let total = Int(seconds.isFinite ? max(seconds, 0) : 0)
        let (hours, minutes, secs) = (total / 3600, total / 60 % 60, total % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs) : String(format: "%d:%02d", minutes, secs)
    }
}

/// A thin line along the bottom of the card showing how far through the song it is.
private struct MediaProgressLine: View {
    let reader: NowPlayingReader
    let tabID: UUID
    @Environment(\.accent) private var accent

    var body: some View {
        if reader.tabID == tabID, let progress = reader.progress {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Rectangle().fill(.primary.opacity(0.08))
                    Rectangle().fill(accent.opacity(0.85))
                        .frame(width: geometry.size.width * progress.fraction)
                }
            }
            .frame(height: 2)
            .transition(.opacity)
        }
    }
}

/// Cover art, fetched without cookies and kept in memory for the last few songs.
@MainActor
enum ArtworkCache {
    private static var images: [URL: NSImage] = [:]
    private static var order: [URL] = []

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    static func image(for url: URL) async -> NSImage? {
        if let image = images[url] { return image }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue(WebEngine.userAgentApplicationName, forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await session.data(for: request), data.count < 4_000_000,
              let image = NSImage(data: data) else { return nil }
        images[url] = image
        order.append(url)
        if order.count > 12 { images[order.removeFirst()] = nil }
        return image
    }
}

/// The cover, with the site's icon in its bottom-right corner (as macOS's Now Playing shows the app).
private struct NowPlayingArtwork: View {
    let tab: Tab
    let image: NSImage?
    private let side: CGFloat = 34

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(.primary.opacity(0.1))
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.4))
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
        )
        .overlay(alignment: .bottomTrailing) {
            if tab.favicon != nil {
                TabIcon(tab: tab, size: 14)
                    .shadow(color: .black.opacity(0.35), radius: 1.5, y: 0.5)
                    .offset(x: 3, y: 3)
            }
        }
        .animation(Motion.quick, value: image != nil)
    }
}
