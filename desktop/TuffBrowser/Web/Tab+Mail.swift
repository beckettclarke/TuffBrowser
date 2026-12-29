import AppKit
import WebKit

/// The email a tab's page was made from, kept so that its attachments can be saved.
///
/// An email on this Mac is read again when one is: its file may have been changed or moved since, and memory mapped
/// from a file that gets shorter would crash Tuff. One from a website has no file, so its bytes are kept.
final class MailFile {
    let url: URL
    /// Every page can see the message handler. Only the one that has this gets an answer.
    let token = UUID().uuidString
    private let kept: Data?
    private let filenames: [String]

    init(url: URL, data: Data, content: MailMessage.Content) {
        self.url = url
        kept = url.isFileURL ? nil : data
        filenames = content.attachments.map(\.filename)
    }

    /// The attachment's name and content. Slow for a big one: off the main thread.
    func attachment(at index: Int) -> (filename: String, data: Data)? {
        guard filenames.indices.contains(index), let data = kept ?? (try? Data(contentsOf: url)) else { return nil }
        let message = MailMessage(data)
        let attachments = message.content().attachments
        guard attachments.indices.contains(index), attachments[index].filename == filenames[index] else { return nil }
        return (filenames[index], message.bytes(of: attachments[index].part))
    }
}

/// Saves an attachment when it's clicked on the email's page (`MailRenderer`).
final class MailPageHandler: NSObject, WKScriptMessageHandlerWithReply {
    static let shared = MailPageHandler()

    static func install(into controller: WKUserContentController) {
        controller.addScriptMessageHandler(shared, contentWorld: .page, name: "tuffMail")
    }

    func userContentController(
        _ controller: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void
    ) {
        guard message.frameInfo.isMainFrame, let tab = (message.webView as? TuffWebView)?.tab, let mail = tab.mail,
              let body = message.body as? [String: Any], body["token"] as? String == mail.token,
              body["type"] as? String == "save", let index = body["index"] as? Int else {
            replyHandler(nil, "Not available")
            return
        }
        let isPrivate = tab.browser?.isPrivate ?? false
        DispatchQueue.global(qos: .userInitiated).async {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-attachment-\(UUID().uuidString)", isDirectory: true)
            var saved: (file: URL, filename: String)?
            if let (filename, data) = mail.attachment(at: index) {
                let file = folder.appendingPathComponent("attachment")
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                if (try? data.write(to: file)) != nil {
                    // It came by email, so macOS checks it before it opens, wherever the email itself was.
                    DownloadManager.markQuarantined(file, source: mail.url)
                    saved = (file, filename)
                }
            }
            DispatchQueue.main.async {
                if let saved {
                    DownloadManager.shared.addLocalCopy(of: saved.file, filename: saved.filename, sourceURL: nil, isPrivate: isPrivate)
                } else {
                    DownloadManager.window(isPrivate: isPrivate).show(
                        Toast(symbol: "exclamationmark.triangle", text: "Couldn’t save the attachment. Reload the email and try again."))
                }
                try? FileManager.default.removeItem(at: folder)
                replyHandler(nil, nil)
            }
        }
    }
}
