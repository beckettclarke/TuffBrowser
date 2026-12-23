import AVFoundation
import SwiftUI
import WebKit

/// Reader mode: a page's article (`ReaderScript`), shown in a web view of its own in the page's place. No scripts run
/// there and nothing but images, video and Tuff's own styles gets in (`ReaderPage`). The page is left as it was, so
/// going back to it is instant.
@MainActor
final class Reader: NSObject, WKNavigationDelegate {
    let url: URL
    let view: WKWebView
    let speech: ReaderSpeech
    private weak var tab: WebTab?
    private var scrolling: NSKeyValueObservation?

    init(article: ReaderArticle, url: URL, tab: WebTab, store: WKWebsiteDataStore, uiDelegate: WKUIDelegate?) {
        self.url = url
        self.tab = tab
        speech = ReaderSpeech(article: article)
        let configuration = WKWebViewConfiguration()
        // The page's own, so images load with its cookies and Incognito stays off the disk.
        configuration.websiteDataStore = store
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.allowsInlineMediaPlayback = true
        view = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        view.navigationDelegate = self
        view.uiDelegate = uiDelegate
        view.isFindInteractionEnabled = true
        view.isOpaque = false
        let edge = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(swipedBack))
        edge.edges = .left
        view.addGestureRecognizer(edge)
        view.scrollView.panGestureRecognizer.require(toFail: edge)
        view.scrollView.panGestureRecognizer.addTarget(tab, action: #selector(WebTab.scrollPanned))
        scrolling = view.scrollView.observe(\.contentOffset) { [weak tab] scroll, _ in
            MainActor.assumeIsolated { tab?.scrolled(scroll) }
        }
        view.loadHTMLString(ReaderPage.html(for: article, prefs: ReaderSettings.shared.prefs), baseURL: url)
        applyLook()
    }

    /// The colour of its page, which the bars take too.
    static var background: UIColor {
        let theme = ReaderSettings.shared.prefs.theme
        return UIColor { traits in
            let color = theme.backgroundRGB(systemDark: traits.userInterfaceStyle == .dark)
            return UIColor(red: color.red, green: color.green, blue: color.blue, alpha: 1)
        }
    }

    /// Puts a change of theme, font or size into the page as it is.
    func applyLook() {
        let prefs = ReaderSettings.shared.prefs
        view.backgroundColor = Self.background
        view.evaluateJavaScript("""
            (() => { const r = document.documentElement;
              r.dataset.theme = '\(prefs.theme.rawValue)'; r.dataset.font = '\(prefs.font.rawValue)';
              r.style.setProperty('--size', '\(prefs.size)px'); })()
            """)
    }

    func toggleSpeech() {
        // Heard with the phone on silent, as a podcast is.
        if !speech.isSpeaking {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try? AVAudioSession.sharedInstance().setActive(true)
        }
        speech.togglePlayPause()
    }

    func stopSpeech() {
        guard speech.isSpeaking else { return }
        speech.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func close() {
        stopSpeech()
        scrolling = nil
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.stopLoading()
    }

    @objc private func swipedBack(_ gesture: UIScreenEdgePanGestureRecognizer) {
        guard gesture.state == .ended, gesture.translation(in: view).x > 60 else { return }
        Haptics.tap()
        tab?.closeReader()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.navigationType == .linkActivated, let target = action.request.url else {
            // The article itself; without scripts nothing else navigates.
            return action.targetFrame?.isMainFrame == true ? .allow : .cancel
        }
        // A footnote, or a heading further down.
        if target.fragment != nil, target.isSamePage(as: url) { return .allow }
        guard ["http", "https"].contains(target.scheme?.lowercased() ?? "") else { return .cancel }
        tab?.closeReader()
        tab?.load(target)
        return .cancel
    }
}

/// The reader's controls, over its page: how the text looks, listening to it, and leaving.
struct ReaderBar: View {
    let tab: WebTab
    let reader: Reader

    var body: some View {
        let speech = reader.speech, talking = speech.isSpeaking && !speech.isPaused
        HStack(spacing: 0) {
            Menu { ReaderLook() } label: { symbol("textformat.size").foregroundStyle(Color.primary) }
                .menuActionDismissBehavior(.disabled)
                .accessibilityLabel("Text Size and Colours")
            button(talking ? "pause.fill" : "speaker.wave.2", label: talking ? "Pause Listening" : "Listen") { reader.toggleSpeech() }
                .contentTransition(.symbolEffect(.replace))
            if speech.isSpeaking {
                Button {
                    Haptics.select()
                    speech.cycleSpeed()
                } label: {
                    Text(speech.speedLabel).font(.system(size: 15, weight: .semibold, design: .rounded)).frame(width: 48, height: 46).contentShape(Rectangle())
                }
                .buttonStyle(PressScale())
                .accessibilityLabel("Speed, \(speech.speedLabel)")
                button("stop.fill", label: "Stop Listening") { reader.stopSpeech() }
            }
            button("xmark", label: "Leave Reader") { tab.closeReader() }
        }
        .padding(.horizontal, 6)
        .glassEffect(.regular.interactive(), in: .capsule)
        .animation(.spring(duration: 0.3), value: speech.isSpeaking)
        .onChange(of: ReaderSettings.shared.prefs) { reader.applyLook() }
    }

    private func button(_ name: String, label: String, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            action()
        } label: { symbol(name) }
            .buttonStyle(PressScale())
            .accessibilityLabel(label)
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 17, weight: .semibold)).frame(width: 46, height: 46).contentShape(Rectangle())
    }
}

private struct ReaderLook: View {
    @Bindable private var settings = ReaderSettings.shared

    var body: some View {
        ControlGroup {
            Button("Smaller", systemImage: "textformat.size.smaller") { settings.shrink() }.disabled(!settings.prefs.canShrink)
            Button("Bigger", systemImage: "textformat.size.larger") { settings.grow() }.disabled(!settings.prefs.canGrow)
        }
        Picker("Font", selection: $settings.prefs.font) {
            ForEach(ReaderFont.allCases) { Text($0.label).tag($0) }
        }
        Picker("Colours", selection: $settings.prefs.theme) {
            ForEach(ReaderTheme.allCases) { Text($0 == .auto ? "Automatic" : $0.label).tag($0) }
        }
    }
}
