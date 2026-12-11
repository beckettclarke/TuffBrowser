// A bare WKWebView host: the "pure WebKit" floor Tuff is compared against.
//
//   swiftc -O -swift-version 5 bare.swift -o bare
//
//   bare load <runs> <url>...          fresh web view per run; prints commit / finish / paint times
//   bare waitjs <timeout> <url> <js>   loads url, polls js until truthy, prints it (Speedometer etc.)
//
// Options (env): BARE_PERSISTENT=1 uses a persistent data store with its own identifier.
import AppKit
import WebKit

let args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 3 else { print("usage: bare load <runs> <url>... | bare waitjs <timeout> <url> <js>"); exit(2) }

let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "benchmark")

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1280, height: 860), styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
window.title = "bare"
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)

let store: WKWebsiteDataStore = ProcessInfo.processInfo.environment["BARE_PERSISTENT"] != nil
    ? WKWebsiteDataStore(forIdentifier: UUID(uuidString: "7A1E0B5C-1111-4222-8333-0123456789AB")!)
    : .nonPersistent()

/// CPU time (user + system, ms) a process has used so far.
func cpuMillis(of pid: pid_t) -> Double {
    var info = rusage_info_v2()
    let ok = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
    }
    guard ok == 0 else { return -1 }
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    let ticks = Double(info.ri_user_time + info.ri_system_time)
    return ticks * Double(timebase.numer) / Double(timebase.denom) / 1_000_000
}

func webProcessID(_ view: WKWebView) -> pid_t {
    (view.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value ?? 0
}

let metricsJS = """
(() => { const n = performance.getEntriesByType('navigation')[0] || {}; const p = performance.getEntriesByType('paint');
const f = p.find(e => e.name === 'first-contentful-paint');
return JSON.stringify({resp: Math.round(n.responseStart||0), dcl: Math.round(n.domContentLoadedEventEnd||0), load: Math.round(n.loadEventEnd||0), fcp: f ? Math.round(f.startTime) : null}) })()
"""

/// Extras added to every web view, to price Tuff's pieces one at a time.
var ruleLists: [WKContentRuleList] = []
var userScripts: [WKUserScript] = []

final class Runner: NSObject, WKNavigationDelegate {
    var view: WKWebView?
    var start: CFTimeInterval = 0
    var commit: CFTimeInterval = 0
    var onFinish: (() -> Void)?

    func makeView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.applicationNameForUserAgent = "Version/18.6 Safari/605.1.15"
        ruleLists.forEach(config.userContentController.add)
        userScripts.forEach(config.userContentController.addUserScript)
        let v = WKWebView(frame: window.contentView!.bounds, configuration: config)
        v.autoresizingMask = [.width, .height]
        v.navigationDelegate = self
        window.contentView!.subviews.forEach { $0.removeFromSuperview() }
        window.contentView!.addSubview(v)
        view = v
        return v
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { commit = CACurrentMediaTime() }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onFinish?() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { print("FAIL \(error.localizedDescription)"); onFinish?() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { print("FAILP \(error.localizedDescription)"); onFinish?() }
}

let runner = Runner()

func loadRuns(_ urls: [URL], runs: Int) {
    var queue: [(URL, Int)] = urls.flatMap { u in (0..<runs).map { (u, $0) } }
    func next() {
        guard !queue.isEmpty else { exit(0) }
        let (url, run) = queue.removeFirst()
        runner.start = CACurrentMediaTime()
        runner.commit = 0
        let view = runner.makeView()
        runner.onFinish = {
            let finish = CACurrentMediaTime()
            runner.onFinish = nil
            // Give paint entries a moment to land.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                view.evaluateJavaScript(metricsJS) { result, _ in
                    print(String(format: "load %@ run=%d commit=%.0f finish=%.0f cpu=%.0f page=%@",
                                 url.lastPathComponent.isEmpty ? (url.host ?? "") : url.lastPathComponent, run,
                                 (runner.commit - runner.start) * 1000, (finish - runner.start) * 1000,
                                 cpuMillis(of: webProcessID(view)), "\(result ?? "nil")"))
                    fflush(stdout)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { next() }
                }
            }
        }
        view.load(URLRequest(url: url))
    }
    next()
}

func waitJS(url: URL, js: String, timeout: Double) {
    let view = runner.makeView()
    let deadline = Date().addingTimeInterval(timeout)
    func poll() {
        view.evaluateJavaScript(js) { result, _ in
            let text = result.map { "\($0)" } ?? ""
            if !text.isEmpty, text != "0", text != "false", text != "<null>" {
                print("waitjs => \(text)"); fflush(stdout); exit(0)
            } else if Date() > deadline {
                print("waitjs timed out"); exit(1)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { poll() }
            }
        }
    }
    runner.onFinish = { runner.onFinish = nil; poll() }
    view.load(URLRequest(url: url))
}

func begin() {
    switch args[0] {
    case "load":
        loadRuns(args.dropFirst(2).compactMap { URL(string: $0) }, runs: Int(args[1]) ?? 3)
    case "waitjs":
        waitJS(url: URL(string: args[2])!, js: args[3], timeout: Double(args[1]) ?? 60)
    default:
        exit(2)
    }
}

// BARE_SCRIPTS="world:path,world:path" — user scripts at document start in every frame
// (world: page | iso). BARE_RULE_STORE + BARE_RULE_IDS — compiled content rule lists.
let env = ProcessInfo.processInfo.environment
let isoWorld = WKContentWorld.world(name: "Tuff")
for spec in (env["BARE_SCRIPTS"] ?? "").split(separator: ",") {
    let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
    guard parts.count == 2, let source = try? String(contentsOfFile: parts[1], encoding: .utf8) else { print("bad script \(spec)"); continue }
    userScripts.append(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: parts[0] == "page" ? .page : isoWorld))
}
// BARE_RULE_JSON="path,path" — content rule lists compiled from JSON at startup (temporary store).
let jsonLists = (env["BARE_RULE_JSON"] ?? "").split(separator: ",").map(String.init)
if !jsonLists.isEmpty {
    let temp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bare-rules-\(ProcessInfo.processInfo.processIdentifier)")
    let store = WKContentRuleListStore(url: temp)!
    var remaining = jsonLists.count
    var found: [Int: WKContentRuleList] = [:]
    for (i, path) in jsonLists.enumerated() {
        let source = (try? String(contentsOfFile: path, encoding: .utf8)) ?? "[]"
        store.compileContentRuleList(forIdentifier: "json\(i)", encodedContentRuleList: source) { list, error in
            if let list { found[i] = list } else { print("compile failed \(path): \(error?.localizedDescription ?? "")") }
            remaining -= 1
            if remaining == 0 {
                ruleLists = jsonLists.indices.compactMap { found[$0] }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { begin() }
            }
        }
    }
    app.run()
}
DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
    let ids = (env["BARE_RULE_IDS"] ?? "").split(separator: ",").map(String.init)
    guard let storePath = env["BARE_RULE_STORE"], !ids.isEmpty, let store = WKContentRuleListStore(url: URL(fileURLWithPath: storePath)) else { begin(); return }
    var remaining = ids.count
    var found: [String: WKContentRuleList] = [:]
    for id in ids {
        store.lookUpContentRuleList(forIdentifier: id) { list, error in
            if let list { found[id] = list } else { print("no list \(id): \(error?.localizedDescription ?? "")") }
            remaining -= 1
            if remaining == 0 { ruleLists = ids.compactMap { found[$0] }; begin() }
        }
    }
}
app.run()
