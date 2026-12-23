import UIKit
import UniformTypeIdentifiers

/// "Open in Tuff" in the share sheet: a link opens in a new tab, other text is searched for. Shows nothing itself.
@objc(ActionController)
final class ActionController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        Task {
            if let link = await arrival()?.link { await open(link) }
            extensionContext?.completeRequest(returningItems: nil)
        }
    }

    private func arrival() async -> Arrival? {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL, let arrival = Arrival(link: url) { return arrival }
        }
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            guard let text = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String else { continue }
            // A link among other words, as some apps share one.
            let links = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
            if let url = links?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))?.url, let arrival = Arrival(link: url) { return arrival }
            let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !words.isEmpty { return .search(String(words.prefix(500))) }
        }
        return nil
    }

    /// An extension has no way of its own to open its app; the application at the end of the responder chain does.
    private func open(_ link: URL) async {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                await application.open(link)
                return
            }
            responder = current.next
        }
    }
}
