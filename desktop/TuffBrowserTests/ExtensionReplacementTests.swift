import XCTest
@testable import Tuff

final class ExtensionReplacementTests: XCTestCase {
    func testKeepOrRestoreEntirePackage() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        func package(_ name: String) throws -> URL {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: folder.appendingPathComponent("manifest.json"))
            return folder
        }
        let installed = try package("original")
        func contents() throws -> String {
            try String(contentsOf: installed.appendingPathComponent("manifest.json"), encoding: .utf8)
        }
        let attempt = try ExtensionReplacement(destination: installed, candidate: package("broken"))
        XCTAssertEqual(try contents(), "broken")
        try attempt.rollBack()
        XCTAssertEqual(try contents(), "original")
        let next = try ExtensionReplacement(destination: installed, candidate: package("working"))
        next.commit()
        XCTAssertEqual(try contents(), "working")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: root.path), ["original"])
    }
}
