import Foundation

extension CoreHandlers {
    static let viewers: [String: CoreServer.Handler] = [
        /// A Markdown, JSON or text file as a page: what the browser has at `url`, of the type its server says. Null when it's
        /// none of those, or too big to be worth it.
        "viewer.page": { p in
            guard let url = URL(string: p.text("url")) else { return nil }
            let response = URLResponse(url: url, mimeType: p.text("type"), expectedContentLength: 0, textEncodingName: nil)
            let text = p.text("text"), accent = p.text("accent")
            func page(_ kind: String, _ html: String, _ update: [String: Any]?) -> [String: Any] {
                var answer: [String: Any] = ["kind": kind, "html": html]
                if p["update"] as? Bool == true, let update { answer["update"] = update }
                return answer
            }
            if MarkdownRenderer.isMarkdownResponse(response) {
                guard text.utf8.count <= MarkdownRenderer.maxRenderBytes else { return nil }
                return page("markdown", MarkdownRenderer.pageHTML(for: text, url: url, accentHex: accent), MarkdownRenderer.updatePayload(for: text, url: url))
            }
            if JSONRenderer.isJSONResponse(response) {
                guard text.utf8.count <= JSONRenderer.maxRenderBytes else { return nil }
                return page("json", JSONRenderer.pageHTML(for: text, url: url, accentHex: accent), JSONRenderer.updatePayload(for: text, url: url))
            }
            if TextRenderer.isTextResponse(response) {
                guard text.utf8.count <= MarkdownRenderer.maxRenderBytes else { return nil }
                return page("text", TextRenderer.pageHTML(for: text, url: url, accentHex: accent), TextRenderer.updatePayload(for: text, url: url))
            }
            return nil
        },
    ]
}
