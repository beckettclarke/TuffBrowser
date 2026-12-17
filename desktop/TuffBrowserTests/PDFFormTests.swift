import PDFKit
import XCTest
@testable import Tuff

/// A PDF form filled in in Tuff's viewer: saving and opening elsewhere take what was typed, a
/// form left alone is handed on byte for byte, and a protected PDF stays protected.
final class PDFFormTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-pdfform-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    /// A one-page PDF with a text field ("name") and a checkbox ("agree").
    private func formPDF() -> Data {
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R] /NeedAppearances true /DA (/Helv 0 Tf 0 g) /DR << /Font << /Helv 6 0 R >> >> >> >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [4 0 R 5 0 R] /Contents 7 0 R /Resources << /Font << /Helv 6 0 R >> >> >>",
            "<< /Type /Annot /Subtype /Widget /FT /Tx /T (name) /Rect [100 600 400 630] /P 3 0 R /DA (/Helv 14 Tf 0 g) /F 4 >>",
            "<< /Type /Annot /Subtype /Widget /FT /Btn /T (agree) /Rect [100 500 130 530] /P 3 0 R /V /Off /AS /Off /F 4 >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "<< /Length 43 >>\nstream\nBT /Helv 18 Tf 100 700 Td (Form test) Tj ET\nendstream",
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

    private func viewer(for file: URL) -> PDFViewer {
        let viewer = PDFViewer(url: file, filename: "form.pdf", tab: nil)
        viewer.open(file: file)
        return viewer
    }

    private func currentFile(of viewer: PDFViewer) throws -> (URL, Bool) {
        let done = expectation(description: "file")
        var result: (URL, Bool)?
        viewer.withCurrentFile { file, written in
            result = (file, written)
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
        return try XCTUnwrap(result)
    }

    private func nameField(_ document: PDFDocument?) -> PDFAnnotation? {
        document?.page(at: 0)?.annotations.first { $0.fieldName == "name" }
    }

    func testAFilenameFromTheAddressStaysInItsFolder() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/files/..%2F..%2F..%2Fescape.pdf"))
        let name = PDFViewer.cleanFilename(nil, url: url, format: .pdf)
        XCTAssertFalse(name.contains("/"), name)
        XCTAssertFalse(name.hasPrefix("."), name)
        XCTAssertEqual(PDFFiles.directory.appendingPathComponent(name).deletingLastPathComponent().standardizedFileURL,
                       PDFFiles.directory.standardizedFileURL)
        XCTAssertEqual(PDFViewer.cleanFilename("Report: Q3.pdf", url: url, format: .pdf), "Report_ Q3.pdf")
    }

    func testUntouchedFormIsHandedOnAsItCame() throws {
        let file = folder.appendingPathComponent("form.pdf")
        try formPDF().write(to: file)
        let viewer = viewer(for: file)
        defer { viewer.close() }
        XCTAssertEqual(viewer.phase, .ready)
        viewer.willInteract()
        XCTAssertFalse(viewer.formChanged, "looking isn't filling in")
        let (handed, written) = try currentFile(of: viewer)
        XCTAssertFalse(written)
        XCTAssertEqual(handed, file)
        XCTAssertEqual(try Data(contentsOf: handed), try Data(contentsOf: file))
    }

    func testFilledInFormIsWrittenWithWhatWasTyped() throws {
        let file = folder.appendingPathComponent("form.pdf")
        try formPDF().write(to: file)
        let viewer = viewer(for: file)
        defer { viewer.close() }
        viewer.willInteract()
        try XCTUnwrap(nameField(viewer.document)).widgetStringValue = "Ada Lovelace"
        XCTAssertTrue(viewer.formChanged)
        let (handed, written) = try currentFile(of: viewer)
        XCTAssertTrue(written)
        XCTAssertNotEqual(handed, file)
        XCTAssertEqual(handed.lastPathComponent, "form.pdf")
        XCTAssertEqual(nameField(PDFDocument(url: handed))?.widgetStringValue, "Ada Lovelace")
        // The original is left as it was.
        XCTAssertEqual(try Data(contentsOf: file), formPDF())
        try? FileManager.default.removeItem(at: handed.deletingLastPathComponent())
    }

    func testProtectedFormStaysProtected() throws {
        let plain = folder.appendingPathComponent("plain.pdf")
        try formPDF().write(to: plain)
        let file = folder.appendingPathComponent("locked.pdf")
        // Form filling and low-quality printing only (PDFAccessPermissions is a plain enum).
        let permissions = PDFAccessPermissions.allowsFormFieldEntry.rawValue | PDFAccessPermissions.allowsLowQualityPrinting.rawValue
        XCTAssertTrue(try XCTUnwrap(PDFDocument(url: plain)).write(to: file, withOptions: [
            .userPasswordOption: "open sesame", .ownerPasswordOption: "owner secret",
            .accessPermissionsOption: NSNumber(value: permissions),
        ]))
        let viewer = viewer(for: file)
        defer { viewer.close() }
        XCTAssertEqual(viewer.phase, .locked)
        XCTAssertFalse(viewer.unlock(withPassword: "wrong"))
        XCTAssertTrue(viewer.unlock(withPassword: "open sesame"))
        viewer.willInteract()
        try XCTUnwrap(nameField(viewer.document)).widgetStringValue = "Grace Hopper"
        let (handed, written) = try currentFile(of: viewer)
        XCTAssertTrue(written)
        let copy = try XCTUnwrap(PDFDocument(url: handed))
        XCTAssertTrue(copy.isEncrypted)
        XCTAssertTrue(copy.isLocked, "still needs its password")
        XCTAssertFalse(copy.unlock(withPassword: "wrong"))
        XCTAssertTrue(copy.unlock(withPassword: "open sesame"))
        XCTAssertEqual(copy.permissionsStatus, .user, "the user password doesn't give the owner's rights")
        // The same restrictions: no copying, form filling and printing allowed.
        XCTAssertEqual(copy.accessPermissions.rawValue, try XCTUnwrap(viewer.document).accessPermissions.rawValue)
        XCTAssertFalse(copy.allowsCopying)
        XCTAssertTrue(copy.allowsFormFieldEntry)
        XCTAssertTrue(copy.allowsPrinting)
        XCTAssertEqual(nameField(copy)?.widgetStringValue, "Grace Hopper")
        try? FileManager.default.removeItem(at: handed.deletingLastPathComponent())
    }

    /// PDFKit still writes each permission the way `PDFViewer.permissionsToWrite` expects.
    func testWrittenPermissionsAreAsMeasured() throws {
        let plain = try XCTUnwrap(PDFDocument(data: formPDF()))
        for (permission, reported) in PDFViewer.writtenPermission {
            let file = folder.appendingPathComponent("p\(permission).pdf")
            XCTAssertTrue(plain.write(to: file, withOptions: [
                .userPasswordOption: "u", .ownerPasswordOption: "o", .accessPermissionsOption: NSNumber(value: permission),
            ]))
            let copy = try XCTUnwrap(PDFDocument(url: file))
            XCTAssertTrue(copy.unlock(withPassword: "u"))
            XCTAssertEqual(copy.accessPermissions.rawValue, reported, "permission \(permission)")
        }
    }
}
