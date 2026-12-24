import Foundation

extension CoreHandlers {
    static let reader: [String: CoreServer.Handler] = [
        /// The script that finds a page's article, as the body of an async function.
        "reader.script": { _ in ReaderScript.extract },
        /// The page made of what it found: `article`, and how it should look.
        "reader.page": { p in
            guard let article = ReaderArticle(p["article"]) else { throw CoreError("There’s no article") }
            var prefs = ReaderPreferences()
            prefs.theme = ReaderTheme(rawValue: p.text("theme")) ?? prefs.theme
            prefs.font = ReaderFont(rawValue: p.text("font")) ?? prefs.font
            prefs.sizeIndex = p.int("size", or: prefs.sizeIndex)
            return ReaderPage.html(for: article, prefs: prefs)
        },
    ]
}
