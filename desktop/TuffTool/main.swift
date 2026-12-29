import Foundation

// `tuff`: hands its words to the Tuff that is running (`ControlServer`) and prints the answer. What they mean is Tuff's to say
// (`ControlCommands`), so this stays the same from one version to the next.

func fail(_ text: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((text + "\n").utf8))
    exit(code)
}

var words = Array(CommandLine.arguments.dropFirst())
var testing = ProcessInfo.processInfo.environment["TUFF_TEST"] == "1"
if let first = words.first, first == "-t" || first == "--test" {
    testing = true
    words.removeFirst()
}
// Its window is its own to show.
if words.count == 2, words[0] == "test", ["show", "hide"].contains(words[1]) {
    testing = true
    words.removeFirst()
}
if words.isEmpty { words = ["help"] }

var folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(ControlAddress.folderName)
#if DEBUG
if let own = ProcessInfo.processInfo.environment["TUFF_DATA_DIR"] { folder = URL(fileURLWithPath: own, isDirectory: true) }
#endif
if testing { folder = ControlAddress.testData(in: folder) }

guard let descriptor = ControlAddress.open(ControlAddress.socket(in: folder), { connect($0, $1, $2) }) else {
    fail(testing
        ? "The test copy isn’t running. Start it with: tuff test start"
        : "Tuff isn’t listening. Open it if it’s closed. If it’s open, programs may not ask to be let in: see Settings → Advanced → Other programs.", code: 2)
}
var request: [String: Any] = ["words": words, "folder": FileManager.default.currentDirectoryPath]
if isatty(STDIN_FILENO) == 0, words.last == "-" {
    request["input"] = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
}
guard var data = try? JSONSerialization.data(withJSONObject: request) else { fail("That can’t be sent.") }
data.append(0x0A)
ControlAddress.send(data, to: descriptor)
guard let answer = ControlAddress.receive(from: descriptor, limit: 512 << 20), !answer.isEmpty,
      let object = try? JSONSerialization.jsonObject(with: answer) as? [String: Any] else { fail("Tuff didn’t answer.", code: 2) }
if let file = object["file"] as? String, let content = (object["data"] as? String).flatMap({ Data(base64Encoded: $0) }) {
    let url = URL(fileURLWithPath: file)
    do { try content.write(to: url) } catch { fail("Couldn’t save \(file): \(error.localizedDescription)") }
    print(url.path)
}
if let text = object["text"] as? String, !text.isEmpty { print(text) }
if let error = object["error"] as? String { fail(error) }
