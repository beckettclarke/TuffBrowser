import AppKit
import IOKit.hid
import WebKit

/// Web Serial (`navigator.serial`) and WebHID (`navigator.hid`), which WebKit doesn't have:
/// flashing a Flipper Zero or an ESP32 from a web page, setting up a keyboard in NuPhyIO or VIA.
///
/// The page's side is `PageDevicesScript`, in main frames of secure pages. This side holds what
/// each page (or worker of a page) has open, and answers one message at a time. The script is in
/// the page's own world, so nothing it says is trusted beyond what the page could ask for anyway:
/// the origin comes from WebKit, each message is checked against the devices the user picked for
/// that site (`DevicePermissions`), and HID reports against the device's own descriptor and
/// WebHID's blocklist (`HIDAccess`).
///
/// Everything a page has open closes when it is left, reloaded, unloaded or crashes.
@MainActor
final class PageDevices {
    static let shared = PageDevices()
    nonisolated static let handlerName = "tuffDevices"

    typealias Reply = (_ value: Any?, _ error: Problem?) -> Void

    struct Problem: Error {
        let name: String
        let message: String
        static let lost = Problem(name: "NetworkError", message: "The device has been lost.")
        static let badRequest = Problem(name: "TypeError", message: "The request could not be understood.")
        static let closed = Problem(name: "InvalidStateError", message: "The port is closed.")
        static let notOpen = Problem(name: "InvalidStateError", message: "The device must be opened first.")
    }

    /// Picks a device for a site; nil when the user picked none. The tests answer it themselves.
    var choose: (_ request: DeviceChooser.Request, _ webView: WKWebView) async -> [AttachedDevice] = { request, webView in
        await DeviceChooser.shared.choose(request, for: webView)
    }

    private let registry = DeviceRegistry.shared
    private let permissions = DevicePermissions.shared

    /// One page's or worker's use of the APIs.
    private final class Context {
        weak var webView: WKWebView?
        let site: DevicePermissions.Site
        /// The page's numbers for devices, so it never sees macOS's own.
        var numbers: [UInt64: Int] = [:]
        var devices: [Int: AttachedDevice] = [:]
        var serial: [Int: SerialConnection] = [:]
        var hid: [Int: HIDConnection] = [:]
        /// Being opened now.
        var opening: Set<Int> = []
        var watching: [DeviceKind: Reply] = [:]
        var changes: [DeviceKind: [[String: Any]]] = [:]
        var watched: Set<DeviceKind> = []
        var gone = false

        init(webView: WKWebView, site: DevicePermissions.Site) {
            self.webView = webView
            self.site = site
        }

        func number(_ device: AttachedDevice) -> Int {
            if let number = numbers[device.id] { return number }
            let number = numbers.count + 1
            numbers[device.id] = number
            devices[number] = device
            return number
        }
    }

    private var contexts: [ObjectIdentifier: [String: Context]] = [:]

    private init() {
        registry.onChange = { device, attached in
            MainActor.assumeIsolated { PageDevices.shared.changed(device, attached: attached) }
        }
        permissions.onRevoke = {
            MainActor.assumeIsolated { PageDevices.shared.closeRevoked() }
        }
    }

    // MARK: The page's messages

    private static let userScript = WKUserScript(
        source: PageDevicesScript.source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page
    )
    private static let handler = Handler()

    nonisolated static func install(into controller: WKUserContentController) {
        MainActor.assumeIsolated {
            controller.addUserScript(userScript)
            controller.addScriptMessageHandler(handler, contentWorld: .page, name: handlerName)
        }
    }

    private final class Handler: NSObject, WKScriptMessageHandlerWithReply {
        func userContentController(
            _ controller: WKUserContentController, didReceive message: WKScriptMessage,
            replyHandler: @escaping (Any?, String?) -> Void
        ) {
            MainActor.assumeIsolated {
                PageDevices.shared.receive(message) { value, problem in
                    if let problem {
                        replyHandler(["error": [problem.name, problem.message]], nil)
                    } else {
                        replyHandler(value.map { ["value": $0] } ?? [String: Any](), nil)
                    }
                }
            }
        }
    }

    private func receive(_ message: WKScriptMessage, reply: @escaping Reply) {
        let origin = message.frameInfo.securityOrigin
        guard message.frameInfo.isMainFrame, Self.isSecure(origin), let webView = message.webView,
              let body = message.body as? [String: Any], let op = body["op"] as? String,
              let token = body["ctx"] as? String, token.count <= 64 else { return reply(nil, .badRequest) }
        let view = ObjectIdentifier(webView)
        if op == "gone" {
            if let context = contexts[view]?.removeValue(forKey: token) { end(context) }
            return reply(nil, nil)
        }
        let context: Context
        if let known = contexts[view]?[token], known.webView === webView {
            context = known
        } else {
            guard (contexts[view]?.count ?? 0) < 64 else { return reply(nil, .badRequest) }
            context = Context(webView: webView, site: Self.site(origin: origin, webView: webView))
            contexts[view, default: [:]][token] = context
        }
        perform(op, body, in: context, webView: webView, reply: reply)
    }

    private static func isSecure(_ origin: WKSecurityOrigin) -> Bool {
        origin.protocol.lowercased() == "https" || ["localhost", "127.0.0.1", "::1", "[::1]"].contains(origin.host.lowercased())
    }

    private static func site(origin: WKSecurityOrigin, webView: WKWebView) -> DevicePermissions.Site {
        let tab = (webView as? TuffWebView)?.tab, browser = tab?.browser
        let incognito = browser?.isPrivate ?? !webView.configuration.websiteDataStore.isPersistent
        let profileID = incognito ? nil : tab.flatMap { browser?.profile(containing: $0)?.id } ?? browser?.currentProfile.id
        return DevicePermissions.Site(origin: SitePermissions.origin(of: origin), profileID: profileID, incognito: incognito)
    }

    private func perform(_ op: String, _ body: [String: Any], in context: Context, webView: WKWebView, reply: @escaping Reply) {
        switch op {
        case "serial.list", "hid.list":
            let kind: DeviceKind = op == "serial.list" ? .serial : .hid
            reply(registry.attached(kind).filter { permissions.allows(context.site, $0) }.map { describe($0, in: context) }, nil)
        case "serial.watch", "hid.watch":
            let kind: DeviceKind = op == "serial.watch" ? .serial : .hid
            // Starts macOS telling Tuff about them.
            _ = registry.attached(kind)
            context.watched.insert(kind)
            context.watching.removeValue(forKey: kind)?([Any](), nil)
            context.watching[kind] = reply
            tell(context, kind)
        case "serial.request", "hid.request":
            request(op == "serial.request" ? .serial : .hid, body, in: context, webView: webView, reply: reply)
        default:
            guard let number = body["id"] as? Int, let device = context.devices[number] else { return reply(nil, .badRequest) }
            if op == "serial.forget" || op == "hid.forget" {
                permissions.revoke(context.site, device)
                return reply(nil, nil)
            }
            if device.kind == .serial {
                performSerial(op, body, number: number, device: device, in: context, reply: reply)
            } else {
                performHID(op, body, number: number, device: device, in: context, reply: reply)
            }
        }
    }

    private func describe(_ device: AttachedDevice, in context: Context) -> [String: Any] {
        var info: [String: Any] = ["id": context.number(device)]
        info["vendorId"] = device.vendorID
        info["productId"] = device.productID
        if let access = device.access {
            info["productName"] = device.name
            info["collections"] = access.collections.map(\.forPage)
        }
        return info
    }

    /// Calls `reply` on the main thread, unless the page has gone.
    private func onMain(_ context: Context, _ reply: @escaping Reply) -> Reply {
        { value, problem in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { context.gone ? reply(nil, .lost) : reply(value, problem) }
            }
        }
    }

    // MARK: Asking

    /// Sites can only ask in answer to a click or a key. They get the 5 seconds Chrome gives them:
    /// WebKit's own window is shorter, and Momentum's updater waits and loads code between the
    /// click and the question. The page's word (`active`) covers clicks that aren't mouse events,
    /// such as VoiceOver's.
    private static func isUserAsking(_ body: [String: Any], in webView: WKWebView) -> Bool {
        if body["active"] as? Bool == true { return true }
        guard let last = (webView as? TuffWebView)?.lastUserInteractionAt else { return false }
        return ProcessInfo.processInfo.systemUptime - last < 5
    }

    private func request(_ kind: DeviceKind, _ body: [String: Any], in context: Context, webView: WKWebView, reply: @escaping Reply) {
        guard Self.isUserAsking(body, in: webView) else {
            return reply(nil, Problem(name: "SecurityError", message: "Must be handling a user gesture to show a permission request."))
        }
        func filters(_ key: String) -> [DeviceFilter] { (body[key] as? [[String: Any]] ?? []).map(DeviceFilter.init) }
        let request = DeviceChooser.Request(
            kind: kind, site: context.site, filters: filters("filters"), exclusions: filters("exclusionFilters")
        )
        Task { @MainActor in
            let chosen = await choose(request, webView)
            guard !context.gone else { return reply(nil, .lost) }
            for device in chosen { permissions.grant(context.site, device) }
            if kind == .hid {
                // Picking none isn't an error in WebHID.
                reply(chosen.map { describe($0, in: context) }, nil)
            } else if let device = chosen.first {
                reply(describe(device, in: context), nil)
            } else {
                reply(nil, Problem(name: "NotFoundError", message: "No port selected by the user."))
            }
        }
    }

    // MARK: Serial

    private func performSerial(_ op: String, _ body: [String: Any], number: Int, device: AttachedDevice, in context: Context, reply: @escaping Reply) {
        if op == "serial.open" { return openSerial(body, number: number, device: device, in: context, reply: reply) }
        guard let connection = context.serial[number] else {
            return reply(nil, op == "serial.close" ? nil : .lost)
        }
        let answer = onMain(context, reply)
        let settle: (SerialConnection.Failure?) -> Void = { failure in
            switch failure {
            case nil: answer(nil, nil)
            case .aborted: answer(nil, Problem(name: "AbortError", message: "The write was aborted."))
            default: answer(nil, .lost)
            }
        }
        switch op {
        case "serial.read":
            let most = min(max(body["most"] as? Int ?? 4096, 1), 1 << 24)
            connection.read(most: most) { result in
                switch result {
                case .success(let data): answer(data?.base64EncodedString(), nil)
                case .failure: answer(nil, .lost)
                }
            }
        case "serial.write":
            guard let data = (body["data"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return reply(nil, .badRequest) }
            connection.write(data, reply: settle)
        case "serial.drain": connection.drain(reply: settle)
        case "serial.discard": connection.discardInput { answer(nil, nil) }
        case "serial.abort": connection.abortWrites { answer(nil, nil) }
        case "serial.signals":
            connection.signals { signals in
                guard let signals else { return answer(nil, Problem(name: "NetworkError", message: "Failed to get control signals.")) }
                answer([
                    "dataCarrierDetect": signals.carrierDetect, "clearToSend": signals.clearToSend,
                    "ringIndicator": signals.ringIndicator, "dataSetReady": signals.dataSetReady,
                ], nil)
            }
        case "serial.setSignals":
            let signals = body["signals"] as? [String: Bool] ?? [:]
            connection.setSignals(
                terminalReady: signals["dataTerminalReady"], requestToSend: signals["requestToSend"], breaking: signals["break"]
            ) { done in
                answer(nil, done ? nil : Problem(name: "NetworkError", message: "Failed to set control signals."))
            }
        case "serial.close":
            context.serial[number] = nil
            connection.close { answer(nil, nil) }
        default: reply(nil, .badRequest)
        }
    }

    private func openSerial(_ body: [String: Any], number: Int, device: AttachedDevice, in context: Context, reply: @escaping Reply) {
        let failed = Problem(name: "NetworkError", message: "Failed to open serial port.")
        guard permissions.allows(context.site, device), registry.device(device.id, kind: .serial) != nil,
              context.serial[number] == nil, context.opening.insert(number).inserted,
              let baudRate = body["baudRate"] as? Int, baudRate > 0 else { return reply(nil, failed) }
        let options = SerialConnection.Options(
            baudRate: baudRate, dataBits: body["dataBits"] as? Int ?? 8, stopBits: body["stopBits"] as? Int ?? 1,
            parity: (body["parity"] as? String).flatMap(SerialConnection.Options.Parity.init) ?? .none,
            hardwareFlow: body["hardwareFlow"] as? Bool ?? false
        )
        SerialConnection.open(path: device.path, options: options) { [permissions] result in
            MainActor.assumeIsolated {
                context.opening.remove(number)
                guard case .success(let connection) = result else { return reply(nil, failed) }
                // The page left, or the user took the device back, while it opened.
                guard !context.gone, permissions.allows(context.site, device) else {
                    connection.close {}
                    return reply(nil, failed)
                }
                context.serial[number] = connection
                reply(nil, nil)
            }
        }
    }

    // MARK: HID

    private func performHID(_ op: String, _ body: [String: Any], number: Int, device: AttachedDevice, in context: Context, reply: @escaping Reply) {
        if op == "hid.open" { return openHID(number: number, device: device, in: context, reply: reply) }
        guard let connection = context.hid[number] else {
            return reply(nil, op == "hid.close" ? nil : .notOpen)
        }
        let answer = onMain(context, reply)
        let id = UInt8(clamping: body["report"] as? Int ?? 0)
        switch op {
        case "hid.read":
            connection.read { inputs in
                answer(inputs?.map { [Int($0.id), $0.data.base64EncodedString()] as [Any] }, nil)
            }
        case "hid.send", "hid.sendFeature":
            guard let data = (body["data"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return reply(nil, .badRequest) }
            let feature = op == "hid.sendFeature"
            connection.send(feature ? .feature : .output, id: id, data: data) { sent in
                answer(nil, sent ? nil : Problem(name: "NotAllowedError", message: "Failed to write the \(feature ? "feature " : "")report."))
            }
        case "hid.feature":
            connection.feature(id: id) { data in
                answer(data?.base64EncodedString(), data == nil ? Problem(name: "NotAllowedError", message: "Failed to receive the feature report.") : nil)
            }
        case "hid.close":
            context.hid[number] = nil
            connection.close { answer(nil, nil) }
        default: reply(nil, .badRequest)
        }
    }

    private func openHID(number: Int, device: AttachedDevice, in context: Context, reply: @escaping Reply) {
        let failed = Problem(name: "NotAllowedError", message: "Failed to open the device.")
        guard permissions.allows(context.site, device), let access = device.access, registry.device(device.id, kind: .hid) != nil,
              context.hid[number] == nil, context.opening.insert(number).inserted else { return reply(nil, failed) }
        HIDConnection.open(id: device.id, access: access) { [weak self, permissions] result in
            MainActor.assumeIsolated {
                context.opening.remove(number)
                switch result {
                case .success(let connection):
                    guard !context.gone, permissions.allows(context.site, device) else {
                        connection.close()
                        return reply(nil, failed)
                    }
                    context.hid[number] = connection
                    reply(nil, nil)
                case .failure(let failure):
                    if failure == .needsInputMonitoring { self?.askForInputMonitoring(device, in: context) }
                    reply(nil, failed)
                }
            }
        }
    }

    /// A keyboard whose settings and keys share one interface: macOS only opens those to apps
    /// the user has allowed.
    private func askForInputMonitoring(_ device: AttachedDevice, in context: Context) {
        IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        (context.webView as? TuffWebView)?.tab?.browser?.show(Toast(
            symbol: "keyboard", text: "To connect to \(device.name), allow Tuff in System Settings → Privacy & Security → Input Monitoring", duration: 8
        ))
    }

    // MARK: Devices coming and going

    private func changed(_ device: AttachedDevice, attached: Bool) {
        for context in contexts.values.flatMap(\.values) where !context.gone {
            let allowed = permissions.allows(context.site, device)
            let number = context.numbers[device.id]
            if !attached, let number {
                context.serial[number]?.deviceGone()
                context.hid.removeValue(forKey: number)?.close()
            }
            if allowed, context.watched.contains(device.kind) {
                context.changes[device.kind, default: []].append(["attached": attached, "device": describe(device, in: context)])
                tell(context, device.kind)
            }
        }
        // Once for the whole device: a keyboard's interfaces go one by one, and each page
        // should hear about all of them.
        if !attached, !registry.attached(device.kind).contains(where: { $0.physicalID == device.physicalID }) {
            DispatchQueue.main.async { self.permissions.deviceGone(device) }
        }
        DeviceChooser.shared.refresh()
    }

    private func tell(_ context: Context, _ kind: DeviceKind) {
        guard let changes = context.changes[kind], !changes.isEmpty, let reply = context.watching.removeValue(forKey: kind) else { return }
        context.changes[kind] = nil
        reply(changes, nil)
    }

    // MARK: Ending

    /// The page was left, or its web view is going away.
    nonisolated static func pageGone(_ webView: WKWebView) {
        MainActor.assumeIsolated { shared.closeAll(in: webView) }
    }

    private func closeAll(in webView: WKWebView) {
        DeviceChooser.shared.pageGone(webView)
        for context in contexts.removeValue(forKey: ObjectIdentifier(webView))?.values.map({ $0 }) ?? [] { end(context) }
    }

    private func end(_ context: Context) {
        context.gone = true
        context.serial.values.forEach { $0.close {} }
        context.hid.values.forEach { $0.close() }
        context.serial = [:]
        context.hid = [:]
        context.watching.values.forEach { $0(nil, .lost) }
        context.watching = [:]
    }

    /// Closes what a page has open of devices it may no longer use.
    private func closeRevoked() {
        for context in contexts.values.flatMap(\.values) {
            for (number, connection) in context.serial {
                guard let device = context.devices[number], !permissions.allows(context.site, device) else { continue }
                // Kept until the page closes it, so its reads and writes end as if unplugged.
                connection.deviceGone()
            }
            for (number, connection) in context.hid {
                guard let device = context.devices[number], !permissions.allows(context.site, device) else { continue }
                context.hid[number] = nil
                connection.close()
            }
        }
    }

    /// Whether the page has a device open: unloading its tab could leave one half flashed.
    nonisolated static func isConnected(_ webView: WKWebView) -> Bool {
        MainActor.assumeIsolated {
            shared.contexts[ObjectIdentifier(webView)]?.values.contains { !$0.serial.isEmpty || !$0.hid.isEmpty } ?? false
        }
    }
}
