import AppKit
import WebKit

/// What a page is looking for. Members it left out match anything.
struct DeviceFilter {
    var vendorID: Int?
    var productID: Int?
    var usagePage: Int?
    var usage: Int?
    /// A Bluetooth service, for serial ports over it.
    var service: String?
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
        service = message["service"] as? String
        classCode = message["classCode"] as? Int
        subclassCode = message["subclassCode"] as? Int
        protocolCode = message["protocolCode"] as? Int
        serialNumber = message["serialNumber"] as? String
    }

    func matches(_ device: AttachedDevice) -> Bool {
        guard service == nil || service == device.bluetooth?.service, vendorID == nil || vendorID == device.vendorID,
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
        /// Bluetooth services the site may be shown ports of, besides the standard one.
        var services: Set<String> = []

        /// Whether the site means ports over Bluetooth, and whether it means nothing else.
        var wantsBluetooth: Bool { !services.isEmpty || filters.contains { $0.service != nil } }
        var wantsOnlyBluetooth: Bool { !filters.isEmpty && filters.allSatisfy { $0.service != nil } }

        private func mayShow(_ device: AttachedDevice) -> Bool {
            guard let port = device.bluetooth else { return true }
            // To a site that doesn't say, macOS's own port for the device is enough: it would be there twice.
            return wantsBluetooth && (port.service == BluetoothPort.standardService || services.contains(port.service))
        }

        /// The devices to list, each a serial port, a USB device or everything that fits of one HID device
        /// (a keyboard's interfaces are one thing to the user).
        func options(from devices: [AttachedDevice]) -> [[AttachedDevice]] {
            if kind == .hid {
                // Group by physical device first so exclusionFilters exclude the whole physical device
                // whenever any of its interfaces match, matching WebHID's device-level exclusion model.
                var order: [UInt64] = [], groups: [UInt64: [AttachedDevice]] = [:]
                for device in devices where mayShow(device) {
                    if groups[device.physicalID] == nil { order.append(device.physicalID) }
                    groups[device.physicalID, default: []].append(device)
                }
                return order.compactMap { id in
                    guard let group = groups[id], !group.contains(where: { dev in exclusions.contains { $0.matches(dev) } }) else { return nil }
                    let matching = filters.isEmpty ? group : group.filter { dev in filters.contains { $0.matches(dev) } }
                    return matching.isEmpty ? nil : matching
                }
            }
            let fitting = devices.filter { device in
                mayShow(device) && (filters.isEmpty || filters.contains { $0.matches(device) }) && !exclusions.contains { $0.matches(device) }
            }
            return fitting.map { [$0] }
        }
    }

    /// The cards currently open (at most one per web view), and how to fill each in again.
    private var active: [UUID: (webView: WKWebView, prompt: UUID, choices: () -> [Prompt.Choice], placeholder: () -> String)] = [:]

    private func isBusy(for webView: WKWebView) -> Bool {
        active.values.contains { $0.webView === webView }
    }

    func choose(_ request: Request, for webView: WKWebView) async -> [AttachedDevice] {
        let radio = request.wantsBluetooth ? PageBluetooth.radio : nil, only = request.wantsOnlyBluetooth
        guard !isBusy(for: webView) else { return [] }
        let looking = radio.map { look(for: $0) }
        defer {
            looking?.cancel()
            radio?.onState = nil
        }
        let id = await ask(
            request.site, in: webView, for: only ? "a Bluetooth device" : Self.noun(request.kind), symbol: only ? Self.radioSymbol : request.kind.symbol,
            choices: { [self] in Self.choices(options(for: request)) },
            placeholder: {
                guard only, let radio else { return "No devices found. Plug one in and it appears here." }
                return Self.trouble(radio.state) ?? "No paired devices that fit. Pair yours in System Settings → Bluetooth and it appears here."
            }
        )
        return options(for: request).first { Self.id($0) == id } ?? []
    }

    /// Keeps the list of paired devices up to date while a card is up: macOS doesn't say when one is paired.
    private func look(for radio: BluetoothRadio) -> Task<Void, Never> {
        let look = { [weak self] in
            if radio.state == .on { DeviceRegistry.shared.lookForBluetoothPorts() }
            self?.refresh()
        }
        radio.onState = look
        radio.start()
        return Task { @MainActor in
            while !Task.isCancelled {
                look()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private static func trouble(_ state: BluetoothRadioState) -> String? {
        switch state {
        case .on, .starting: nil
        case .off: "Bluetooth is off. Turn it on in Control Center to look for devices."
        case .denied: "Tuff may not use Bluetooth. Allow it in System Settings → Privacy & Security → Bluetooth."
        case .unsupported: "This Mac doesn’t have Bluetooth."
        }
    }

    /// The same for Bluetooth, looking around for as long as the card is up.
    func choose(_ search: BluetoothSearch, for site: DevicePermissions.Site, in webView: WKWebView) async -> BluetoothSighting? {
        let radio = PageBluetooth.radio
        guard !isBusy(for: webView) else { return nil }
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
            placeholder: { Self.trouble(radio.state) ?? "Looking for devices… Turn on the one you want and keep it close." }
        )
        return search.found.first { $0.id.uuidString == id }
    }

    private static let radioSymbol = "antenna.radiowaves.left.and.right"

    private func ask(
        _ site: DevicePermissions.Site, in webView: WKWebView, for noun: String, symbol: String,
        choices: @escaping () -> [Prompt.Choice], placeholder: @escaping () -> String
    ) async -> String? {
        // One at a time per page; background tabs cannot open a chooser or hold a lock while hidden.
        let tab = (webView as? TuffWebView)?.tab, owner = ExtensionManager.shared.context(forPage: webView.url)?.uniqueIdentifier
        guard !isBusy(for: webView), tab != nil || owner != nil else { return nil }
        if let tab, tab.browser?.isOnScreen(tab) != true { return nil }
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
        active[prompt.id] = (webView, prompt.id, choices, placeholder)
        defer { active[prompt.id] = nil }
        let asked = if let tab { await tab.askForPage(prompt) } else { await PromptPresenter.ask(prompt) }
        guard let answer = asked, answer.confirmed else { return nil }
        return answer.selectedChoiceID
    }

    /// A device came or went while a card is up.
    func refresh() {
        for entry in active.values {
            let choices = entry.choices(), placeholder = entry.placeholder()
            PromptPresenter.update(entry.prompt) { prompt in
                prompt.choices = choices
                prompt.choicesPlaceholder = placeholder
                if !choices.contains(where: { $0.id == prompt.selectedChoiceID }) { prompt.selectedChoiceID = nil }
            }
        }
    }

    func pageGone(_ webView: WKWebView) {
        for entry in active.values where entry.webView === webView { PromptPresenter.withdraw(entry.prompt) }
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
                id: id(option), symbol: device.bluetooth == nil ? device.kind.symbol : radioSymbol, title: device.name, subtitle: detail(device)
            )
        }
    }

    private static func detail(_ device: AttachedDevice) -> String? {
        if let port = device.bluetooth {
            // One device can have several.
            return "Bluetooth: " + (port.serviceName ?? (port.service == BluetoothPort.standardService ? "Serial Port" : port.service))
        }
        return switch device.kind {
        // Two ports of one device have the same name.
        case .serial: device.path.hasPrefix("/dev/") ? String(device.path.dropFirst("/dev/".count)) : device.path
        case .hid: nil
        // "Android" and the like say little alone.
        case .usb: device.usb?.manufacturer.flatMap { device.name.localizedCaseInsensitiveContains($0) ? nil : $0 }
        }
    }
}
