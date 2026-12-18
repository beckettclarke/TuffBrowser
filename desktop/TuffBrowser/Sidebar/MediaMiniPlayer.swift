import SwiftUI
import WebKit

/// Compact sidebar card showing media playing in a background tab: click it to go to the tab; hover
/// it for play / pause, previous / next and mute, without switching away from what you're reading.
/// When the page says what's playing (its Media Session), the card shows the cover, the song and
/// the artist instead of the tab's title and site, and stays while you're on that tab too, unless
/// what's playing is a video on the page (you're already looking at it).
struct MediaMiniPlayer: View {
    @Environment(BrowserState.self) private var state
    @Environment(AppSettings.self) private var settings
    @Environment(\.accent) private var accent
    @State private var hovering = false
    @State private var nowPlaying = NowPlayingReader()

    var body: some View {
        // Settings → Mods → Media Player.
        let candidate = settings.mods.mediaPlayer ? mediaTab : nil
        let shown = candidate.flatMap { shows($0) ? $0 : nil }
        VStack(spacing: 0) {
            // Something always on screen, so the reader can find out whether the tab in front is
            // playing music before there's a card to hang it on.
            Color.clear.frame(height: 0)
            if let shown { card(for: shown) }
        }
        .animation(Motion.snappy, value: shown?.id)
        .task(id: candidate?.id) {
            if let candidate { await nowPlaying.follow(candidate) }
        }
    }

    @ViewBuilder
    private func card(for tab: Tab) -> some View {
        let info = nowPlaying.tabID == tab.id ? nowPlaying.info : nil
        let controls = nowPlaying.tabID == tab.id ? nowPlaying.controls : MediaControls()
        // Settings → Mods → Media Player → Album colours: the card, its bars and its line take the cover's colour.
        let palette = settings.mods.mediaPlayerTint && nowPlaying.tabID == tab.id ? nowPlaying.artworkPalette : nil
        let tint = palette.map { Color(nsColor: $0.dominant) }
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

                // Everything you can press shows on hover, so nothing moves under the pointer. The
                // bars and the buttons share one fixed-width corner (the bars where mute appears),
                // so the title keeps its width and doesn't re-truncate as they swap.
                ZStack(alignment: .trailing) {
                    if !hovering, settings.mods.mediaPlayerVisualizer {
                        PlayingBars(playing: tab.isPlayingAudio && !tab.isMuted)
                            .padding(.trailing, 6)
                            .transition(.opacity)
                    }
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
                .frame(width: tab.isPlayingAudio ? 24 : 48, alignment: .trailing)
            }
            if hovering {
                MediaControlsRow(reader: nowPlaying, tab: tab, controls: controls) {
                    togglePlayback(in: tab)
                }
                // Revealed by the card growing under it (the card clips), with only a nudge of its own.
                .transition(.opacity.combined(with: .offset(y: -4)))
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        // The progress line covers the bottom of the card, so leave room for it.
        .padding(.bottom, 8 + MediaProgressLine.height)
        .background {
            ZStack {
                if settings.mods.mediaPlayerGlass {
                    // Frosted: the tabs scrolling under the card show through, blurred.
                    VisualEffect(material: .popover, blending: .withinWindow)
                }
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.primary.opacity(settings.mods.mediaPlayerGlass ? (hovering ? 0.08 : 0.04) : (hovering ? 0.12 : 0.08)))
                if let palette {
                    // The cover's key colours as soft blobs, roughly where they are in the art.
                    MeshGradient(width: 3, height: 3, points: Self.meshPoints, colors: palette.grid.map { Color(nsColor: $0) })
                        .opacity(hovering ? 0.42 : 0.34)
                        .transition(.opacity)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if settings.mods.mediaPlayerProgress {
                MediaProgressLine(reader: nowPlaying, tabID: tab.id)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder((tint ?? accent).opacity(tab.isPlayingAudio ? 0.35 : 0.12), lineWidth: 0.5)
        )
        // Lifts the floating card off the tabs; drawn from the outline, never from the blur.
        .modifier(CardShadow(cornerRadius: 10, opacity: 0.22, radius: 8, y: 2, enabled: settings.mods.mediaPlayerGlass, hollow: true))
        .environment(\.accent, tint ?? accent)
        .animation(.easeInOut(duration: 0.6), value: nowPlaying.artworkPalette)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
        // One animation for the whole sidebar, so the card's growing and everything above it
        // moving up happen together (an `.animation` here reached only the card).
        .onHover { inside in withAnimation(Motion.snappy) { hovering = inside } }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// The mesh's points: a regular 3×3 grid with its middle row bent, so the colours meet in
    /// blobs rather than straight bands.
    private static let meshPoints: [SIMD2<Float>] = [
        [0, 0], [0.5, 0], [1, 0],
        [0, 0.55], [0.42, 0.62], [1, 0.4],
        [0, 1], [0.6, 1], [1, 1],
    ]

    /// The tab the card is about: a background tab playing, else the tab in front if it plays,
    /// else the one paused last. The tab in front only counts with "Show music on its own tab".
    private var mediaTab: Tab? {
        let selected = state.selectedTab
        let onItsTab = settings.mods.mediaPlayerOnItsTab
        if let playing = state.allTabs.first(where: { $0 !== selected && $0.isPlayingAudio }) {
            return playing
        }
        if onItsTab, let selected, selected.isPlayingAudio { return selected }
        if let pausedID = state.pausedMediaTabID,
           let tab = state.allTabs.first(where: { $0.id == pausedID && $0.isAwake && (onItsTab || $0 !== selected) }) {
            return tab
        }
        return nil
    }

    /// Always for a tab you're not on; for the one in front, only when it's music, not a video.
    private func shows(_ tab: Tab) -> Bool {
        tab !== state.selectedTab || (nowPlaying.tabID == tab.id && nowPlaying.isMusic)
    }

    private func togglePlayback(in tab: Tab) {
        guard let webView = tab.webView else { return }
        if tab.isPlayingAudio {
            state.pausedMediaTabID = tab.id
        }
        // The page's own play / pause first: Spotify's player isn't in the document, and the one
        // video that is there is its muted Canvas loop.
        nowPlaying.setPlaying(!tab.isPlayingAudio, in: tab) { handled in
            if !handled { toggleDocumentMedia(in: tab, webView: webView) }
        }
    }

    /// For pages without Tuff's hook (an embedded player in a frame): every playing element.
    private func toggleDocumentMedia(in tab: Tab, webView: WKWebView) {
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

    init?(elapsed: Double, duration: Double) {
        // The time labels use whole seconds. Even a finite duration reported
        // by a player can exceed Int's range (for example, a live stream).
        guard duration > 0, duration < Double(Int.max), elapsed.isFinite else { return nil }
        self.duration = duration
        // Extrapolating between updates can take us past the end of a song.
        self.elapsed = min(max(elapsed, 0), duration)
    }

    var fraction: Double { elapsed / duration }
}

/// Keeps the mini player's song, artist, cover and position up to date while it's on screen.
/// Asks the page once a second while it plays (every few seconds while paused), so it costs
/// nothing while no background tab has media.
@MainActor @Observable
final class NowPlayingReader {
    private(set) var tabID: UUID?
    private(set) var info: NowPlayingInfo?
    private(set) var artwork: NSImage?
    /// The cover's colours, made gentle enough to colour the card with (`ArtworkCache.palette`).
    private(set) var artworkPalette: ArtworkPalette?
    /// Read only by `MediaProgressLine` and `MediaControlsRow`, so the card itself doesn't redraw every second.
    private(set) var progress: MediaProgress?
    private(set) var controls = MediaControls()
    /// Whether the page's player is a video shown on the page.
    private(set) var showsVideo = false
    /// Music, or anything else the page names that isn't a video on screen: worth a card even in front.
    var isMusic: Bool { info != nil && !showsVideo }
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
        /// Whether the player is a `<video>` shown on the page.
        let video: Bool
    }

    /// Runs in the page's world, where `MediaSessionHook` keeps the position the page last gave
    /// `setPositionState`, or else finds the player you're hearing (never a muted loop like
    /// Spotify's Canvas video).
    private static let script = """
    (() => {
        const s = navigator.mediaSession, m = s && s.metadata;
        const metadata = m && m.title ? {
            title: String(m.title), artist: String(m.artist || ''), album: String(m.album || ''),
            artwork: Array.from(m.artwork || []).map(a => ({ src: String(a.src || ''), sizes: String(a.sizes || '') }))
        } : null;
        const hook = s && typeof s['\(MediaSessionHook.key)'] === 'function' ? s['\(MediaSessionHook.key)']() : null;
        if (hook) return JSON.stringify({ metadata, progress: hook.progress, actions: hook.actions, seekable: hook.seekable, video: hook.video });
        // A frame without the hook (an embedded player): the playing <audio> / <video> with sound.
        const media = Array.from(document.querySelectorAll('video, audio'))
            .filter(e => !e.muted && e.volume > 0 && isFinite(e.duration) && e.duration > 0);
        const element = media.find(e => !e.paused && !e.ended) || media.find(e => e.currentTime > 0);
        const progress = element ? { duration: element.duration, position: element.currentTime, age: 0 } : null;
        const video = !!element && element.tagName === 'VIDEO' && element.videoWidth > 0 && element.offsetWidth > 0;
        return JSON.stringify({ metadata, progress, actions: [], seekable: !!element, video });
    })()
    """

    func follow(_ tab: Tab) async {
        if tabID != tab.id {
            tabID = tab.id
            info = nil
            artwork = nil
            artworkPalette = nil
            artworkURL = nil
            progress = nil
            controls = MediaControls()
            showsVideo = false
            playerFrame = nil
        }
        while !Task.isCancelled {
            await refresh(from: tab)
            // Once a second for a card that shows the time; slower for a paused one, or for the
            // tab in front while it's only being checked for music.
            let checkingOnly = tab === tab.browser?.selectedTab && !isMusic
            try? await Task.sleep(for: .seconds(tab.isPlayingAudio && !checkingOnly ? 1 : 3))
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
        let video = found?.video ?? false
        if video != showsVideo { showsVideo = video }
        let position = found?.progress.flatMap { p in
            MediaProgress(elapsed: p.position + (tab.isPlayingAudio ? p.age / 1000 : 0), duration: p.duration)
        }
        if position != progress { progress = position }
        let url = info?.bestArtworkURL
        guard url != artworkURL else { return }
        artworkURL = url
        artwork = nil
        // The old colours stay until the new cover's arrive, so they move from one to the next.
        guard let url else { artworkPalette = nil; return }
        let image = await ArtworkCache.image(for: url)
        if artworkURL == url {
            artwork = image
            artworkPalette = image.flatMap { ArtworkCache.palette(of: $0) }
        }
    }

    /// Plays or pauses through the page's own handler, or the player the hook knows; false if
    /// the page has no hook (a frame), and the caller should look in the document itself.
    func setPlaying(_ play: Bool, in tab: Tab, completion: @escaping (Bool) -> Void) {
        guard let webView = tab.webView, tabID == tab.id else { completion(false); return }
        let body = """
        const s = navigator.mediaSession, run = s && s['\(MediaSessionHook.key)'];
        return typeof run === 'function' && run.call(s, play ? 'play' : 'pause');
        """
        webView.callAsyncJavaScript(body, arguments: ["play": play], in: playerFrame, in: .page) { result in
            completion((try? result.get()) as? Bool ?? false)
        }
    }

    /// Presses previous / next (or skips 10 seconds), then reads the page again so the new song shows.
    func perform(_ control: MediaControls.Control, in tab: Tab) {
        guard let webView = tab.webView, tabID == tab.id else { return }
        let body = """
        const s = navigator.mediaSession, run = s && s['\(MediaSessionHook.key)'];
        if (typeof run === 'function') {
            if (action && run.call(s, action)) return true;
            return !!delta && run.call(s, 'skip', delta);
        }
        if (!delta) return false;
        const media = Array.from(document.querySelectorAll('video, audio'))
            .filter(e => !e.muted && e.volume > 0 && isFinite(e.duration) && e.duration > 0);
        const e = media.find(e => !e.paused && !e.ended) || media.find(e => e.currentTime > 0);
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
                .foregroundStyle(.primary.opacity(0.5))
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
                .foregroundStyle(.primary.opacity(0.5))
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        // Only the times are dimmed: on the row, it compounded with the buttons' own dimming.
        .font(.system(size: 10).monospacedDigit())
        // Halfway between the cover and the progress line (the card's bottom padding is below).
        .padding(.top, 4)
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
        let total = Int(seconds)
        let (hours, minutes, secs) = (total / 3600, total / 60 % 60, total % 60)
        return hours > 0 ? String(format: "%lld:%02d:%02d", hours, minutes, secs) : String(format: "%d:%02d", minutes, secs)
    }
}

/// Three bars bouncing while the tab plays, still while it's paused or muted. Not the real sound
/// (a page's audio, Spotify's least of all, isn't Tuff's to listen to): Core Animation moves them,
/// so the sidebar doesn't redraw while they do.
struct PlayingBars: View {
    let playing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Representable: NSViewRepresentable {
        let tint: NSColor
        let animating: Bool

        final class BarsView: NSView {
            private let bars = (0..<3).map { _ in CALayer() }
            /// Each bar's own period and lowest point, so they never line up.
            private static let rhythm: [(duration: Double, low: CGFloat)] = [(0.52, 0.3), (0.38, 0.22), (0.6, 0.35)]
            var tint: NSColor = .controlAccentColor { didSet { updateColor() } }
            var animating = false { didSet { if animating != oldValue { updateAnimation() } } }

            override init(frame frameRect: NSRect) {
                super.init(frame: frameRect)
                wantsLayer = true
                for bar in bars {
                    bar.anchorPoint = CGPoint(x: 0.5, y: 0)
                    bar.cornerRadius = 1
                    layer?.addSublayer(bar)
                }
                updateColor()
                updateAnimation()
            }

            required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

            override var isFlipped: Bool { false }

            override func layout() {
                super.layout()
                let width: CGFloat = 2.5
                let gap = (bounds.width - width * 3) / 2
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                for (index, bar) in bars.enumerated() {
                    bar.bounds = CGRect(x: 0, y: 0, width: width, height: bounds.height)
                    bar.position = CGPoint(x: width / 2 + CGFloat(index) * (width + gap), y: 0)
                }
                CATransaction.commit()
            }

            /// The tint is a system colour that differs in light and dark, resolved for this view.
            private func updateColor() {
                var color: CGColor = tint.cgColor
                effectiveAppearance.performAsCurrentDrawingAppearance { color = tint.cgColor }
                for bar in bars { bar.backgroundColor = color }
            }

            override func viewDidChangeEffectiveAppearance() {
                super.viewDidChangeEffectiveAppearance()
                updateColor()
            }

            private func updateAnimation() {
                for (index, bar) in bars.enumerated() {
                    bar.removeAnimation(forKey: "bounce")
                    let (duration, low) = Self.rhythm[index]
                    // Still: a little step, so a paused card still reads as "music".
                    bar.transform = CATransform3DMakeScale(1, animating ? low : [0.35, 0.6, 0.45][index], 1)
                    guard animating else { continue }
                    let bounce = CABasicAnimation(keyPath: "transform.scale.y")
                    bounce.fromValue = low
                    bounce.toValue = 1
                    bounce.duration = duration
                    bounce.autoreverses = true
                    bounce.repeatCount = .infinity
                    bounce.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    bounce.timeOffset = duration * Double(index) * 0.4
                    bounce.isRemovedOnCompletion = false
                    bar.add(bounce, forKey: "bounce")
                }
            }
        }

        func makeNSView(context: Context) -> BarsView {
            let view = BarsView(frame: NSRect(x: 0, y: 0, width: 12, height: 12))
            view.tint = tint
            view.animating = animating
            return view
        }

        func updateNSView(_ view: BarsView, context: Context) {
            view.tint = tint
            view.animating = animating
        }
    }

    var body: some View {
        // The text colour, not the cover's: the card's background is made of the cover's colours,
        // and bars in one of them disappeared into it.
        Representable(tint: .labelColor.withAlphaComponent(playing ? 0.8 : 0.45), animating: playing && !reduceMotion)
            .frame(width: 12, height: 12)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// A thin line along the bottom of the card showing how far through the song it is.
private struct MediaProgressLine: View {
    static let height: CGFloat = 3

    let reader: NowPlayingReader
    let tabID: UUID

    var body: some View {
        if reader.tabID == tabID, let progress = reader.progress {
            // The text colour, like the bars: in the cover's colour it vanished into the
            // background, which is made of the cover's colours.
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Rectangle().fill(.primary.opacity(0.14))
                    Rectangle().fill(.primary.opacity(0.75))
                        .frame(width: geometry.size.width * progress.fraction)
                }
            }
            .frame(height: Self.height)
            .transition(.opacity)
        }
    }
}

/// The cover's colours for the card (Settings → Mods → Media Player → Album colours).
struct ArtworkPalette: Equatable {
    /// The cover's leading colour: the card's outline.
    let dominant: NSColor
    /// Nine colours, top row first, for the card's mesh gradient.
    let grid: [NSColor]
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

    /// Up to five key colours of the cover (k-means over a 24×24 copy), laid out as a 3×3 grid:
    /// each cell takes the key colour that most of that part of the cover belongs to, so the
    /// card's gradient follows the art. Worked out once per song.
    static func palette(of image: NSImage) -> ArtworkPalette? {
        let side = 24
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let data = context.data else { return nil }
        let bytes = data.bindMemory(to: UInt8.self, capacity: side * side * 4)

        // The bitmap's first row is the top of the image.
        var colors: [SIMD3<Double>] = []
        var regions: [Int] = []
        for y in 0..<side {
            for x in 0..<side {
                let i = (y * side + x) * 4
                let alpha = Double(bytes[i + 3]) / 255
                guard alpha > 0.5 else { continue }
                let rgb = SIMD3(Double(bytes[i]), Double(bytes[i + 1]), Double(bytes[i + 2])) / (255 * alpha)
                colors.append(rgb.clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 1)))
                regions.append((y * 3 / side) * 3 + x * 3 / side)
            }
        }
        guard !colors.isEmpty else { return nil }

        func distance(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double { let d = a - b; return (d * d).sum() }
        func nearest(_ color: SIMD3<Double>, in centres: [SIMD3<Double>]) -> Int {
            centres.indices.min { distance(color, centres[$0]) < distance(color, centres[$1]) } ?? 0
        }

        // Seeds: the average, then each time the pixel furthest from every seed so far.
        let k = min(5, colors.count)
        var centres: [SIMD3<Double>] = [colors.reduce(SIMD3<Double>.zero, +) / Double(colors.count)]
        while centres.count < k {
            let gap = { (c: SIMD3<Double>) in centres.map { distance(c, $0) }.min() ?? 0 }
            guard let furthest = colors.max(by: { gap($0) < gap($1) }), gap(furthest) > 0.002 else { break }
            centres.append(furthest)
        }
        var cluster = [Int](repeating: 0, count: colors.count)
        for round in 0..<9 {
            for i in colors.indices { cluster[i] = nearest(colors[i], in: centres) }
            guard round < 8 else { break }
            var sums = [SIMD3<Double>](repeating: .zero, count: centres.count)
            var counts = [Int](repeating: 0, count: centres.count)
            for i in colors.indices { sums[cluster[i]] += colors[i]; counts[cluster[i]] += 1 }
            for c in centres.indices where counts[c] > 0 { centres[c] = sums[c] / Double(counts[c]) }
        }

        var counts = [Int](repeating: 0, count: centres.count)
        var byRegion = [[Int]](repeating: [Int](repeating: 0, count: centres.count), count: 9)
        for i in colors.indices {
            counts[cluster[i]] += 1
            byRegion[regions[i]][cluster[i]] += 1
        }
        // The leading colour: common, and colourful rather than grey or near black.
        func vividness(_ c: SIMD3<Double>) -> Double {
            let high = c.max(), low = c.min()
            return (high > 0 ? (high - low) / high : 0) * high
        }
        let leading = centres.indices.max { Double(counts[$0]) * (0.25 + vividness(centres[$0])) < Double(counts[$1]) * (0.25 + vividness(centres[$1])) } ?? 0
        let grid = byRegion.map { tally -> NSColor in
            let best = tally.indices.max { tally[$0] < tally[$1] } ?? leading
            return gentle(tally[best] > 0 ? centres[best] : centres[leading])
        }
        return ArtworkPalette(dominant: gentle(centres[leading]), grid: grid)
    }

    /// A cover colour brought into a range that reads in light and dark sidebars.
    private static func gentle(_ rgb: SIMD3<Double>) -> NSColor {
        let color = NSColor(srgbRed: rgb.x, green: rgb.y, blue: rgb.z, alpha: 1)
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        return NSColor(hue: hue, saturation: min(saturation * 1.15, 0.8), brightness: min(max(brightness, 0.4), 0.85), alpha: 1)
    }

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
                    // Fills the see-through parts of icons like Spotify's (its stripes), which
                    // otherwise show a light cover through them. Inset so it hides under the icon's edge.
                    .background(Circle().fill(.black).padding(1.5))
                    .compositingGroup()
                    .shadow(color: .black.opacity(0.35), radius: 1.5, y: 0.5)
                    .offset(x: 3, y: 3)
            }
        }
        .animation(Motion.quick, value: image != nil)
    }
}
