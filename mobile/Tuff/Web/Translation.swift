import SwiftUI
import Translation
import WebKit

// Translating pages, the iPhone app's side of `TranslatableTab`.

extension WebTab: TranslatableTab {
    var translatableWebView: WKWebView? { loadedWebView }
    var translatesPrivately: Bool { isPrivate }
    func tellTranslation(_ symbol: String, _ text: String) {
        guard browser?.selectedID == id else { return }
        browser?.tell(symbol, text)
    }

    func chooseEngine(source: Locale.Language, target: Locale.Language, canDownload: Bool) async -> PageTranslation.Engine? {
        guard let browser, browser.isShowing(self) else { return nil }
        let settings = browser.settings
        if settings.translationFallback == .download, canDownload { return .device }
        if settings.translationFallback == .google, !isPrivate { return .google }
        let from = PageTranslation.name(of: source), into = PageTranslation.name(of: target)
        let device = UIDevice.current.localizedModel
        let result = await PromptPresenter.ask(Prompt(
            icon: favicons.icon(for: url), symbol: "translate",
            title: canDownload ? "Translate this page from \(from)?" : "Translate with Google?",
            message: canDownload
                ? "\(from) isn’t on this \(device) yet. Download it to translate here, privately and offline, or use Google Translate now, which sends the page’s text to Google."
                : "This \(device) can’t translate \(from) into \(into). Google Translate can, but it sends the page’s text to Google.",
            confirmTitle: canDownload ? "Download" : "Use Google Translate",
            alternateTitle: canDownload ? "Use Google" : nil,
            checkbox: isPrivate ? nil : "Remember my choice"))
        guard result.confirmed || result.alternate else { return nil }
        let engine: PageTranslation.Engine = result.confirmed && canDownload ? .device : .google
        if result.checked { settings.translationFallback = engine == .device ? .download : .google }
        return engine
    }
}

/// Gets the Translation framework's session for a tab's page: it only hands one out through a SwiftUI view, which
/// also holds its sheet for downloading a language. Draws nothing.
///
/// Keyed by `translation.id` so toggling Show Original → Translate, or following a translation
/// onto a later page in the same language, always gets a fresh `.translationTask`.
struct TranslationHost: View {
    let tab: WebTab

    var body: some View {
        if let translation = tab.translation, let configuration = translation.configuration {
            Color.clear
                .translationTask(configuration) { session in
                    await tab.runTranslation(session)
                }
                .id(translation.id)
        }
    }
}
