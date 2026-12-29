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

    @MainActor
    func testRestoreCannotRestartWithoutResolvingPDFChangesInAnotherWindow() async throws {
        let state = BrowserState.makeWindow(from: .shared)
        defer { state.tearDownAll() }
        let url = try file()
        let tab = Tab(url: url)
        tab.browser = state
        state.currentSpace.tabs = [tab]
        state.currentSpace.selectedTabID = tab.id
        let viewer = viewer(for: url)
        tab.pdf = viewer
        viewer.tab = tab
        viewer.mark(try select("quick brown fox", in: viewer), style: .highlight, color: .yellow)
        // A card without a host window is answered as Cancel.
        let allowed = await BackupRestore.canRestart()
        XCTAssertFalse(allowed)
        XCTAssertTrue(viewer.hasUnsavedChanges)
        viewer.forgetChanges()
        let resolved = await BackupRestore.canRestart()
        XCTAssertTrue(resolved)
    }

    @MainActor
    func testCancellingFavouritePDFInAnotherWindowPreservesProfileEverywhere() async throws {
        let first = BrowserState.makeWindow(from: .shared)
        first.profiles = [Profile(name: "Work", icon: "star"), Profile(name: "Home", icon: "house")]
        first.currentSpace.profileID = first.profiles[0].id
        let second = BrowserState.makeWindow(from: first)
        defer { first.tearDownAll(); second.tearDownAll() }
        let url = try file()
        let tab = Tab(url: url)
        tab.browser = second
        second.profiles[0].favorites = [tab]
        second.currentSpace.selectedTabID = tab.id
        let viewer = viewer(for: url)
        tab.pdf = viewer
        viewer.tab = tab
        viewer.mark(try select("quick brown fox", in: viewer), style: .highlight, color: .yellow)
        let removed = await first.delete(first.profiles[0])
        XCTAssertFalse(removed)
        XCTAssertEqual(first.profiles.count, 2)
        XCTAssertEqual(second.profiles.count, 2)
        XCTAssertTrue(second.profiles[0].favorites.first === tab)
        XCTAssertTrue(viewer.hasUnsavedChanges)
    }

    @MainActor
    func testMovingSpaceToAnotherProfileAsksAboutEditedPDF() async throws {
        let window = BrowserState.makeWindow(from: .shared)
        defer { window.tearDownAll() }
        window.profiles = [Profile(name: "Work", icon: "star"), Profile(name: "Home", icon: "house")]
        let (work, home) = (window.profiles[0], window.profiles[1])
        let space = window.currentSpace
        space.profileID = work.id
        let url = try file()
        let tab = Tab(url: url)
        tab.browser = window
        space.tabs = [tab]
        space.selectedTabID = tab.id
        let viewer = viewer(for: url)
        tab.pdf = viewer
        viewer.tab = tab
        viewer.mark(try select("quick brown fox", in: viewer), style: .highlight, color: .yellow)
        // A card without a host window is answered as Cancel: the space stays put.
        window.setProfile(home, for: space)
        for _ in 0..<20 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(space.profileID, work.id)
        XCTAssertTrue(tab.pdf === viewer)
        XCTAssertTrue(viewer.hasUnsavedChanges)
        let other = window.addSpace(profileID: home.id, select: false)
        window.move(tab, to: .tabs, in: other)
        await Task.yield()
        XCTAssertTrue(space.containsTab(tab))
        XCTAssertFalse(other.containsTab(tab))
        let folder = window.addFolder(in: space, with: tab, interactive: false)
        window.move(folder, toSpace: other)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(space.folder(containing: tab) === folder)
        XCTAssertTrue(viewer.hasUnsavedChanges)
        // Nothing unsaved: it moves straight away.
        viewer.forgetChanges()
        window.setProfile(home, for: space)
        XCTAssertEqual(space.profileID, home.id)
    }

    @MainActor
    func testSpacesSyncProtectsEditedPDFsOnlyWhenAtRisk() throws {
        let window = BrowserState.makeWindow(from: .shared)
        defer { window.tearDownAll() }
        let profile = Profile(name: "Work", icon: "star")
        window.profiles = [profile]
        let space = window.currentSpace
        space.profileID = profile.id
        let url = try file()
        let tab = Tab(url: url)
        tab.browser = window
        space.tabs = [tab]
        let viewer = viewer(for: url)
        tab.pdf = viewer
        viewer.tab = tab
        viewer.mark(try select("quick brown fox", in: viewer), style: .highlight, color: .yellow)
        var plan = window.sidebarSnapshot()
        XCTAssertTrue(window.editedPDFsAtRisk(in: plan, includeTabs: true).isEmpty)
        plan.spaces.removeAll()
        XCTAssertTrue(window.editedPDFsAtRisk(in: plan, includeTabs: false).first === tab)
        tab.url = URL(string: "https://example.com/text.pdf")
        plan = window.sidebarSnapshot()
        plan.spaces[0].tabs = []
        XCTAssertTrue(window.editedPDFsAtRisk(in: plan, includeTabs: false).isEmpty)
        XCTAssertTrue(window.editedPDFsAtRisk(in: plan, includeTabs: true).first === tab)
        plan.spaces[0].profile = UUID()
        XCTAssertTrue(window.editedPDFsAtRisk(in: plan, includeTabs: false).first === tab)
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

    /// A copy saved with a mark, the mark undone and another made: as many changes as were saved,
    /// but not the ones that were.
    func testADifferentMarkAfterUndoingASavedOneIsUnsaved() throws {
        let viewer = viewer(for: try file())
        defer { viewer.close() }
        viewer.mark(try select("lazy dog", in: viewer))
        viewer.markSaved(edits: viewer.edits, form: nil)
        XCTAssertFalse(viewer.hasUnsavedChanges)
        viewer.undoMark()
        XCTAssertTrue(viewer.hasUnsavedChanges)
        viewer.redoMark()
        XCTAssertFalse(viewer.hasUnsavedChanges, "back to what was saved")
        viewer.undoMark()
        viewer.mark(try select("second line", in: viewer))
        XCTAssertTrue(viewer.hasUnsavedChanges)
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

/// Signatures: a picture on the page that is written into the PDF and moves with Undo, and the
/// saved one sealed on disk.
final class PDFSignatureTests: XCTestCase {
    private var folder: URL!
    private var savedFolder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-pdfsig-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        savedFolder = SavedSignature.folder
        SavedSignature.folder = folder
    }

    override func tearDown() {
        SavedSignature.folder = savedFolder
        try? FileManager.default.removeItem(at: folder)
    }

    private func signature() throws -> CGImage {
        let pad = SignaturePadModel()
        pad.strokes = [(0...60).map { CGPoint(x: 20 + Double($0) * 5, y: 70 - 25 * sin(Double($0) / 5)) }]
        return try XCTUnwrap(pad.image().flatMap(PDFSignature.normalized))
    }

    /// The share of dark pixels in `rect` of the page as drawn.
    private func ink(in rect: CGRect, of page: PDFPage) -> Double {
        let box = page.bounds(for: .mediaBox)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: Int(box.width), height: Int(box.height), bitsPerComponent: 8, bytesPerRow: 0,
                                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(.white)
        context.fill(box)
        page.draw(with: .mediaBox, to: context)
        let data = context.makeImage()!.dataProvider!.data! as Data
        var dark = 0, all = 0
        for y in Int(rect.minY)..<Int(rect.maxY) {
            for x in Int(rect.minX)..<Int(rect.maxX) {
                // Rows run from the top in the bitmap.
                let i = (Int(box.height) - 1 - y) * context.bytesPerRow + x * 4
                all += 1
                if data[i] < 128 && data[i + 1] < 128 && data[i + 2] < 160 { dark += 1 }
            }
        }
        return Double(dark) / Double(max(all, 1))
    }

    func testSignatureIsWrittenIntoThePDFAndMovesWithUndo() throws {
        let file = folder.appendingPathComponent("text.pdf")
        try PDFMarkupTests.textPDF().write(to: file)
        let viewer = PDFViewer(url: URL(string: "https://example.com/text.pdf")!, filename: "text.pdf", tab: nil)
        viewer.open(file: file)
        defer { viewer.close() }
        let stamp = try XCTUnwrap(viewer.placeSignature(try signature()))
        let placed = stamp.bounds
        XCTAssertEqual(placed.width, 160, accuracy: 0.5)
        XCTAssertTrue(viewer.hasUnsavedChanges)

        let moved = placed.offsetBy(dx: -40, dy: -200)
        viewer.setSignatureBounds(stamp, to: moved)
        XCTAssertEqual(viewer.marks.undoActionName, "Move Signature")
        viewer.undoMark()
        XCTAssertEqual(stamp.bounds, placed)
        viewer.redoMark()
        XCTAssertEqual(stamp.bounds, moved)

        let done = expectation(description: "written")
        var written: URL?
        viewer.withCurrentFile { url, _ in written = url; done.fulfill() }
        wait(for: [done], timeout: 20)
        let copy = try XCTUnwrap(written)
        defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
        let page = try XCTUnwrap(PDFDocument(url: copy)?.page(at: 0))
        let stamps = page.annotations.filter { $0.type == "Stamp" }
        XCTAssertEqual(stamps.count, 1)
        let back = stamps.first?.bounds ?? .zero
        XCTAssertEqual(back.minX, moved.minX, accuracy: 0.01)
        XCTAssertEqual(back.minY, moved.minY, accuracy: 0.01)
        XCTAssertEqual(back.width, moved.width, accuracy: 0.01)
        XCTAssertEqual(back.height, moved.height, accuracy: 0.01)
        XCTAssertTrue(stamps.first?.shouldPrint ?? false)
        // The picture itself is in the file: ink where the signature is, none where it was.
        XCTAssertGreaterThan(ink(in: moved, of: page), 0.02)
        XCTAssertEqual(ink(in: placed, of: page), 0, accuracy: 0.001)
    }

    func testSavedSignatureIsSealedAndDeletable() throws {
        XCTAssertFalse(SavedSignature.exists)
        let image = try signature()
        SavedSignature.save(image)
        XCTAssertTrue(SavedSignature.exists)
        let sealed = try Data(contentsOf: folder.appendingPathComponent("signature.sealed"))
        XCTAssertNil(NSImage(data: sealed), "not readable as a picture on disk")
        let attributes = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("signature.sealed").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let back = try XCTUnwrap(SavedSignature.load())
        XCTAssertEqual(back.width, image.width)
        XCTAssertEqual(back.height, image.height)

        SavedSignature.delete()
        XCTAssertFalse(SavedSignature.exists)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("signature.key").path))
        XCTAssertNil(SavedSignature.load())
    }

    func testPictureOfSignatureLosesItsPaper() throws {
        // Dark ink on off-white paper.
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: 400, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: 0.95, green: 0.94, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 200))
        context.setStrokeColor(CGColor(srgbRed: 0.05, green: 0.05, blue: 0.2, alpha: 1))
        context.setLineWidth(6)
        context.move(to: CGPoint(x: 100, y: 80))
        context.addLine(to: CGPoint(x: 300, y: 120))
        context.strokePath()
        let result = try XCTUnwrap(PDFSignature.fromPicture(context.makeImage()!))
        XCTAssertLessThan(result.width, 240, "cropped to the ink")
        let data = result.dataProvider!.data! as Data
        XCTAssertEqual(data[3], 0, "the paper's corner is see-through")
    }
}
