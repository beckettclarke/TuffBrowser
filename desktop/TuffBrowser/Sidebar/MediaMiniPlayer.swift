import SwiftUI
import WebKit

/// Compact sidebar card showing media playing in a background tab: jump to the tab, play/pause,
/// or mute/unmute without switching away from what you're reading.
struct MediaMiniPlayer: View {
    @Environment(BrowserState.self) private var state
    @Environment(\.accent) private var accent
    @State private var hovering = false

    var body: some View {
        if let tab = activeBackgroundMediaTab {
            HStack(spacing: 8) {
                Button {
                    state.select(tab)
                } label: {
                    HStack(spacing: 8) {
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
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.primary.opacity(hovering ? 0.12 : 0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(accent.opacity(tab.isPlayingAudio ? 0.35 : 0.12), lineWidth: 0.5)
            )
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
            .onHover { hovering = $0 }
            .transition(.move(edge: .bottom).combined(with: .opacity))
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
