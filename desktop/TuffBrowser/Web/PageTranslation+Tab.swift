import SwiftUI
import Translation
import WebKit

// Translating pages, the Mac app's side of `TranslatableTab`.

extension Tab: TranslatableTab {
    var translatableWebView: WKWebView? { pdf == nil ? webView : nil }
    var translatesPrivately: Bool { browser?.isPrivate ?? false }
    func tellTranslation(_ symbol: String, _ text: String) { browser?.show(Toast(symbol: symbol, text: text)) }

    /// The language isn't on this Mac: download it, or use Google? Settings can answer for
    /// the user; Incognito always asks before a page goes to Google.
    @MainActor
    func chooseEngine(source: Locale.Language, target: Locale.Language, canDownload: Bool) async -> PageTranslation.Engine? {
        let incognito = browser?.isPrivate ?? false
        let setting = AppSettings.shared.privacy.translationFallback
        if setting == .download, canDownload { return .device }
        if setting == .google, !incognito { return .google }
        let from = PageTranslation.name(of: source), into = PageTranslation.name(of: target)
        let prompt = canDownload
            ? Prompt(
                icon: favicon, symbol: "character.bubble",
                title: "Translate this page from \(from)?",
                message: "\(from) isn’t on this Mac yet. Download it to translate here, privately (it works offline after), or use Google Translate now, which sends the page’s text to Google.",
                confirmTitle: "Download",
                alternateTitle: "Use Google",
                checkbox: incognito ? nil : "Remember my choice"
            )
            : Prompt(
                icon: favicon, symbol: "character.bubble",
                title: "Translate with Google?",
                message: "This Mac can’t translate \(from) into \(into). Google Translate can, but it sends the page’s text to Google.",
                confirmTitle: "Use Google Translate",
                checkbox: incognito ? nil : "Remember my choice"
            )
        guard let result = await askForPage(prompt), result.confirmed || result.alternate else { return nil }
        let engine: PageTranslation.Engine = result.confirmed && canDownload ? .device : .google
        if result.checked { AppSettings.shared.privacy.translationFallback = engine == .device ? .download : .google }
        return engine
    }
}

/// Hosts the Translation framework's session for a tab's page (it only hands one out through
/// a SwiftUI view, which also holds the language download sheet). Draws nothing.
///
/// Keyed by `translation.id` so toggling Show Original → Translate, or following a translation
/// onto a later page in the same language, always gets a fresh `.translationTask` instead of
/// being skipped as an equal `TranslationSession.Configuration`.
struct TranslationHost: View {
    let tab: Tab

    var body: some View {
        if let translation = tab.translation, let configuration = translation.configuration {
            Color.clear
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .translationTask(configuration) { session in
                    await tab.runTranslation(session)
                }
                .id(translation.id)
        }
    }
}
