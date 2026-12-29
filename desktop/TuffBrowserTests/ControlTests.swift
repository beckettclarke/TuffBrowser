import JavaScriptCore
import XCTest
@testable import Tuff

/// The `tuff` command: what each word needs, who may do it, and the way it reaches Tuff.
final class ControlTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("control-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func command(_ words: String...) throws -> ControlCommand {
        try ControlCommands.command(for: ControlRequest(words: words, folder: "/tmp", input: nil))
    }

    // MARK: Access

    func testOnlyLookingNeedsNoAsking() throws {
        for words in [["tabs"], ["shot"], ["logs", "abc"], ["settled", "abc"], ["trace", "abc", "start"], ["ext", "list"], ["ext", "logs", "x"]] {
            XCTAssertEqual(try ControlCommands.command(for: ControlRequest(words: words, folder: "/")).need, .look, "\(words)")
        }
        for words in [["open", "example.com"], ["go", "abc", "example.com"], ["close", "abc"], ["click", "abc", "#b"], ["type", "abc", "hi"], ["key", "abc", "Enter"],
                      ["upload", "abc", "#f", "a.txt"], ["eval", "abc", "1"], ["cdp", "abc", "Page.reload"], ["ext", "reload", "x"], ["ext", "install", "x"], ["ext", "panel", "x"]] {
            let command = try ControlCommands.command(for: ControlRequest(words: words, folder: "/"))
            XCTAssertEqual(command.need, .change, "\(words)")
            XCTAssertFalse(command.summary.isEmpty, "The card has to say what \(words) does")
        }
        XCTAssertEqual(try command("help").need, .nothing)
        for action in ["start", "stop", "status", "reset"] { XCTAssertEqual(try command("test", action).need, .testCopy) }
    }

    func testVerdicts() {
        for access in ControlAccess.allCases { XCTAssertEqual(ControlServer.verdict(on: .look, access: access), .allowed) }
        XCTAssertEqual(ControlServer.verdict(on: .change, access: .look), .refused)
        XCTAssertEqual(ControlServer.verdict(on: .change, access: .ask), .ask)
        XCTAssertEqual(ControlServer.verdict(on: .change, access: .full), .allowed)
    }

    func testQuestionsAreOnlyAnsweredInTheTestCopy() {
        XCTAssertThrowsError(try command("card", "yes"))
        XCTAssertThrowsError(try command("show"))
    }

    func testWrongWords() {
        for words in [["nonsense"], ["open"], ["go", "abc"], ["click", "abc"], ["upload", "abc", "#f"], ["cdp", "abc", "Page.reload", "[1]"], ["shot", "-o"],
                      ["settled", "abc", "--timeout", "soon"], ["trace", "abc", "pause"], ["test", "dance"], ["ext", "dance"]] {
            XCTAssertThrowsError(try ControlCommands.command(for: ControlRequest(words: words, folder: "/")), "\(words)")
        }
    }

    func testThePathIsFromWhereTheCommandRan() {
        let request = ControlRequest(words: [], folder: "/tmp/a b")
        XCTAssertEqual(request.path("../c.png"), "/tmp/c.png")
        XCTAssertEqual(request.path("/x/y.png"), "/x/y.png")
        XCTAssertEqual(request.path("~/y.png"), NSHomeDirectory() + "/y.png")
    }

    // MARK: Programs

    func testOffUntilTurnedOnAndAProgramCanBeForgotten() {
        let programs = ControlPrograms(folder: folder)
        XCTAssertEqual(programs.mode, .off)
        XCTAssertTrue(programs.programs.isEmpty)
        programs.allow(ControlProgram(id: "T/a", name: "A", path: "/a", access: nil))
        programs.allow(ControlProgram(id: "T/a", name: "A", path: "/a", access: .look))
        XCTAssertEqual(ControlPrograms(folder: folder).programs, [ControlProgram(id: "T/a", name: "A", path: "/a", access: .look)])
        programs.remove("T/a")
        XCTAssertTrue(ControlPrograms(folder: folder).programs.isEmpty)
    }

    func testACardTurnsTheSettingOnForThatProgramAlone() {
        func program(_ id: String, _ access: ControlAccess?) -> ControlProgram { ControlProgram(id: id, name: id, path: "/\(id)", access: access) }
        let programs = ControlPrograms(folder: folder)
        XCTAssertTrue(programs.asks)
        XCTAssertTrue(programs.needsAsking("a", forTestCopy: true))
        programs.letIn(program("a", nil))
        XCTAssertEqual(programs.mode, .test)
        XCTAssertFalse(programs.needsAsking("a", forTestCopy: true))
        XCTAssertTrue(programs.needsAsking("a", forTestCopy: false), "The test copy isn't this Tuff")
        programs.letIn(program("a", .full))
        XCTAssertEqual(programs.mode, .all)
        XCTAssertFalse(programs.needsAsking("a", forTestCopy: false))
        programs.letIn(program("b", nil))
        XCTAssertEqual(programs.mode, .all, "Asking for less doesn't turn the setting down")
        XCTAssertEqual(programs.program("a")?.access, .full)

        programs.setMode(.test)
        XCTAssertTrue(programs.needsAsking("a", forTestCopy: false))
        programs.letIn(program("b", .look))
        XCTAssertEqual(programs.program("a"), program("a", nil), "Full access from before doesn't come back with b's card")

        programs.setMode(.off)
        XCTAssertTrue(programs.needsAsking("a", forTestCopy: true))
        programs.letIn(program("b", .ask))
        XCTAssertEqual(programs.programs, [program("b", .ask)])
        programs.setAsks(false)
        XCTAssertFalse(ControlPrograms(folder: folder).asks)
    }

    func testAnUnknownAccessLetsNobodyIn() throws {
        try Data(#"{"mode":"all","programs":[{"id":"T/a","name":"A","path":"/a","access":"everything"}]}"#.utf8).write(to: folder.appendingPathComponent("control.json"))
        XCTAssertTrue(ControlPrograms(folder: folder).programs.isEmpty)
    }

    func testTheSettingIsNotInBackups() {
        XCTAssertFalse(BackupItem.allCases.flatMap(\.paths).contains { "\($0)".contains("control.json") || "\($0)".contains("Test Copy") })
    }

    // MARK: The command in the terminal's folders

    func testTheCommandInstallsItselfButTakesNothingOver() throws {
        let fm = FileManager.default
        let old = (ControlTool.tool, ControlTool.folders, ControlTool.ownFolder, ControlTool.isWanted)
        defer { (ControlTool.tool, ControlTool.folders, ControlTool.ownFolder, ControlTool.isWanted) = old }
        func app(_ name: String) throws -> URL {
            let helpers = folder.appendingPathComponent("\(name).app/Contents/Helpers", isDirectory: true)
            try fm.createDirectory(at: helpers, withIntermediateDirectories: true)
            try Data("tool".utf8).write(to: helpers.appendingPathComponent("tuff"))
            return helpers.appendingPathComponent("tuff")
        }
        let own = folder.appendingPathComponent("home/bin").path, link = own + "/tuff"
        ControlTool.tool = try app("Tuff")
        ControlTool.ownFolder = own
        ControlTool.folders = [folder.appendingPathComponent("missing").path, own]
        ControlTool.isWanted = false
        ControlTool.installIfWanted()
        XCTAssertNil(ControlTool.link, "The user turned it off")
        ControlTool.isWanted = true
        ControlTool.installIfWanted()
        XCTAssertEqual(ControlTool.link, link, "The folder is made if there is none")
        XCTAssertNil(ControlTool.remove())
        XCTAssertFalse(fm.fileExists(atPath: link))

        let other = try app("Other Tuff")
        try fm.createSymbolicLink(atPath: link, withDestinationPath: other.path)
        ControlTool.installIfWanted()
        XCTAssertNil(ControlTool.link, "Another Tuff's command that works stays")
        try fm.removeItem(at: other)
        ControlTool.installIfWanted()
        XCTAssertEqual(ControlTool.link, link, "One whose Tuff is gone doesn't")

        try fm.removeItem(atPath: link)
        try Data("mine".utf8).write(to: URL(fileURLWithPath: link))
        ControlTool.installIfWanted()
        XCTAssertNotNil(ControlTool.install())
        XCTAssertEqual(try String(contentsOfFile: link, encoding: .utf8), "mine", "Never another program of that name")
    }

    // MARK: The way there

    func testALineGoesThereAndBack() throws {
        let path = ControlAddress.socket(in: folder)
        XCTAssertNil(ControlAddress.open(path) { Darwin.connect($0, $1, $2) }, "Nobody listens yet")
        let listener = try XCTUnwrap(ControlAddress.open(path) { Darwin.bind($0, $1, $2) })
        XCTAssertEqual(Darwin.listen(listener, 1), 0)
        defer { close(listener); unlink(path) }
        let client = try XCTUnwrap(ControlAddress.open(path) { Darwin.connect($0, $1, $2) })
        let server = accept(listener, nil, nil)
        defer { close(client); close(server) }
        // More than a socket holds at once.
        let line = Data(repeating: 0x61, count: 3_000_000) + Data([0x0A])
        DispatchQueue.global().async { ControlAddress.send(line, to: client) }
        XCTAssertEqual(ControlAddress.receive(from: server, limit: 4_000_000), line)
        // Who is asking is this very program, or what macOS holds responsible for it.
        let caller = try XCTUnwrap(ControlCaller.program(on: server))
        XCTAssertFalse(caller.id.isEmpty)
        XCTAssertNil(caller.access)
        DispatchQueue.global().async { ControlAddress.send(line, to: client) }
        XCTAssertNil(ControlAddress.receive(from: server, limit: 1000), "Too long a line isn't read to its end")
    }

    func testADeepFolderHasAShortAddress() {
        let deep = URL(fileURLWithPath: "/" + String(repeating: "folder/", count: 30), isDirectory: true)
        let path = ControlAddress.socket(in: deep)
        XCTAssertLessThan(path.utf8.count, 104)
        XCTAssertEqual(path, ControlAddress.socket(in: deep))
        XCTAssertNotEqual(path, ControlAddress.socket(in: deep.appendingPathComponent("x")))
        XCTAssertTrue(ControlAddress.socket(in: URL(fileURLWithPath: "/tmp/short")).hasSuffix("/short/control.sock"))
    }

    // MARK: An extension's console

    func testAnExtensionsConsoleReachesTuff() throws {
        try Data(#"{"manifest_version":3,"name":"T","version":"1","background":{"service_worker":"w.js","type":"module"}}"#.utf8).write(to: folder.appendingPathComponent("manifest.json"))
        try Data("self.mine = 1;".utf8).write(to: folder.appendingPathComponent("w.js"))
        ExtensionCompat.patch(extensionAt: folder)
        ExtensionCompat.forwardConsole(extensionAt: folder)
        let worker = try String(contentsOf: folder.appendingPathComponent("w.js"), encoding: .utf8)
        XCTAssertTrue(worker.hasSuffix("self.mine = 1;"))
        let start = try XCTUnwrap(worker.range(of: "(() => {\n  const scope = globalThis;\n  if (scope.__tuffConsole"))
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("""
        var asked = [], heard = {}, printed = [];
        var location = { protocol: 'webkit-extension:' }, setInterval = () => 0, addEventListener = (type, f) => { heard[type] = f; };
        var chrome = { tabs: { create(o) { asked.push(o.url); } } };
        var console = {}; for (const l of ['log', 'info', 'warn', 'error', 'debug']) console[l] = (...a) => printed.push(a.length);
        """)
        context.evaluateScript(String(worker[start.lowerBound...]).replacingOccurrences(of: "self.mine", with: "globalThis.mine"))
        XCTAssertNil(context.exception)
        context.evaluateScript("console.warn('a', { b: 1 }); heard.unhandledrejection({ reason: new TypeError('no') });")
        XCTAssertEqual(context.objectForKeyedSubscript("printed").toArray() as? [Int], [2], "It still reaches the console itself")
        let asked = try XCTUnwrap(context.objectForKeyedSubscript("asked").toArray() as? [String])
        let said = try asked.map { try XCTUnwrap(URLComponents(string: $0)?.queryItems?.first?.value) }
        XCTAssertEqual(said.count, 2)
        XCTAssertTrue(said[0].contains(#""level":"warn""#) && said[0].contains(#"a {\"b\":1}"#), said[0])
        XCTAssertTrue(said[1].contains("TypeError: no"), said[1])
    }

    func testTraceEscapesWhatPagesSay() {
        let page = TracePage.html([["at": 1.0, "kind": "request", "name": "<script>x</script>", "ms": 4.0]], title: "<b>")
        XCTAssertFalse(page.contains("<script>") || page.contains("<title>Trace of <b>"))
    }
}
