import AppKit
import CryptoKit
import WebKit

/// What `tuff <words>` does. Each command says what it needs, which `ControlServer` holds against the program's access before running it.
struct ControlCommand {
    enum Need { case nothing, look, change, testCopy }
    let need: Need
    /// For the card that asks: "Open example.com in a new tab".
    var summary = ""
    let run: @MainActor (ControlContext) async throws -> ControlReply
}

enum ControlCommands {
    static let help = """
    Controls the Tuff on this Mac.  tuff [-t] <command>   (-t: the test copy, not this Tuff)

      ask                               asks to be let in, if you aren’t yet (so does any other command)

    Test copy: a second Tuff with its own sign-ins, out of sight. It never takes the focus.
      test start | stop | show | hide | reset | status
    Tabs (a tab is the start of its id, or “current”)
      tabs [--json]                     every open tab
      open <address> [--background]     prints the new tab’s id
      go <tab> <address>    back | forward | reload | select | close <tab>
      shot <tab | panel:ext> [-o file] [--full]
      settled <tab> [--timeout ms] [--quiet ms]     waits until the page has nothing left to do
    Pages
      click <tab> <selector | x y>      type <tab> <text>      key <tab> <key>
      upload <tab> <selector> <file …>
      eval <tab | panel:ext> <script>   (“-” reads it from the input)
      cdp <tab> <Method> [json]         any DevTools command Tuff knows
      logs <tab>                        console, errors and failed requests since the last time
      trace <tab> start [--no-pictures] | stop [-o file.html | file.json]
    Extensions (by name or id)
      ext list                          with the build that is running
      ext reload <ext>                  returns once it’s ready
      ext logs <ext>                    errors and console of its background, panel and pages
      ext install <folder>    ext panel <ext> [close]
    Test copy only
      card [yes | no]                   the question on its screen
    """

    static func command(for request: ControlRequest) throws -> ControlCommand {
        var words = request.words
        func flag(_ name: String) -> Bool {
            guard let index = words.firstIndex(of: name) else { return false }
            words.remove(at: index)
            return true
        }
        func option(_ name: String) throws -> String? {
            guard let index = words.firstIndex(of: name) else { return nil }
            guard words.indices.contains(index + 1) else { throw ControlError("\(name) needs a value.") }
            words.remove(at: index)
            return words.remove(at: index)
        }
        func number(_ name: String) throws -> Double? {
            guard let text = try option(name) else { return nil }
            guard let value = Double(text), value.isFinite else { throw ControlError("\(name) needs a number.") }
            return value
        }
        func next(_ what: String) throws -> String {
            guard !words.isEmpty else { throw ControlError("Which \(what)? See: tuff help") }
            return words.removeFirst()
        }

        let name = words.isEmpty ? "help" : words.removeFirst()
        switch name {
        case "help", "-h", "--help":
            return ControlCommand(need: .nothing) { _ in ControlReply(text: help) }

        case "ask":
            return ControlCommand(need: .look) { context in
                ControlReply(text: TestCopy.isActive ? "You control the test copy." : "You’re let in: \(context.access.title). \(context.access.detail)")
            }

        case "test":
            let action = words.first ?? "status"
            guard !TestCopy.isActive else { throw ControlError("This is the test copy.") }
            switch action {
            case "start": return ControlCommand(need: .testCopy) { _ in ControlReply(text: try await TestCopy.start()) }
            case "stop": return ControlCommand(need: .testCopy) { _ in await TestCopy.stop(); return ControlReply(text: "The test copy has stopped.") }
            case "status": return ControlCommand(need: .testCopy) { _ in ControlReply(text: TestCopy.running == nil ? "The test copy isn’t running." : "The test copy is running.") }
            case "reset":
                return ControlCommand(need: .testCopy) { context in
                    let sure = await PromptPresenter.present(Prompt(
                        symbol: "trash", title: "Erase the test copy?", message: "\(context.program.name) asks for this. It removes the test copy’s tabs, sign-ins and extensions. Yours aren’t touched.",
                        confirmTitle: "Erase", destructive: true
                    ))
                    guard sure else { throw ControlError("You didn’t allow that.") }
                    await TestCopy.erase()
                    return ControlReply(text: "The test copy starts afresh next time.")
                }
            default: throw ControlError("tuff test start | stop | show | hide | reset | status")
            }

        case "show", "hide":
            guard TestCopy.isActive else { throw ControlError("Only the test copy can be hidden: tuff test \(name)") }
            return ControlCommand(need: .change) { _ in TestCopy.setShown(name == "show"); return ControlReply() }
        case "card":
            guard TestCopy.isActive else { throw ControlError("Only you answer questions in this Tuff.") }
            let answer = words.first
            return ControlCommand(need: .change) { _ in
                guard let card = PromptPresenter.showing else { return ControlReply(text: "No question on screen.") }
                switch answer {
                case "yes": PromptPresenter.resolve(true)
                case "no": PromptPresenter.resolve(false)
                default: break
                }
                return ControlReply(text: [card.title, card.subtitle, card.message].compactMap { $0 }.joined(separator: "\n"))
            }

        case "tabs":
            let json = flag("--json")
            return ControlCommand(need: .look) { context in try listTabs(context, json: json) }
        case "open":
            let background = flag("--background")
            let address = try url(next("address"))
            return ControlCommand(need: .change, summary: "Open \(short(address)) in a new tab.") { context in
                try checkAddress(address, context)
                let browser = BrowserState.active.isPrivate ? BrowserState.shared : BrowserState.active
                return ControlReply(text: id(browser.newTab(url: address, select: !background)))
            }
        case "go":
            let tab = try next("tab"), address = try url(next("address"))
            return ControlCommand(need: .change, summary: "Take a tab to \(short(address)).") { context in
                try checkAddress(address, context)
                try find(tab, context).load(address)
                return ControlReply()
            }
        case "back", "forward", "reload", "select", "close":
            let tab = try next("tab")
            let what = ["back": "Go back in", "forward": "Go forward in", "reload": "Reload", "select": "Switch to", "close": "Close"][name] ?? ""
            return ControlCommand(need: .change, summary: "\(what) \(describe(tab)).") { context in
                let tab = try find(tab, context)
                switch name {
                case "back": tab.goBack()
                case "forward": tab.goForward()
                case "reload": tab.reload()
                case "select": tab.browser?.select(tab)
                default: tab.browser?.close(tab)
                }
                return ControlReply()
            }

        case "shot":
            let output = try option("-o"), full = flag("--full")
            let target = words.first ?? "current"
            let path = request.path(output ?? "tuff-\(target.replacingOccurrences(of: ":", with: "-").replacingOccurrences(of: "/", with: "-")).png")
            let jpeg = ["jpg", "jpeg"].contains((path as NSString).pathExtension.lowercased())
            return ControlCommand(need: .look) { context in
                if target.hasPrefix("panel:") {
                    let image = try await panel(target).takeSnapshot(configuration: nil)
                    guard let data = ExtensionPageCapture.encode(image, scale: 2, jpeg: jpeg, quality: 90) else { throw ControlError("The picture couldn’t be made.") }
                    return ControlReply(file: (path, data))
                }
                let answer = try await cdp("Page.captureScreenshot", ["format": jpeg ? "jpeg" : "png", "captureBeyondViewport": full], find(target, context), context)
                guard let data = (answer["data"] as? String).flatMap({ Data(base64Encoded: $0) }) else { throw ControlError("The picture couldn’t be made.") }
                return ControlReply(file: (path, data))
            }
        case "settled":
            var params: [String: Any] = ["timeout": try number("--timeout") ?? 10_000]
            if let quiet = try number("--quiet") { params["quiet"] = quiet }
            let tab = try next("tab")
            return ControlCommand(need: .look) { context in
                let answer = try await cdp("Tuff.waitForSettled", params, find(tab, context), context)
                guard answer["settled"] as? Bool == true else {
                    let open = answer["requests"] as? [String] ?? []
                    throw ControlError("Still busy after \(answer["elapsed"] ?? 0) ms\(open.isEmpty ? "" : ", waiting for:\n" + open.joined(separator: "\n"))")
                }
                return ControlReply(text: "settled after \(Int(answer["elapsed"] as? Double ?? 0)) ms")
            }

        case "click":
            let tab = try next("tab"), first = try next("element")
            let point = words.first.flatMap(Double.init).flatMap { y in Double(first).map { ($0, y) } }
            return ControlCommand(need: .change, summary: "Click in \(describe(tab)).") { context in
                let tab = try find(tab, context)
                let (x, y) = if let point { point } else { try await middle(of: first, tab, context) }
                for type in ["mouseMoved", "mousePressed", "mouseReleased"] {
                    _ = try await cdp("Input.dispatchMouseEvent", ["type": type, "x": x, "y": y, "button": type == "mouseMoved" ? "none" : "left", "clickCount": 1], tab, context)
                }
                return ControlReply()
            }
        case "type":
            let tab = try next("tab"), text = words == ["-"] ? request.input ?? "" : words.joined(separator: " ")
            return ControlCommand(need: .change, summary: "Type in \(describe(tab)).") { context in
                _ = try await cdp("Input.insertText", ["text": text], find(tab, context), context)
                return ControlReply()
            }
        case "key":
            let tab = try next("tab"), key = try next("key")
            return ControlCommand(need: .change, summary: "Press \(key) in \(describe(tab)).") { context in
                let tab = try find(tab, context)
                let text = key == "Enter" ? "\r" : key.count == 1 ? key : nil
                var down: [String: Any] = ["type": text == nil ? "rawKeyDown" : "keyDown", "key": key]
                if let text { down["text"] = text }
                _ = try await cdp("Input.dispatchKeyEvent", down, tab, context)
                _ = try await cdp("Input.dispatchKeyEvent", ["type": "keyUp", "key": key], tab, context)
                return ControlReply()
            }
        case "upload":
            let tab = try next("tab"), selector = try next("element"), files = words.map(request.path)
            guard !files.isEmpty else { throw ControlError("Which file?") }
            return ControlCommand(need: .change, summary: "Upload \(files.map { ($0 as NSString).abbreviatingWithTildeInPath }.joined(separator: ", ")) in \(describe(tab)).") { context in
                let tab = try find(tab, context)
                let found = try await cdp("Runtime.evaluate", ["expression": "document.querySelector(\(quoted(selector)))", "returnByValue": false], tab, context)
                guard let object = (found["result"] as? [String: Any])?["objectId"] as? String else { throw ControlError("Nothing on the page matches \(selector).") }
                _ = try await cdp("DOM.setFileInputFiles", ["objectId": object, "files": files], tab, context)
                return ControlReply()
            }
        case "eval":
            let target = try next("tab"), script = words == ["-"] ? request.input ?? "" : words.joined(separator: " ")
            return ControlCommand(need: .change, summary: "Run a script in \(describe(target)).") { context in
                let answer: [String: Any]
                if target.hasPrefix("panel:") {
                    answer = ["result": ["value": try await panel(target).callAsyncJavaScript("return (\n\(script)\n);", arguments: [:], in: nil, contentWorld: .page) ?? NSNull()]]
                } else {
                    answer = try await cdp("Runtime.evaluate", ["expression": script, "returnByValue": true], find(target, context), context)
                }
                if let problem = (answer["exceptionDetails"] as? [String: Any])?["exception"] as? [String: Any] { throw ControlError(problem["description"] as? String ?? "The script failed.") }
                return ControlReply(text: written((answer["result"] as? [String: Any])?["value"]))
            }
        case "cdp":
            let tab = try next("tab"), method = try next("method"), text = words == ["-"] ? request.input ?? "" : words.joined(separator: " ")
            guard let params = text.isEmpty ? [:] : try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { throw ControlError("What the command takes has to be a JSON object.") }
            return ControlCommand(need: .change, summary: "Use the developer tools (\(method)) in \(describe(tab)).") { context in
                ControlReply(text: written(try await cdp(method, params, find(tab, context), context)))
            }
        case "logs":
            let tab = try next("tab")
            return ControlCommand(need: .look) { context in
                let tab = try find(tab, context), key = "tab \(tab.id)"
                let isNew = try await ExtensionDebugger.shared.listen(to: tab, program: context.program) { ControlLog.shared.add($0, level: $1, from: "page", to: key) }
                if isNew { return ControlReply(text: "Listening from now on. Ask again for what the page says.") }
                return ControlReply(text: ControlLog.shared.take(key))
            }
        case "trace":
            let output = try option("-o"), pictures = !flag("--no-pictures")
            let tab = try next("tab"), action = try next("action: start or stop")
            let path = request.path(output ?? "tuff-trace.html")
            guard ["start", "stop"].contains(action) else { throw ControlError("tuff trace <tab> start | stop") }
            return ControlCommand(need: .look) { context in
                let tab = try find(tab, context)
                if action == "start" {
                    _ = try await cdp("Tuff.startTrace", ["screenshots": pictures], tab, context)
                    return ControlReply(text: "Keeping a trace.")
                }
                let events = try await cdp("Tuff.stopTrace", [:], tab, context)["events"] as? [[String: Any]] ?? []
                let data = path.hasSuffix(".json") ? try JSONSerialization.data(withJSONObject: events) : Data(TracePage.html(events, title: tab.displayTitle).utf8)
                return ControlReply(text: "\(events.count) events", file: (path, data))
            }
        case "ext", "extension", "extensions":
            return try extensions(&words, request)
        default:
            throw ControlError("Tuff doesn’t know “\(name)”. See: tuff help")
        }
    }

    // MARK: Extensions

    private static func extensions(_ words: inout [String], _ request: ControlRequest) throws -> ControlCommand {
        let action = words.isEmpty ? "list" : words.removeFirst()
        let rest = words
        func record() throws -> ExtensionRecord {
            guard let name = rest.first else { throw ControlError("Which extension? See: tuff ext list") }
            return try findExtension(name)
        }
        switch action {
        case "list":
            return ControlCommand(need: .look) { _ in
                let manager = ExtensionManager.shared
                return ControlReply(text: manager.records.filter { !$0.isStaticTheme }.map { record in
                    let state = !record.enabled ? "off" : record.lastError.map { "failed: \($0)" } ?? (manager.contexts[record.id] == nil ? "not loaded" : "on")
                    return "\(record.id)  \(record.name) \(record.versionName ?? record.version)  \(state)" + (manager.builds[record.id].map { "  build \($0)" } ?? "")
                }.joined(separator: "\n"))
            }
        case "reload":
            let name = (try? record().name) ?? rest.first ?? ""
            return ControlCommand(need: .change, summary: "Reload the extension \(name).") { _ in
                let record = try record()
                guard record.enabled else { throw ControlError("\(record.name) is off.") }
                let start = Date()
                try await ExtensionManager.shared.reloadNow(id: record.id)
                let now = try findExtension(record.id)
                let build = ExtensionManager.shared.builds[record.id].map { ", build \($0)" } ?? ""
                return ControlReply(text: "\(now.name) \(now.versionName ?? now.version)\(build) is ready (\(Int(Date().timeIntervalSince(start) * 1000)) ms)")
            }
        case "logs", "errors":
            return ControlCommand(need: .look) { _ in
                let record = try record()
                var lines = [record.lastError.map { "couldn’t load: \($0)" }].compactMap { $0 }
                lines += ExtensionManager.shared.contexts[record.id]?.errors.map { "error  Tuff  \($0.localizedDescription)" } ?? []
                let said = ControlLog.shared.take("ext \(record.id)")
                if !said.isEmpty { lines.append(said) }
                if record.path == nil { lines.append("(Only extensions loaded from a folder pass on their console.)") }
                return ControlReply(text: lines.isEmpty ? "Nothing since the last time." : lines.joined(separator: "\n"))
            }
        case "install":
            guard let folder = rest.first.map(request.path) else { throw ControlError("Which folder?") }
            return ControlCommand(need: .change, summary: "Add the extension in \((folder as NSString).abbreviatingWithTildeInPath).") { context in
                let known = Set(ExtensionManager.shared.records.map(\.id))
                try await ExtensionManager.shared.performInstall(.folder(URL(fileURLWithPath: folder, isDirectory: true)), confirm: context.access != .full)
                let added = ExtensionManager.shared.records.filter { !known.contains($0.id) || $0.path == folder }
                return ControlReply(text: added.map { "\($0.id)  \($0.name)" }.joined(separator: "\n"))
            }
        case "panel":
            let closes = rest.dropFirst().first == "close"
            return ControlCommand(need: .change, summary: "\(closes ? "Close" : "Open") an extension’s side panel.") { _ in
                let record = try record()
                if closes { SidePanelManager.shared.close(record.id) } else if !SidePanelManager.shared.open(record.id) { throw ControlError("\(record.name) has no side panel here.") }
                return ControlReply()
            }
        default: throw ControlError("tuff ext list | reload | logs | install | panel")
        }
    }

    private static func findExtension(_ name: String) throws -> ExtensionRecord {
        let records = ExtensionManager.shared.records
        if let exact = records.first(where: { $0.id == name || $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) { return exact }
        let close = records.filter { $0.id.hasPrefix(name) || $0.name.localizedCaseInsensitiveContains(name) }
        guard let only = close.first, close.count == 1 else { throw ControlError(close.isEmpty ? "No extension called \(name)." : "Several extensions match \(name): \(close.map(\.name).joined(separator: ", "))") }
        return only
    }

    /// `panel:<extension>`, showing or kept running after it was closed.
    @MainActor private static func panel(_ target: String) throws -> WKWebView {
        let record = try findExtension(String(target.dropFirst("panel:".count)))
        guard let host = SidePanelManager.shared.page(of: record.id) else { throw ControlError("\(record.name)’s panel isn’t open. Open it with: tuff ext panel \"\(record.name)\"") }
        return host.webView
    }

    // MARK: Tabs

    static func id(_ tab: Tab) -> String { String(tab.id.uuidString.prefix(8)).lowercased() }

    /// Incognito and Tuff's own pages are only for full access.
    private static func windows(_ context: ControlContext) -> [BrowserState] { context.access == .full ? BrowserState.all : BrowserState.normalWindows }

    private static func find(_ text: String, _ context: ControlContext) throws -> Tab {
        let windows = windows(context)
        if text == "current" {
            guard let tab = (windows.first { $0 === BrowserState.active } ?? windows.first)?.selectedTab else { throw ControlError("No tab is showing.") }
            return tab
        }
        let found = windows.flatMap(\.allTabs).filter { $0.id.uuidString.lowercased().hasPrefix(text.lowercased()) }
        guard let tab = found.first, found.count == 1, text.count >= 3 else { throw ControlError("No tab \(text). See: tuff tabs") }
        return tab
    }

    private static func listTabs(_ context: ControlContext, json: Bool) throws -> ControlReply {
        var lines: [String] = [], objects: [[String: Any]] = []
        for (index, browser) in windows(context).enumerated() {
            for tab in browser.allTabs {
                let selected = browser.selectedTab === tab
                lines.append("\(id(tab)) \(selected ? "*" : " ") \(index + 1)  \(tab.displayTitle)  \(tab.url?.absoluteString ?? "")\(tab.isLoading ? "  (loading)" : "")")
                objects.append(["id": tab.id.uuidString.lowercased(), "title": tab.displayTitle, "url": tab.url?.absoluteString ?? "", "window": index + 1,
                                "selected": selected, "loading": tab.isLoading, "awake": tab.isAwake, "incognito": browser.isPrivate])
            }
        }
        return ControlReply(text: json ? written(objects) : lines.joined(separator: "\n"))
    }

    /// For the card, which shows before the command looks for its tab.
    private static func describe(_ text: String) -> String {
        if text.hasPrefix("panel:") { return "the side panel of \(text.dropFirst("panel:".count))" }
        let tab = text == "current" ? BrowserState.active.selectedTab : BrowserState.normalWindows.flatMap(\.allTabs).first { $0.id.uuidString.lowercased().hasPrefix(text.lowercased()) }
        guard let tab else { return "a tab" }
        return "“\(tab.displayTitle.prefix(60))”" + (tab.url?.host.map { " (\($0))" } ?? "")
    }

    private static func url(_ text: String) throws -> URL {
        let hasScheme = text.range(of: "^[a-zA-Z][a-zA-Z0-9+.-]*:(?![0-9])", options: .regularExpression) != nil
        let isLocal = text.hasPrefix("localhost") || text.hasPrefix("127.0.0.1") || text.hasPrefix("[::1]")
        guard let url = URL(string: hasScheme ? text : (isLocal ? "http://" : "https://") + text), url.scheme != nil else { throw ControlError("\(text) isn’t an address.") }
        return url
    }

    private static func checkAddress(_ url: URL, _ context: ControlContext) throws {
        let isPage = ExtensionDebugger.isNavigableURL(url)
        guard isPage || context.access == .full && url.scheme?.lowercased() != "javascript" else { throw ControlError("Only web addresses can be opened (\(url.scheme ?? "")).") }
    }

    private static func short(_ url: URL) -> String { String(url.absoluteString.prefix(120)) }

    // MARK: Pages

    @MainActor
    private static func cdp(_ method: String, _ params: [String: Any], _ tab: Tab, _ context: ControlContext) async throws -> [String: Any] {
        do {
            return try await ExtensionDebugger.shared.run(method, params, in: tab, program: context.program, limited: context.access != .full) as? [String: Any] ?? [:]
        } catch {
            // Errors come as Chrome's JSON.
            let object = (try? JSONSerialization.jsonObject(with: Data(error.localizedDescription.utf8))) as? [String: Any]
            throw ControlError([object?["message"] as? String, object?["data"] as? String].compactMap { $0 }.joined(separator: ": ").nonEmpty ?? error.localizedDescription)
        }
    }

    /// Where to click an element, once it's in view.
    @MainActor
    private static func middle(of selector: String, _ tab: Tab, _ context: ControlContext) async throws -> (Double, Double) {
        let script = """
        (() => { const el = document.querySelector(\(quoted(selector))); if (!el) return null;
          el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
          const r = el.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]; })()
        """
        let answer = try await cdp("Runtime.evaluate", ["expression": script, "returnByValue": true], tab, context)
        guard let point = (answer["result"] as? [String: Any])?["value"] as? [NSNumber], point.count == 2 else { throw ControlError("Nothing on the page matches \(selector).") }
        return (point[0].doubleValue, point[1].doubleValue)
    }

    private static func quoted(_ text: String) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: text, options: .fragmentsAllowed)) ?? Data("\"\"".utf8), as: UTF8.self)
    }

    static func written(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "null" }
        if let text = value as? String { return text }
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return "\(value)" }
        return String(decoding: data, as: UTF8.self)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
    var forHTML: String {
        replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}

/// What pages and extensions said, until a program asks for it.
final class ControlLog {
    static let shared = ControlLog()
    private var lines: [String: [String]] = [:]
    private let clock: DateFormatter = {
        let format = DateFormatter()
        format.dateFormat = "HH:mm:ss.SSS"
        return format
    }()

    func add(_ text: String, level: String, from source: String, to key: String) {
        var list = lines[key] ?? []
        list.append("\(clock.string(from: Date()))  \(level)  \(source)  \(text.prefix(4000))")
        if list.count > 1000 { list.removeFirst(list.count - 1000) }
        lines[key] = list
    }

    func take(_ key: String) -> String { (lines.removeValue(forKey: key) ?? []).joined(separator: "\n") }
}

/// A trace as a page to look at.
enum TracePage {
    static func html(_ events: [[String: Any]], title: String) -> String {
        let end = max(events.map { ($0["at"] as? Double ?? 0) + ($0["ms"] as? Double ?? 0) }.max() ?? 1, 1)
        let rows = events.map { event -> String in
            let at = event["at"] as? Double ?? 0, ms = event["ms"] as? Double, kind = event["kind"] as? String ?? ""
            if let jpeg = event["jpeg"] as? String {
                return "<div class=row><time>\(Int(at))</time><b>picture</b><img src=\"data:image/jpeg;base64,\(jpeg)\"></div>"
            }
            let bar = "<i style=\"left:\(at / end * 100)%;width:\(max((ms ?? 0) / end * 100, 0.15))%\"></i>"
            return "<div class=\"row \(kind)\"><time>\(Int(at))</time><b>\(kind)</b><span>\((event["name"] as? String ?? "").forHTML)<small>\((event["detail"] as? String ?? "").forHTML)</small></span><em>\(ms.map { "\(Int($0)) ms" } ?? "")</em><u>\(bar)</u></div>"
        }
        return """
        <!doctype html><meta charset="utf-8"><title>Trace of \(title.forHTML)</title><style>
        :root { color-scheme: light dark } body { font: 13px -apple-system, sans-serif; margin: 24px }
        .row { display: grid; grid-template-columns: 56px 70px minmax(0, 1fr) 70px 30%; gap: 10px; padding: 4px 0; border-top: 1px solid #8883 }
        time, em { color: GrayText; font-style: normal; text-align: right; font-variant-numeric: tabular-nums } b { font-weight: 500 }
        span { overflow-wrap: anywhere } small { color: GrayText; margin-left: 8px } img { grid-column: 3 / 6; width: 320px; border-radius: 6px }
        u { position: relative; text-decoration: none } i { position: absolute; top: 4px; height: 8px; border-radius: 4px; background: #8a8a8a }
        .action i { background: #2f7cf6 } .request i { background: #35a36b } .error i { background: #d9423a } .error span { color: #d9423a }
        </style><h1>\(title.forHTML)</h1><p>\(events.count) events in \(Int(end)) ms. Times are in ms from the start.</p>\(rows.joined(separator: "\n"))
        """
    }
}
