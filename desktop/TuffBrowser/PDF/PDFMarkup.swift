import AppKit
import PDFKit
import SwiftUI

/// How a mark looks: PDF text-markup annotations, so every PDF reader shows them.
enum MarkupStyle: String, CaseIterable {
    case highlight, underline, strikeOut

    var subtype: PDFAnnotationSubtype {
        switch self {
        case .highlight: .highlight
        case .underline: .underline
        case .strikeOut: .strikeOut
        }
    }

    var title: String {
        switch self {
        case .highlight: "Highlight"
        case .underline: "Underline"
        case .strikeOut: "Strikethrough"
        }
    }

    var symbol: String {
        switch self {
        case .highlight: "highlighter"
        case .underline: "underline"
        case .strikeOut: "strikethrough"
        }
    }
}

enum MarkupColor: String, CaseIterable {
    case yellow, green, blue, pink, purple

    var title: String { rawValue.capitalized }

    /// A highlight is drawn under the text, so it is light; a line through or under it is deeper.
    func color(for style: MarkupStyle) -> NSColor {
        let (light, deep): ((CGFloat, CGFloat, CGFloat), (CGFloat, CGFloat, CGFloat)) = switch self {
        case .yellow: ((1, 0.89, 0.3), (0.88, 0.62, 0))
        case .green: ((0.62, 0.92, 0.52), (0.13, 0.62, 0.24))
        case .blue: ((0.55, 0.8, 1), (0.1, 0.45, 0.95))
        case .pink: ((1, 0.62, 0.8), (0.9, 0.2, 0.5))
        case .purple: ((0.8, 0.68, 1), (0.55, 0.3, 0.9))
        }
        let c = style == .highlight ? light : deep
        return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
    }

    var swatch: Color { Color(nsColor: color(for: .highlight)) }
}

/// Marks on a PDF (highlights, underlines, strikethroughs): real `PDFAnnotation`s on the pages,
/// undone with the viewer's own `marks`, and kept by the same path as a filled-in form
/// (`withCurrentFile`), so they count as unsaved changes until saved. Nothing here runs until the
/// user marks something.
extension PDFViewer {
    /// The annotation types made here, as `PDFAnnotation.type` names them.
    static let markTypes: Set<String> = ["Highlight", "Underline", "StrikeOut"]

    /// Something to keep: a form filled in, or marks made since the PDF opened or was last saved.
    var hasUnsavedChanges: Bool { edits != savedEdits || formChanged }

    /// What was written (`edits` marks in, the form as it was) is now the saved state.
    func markSaved(edits: Int, form: [String]?) {
        savedEdits = edits
        if let form { formSnapshot = form }
    }

    /// The changes are let go (the user picked Don't Save): nothing counts as unsaved any more.
    func forgetChanges() {
        savedEdits = edits
        if formSnapshot != nil, let document { formSnapshot = Self.formValues(of: document) }
    }

    // MARK: Marking

    /// Marks the text selected in the view (or `selection`, as it was when a menu opened) with the
    /// current colour, then lets go of the selection.
    func markSelection(_ selection: PDFSelection? = nil, style: MarkupStyle? = nil) {
        guard let selection = selection ?? view.currentSelection, !(selection.string ?? "").trimmed.isEmpty,
              let copy = selection.copy() as? PDFSelection else { return }
        whenMarkingAllowed { [weak self] in
            self?.mark(copy, style: style)
            self?.view.clearSelection()
        }
    }

    /// Adds a mark over `selection`: one annotation per page, with a quadrilateral per line, as
    /// Preview and Acrobat make them.
    @discardableResult
    func mark(_ selection: PDFSelection, style: MarkupStyle? = nil, color: MarkupColor? = nil) -> [PDFAnnotation] {
        let style = style ?? markupStyle
        let color = color ?? markupColor
        var pages: [PDFPage] = []
        var lines: [PDFPage: [CGRect]] = [:]
        for line in selection.selectionsByLine() {
            for page in line.pages {
                let rect = line.bounds(for: page)
                guard rect.width > 0.5, rect.height > 0.5 else { continue }
                if lines[page] == nil { pages.append(page) }
                lines[page, default: []].append(rect)
            }
        }
        let made: [(PDFAnnotation, PDFPage)] = pages.compactMap { page in
            guard let rects = lines[page], let first = rects.first else { return nil }
            let bounds = rects.dropFirst().reduce(first) { $0.union($1) }
            let mark = PDFAnnotation(bounds: bounds, forType: style.subtype, withProperties: nil)
            mark.color = color.color(for: style)
            // Corners of each line, relative to the annotation: top left, top right, bottom left, bottom right.
            mark.quadrilateralPoints = rects.flatMap { r -> [NSValue] in
                let x0 = r.minX - bounds.minX, x1 = r.maxX - bounds.minX
                let y0 = r.minY - bounds.minY, y1 = r.maxY - bounds.minY
                return [NSPoint(x: x0, y: y1), NSPoint(x: x1, y: y1), NSPoint(x: x0, y: y0), NSPoint(x: x1, y: y0)].map { NSValue(point: $0) }
            }
            mark.shouldPrint = true
            mark.modificationDate = Date()
            return (mark, page)
        }
        add(made, named: style.title)
        return made.map(\.0)
    }

    /// Takes a mark (or a note, or a signature) off its page; Undo puts it back.
    func removeMark(_ annotation: PDFAnnotation) {
        guard let page = annotation.page else { return }
        whenMarkingAllowed { [weak self] in
            self?.remove([(annotation, page)], named: "Remove \(Self.kindName(annotation))")
        }
    }

    static func kindName(_ annotation: PDFAnnotation) -> String {
        switch annotation.type {
        case "Underline": "Underline"
        case "StrikeOut": "Strikethrough"
        case "FreeText", "Text": "Note"
        case "Stamp": "Signature"
        default: "Highlight"
        }
    }

    /// Every mark in the document, page by page.
    func allMarks() -> [PDFAnnotation] {
        guard let document else { return [] }
        return (0..<document.pageCount).flatMap { index in
            (document.page(at: index)?.annotations ?? []).filter { Self.markTypes.contains($0.type ?? "") }
        }
    }

    /// The mark under a point in the view (its lines, not the gaps between them), topmost first.
    func mark(atViewPoint point: NSPoint) -> PDFAnnotation? {
        guard let page = view.page(for: point, nearest: false) else { return nil }
        let onPage = view.convert(point, to: page)
        return page.annotations.reversed().first { annotation in
            guard Self.markTypes.contains(annotation.type ?? ""), annotation.bounds.insetBy(dx: -2, dy: -2).contains(onPage) else { return false }
            let quads = (annotation.quadrilateralPoints ?? []).map(\.pointValue)
            guard quads.count >= 4 else { return true }
            let origin = annotation.bounds.origin
            return stride(from: 0, to: quads.count - 3, by: 4).contains { i in
                let xs = quads[i..<i + 4].map { $0.x + origin.x }
                let ys = quads[i..<i + 4].map { $0.y + origin.y }
                return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
                    .insetBy(dx: -1, dy: -2).contains(onPage)
            }
        }
    }

    // MARK: Undo

    /// Puts annotations on their pages, as one step Undo takes back.
    func add(_ items: [(PDFAnnotation, PDFPage)], named name: String) {
        guard !items.isEmpty else { return }
        for (annotation, page) in items { page.addAnnotation(annotation) }
        changed(items.map(\.1), named: name) { $0.remove(items, named: name) }
    }

    func remove(_ items: [(PDFAnnotation, PDFPage)], named name: String) {
        guard !items.isEmpty else { return }
        for (annotation, page) in items { page.removeAnnotation(annotation) }
        changed(items.map(\.1), named: name) { $0.add(items, named: name) }
    }

    /// Records the opposite of a change for Undo / Redo, and counts it as unsaved.
    func changed(_ pages: [PDFPage], named name: String, undo: @escaping (PDFViewer) -> Void) {
        let grouping = !marks.isUndoing && !marks.isRedoing
        if grouping { marks.beginUndoGrouping() }
        marks.registerUndo(withTarget: self, handler: undo)
        marks.setActionName(name)
        if grouping { marks.endUndoGrouping() }
        // A new change after undoing past the saved one: no amount of undoing brings the saved state
        // back, so counting up to the same number must not read as saved.
        if grouping, edits < savedEdits { savedEdits = .min }
        edits += marks.isUndoing ? -1 : 1
        for page in Set(pages) { view.annotationsChanged(on: page) }
        view.sharpenAnnotationsSoon()
        // The sidebar's pictures of the pages show the marks too.
        thumbnails.reset()
        rotationGeneration += 1
    }

    func undoMark() { if marks.canUndo { marks.undo() } }
    func redoMark() { if marks.canRedo { marks.redo() } }

    // MARK: Signed PDFs

    /// The PDF says it holds signatures (its form's `SigFlags`). Changing it then means the saved
    /// file's signature won't check out any more.
    var isSigned: Bool {
        guard let catalog = document?.documentRef?.catalog else { return false }
        var form: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(catalog, "AcroForm", &form), let form else { return false }
        var flags: CGPDFInteger = 0
        return CGPDFDictionaryGetInteger(form, "SigFlags", &flags) && flags & 1 != 0
    }

    /// Runs `body` once marking is fine: at once, or for a signed PDF, the first time, after the
    /// user has been told what marking does to its signature.
    func whenMarkingAllowed(_ body: @escaping () -> Void) {
        if markingAllowed || !isSigned {
            markingAllowed = true
            body()
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.ask(Prompt(
                symbol: "checkmark.seal",
                title: "This PDF is signed",
                message: "Changing it means its signature won’t match once the changes are saved. Until you save, the file stays as it is.",
                confirmTitle: "Change Anyway"
            ))
            guard result.confirmed else { return }
            self.markingAllowed = true
            body()
        }
    }

    // MARK: Saving

    /// Keeps the changes: written into the file itself for a PDF opened from this Mac, or as a
    /// copy in the downloads folder for one from the web (the copy then counts as saved).
    /// `done` gets whether they were kept.
    func saveChanges(then done: ((Bool) -> Void)? = nil) {
        guard hasUnsavedChanges, format.isPDF, document != nil else { done?(true); return }
        let edits = edits
        let form = formSnapshot == nil ? nil : document.map(Self.formValues)
        guard url.isFileURL, let original = fileURL else {
            let copy = PDFFiles.directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                .appendingPathComponent(filename.lowercased().hasSuffix(".pdf") ? filename : filename + ".pdf")
            writeDocument(to: copy) { [weak self] ok in
                guard let self, ok else { done?(false); return }
                DownloadManager.shared.addLocalCopy(of: copy, filename: self.filename, sourceURL: self.url, isPrivate: self.tab?.browser?.isPrivate ?? false)
                PDFFiles.remove([copy.deletingLastPathComponent()])
                self.markSaved(edits: edits, form: form)
                done?(true)
            }
            return
        }
        // Written beside the file (the same volume), then swapped in for it in one step.
        guard let folder = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: original, create: true) else {
            tab?.browser?.show(Toast(symbol: "exclamationmark.triangle.fill", text: "Couldn’t save “\(filename)”"))
            done?(false)
            return
        }
        let written = folder.appendingPathComponent(original.lastPathComponent)
        writeDocument(to: written, temporary: false) { [weak self] ok in
            defer { try? FileManager.default.removeItem(at: folder) }
            guard let self, ok else { done?(false); return }
            do {
                _ = try FileManager.default.replaceItemAt(original, withItemAt: written)
            } catch {
                self.tab?.browser?.show(Toast(symbol: "exclamationmark.triangle.fill", text: "Couldn’t save “\(self.filename)”: \(error.localizedDescription)"))
                done?(false)
                return
            }
            // PDFKit reads the file as it goes, so the document is opened again from the new one,
            // on the same page.
            self.reopen(original)
            self.tab?.browser?.show(Toast(symbol: "checkmark.circle.fill", text: "Saved “\(self.filename)”"))
            done?(true)
        }
    }

    /// Before the PDF goes (`doing`: "close the tab", "quit"…): nothing to ask when there's
    /// nothing unsaved; otherwise Save, Don't Save or Cancel. True when it may go.
    @MainActor
    func askToKeepChanges(_ doing: String) async -> Bool {
        guard hasUnsavedChanges else { return true }
        guard !askingToKeep else { return false }
        askingToKeep = true
        defer { askingToKeep = false }
        let local = url.isFileURL
        let result = await ask(Prompt(
            symbol: "highlighter",
            title: "Save the changes to “\(filename)”?",
            message: (local ? "They’re saved into the file." : "A copy with them is saved to your downloads folder.")
                + " If you don’t save, they’re lost when you \(doing).",
            confirmTitle: local ? "Save" : "Save a Copy",
            alternateTitle: "Don’t Save"
        ))
        if result.alternate {
            forgetChanges()
            return true
        }
        guard result.confirmed else { return false }
        return await withCheckedContinuation { continuation in
            saveChanges { continuation.resume(returning: $0) }
        }
    }
}

/// The markup dropdown off the PDF toolbar: the tool, the style and colour, and saving.
struct PDFMarkupMenu: View {
    @Environment(\.accent) private var accent
    let viewer: PDFViewer

    var body: some View {
        VStack(spacing: 1) {
            MenuRow(symbol: "highlighter", title: "Mark Up Text", checked: viewer.tool == .markup) {
                run { viewer.setTool(viewer.tool == .markup ? .select : .markup) }
            }
            SegmentRow(
                title: "Style",
                options: MarkupStyle.allCases.map { .init(id: $0.rawValue, symbol: $0.symbol, help: $0.title) },
                selected: viewer.markupStyle.rawValue
            ) { viewer.markupStyle = MarkupStyle(rawValue: $0) ?? .highlight }
            HStack(spacing: 8) {
                Text("Colour")
                    .font(.system(size: 13))
                    .foregroundStyle(.primary.opacity(0.8))
                Spacer(minLength: 6)
                ForEach(MarkupColor.allCases, id: \.self) { color in
                    Swatch(color: color, on: viewer.markupColor == color, accent: accent) { viewer.markupColor = color }
                }
            }
            .padding(.leading, 9)
            .padding(.trailing, 6)
            .frame(height: 34)
            MenuDivider()
            MenuRow(symbol: "text.cursor", title: "\(viewer.markupStyle.title) Selected Text",
                    disabled: (viewer.view.currentSelection?.string ?? "").trimmed.isEmpty) {
                run { viewer.markSelection() }
            }
            MenuRow(symbol: "square.and.arrow.down", title: viewer.url.isFileURL ? "Save Changes" : "Save a Copy with Changes",
                    disabled: viewer.edits == viewer.savedEdits && !viewer.hasUnsavedChanges) {
                run { viewer.saveChanges() }
            }
        }
    }

    private func run(_ action: @escaping () -> Void) {
        viewer.dropdown = nil
        DispatchQueue.main.async(execute: action)
    }

    private struct Swatch: View {
        let color: MarkupColor
        let on: Bool
        let accent: Color
        let action: () -> Void
        @State private var hovering = false

        var body: some View {
            Button(action: action) {
                Circle()
                    .fill(color.swatch)
                    .overlay(Circle().strokeBorder(.black.opacity(0.15), lineWidth: 0.5))
                    .frame(width: 18, height: 18)
                    .padding(3)
                    .overlay(Circle().strokeBorder(on ? accent : .primary.opacity(hovering ? 0.25 : 0), lineWidth: 2))
                    .contentShape(Circle())
            }
            .buttonStyle(SquishButtonStyle(scale: 0.9))
            .onHover { hovering = $0 }
            .help(color.title)
            .accessibilityLabel(Text(color.title))
            .accessibilityAddTraits(on ? .isSelected : [])
        }
    }
}
