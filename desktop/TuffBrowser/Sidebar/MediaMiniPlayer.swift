import SwiftUI
import WebKit

/// Compact sidebar card showing media playing in a background tab: jump to the tab, play/pause,
/// or mute/unmute without switching away from what you're reading. When the page says what's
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

                IconButton(
                    symbol: tab.isPlayingAudio ? "pause.fill" : "play.fill",
                    size: 11, side: 24,
                    help: tab.isPlayingAudio ? "Pause" : "Play"
                ) {
                    togglePlayback(in: tab)
                }

                IconButton(
                    symbol: tab.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                    size: 11, side: 24,
                    help: tab.isMuted ? "Unmute" : "Mute"
                ) {
                    tab.setMuted(!tab.isMuted)
                }

                if !tab.isPlayingAudio {
                    IconButton(symbol: "xmark", size: 9, weight: .bold, side: 20, help: "Dismiss") {
                        state.pausedMediaTabID = nil
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, info == nil ? 8 : 7)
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
    /// Read only by `MediaProgressLine`, so the card itself doesn't redraw every second.
    private(set) var progress: MediaProgress?
    @ObservationIgnored private var artworkURL: URL?

    private struct Snapshot: Decodable {
        struct Position: Decodable {
            let duration: Double
            let position: Double
            /// Milliseconds since the page reported `position`.
            let age: Double
        }

        let metadata: NowPlayingInfo?
        let progress: Position?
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
        let progress = s && typeof s['\(MediaSessionHook.key)'] === 'function' ? s['\(MediaSessionHook.key)']() : null;
        if (!progress) {
            const media = Array.from(document.querySelectorAll('video, audio')).filter(e => isFinite(e.duration) && e.duration > 0);
            const e = media.find(e => !e.paused && !e.ended) || media.find(e => e.currentTime > 0);
            if (e) progress = { duration: e.duration, position: e.currentTime, age: 0 };
        }
        return JSON.stringify({ metadata, progress });
    })()
    """

    func follow(_ tab: Tab) async {
        if tabID != tab.id {
            tabID = tab.id
            info = nil
            artwork = nil
            artworkURL = nil
            progress = nil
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
        for frame in frames {
            if let read = await Self.read(webView, frame: frame), read.metadata != nil || read.progress != nil {
                found = read
                break
            }
        }
        guard !Task.isCancelled, tabID == tab.id else { return }
        if found?.metadata != info { info = found?.metadata }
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
                    .offset(x: 4, y: 4)
            }
        }
        .animation(Motion.quick, value: image != nil)
    }
}
