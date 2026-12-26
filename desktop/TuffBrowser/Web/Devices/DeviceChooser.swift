import AppKit
import WebKit

/// What a page is looking for. Members it left out match anything.
struct DeviceFilter {
    var vendorID: Int?
    var productID: Int?
    var usagePage: Int?
    var usage: Int?
    /// A Bluetooth serial service, which macOS's serial ports don't say they are.
    var bluetooth = false
    /// USB: the device's own class, or that of one of its interfaces.
    var classCode: Int?
    var subclassCode: Int?
    var protocolCode: Int?
    var serialNumber: String?

    init(vendorID: Int? = nil, productID: Int? = nil, usagePage: Int? = nil, usage: Int? = nil) {
        (self.vendorID, self.productID, self.usagePage, self.usage) = (vendorID, productID, usagePage, usage)
    }

    init(_ message: [String: Any]) {
        vendorID = message["vendorId"] as? Int
        productID = message["productId"] as? Int
        usagePage = message["usagePage"] as? Int
        usage = message["usage"] as? Int
        bluetooth = message["bluetooth"] != nil
        classCode = message["classCode"] as? Int
        subclassCode = message["subclassCode"] as? Int
        protocolCode = message["protocolCode"] as? Int
        serialNumber = message["serialNumber"] as? String
    }

    func matches(_ device: AttachedDevice) -> Bool {
        guard !bluetooth, vendorID == nil || vendorID == device.vendorID,
              productID == nil || productID == device.productID,
              serialNumber == nil || serialNumber == device.serialNumber, matchesClass(device.usb) else { return false }
        guard usagePage != nil || usage != nil else { return true }
        return device.access?.collections.contains {
            (usagePage == nil || usagePage == $0.usagePage) && (usage == nil || usage == $0.usage)
        } ?? false
    }

    private func matchesClass(_ usb: USBDescription?) -> Bool {
        guard classCode != nil else { return true }
        guard let usb else { return false }
        func fits(_ code: Int, _ subclass: Int, _ proto: Int) -> Bool {
            classCode == code && (subclassCode == nil || subclassCode == subclass) && (protocolCode == nil || protocolCode == proto)
        }
        return fits(usb.classCode, usb.subclassCode, usb.protocolCode) || usb.configurations.contains {
            $0.interfaces.contains { $0.alternates.contains { fits($0.classCode, $0.subclassCode, $0.protocolCode) } }
        }
    }
}

/// The card a site's `requestPort()` / `requestDevice()` shows: the devices that fit, kept up to
/// date as they are plugged in. Nothing is picked beforehand, so a stray Return can't hand a
/// site a device.
@MainActor
final class DeviceChooser {
    static let shared = DeviceChooser()

    struct Request {
        let kind: DeviceKind
        let site: DevicePermissions.Site
        var filters: [DeviceFilter] = []
        var exclusions: [DeviceFilter] = []

        /// The devices to list, each a serial port, a USB device or everything that fits of one HID device
        /// (a keyboard's interfaces are one thing to the user).
        func options(from devices: [AttachedDevice]) -> [[AttachedDevice]] {
            let fitting = devices.filter { device in
                (filters.isEmpty || filters.contains { $0.matches(device) }) && !exclusions.contains { $0.matches(device) }
            }
            guard kind == .hid else { return fitting.map { [$0] } }
            var order: [UInt64] = [], groups: [UInt64: [AttachedDevice]] = [:]
            for device in fitting {
                if groups[device.physicalID] == nil { order.append(device.physicalID) }
                groups[device.physicalID, default: []].append(device)
            }
            return order.compactMap { groups[$0] }
        }
    }

    /// The card on screen, and how to fill it in again.
    private var current: (webView: WKWebView, prompt: UUID, choices: () -> [Prompt.Choice], placeholder: () -> String)?

    func choose(_ request: Request, for webView: WKWebView) async -> [AttachedDevice] {
        let id = await ask(
            request.site, in: webView, for: Self.noun(request.kind), symbol: request.kind.symbol,
            choices: { [self] in Self.choices(options(for: request)) }, placeholder: { "No devices found. Plug one in and it appears here." }
        )
        return options(for: request).first { Self.id($0) == id } ?? []
    }

    /// The same for Bluetooth, looking around for as long as the card is up.
    func choose(_ search: BluetoothSearch, for site: DevicePermissions.Site, in webView: WKWebView) async -> BluetoothSighting? {
        let radio = PageBluetooth.radio
        guard current == nil else { return nil }
        radio.onState = { [weak self] in self?.refresh() }
        radio.scan(for: search.servicesToFind) { [weak self] in if search.add($0) { self?.refresh() } }
        defer {
            radio.stopScan()
            radio.onState = nil
        }
        let id = await ask(
            site, in: webView, for: "a Bluetooth device", symbol: Self.radioSymbol,
            choices: {
                search.found.map { device in
                    Prompt.Choice(
                        id: device.id.uuidString, symbol: Self.radioSymbol, title: device.names.first ?? "Unnamed device (\(device.id.uuidString.prefix(4)))",
                        subtitle: device.isConnected ? "Connected to this Mac" : nil
                    )
                }
            },
            placeholder: {
                switch radio.state {
                case .on, .starting: "Looking for devices… Turn on the one you want and keep it close."
                case .off: "Bluetooth is off. Turn it on in Control Center to look for devices."
                case .denied: "Tuff may not use Bluetooth. Allow it in System Settings → Privacy & Security → Bluetooth."
                case .unsupported: "This Mac doesn’t have Bluetooth."
                }
            }
        )
        return search.found.first { $0.id.uuidString == id }
    }

    private static let radioSymbol = "antenna.radiowaves.left.and.right"

    private func ask(
        _ site: DevicePermissions.Site, in webView: WKWebView, for noun: String, symbol: String,
        choices: @escaping () -> [Prompt.Choice], placeholder: @escaping () -> String
    ) async -> String? {
        // One at a time: a page can't stack them up.
        let tab = (webView as? TuffWebView)?.tab, owner = ExtensionManager.shared.context(forPage: webView.url)?.uniqueIdentifier
        guard current == nil, tab != nil || owner != nil else { return nil }
        let site = SitePermissions.displayName(site.origin), asker = owner == nil ? "site" : "extension"
        let prompt = Prompt(
            icon: owner.flatMap { SidePanelManager.shared.icon(for: $0) } ?? tab?.favicon,
            symbol: symbol,
            title: "\(site) wants to connect to \(noun)",
            message: "The \(asker) can control the device you pick, and may change its settings or firmware. Only connect to \(asker)s you trust.",
            confirmTitle: "Connect",
            choices: choices(),
            choicesPlaceholder: placeholder()
        )
        current = (webView, prompt.id, choices, placeholder)
        defer { current = nil }
        let asked = if let tab { await tab.askForPage(prompt) } else { await PromptPresenter.ask(prompt) }
        guard let answer = asked, answer.confirmed else { return nil }
        return answer.selectedChoiceID
    }

    /// A device came or went while the card is up.
    func refresh() {
        guard let current else { return }
        let choices = current.choices(), placeholder = current.placeholder()
        PromptPresenter.update(current.prompt) { prompt in
            prompt.choices = choices
            prompt.choicesPlaceholder = placeholder
            if !choices.contains(where: { $0.id == prompt.selectedChoiceID }) { prompt.selectedChoiceID = nil }
        }
    }

    func pageGone(_ webView: WKWebView) {
        if let current, current.webView === webView { PromptPresenter.withdraw(current.prompt) }
    }

    private func options(for request: Request) -> [[AttachedDevice]] {
        request.options(from: DeviceRegistry.shared.attached(request.kind))
    }

    private static func noun(_ kind: DeviceKind) -> String {
        switch kind {
        case .serial: "a serial port"
        case .hid: "a device"
        case .usb: "a USB device"
        }
    }

    private static func id(_ option: [AttachedDevice]) -> String {
        guard let first = option.first else { return "" }
        return String(first.kind == .hid ? first.physicalID : first.id)
    }

    private static func choices(_ options: [[AttachedDevice]]) -> [Prompt.Choice] {
        options.compactMap { option in
            guard let device = option.first else { return nil }
            return Prompt.Choice(
                id: id(option), symbol: device.kind.symbol, title: device.name, subtitle: detail(device)
            )
        }
    }

    private static func detail(_ device: AttachedDevice) -> String? {
        switch device.kind {
        // Two ports of one device have the same name.
        case .serial: String(device.path.dropFirst("/dev/".count))
        case .hid: nil
        // "Android" and the like say little alone.
        case .usb: device.usb?.manufacturer.flatMap { device.name.localizedCaseInsensitiveContains($0) ? nil : $0 }
        }
    }
}
