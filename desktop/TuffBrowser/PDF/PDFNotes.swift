import AppKit
import PDFKit

/// Notes on a PDF's pages: free-text annotations (the words show on the page, and print), typed
/// into Tuff's own card. Placed with the note tool or the right-click menu, edited or deleted by
/// clicking one; every change goes through the viewer's Undo like a mark (`PDFMarkup.swift`).
extension PDFViewer {
    /// The note kinds a click opens: Tuff's (FreeText) and other apps' sticky notes (Text).
    static let noteTypes: Set<String> = ["FreeText", "Text"]

    static let noteFont = NSFont(name: "Helvetica", size: 12) ?? .systemFont(ofSize: 12)
    static let noteFill = NSColor(srgbRed: 1, green: 0.96, blue: 0.72, alpha: 1)
    private static let notePadding: CGFloat = 4

    /// Every note in the document, page by page.
    func allNotes() -> [PDFAnnotation] {
        guard let document else { return [] }
        return (0..<document.pageCount).flatMap { index in
            (document.page(at: index)?.annotations ?? []).filter { Self.noteTypes.contains($0.type ?? "") }
        }
    }

    /// The note under a point in the view, topmost first.
    func note(atViewPoint point: NSPoint) -> PDFAnnotation? {
        guard let page = view.page(for: point, nearest: false) else { return nil }
        let onPage = view.convert(point, to: page)
        return page.annotations.reversed().first { Self.noteTypes.contains($0.type ?? "") && $0.bounds.contains(onPage) }
    }

    /// The size a note needs for `text`: as wide as its longest line, up to 260 points.
    static func noteBounds(for text: String, topLeft: CGPoint, within page: CGRect) -> CGRect {
        let attributes: [NSAttributedString.Key: Any] = [.font: noteFont]
        let natural = (text as NSString).boundingRect(
            with: CGSize(width: 260 - 2 * notePadding, height: 2000),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes
        )
        let size = CGSize(width: max(60, ceil(natural.width) + 2 * notePadding + 4),
                          height: max(20, ceil(natural.height) + 2 * notePadding))
        // Kept on the page.
        let x = min(max(page.minX, topLeft.x), page.maxX - size.width)
        let y = min(max(page.minY, topLeft.y - size.height), page.maxY - size.height)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    /// Adds a note whose top left is at `topLeft` on `page` (page space); Undo takes it off.
    @discardableResult
    func addNote(_ text: String, at topLeft: CGPoint, on page: PDFPage) -> PDFAnnotation {
        let note = PDFAnnotation(bounds: Self.noteBounds(for: text, topLeft: topLeft, within: page.bounds(for: .cropBox)),
                                 forType: .freeText, withProperties: nil)
        note.contents = text
        note.font = Self.noteFont
        note.fontColor = .black
        note.color = Self.noteFill
        note.alignment = .left
        let border = PDFBorder()
        border.lineWidth = 0
        note.border = border
        note.shouldPrint = true
        note.modificationDate = Date()
        add([(note, page)], named: "Add Note")
        return note
    }

    /// Changes what a note says (and its size, for one of Tuff's); Undo puts the old words back.
    /// `bounds`: where it goes (Undo putting back the old size); by default, sized to the words.
    func setNote(_ note: PDFAnnotation, text: String, bounds: CGRect? = nil) {
        guard let page = note.page, note.contents != text else { return }
        let old = (text: note.contents ?? "", bounds: note.bounds)
        note.contents = text
        if let bounds {
            note.bounds = bounds
        } else if note.type == "FreeText" {
            note.bounds = Self.noteBounds(for: text, topLeft: CGPoint(x: old.bounds.minX, y: old.bounds.maxY), within: page.bounds(for: .cropBox))
        }
        note.modificationDate = Date()
        changed([page], named: "Edit Note") { $0.setNote(note, text: old.text, bounds: old.bounds) }
    }

    /// The note tool or right-click → Add Note Here: asks for the words, then puts the note where
    /// the click was.
    func placeNote(atViewPoint point: NSPoint) {
        guard let page = view.page(for: point, nearest: true) else { return }
        let onPage = view.convert(point, to: page)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.ask(Prompt(
                symbol: "note.text",
                title: "Add a Note",
                message: "It’s shown on the page, and saved and printed with the PDF.",
                confirmTitle: "Add Note",
                fields: [Prompt.Field(placeholder: "Note")]
            ))
            let text = (result.fields.first ?? "").trimmed
            guard result.confirmed, !text.isEmpty else { return }
            self.whenMarkingAllowed { self.addNote(text, at: onPage, on: page) }
        }
    }

    /// A click on a note: change its words, or delete it.
    func editNote(_ note: PDFAnnotation) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.ask(Prompt(
                symbol: "note.text",
                title: "Note",
                confirmTitle: "Save",
                alternateTitle: "Delete Note",
                fields: [Prompt.Field(placeholder: "Note", text: note.contents ?? "")]
            ))
            if result.alternate {
                self.whenMarkingAllowed { self.removeNote(note) }
                return
            }
            let text = (result.fields.first ?? "").trimmed
            guard result.confirmed, text != (note.contents ?? "") else { return }
            self.whenMarkingAllowed {
                if text.isEmpty { self.removeNote(note) } else { self.setNote(note, text: text) }
            }
        }
    }

    func removeNote(_ note: PDFAnnotation) {
        guard let page = note.page else { return }
        // A sticky note's pop-up goes with it.
        let popup = note.popup.flatMap { popup in page.annotations.contains(popup) ? popup : nil }
        remove([(note, page)] + (popup.map { [($0, page)] } ?? []), named: "Delete Note")
    }
}
