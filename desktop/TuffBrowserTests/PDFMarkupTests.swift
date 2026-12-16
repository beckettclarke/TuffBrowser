import PDFKit
import XCTest
@testable import Tuff

/// Marks made in Tuff's PDF viewer: real annotations that come back from the written file, Undo
/// and Redo, a file on this Mac changed only when saved, and signed PDFs noticed.
final class PDFMarkupTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-pdfmarkup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    /// A one-page PDF with four lines of Helvetica text (and, `signed`, a form saying it holds signatures).
    static func textPDF(signed: Bool = false) -> Data {
        let lines = [
            "The quick brown fox jumps over the lazy dog.",
            "This is the second line of the first page.",
            "Tuff marks up PDFs with real annotations.",
        ]
        let body = "BT /F1 16 Tf 72 700 Td 22 TL " + lines.map { "(\($0)) Tj T*" }.joined(separator: " ") + " ET"
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R\(signed ? " /AcroForm << /Fields [] /SigFlags 3 >>" : "") >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
            "<< /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]
        var out = "%PDF-1.7\n"
        var offsets: [Int] = []
        for (i, object) in objects.enumerated() {
            offsets.append(out.utf8.count)
            out += "\(i + 1) 0 obj\n\(object)\nendobj\n"
        }
        let xref = out.utf8.count
        out += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for offset in offsets { out += String(format: "%010d 00000 n \n", offset) }
        out += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        return Data(out.utf8)
    }

    private func file(signed: Bool = false) throws -> URL {
        let file = folder.appendingPathComponent(signed ? "signed.pdf" : "text.pdf")
        try Self.textPDF(signed: signed).write(to: file)
        return file
    }

    /// `url`: where the viewer thinks the PDF came from (a web address unless given).
    private func viewer(for file: URL, url: URL? = nil) -> PDFViewer {
        let viewer = PDFViewer(url: url ?? URL(string: "https://example.com/text.pdf")!, filename: "text.pdf", tab: nil)
        viewer.open(file: file)
        return viewer
    }

    /// The text `from` (through `to`, if given) on the first page, as a selection.
    private func select(_ from: String, through to: String? = nil, in viewer: PDFViewer) throws -> PDFSelection {
        let page = try XCTUnwrap(viewer.document?.page(at: 0))
        let text = try XCTUnwrap(page.string) as NSString
        let start = text.range(of: from)
        XCTAssertNotEqual(start.location, NSNotFound, from)
        let end = to.map { text.range(of: $0) } ?? start
        return try XCTUnwrap(page.selection(for: NSRange(location: start.location, length: NSMaxRange(end) - start.location)))
    }

    private func written(by viewer: PDFViewer) throws -> URL {
        let done = expectation(description: "written")
        var result: URL?
        viewer.withCurrentFile { file, written in
            XCTAssertTrue(written)
            result = file
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
        return try XCTUnwrap(result)
    }

    private func assertColor(_ color: NSColor?, _ expected: NSColor, file: StaticString = #filePath, line: UInt = #line) {
        let a = color?.usingColorSpace(.sRGB), b = expected.usingColorSpace(.sRGB)
        XCTAssertNotNil(a, file: file, line: line)
        guard let a, let b else { return }
        XCTAssertEqual(a.redComponent, b.redComponent, accuracy: 0.02, file: file, line: line)
        XCTAssertEqual(a.greenComponent, b.greenComponent, accuracy: 0.02, file: file, line: line)
        XCTAssertEqual(a.blueComponent, b.blueComponent, accuracy: 0.02, file: file, line: line)
    }

    func testMarksAreWrittenAsAnnotationsAndReadBack() throws {
        let original = try file()
        let viewer = viewer(for: original)
        defer { viewer.close() }
        XCTAssertEqual(viewer.phase, .ready)
        XCTAssertFalse(viewer.hasUnsavedChanges)

        viewer.mark(try select("quick brown fox", in: viewer), style: .highlight, color: .yellow)
        // Across two lines: one annotation, a quadrilateral for each line.
        viewer.mark(try select("first page", through: "Tuff marks", in: viewer), style: .underline, color: .blue)
        viewer.mark(try select("real annotations", in: viewer), style: .strikeOut, color: .pink)
        XCTAssertTrue(viewer.hasUnsavedChanges)
        XCTAssertEqual(viewer.allMarks().count, 3)

        let copy = try written(by: viewer)
        defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
        let annotations = try XCTUnwrap(PDFDocument(url: copy)?.page(at: 0)?.annotations)
        let byType = Dictionary(grouping: annotations, by: { $0.type ?? "" })
        let highlight = try XCTUnwrap(byType["Highlight"]?.first)
        let underline = try XCTUnwrap(byType["Underline"]?.first)
        let strike = try XCTUnwrap(byType["StrikeOut"]?.first)
        XCTAssertEqual(annotations.count, 3)
        assertColor(highlight.color, MarkupColor.yellow.color(for: .highlight))
        assertColor(underline.color, MarkupColor.blue.color(for: .underline))
        assertColor(strike.color, MarkupColor.pink.color(for: .strikeOut))
        XCTAssertEqual(highlight.quadrilateralPoints?.count, 4)
        XCTAssertEqual(underline.quadrilateralPoints?.count, 8, "one quadrilateral per line")
        XCTAssertTrue(annotations.allSatisfy(\.shouldPrint), "marks print")
        // The marked words are under the highlight.
        let page = try XCTUnwrap(PDFDocument(url: copy)?.page(at: 0))
        XCTAssertEqual(page.selection(for: highlight.bounds.insetBy(dx: 1, dy: 3))?.string?.trimmed, "quick brown fox")
        // The PDF that was opened is untouched.
        XCTAssertEqual(try Data(contentsOf: original), Self.textPDF())
    }

    func testUndoRedoAndRemovingAMark() throws {
        let viewer = viewer(for: try file())
        defer { viewer.close() }
        let page = try XCTUnwrap(viewer.document?.page(at: 0))
        let mark = try XCTUnwrap(viewer.mark(try select("lazy dog", in: viewer)).first)
        XCTAssertEqual(page.annotations.count, 1)
        XCTAssertEqual(viewer.marks.undoActionName, viewer.markupStyle.title)

        viewer.undoMark()
        XCTAssertEqual(page.annotations.count, 0)
        XCTAssertFalse(viewer.hasUnsavedChanges, "undone back to how it opened")
        viewer.redoMark()
        XCTAssertEqual(page.annotations.count, 1)
        XCTAssertTrue(viewer.hasUnsavedChanges)

        viewer.removeMark(mark)
        XCTAssertEqual(page.annotations.count, 0)
        XCTAssertTrue(viewer.hasUnsavedChanges)
        XCTAssertTrue(viewer.marks.undoActionName.hasPrefix("Remove"))
        viewer.undoMark()
        XCTAssertEqual(page.annotations.count, 1)
        XCTAssertTrue(page.annotations.first === mark)

        viewer.forgetChanges()
        XCTAssertFalse(viewer.hasUnsavedChanges, "Don't Save lets them go")
    }

    func testLocalFileChangesOnlyWhenSaved() throws {
        let original = try file()
        let viewer = viewer(for: original, url: original)
        defer { viewer.close() }
        viewer.mark(try select("second line", in: viewer), style: .highlight, color: .green)
        XCTAssertEqual(try Data(contentsOf: original), Self.textPDF(), "marking alone doesn't touch the file")

        let saved = expectation(description: "saved")
        viewer.saveChanges { ok in
            XCTAssertTrue(ok)
            saved.fulfill()
        }
        wait(for: [saved], timeout: 20)
        XCTAssertFalse(viewer.hasUnsavedChanges)
        let marks = try XCTUnwrap(PDFDocument(url: original)?.page(at: 0)?.annotations)
        XCTAssertEqual(marks.map(\.type), ["Highlight"])
        assertColor(marks.first?.color, MarkupColor.green.color(for: .highlight))
        // The viewer reads the file just saved, marks and all.
        XCTAssertEqual(viewer.allMarks().count, 1)
        XCTAssertFalse(viewer.marks.canUndo)
    }

    func testExportedPagesAndPrintingKeepMarks() throws {
        let viewer = viewer(for: try file())
        defer { viewer.close() }
        viewer.mark(try select("quick brown fox", in: viewer))
        // Export Pages… copies pages into a document of their own.
        let output = PDFDocument()
        output.insert(try XCTUnwrap(viewer.document?.page(at: 0)?.copy() as? PDFPage), at: 0)
        let exported = folder.appendingPathComponent("export.pdf")
        XCTAssertTrue(output.write(to: exported))
        XCTAssertEqual(PDFDocument(url: exported)?.page(at: 0)?.annotations.map(\.type), ["Highlight"])
    }

    func testSignedPDFIsNoticed() throws {
        let signed = viewer(for: try file(signed: true))
        defer { signed.close() }
        XCTAssertTrue(signed.isSigned)
        let plain = viewer(for: try file())
        defer { plain.close() }
        XCTAssertFalse(plain.isSigned)
    }

    func testNotesAreAddedEditedDeletedWithUndoAndReadBack() throws {
        let viewer = viewer(for: try file())
        defer { viewer.close() }
        let page = try XCTUnwrap(viewer.document?.page(at: 0))
        let note = viewer.addNote("Check this before Friday", at: CGPoint(x: 100, y: 500), on: page)
        XCTAssertEqual(note.type, "FreeText")
        XCTAssertEqual(note.bounds.maxY, 500, accuracy: 0.5, "placed by its top left")
        XCTAssertTrue(viewer.hasUnsavedChanges)

        let small = note.bounds
        viewer.setNote(note, text: "A much longer note that has to wrap onto a second line at the very least")
        XCTAssertGreaterThan(note.bounds.height, small.height)
        viewer.undoMark()
        XCTAssertEqual(note.contents, "Check this before Friday")
        XCTAssertEqual(note.bounds, small)

        viewer.removeNote(note)
        XCTAssertTrue(viewer.allNotes().isEmpty)
        viewer.undoMark()
        XCTAssertEqual(viewer.allNotes().count, 1)

        // Near the page's edge it stays on the page.
        let edge = viewer.addNote("Edge", at: CGPoint(x: 600, y: 5), on: page)
        XCTAssertTrue(page.bounds(for: .cropBox).contains(edge.bounds))

        let copy = try written(by: viewer)
        defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
        let notes = try XCTUnwrap(PDFDocument(url: copy)?.page(at: 0)?.annotations).filter { $0.type == "FreeText" }
        XCTAssertEqual(Set(notes.compactMap(\.contents)), ["Check this before Friday", "Edge"])
        XCTAssertTrue(notes.allSatisfy(\.shouldPrint))
    }
}
