import AppKit
import IOKit.hid
import WebKit

/// Web Serial (`navigator.serial`), WebHID (`navigator.hid`), WebUSB (`navigator.usb`) and Web Bluetooth
/// (`navigator.bluetooth`, see `PageBluetooth`) and Web MIDI (`PageMIDI`), which WebKit doesn't have: flashing a Flipper Zero, an ESP32 or an Android phone from a web page,
/// setting up a keyboard in NuPhyIO or VIA.
///
/// The page's side is `PageDevicesScript`, in every frame of secure pages; `FramePolicy` says which
/// of them may use it, and what they get is the page's, as in Chrome. This side holds what
/// each page (or worker of a page) has open, and answers one message at a time. The script is in
/// the page's own world, so nothing it says is trusted beyond what the page could ask for anyway:
/// the origin comes from WebKit, each message is checked against the devices the user picked for
/// that site (`DevicePermissions`), and HID reports against the device's own descriptor and
/// WebHID's blocklist (`HIDAccess`), and USB transfers against the interfaces the page has claimed
/// (`USBConnection`).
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
    @MainActor private final class Context {
        weak var webView: WKWebView?
        /// Where the frame itself is from.
        let origin: String
        /// The site of the page it is in, whose devices it uses. Not known until a kind is allowed.
        var site: DevicePermissions.Site
        /// By the API's name in Permissions Policy.
        var allowed: [String: Bool] = [:]
        var deciding: [String: [(Bool) -> Void]] = [:]
        /// The page's numbers for devices, so it never sees macOS's own.
        var numbers: [UInt64: Int] = [:]
        var devices: [Int: AttachedDevice] = [:]
        var serial: [Int: SerialConnection] = [:]
        var hid: [Int: HIDConnection] = [:]
        var usb: [Int: USBConnection] = [:]
        lazy var bluetooth = PageBluetooth()
        lazy var midi = PageMIDI(site: site)
        /// Where the page it is in is from, once anything is allowed.
        var page: WKSecurityOrigin?
        /// Being opened now.
        var opening: Set<Int> = []
        var watching: [DeviceKind: Reply] = [:]
        var changes: [DeviceKind: [[String: Any]]] = [:]
        var watched: Set<DeviceKind> = []
        var gone = false
        /// An extension's worker, kept running while it has a device open.
        var keepsWorker = false

        init(webView: WKWebView, origin: String, site: DevicePermissions.Site) {
            self.webView = webView
            self.origin = origin
            self.site = site
        }

        func number(_ device: AttachedDevice) -> Int {
            if let number = numbers[device.id] { return number }
            // Never used twice, so what a page kept from before it was left means nothing to it
            // when the back button brings it back.
            PageDevices.lastNumber += 1
            let number = PageDevices.lastNumber
            numbers[device.id] = number
            devices[number] = device
            return number
        }
    }

    private var contexts: [ObjectIdentifier: [String: Context]] = [:]
    /// USB connections currently driving a `reset()`, so `returned(_:as:)` knows not to close them.
    private var resettingUSB: Set<ObjectIdentifier> = []
    nonisolated(unsafe) private static var lastNumber = 0

    private init() {
        registry.onChange = { device, attached in
            MainActor.assumeIsolated { PageDevices.shared.changed(device, attached: attached) }
        }
        registry.onReturn = { old, new in
            MainActor.assumeIsolated { PageDevices.shared.returned(old, as: new) }
        }
        permissions.onRevoke = {
            MainActor.assumeIsolated { PageDevices.shared.closeRevoked() }
        }
    }

    // MARK: The page's messages

    private static let userScript = ExtensionContentScripts.makeScript(
        source: PageDevicesScript.source, time: .atDocumentStart, mainFrameOnly: false,
        include: WebEngine.secureWebURLPatterns, exclude: [], world: .page
    )
    private static let extensionUserScript = WKUserScript(
        source: PageDevicesScript.source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page
    )
    private static let handler = Handler()

    /// Controllers already given the script (an extension's pages share one).
    private static let installed = NSHashTable<WKUserContentController>.weakObjects()

    nonisolated static func install(into controller: WKUserContentController, forExtension: Bool = false) {
        MainActor.assumeIsolated {
            guard !installed.contains(controller) else { return }
            installed.add(controller)
            controller.addUserScript(forExtension ? extensionUserScript : userScript)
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
        guard FramePolicy.isSecure(origin), let webView = message.webView,
              let body = message.body as? [String: Any], let op = body["op"] as? String,
              let token = body["ctx"] as? String, token.count <= 64 else { return reply(nil, .badRequest) }
        let view = ObjectIdentifier(webView)
        if op == "gone", token == "*", message.frameInfo.isMainFrame {
            closeAll(in: view)
            return reply(nil, nil)
        }
        if op == "gone" {
            if let context = contexts[view]?.removeValue(forKey: token) { end(context) }
            return reply(nil, nil)
        }
        let context: Context
        if let known = contexts[view]?[token], known.webView === webView {
            guard known.origin == origin.webOrigin else { return reply(nil, .badRequest) }
            context = known
        } else {
            guard (contexts[view]?.count ?? 0) < 64 else { return reply(nil, .badRequest) }
            context = Context(webView: webView, origin: origin.webOrigin, site: Self.site(origin: origin, webView: webView))
            contexts[view, default: [:]][token] = context
            Ending.watch(webView)
        }
        // `serial.open`: which API, and what it wants.
        let words = op.split(separator: ".").map(String.init)
        guard words.count == 2, let feature = words.first, DeviceKind(rawValue: feature) != nil || ["bluetooth", "midi"].contains(feature) else { return reply(nil, .badRequest) }
        decide(feature, for: message.frameInfo, in: context, webView: webView) { [self] allowed in
            guard !context.gone else { return reply(nil, .lost) }
            // The one question that isn't refused.
            if op == "bluetooth.availability" { return reply(allowed && PageBluetooth.isAvailable, nil) }
            guard allowed else {
                if op == "midi.state" { return reply("denied", nil) }
                if feature == "midi" { return reply(nil, Problem(name: "SecurityError", message: "Midi has been disabled in this document by permissions policy.")) }
                return reply(nil, Problem(name: "SecurityError", message: "Access to the feature \"\(feature)\" is disallowed by permissions policy."))
            }
            if let kind = DeviceKind(rawValue: feature) {
                perform(op, words[1], kind, body, frame: message.frameInfo, in: context, webView: webView, reply: reply)
            } else if feature == "midi" {
                performMIDI(words[1], body, in: context, webView: webView, reply: reply)
            } else if words[1] == "request" {
                requestBluetooth(body, frame: message.frameInfo, in: context, webView: webView, reply: reply)
            } else {
                context.bluetooth.perform(words[1], body, site: context.site, reply: onMain(context, reply))
            }
        }
    }

    /// Whether the frame may use an API: worked out once, the first time it does.
    private func decide(_ feature: String, for frame: WKFrameInfo, in context: Context, webView: WKWebView, then: @escaping (Bool) -> Void) {
        if let known = context.allowed[feature] { return then(known) }
        context.deciding[feature, default: []].append(then)
        guard context.deciding[feature]?.count == 1 else { return }
        FramePolicy.site(allowing: feature, in: frame, of: webView) { page in
            if let page { (context.site, context.page) = (Self.site(origin: page, webView: webView), page) }
            context.allowed[feature] = page != nil
            context.deciding.removeValue(forKey: feature)?.forEach { $0(page != nil) }
        }
    }

    private static func site(origin: WKSecurityOrigin, webView: WKWebView) -> DevicePermissions.Site {
        let tab = (webView as? TuffWebView)?.tab, browser = tab?.browser
        let incognito = browser?.isPrivate ?? !webView.configuration.websiteDataStore.isPersistent
        // An extension's popup or side panel is in no tab.
        let profileID = incognito ? nil : tab == nil ? BrowserState.shared.currentProfile.id : tab.flatMap { browser?.profile(containing: $0)?.id } ?? browser?.currentProfile.id
        return DevicePermissions.Site(origin: SitePermissions.origin(of: origin), profileID: profileID, incognito: incognito)
    }

    private func perform(
        _ op: String, _ what: String, _ kind: DeviceKind, _ body: [String: Any], frame: WKFrameInfo, in context: Context, webView: WKWebView, reply: @escaping Reply
    ) {
        switch what {
        case "list":
            if kind == .serial, permissions.hasBluetoothPort(context.site), BluetoothPorts.source.isAllowed { registry.lookForBluetoothPorts() }
            reply(registry.attached(kind).filter { permissions.allows(context.site, $0) }.map { describe($0, in: context) }, nil)
        case "watch":
            // Starts macOS telling Tuff about them.
            _ = registry.attached(kind)
            context.watched.insert(kind)
            context.watching.removeValue(forKey: kind)?([Any](), nil)
            context.watching[kind] = reply
            tell(context, kind)
        case "request":
            request(kind, body, frame: frame, in: context, webView: webView, reply: reply)
        default:
            guard let number = body["id"] as? Int, let device = context.devices[number], device.kind == kind else { return reply(nil, .badRequest) }
            if what == "forget" {
                let closingSerial = kind == .serial ? context.serial.removeValue(forKey: number) : nil
                permissions.revoke(context.site, device)
                if let closingSerial {
                    let answer = onMain(context, reply)
                    closingSerial.close { answer(nil, nil) }
                } else {
                    reply(nil, nil)
                }
                return
            }
            switch kind {
            case .serial: performSerial(op, body, number: number, device: device, in: context, reply: reply)
            case .hid: performHID(op, body, number: number, device: device, in: context, reply: reply)
            case .usb: performUSB(what, body, number: number, device: device, in: context, reply: reply)
            }
        }
    }

    private func describe(_ device: AttachedDevice, in context: Context) -> [String: Any] {
        var info: [String: Any] = ["id": context.number(device)]
        info["vendorId"] = device.vendorID
        info["productId"] = device.productID
        if let port = device.bluetooth {
            info["service"] = port.service
            info["connected"] = port.isConnected
        }
        if let access = device.access {
            info["productName"] = device.name
            info["collections"] = access.collections.map(\.forPage)
        }
        if let usb = device.usb {
            info.merge(usb.forPage) { $1 }
            info["productName"] = device.name
            info["serialNumber"] = device.serialNumber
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

    /// Override for tests that run in a plain `WKWebView` without real input events.
    var isUserAskingOverride: ((WKWebView) -> Bool)?

    /// Sites can only ask in answer to a click or a key. They get the 5 seconds Chrome gives them:
    /// WebKit's own window is shorter, and Momentum's updater waits and loads code between the
    /// click and the question. When no recent mouse/key event was recorded (e.g. VoiceOver), check
    /// `navigator.userActivation.isActive` in Tuff's isolated `WebEngine.scriptWorld` so page JS
    /// cannot spoof it.
    private func isUserAsking(in frame: WKFrameInfo, of webView: WKWebView) async -> Bool {
        if let override = isUserAskingOverride { return override(webView) }
        if let last = (webView as? TuffWebView)?.lastUserInteractionAt, last > 0,
           ProcessInfo.processInfo.systemUptime - last < 5 {
            return true
        }
        let active = try? await webView.callAsyncJavaScript(
            "return Boolean(navigator.userActivation && navigator.userActivation.isActive);",
            arguments: [:], in: frame, contentWorld: WebEngine.scriptWorld
        ) as? Bool
        return active == true
    }

    private static let notAsked = Problem(name: "SecurityError", message: "Must be handling a user gesture to show a permission request.")

    private func request(_ kind: DeviceKind, _ body: [String: Any], frame: WKFrameInfo, in context: Context, webView: WKWebView, reply: @escaping Reply) {
        func filters(_ key: String) -> [DeviceFilter] { (body[key] as? [[String: Any]] ?? []).map(DeviceFilter.init) }
        let request = DeviceChooser.Request(
            kind: kind, site: context.site, filters: filters("filters"), exclusions: filters("exclusionFilters"),
            services: Set(body["services"] as? [String] ?? [])
        )
        Task { @MainActor in
            guard await isUserAsking(in: frame, of: webView) else { return reply(nil, Self.notAsked) }
            guard !context.gone else { return reply(nil, .lost) }
            let chosen = await choose(request, webView)
            guard !context.gone else { return reply(nil, .lost) }
            for device in chosen { permissions.grant(context.site, device) }
            if kind == .hid {
                // Picking none isn't an error in WebHID.
                reply(chosen.map { describe($0, in: context) }, nil)
            } else if let device = chosen.first {
                reply(describe(device, in: context), nil)
            } else {
                reply(nil, Problem(name: "NotFoundError", message: kind == .usb ? "No device selected." : "No port selected by the user."))
            }
        }
    }

    private func requestBluetooth(_ body: [String: Any], frame: WKFrameInfo, in context: Context, webView: WKWebView, reply: @escaping Reply) {
        Task { @MainActor in
            guard await isUserAsking(in: frame, of: webView) else { return reply(nil, Self.notAsked) }
            guard !context.gone else { return reply(nil, .lost) }
            // The script found something wrong with them, and says what once it knows it may ask.
            guard let options = body["options"] as? [String: Any] else { return reply(nil, nil) }
            guard let search = BluetoothSearch(options) else { return reply(nil, .badRequest) }
            guard !search.isBlocked else {
                return reply(nil, Problem(name: "SecurityError", message: "requestDevice() called with a filter containing a blocklisted UUID or manufacturer data. https://goo.gl/4NeimX"))
            }
            let chosen = await PageBluetooth.choose(search, context.site, webView)
            guard !context.gone else { return reply(nil, .lost) }
            guard let chosen else { return reply(nil, Problem(name: "NotFoundError", message: "User cancelled the requestDevice() chooser.")) }
            let grant = BluetoothGrants.shared.add(chosen, services: search.services, for: context.site)
            var info: [String: Any] = ["id": grant.id]
            info["name"] = grant.name
            reply(info, nil)
        }
    }

    // MARK: MIDI

    /// Allowed per site, like the camera: a site sees every instrument, so there is none to pick.
    private func performMIDI(_ what: String, _ body: [String: Any], in context: Context, webView: WKWebView, reply: @escaping Reply) {
        let site = context.site
        func known() -> Bool? {
            SitePermissions.shared.decision(origin: site.origin, kind: .midi, profileID: site.profileID, incognito: site.incognito)
        }
        switch what {
        case "state": reply(known().map { $0 ? "granted" : "denied" } ?? "prompt", nil)
        case "request":
            let answered: (Bool) -> Void = { allowed in
                guard !context.gone else { return reply(nil, .lost) }
                guard allowed else { return reply(nil, Problem(name: "NotAllowedError", message: "Permission to use Web MIDI API was not granted.")) }
                context.midi.start(body, reply: self.onMain(context, reply))
            }
            if context.allowed["midi"] == true, context.midi.isStarted { return answered(true) }
            askForMIDI(context, webView, answered)
        default: context.midi.perform(what, body, reply: reply)
        }
    }

    /// Asks the user, or answers as they did before. The tests answer it themselves.
    var allowMIDI: ((_ site: DevicePermissions.Site) -> Bool)?

    private func askForMIDI(_ context: Context, _ webView: WKWebView, _ answer: @escaping (Bool) -> Void) {
        if let allowMIDI { return answer(allowMIDI(context.site)) }
        guard let page = context.page else { return answer(false) }
        if let tab = (webView as? TuffWebView)?.tab {
            tab.askPermission(origin: page, kind: .midi) { answer($0 == true) }
        } else if let panel = webView.uiDelegate as? SidePanelHost {
            panel.askPermission(origin: page, kind: .midi, then: answer)
        } else {
            answer(SitePermissions.shared.decision(origin: context.site.origin, kind: .midi, profileID: context.site.profileID, incognito: context.site.incognito) == true)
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
        if let existing = context.serial[number], !existing.isAlive {
            context.serial[number] = nil
            existing.close {}
        }
        guard permissions.allows(context.site, device), registry.device(device.id, kind: .serial) != nil,
              context.serial[number] == nil, context.opening.insert(number).inserted,
              let baudRate = body["baudRate"] as? Int, baudRate > 0 else { return reply(nil, failed) }
        let options = SerialConnection.Options(
            baudRate: baudRate, dataBits: body["dataBits"] as? Int ?? 8, stopBits: body["stopBits"] as? Int ?? 1,
            parity: (body["parity"] as? String).flatMap(SerialConnection.Options.Parity.init) ?? .none,
            hardwareFlow: body["hardwareFlow"] as? Bool ?? false
        )
        let opened: (Result<SerialConnection, SerialConnection.Failure>) -> Void = { [registry, permissions] result in
            MainActor.assumeIsolated {
                context.opening.remove(number)
                guard case .success(let connection) = result else { return reply(nil, failed) }
                // The page left, the device unplugged, or the user took it back while it opened.
                guard !context.gone, permissions.allows(context.site, device), registry.device(device.id, kind: .serial) != nil else {
                    connection.close {}
                    return reply(nil, failed)
                }
                context.serial[number] = connection
                reply(nil, nil)
            }
        }
        if let port = device.bluetooth {
            BluetoothPorts.shared.open(port, done: opened)
        } else {
            SerialConnection.open(path: device.path, options: options, done: opened)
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
        HIDConnection.open(id: device.id, access: access) { [weak self, registry, permissions] result in
            MainActor.assumeIsolated {
                context.opening.remove(number)
                switch result {
                case .success(let connection):
                    guard !context.gone, permissions.allows(context.site, device), registry.device(device.id, kind: .hid) != nil else {
                        connection.close()
                        return reply(nil, failed)
                    }
                    context.hid[number] = connection
                    PageDevices.shared.keepWorkerAwake(context)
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

    // MARK: USB

    private func performUSB(_ op: String, _ body: [String: Any], number: Int, device: AttachedDevice, in context: Context, reply: @escaping Reply) {
        if op == "open" { return openUSB(number: number, device: device, in: context, reply: reply) }
        guard let connection = context.usb[number] else {
            return reply(nil, op == "close" ? nil : registry.device(device.id, kind: .usb) == nil ? .disconnected : .usbNotOpen)
        }
        let answer = onMain(context, reply)
        let settle: (Problem?) -> Void = { answer(nil, $0) }
        let interface = body["interface"] as? Int ?? -1
        let endpoint = UInt8(clamping: body["endpoint"] as? Int ?? 0)
        let length = body["length"] as? Int
        var data = Data()
        if let text = body["data"] as? String {
            guard let decoded = Data(base64Encoded: text) else { return reply(nil, .badRequest) }
            data = decoded
        }
        // How it went, then what came in or how much went out.
        func finish(incoming: Bool) -> (USBOutcome?, Problem?) -> Void {
            { outcome, problem in
                answer(outcome.map {
                    ["\($0.status)", incoming ? $0.data.base64EncodedString() : $0.count, $0.packets.map { ["\($0.status)", $0.count] as [Any] }] as [Any]
                }, problem)
            }
        }
        switch op {
        case "configure": connection.configure(body["value"] as? Int ?? -1, reply: settle)
        case "claim": connection.claim(interface, reply: settle)
        case "release": connection.release(interface, reply: settle)
        case "select": connection.select(interface, alternate: body["alternate"] as? Int ?? -1, reply: settle)
        case "clearHalt": connection.clearHalt(endpoint, reply: settle)
        case "transfer":
            connection.transfer(endpoint, data: data, length: length ?? 0, reply: finish(incoming: endpoint & 0x80 != 0))
        case "isochronous":
            connection.isochronous(endpoint, data: data, lengths: body["lengths"] as? [Int] ?? [], reply: finish(incoming: endpoint & 0x80 != 0))
        case "reset": resetUSB(connection, number: number, device: device, in: context, reply: reply)
        case "control":
            guard let kind = (body["type"] as? String).flatMap(USBSetup.Kind.init), let recipient = (body["recipient"] as? String).flatMap(USBSetup.Recipient.init),
                  let request = body["request"] as? Int, (0...0xFF).contains(request),
                  let value = body["value"] as? Int, (0...0xFFFF).contains(value),
                  let index = body["index"] as? Int, (0...0xFFFF).contains(index) else { return reply(nil, .badRequest) }
            if let length, !(0...0xFFFF).contains(length) { return reply(nil, .notAllowed) }
            let setup = USBSetup(
                kind: kind, recipient: recipient, request: UInt8(request), value: UInt16(value), index: UInt16(index)
            )
            connection.control(setup, data: data, length: length, reply: finish(incoming: length != nil))
        case "close":
            context.usb[number] = nil
            connection.close { answer(nil, nil) }
        default: reply(nil, .badRequest)
        }
    }

    private func openUSB(number: Int, device: AttachedDevice, in context: Context, reply: @escaping Reply) {
        guard let usb = device.usb, registry.device(device.id, kind: .usb) != nil else { return reply(nil, .disconnected) }
        guard permissions.allows(context.site, device), context.usb[number] == nil, context.opening.insert(number).inserted else {
            return reply(nil, Problem(name: "SecurityError", message: "Access denied."))
        }
        USBConnection.open(device.hardware, description: usb) { [registry, permissions] result in
            MainActor.assumeIsolated {
                context.opening.remove(number)
                switch result {
                case .success(let opened):
                    guard !context.gone, permissions.allows(context.site, device), registry.device(device.id, kind: .usb) != nil else {
                        opened.connection.close {}
                        return reply(nil, .disconnected)
                    }
                    context.usb[number] = opened.connection
                    PageDevices.shared.keepWorkerAwake(context)
                    reply(["active": opened.active ?? 0, "names": opened.names, "interfaceNames": opened.interfaceNames] as [String: Any], nil)
                case .failure(let problem): reply(nil, problem)
                }
            }
        }
    }

    /// On a Mac a reset makes the device leave and come back as another. The page isn't told: for
    /// it, as in Chrome, it is one device throughout, set up as it was.
    private func resetUSB(_ connection: USBConnection, number: Int, device: AttachedDevice, in context: Context, reply: @escaping Reply) {
        let answer = onMain(context, reply)
        let failed = Problem.failed("Unable to reset the device.")
        let connID = ObjectIdentifier(connection)
        resettingUSB.insert(connID)
        var resetStarted = false
        let token = registry.expectReturn(of: device) { [weak self] returned in
            self?.resettingUSB.remove(connID)
            guard let returned else {
                // If `USBDeviceReEnumerate` already closed the old handle, drop the dead connection.
                if resetStarted, context.usb[number] === connection {
                    context.usb[number] = nil
                    connection.deviceGone()
                }
                return answer(nil, failed)
            }
            connection.resume(on: returned.hardware) { problem in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if problem != nil, context.usb[number] === connection {
                            context.usb[number] = nil
                        }
                        context.gone ? reply(nil, .lost) : reply(nil, problem)
                    }
                }
            }
        }
        connection.reset { [registry] started in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    resetStarted = started
                    if !started { registry.stopExpecting(device, token: token) }
                }
            }
        }
    }

    private func returned(_ old: AttachedDevice, as new: AttachedDevice) {
        permissions.deviceReturned(old, as: new)
        for context in contexts.values.flatMap(\.values) {
            guard let number = context.numbers.removeValue(forKey: old.id) else { continue }
            context.numbers[new.id] = number
            context.devices[number] = new
            // Other contexts that had the pre-reset device open keep a dead handle unless closed.
            if let other = context.usb[number], !resettingUSB.contains(ObjectIdentifier(other)) {
                context.usb[number] = nil
                other.deviceGone()
            }
        }
    }

    /// WebKit stops an extension's service worker after 30 idle seconds; Chrome leaves one with a device open.
    private func keepWorkerAwake(_ context: Context) {
        guard !context.keepsWorker, let view = context.webView, let url = view.url, url.lastPathComponent == ExtensionCompat.socketRelayPage,
              let owner = view.configuration.webExtensionController?.extensionContext(for: url) else { return }
        context.keepsWorker = true
        Task { @MainActor [weak context, weak owner] in
            while true {
                try? await Task.sleep(for: .seconds(15))
                guard let context, let owner, !context.gone, !context.hid.isEmpty || !context.usb.isEmpty else { break }
                try? await owner.loadBackgroundContent()
            }
            context?.keepsWorker = false
        }
    }

    // MARK: Devices coming and going

    private func changed(_ device: AttachedDevice, attached: Bool) {
        for context in contexts.values.flatMap(\.values) where !context.gone {
            let allowed = permissions.allows(context.site, device)
            let number = context.numbers[device.id]
            if !attached, let number {
                // Keep serial in map until closed so already-buffered final bytes (e.g. Bluetooth hangup)
                // can still be drained; `isConnected` checks `isAlive`.
                context.serial[number]?.deviceGone()
                context.hid.removeValue(forKey: number)?.close()
                context.usb.removeValue(forKey: number)?.deviceGone()
            }
            if allowed, context.watched.contains(device.kind) {
                context.changes[device.kind, default: []].append(["attached": attached, "device": describe(device, in: context)])
                tell(context, device.kind)
            }
        }
        // Once for the whole device: a keyboard's interfaces go one by one, and each page
        // should hear about all of them. Serial ports track their own IDs.
        let stillThere = device.kind == .serial
            ? registry.attached(.serial).contains { $0.id == device.id }
            : registry.attached(device.kind).contains { $0.physicalID == device.physicalID }
        if !attached, !stillThere {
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
        closeAll(in: ObjectIdentifier(webView))
    }

    private func closeAll(in view: ObjectIdentifier) {
        for context in contexts.removeValue(forKey: view)?.values.map({ $0 }) ?? [] { end(context) }
    }

    /// Goes with a web view: nobody tells Tuff when an extension's popup closes.
    private final class Ending {
        private let view: ObjectIdentifier
        private static let key = malloc(1)!

        private init(_ view: ObjectIdentifier) { self.view = view }

        static func watch(_ webView: WKWebView) {
            guard objc_getAssociatedObject(webView, key) == nil else { return }
            objc_setAssociatedObject(webView, key, Ending(ObjectIdentifier(webView)), .OBJC_ASSOCIATION_RETAIN)
        }

        deinit {
            let view = view
            MainActor.assumeIsolated { PageDevices.shared.closeAll(in: view) }
        }
    }

    private func end(_ context: Context) {
        context.gone = true
        context.serial.values.forEach { $0.close {} }
        context.hid.values.forEach { $0.close() }
        context.usb.values.forEach { $0.close {} }
        context.serial = [:]
        context.hid = [:]
        context.usb = [:]
        if context.allowed["bluetooth"] == true { context.bluetooth.end() }
        if context.allowed["midi"] == true { context.midi.end() }
        context.watching.values.forEach { $0(nil, .lost) }
        context.watching = [:]
    }

    /// Closes what a page has open of devices it may no longer use, and forgets their context IDs
    /// so re-granting the same device produces a fresh, unwedged handle in JS.
    private func closeRevoked() {
        for context in contexts.values.flatMap(\.values) {
            for (deviceID, number) in context.numbers {
                guard let device = context.devices[number], !permissions.allows(context.site, device) else { continue }
                context.numbers[deviceID] = nil
                context.serial.removeValue(forKey: number)?.deviceGone(dropBuffered: true)
                context.hid.removeValue(forKey: number)?.close()
                context.usb.removeValue(forKey: number)?.deviceGone()
            }
        }
    }

    /// Whether the page has a device open: unloading its tab could leave one half flashed.
    nonisolated static func isConnected(_ webView: WKWebView) -> Bool {
        MainActor.assumeIsolated {
            shared.contexts[ObjectIdentifier(webView)]?.values.contains {
                $0.serial.values.contains(where: \.isAlive) || !$0.hid.isEmpty || !$0.usb.isEmpty || ($0.allowed["bluetooth"] == true && $0.bluetooth.isConnected)
            } ?? false
        }
    }
}
