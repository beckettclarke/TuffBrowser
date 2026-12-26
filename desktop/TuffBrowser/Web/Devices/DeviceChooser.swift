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

    init(vendorID: Int? = nil, productID: Int? = nil, usagePage: Int? = nil, usage: Int? = nil) {
        (self.vendorID, self.productID, self.usagePage, self.usage) = (vendorID, productID, usagePage, usage)
    }

    init(_ message: [String: Any]) {
        vendorID = message["vendorId"] as? Int
        productID = message["productId"] as? Int
        usagePage = message["usagePage"] as? Int
        usage = message["usage"] as? Int
        bluetooth = message["bluetooth"] != nil
    }

    func matches(_ device: AttachedDevice) -> Bool {
        guard !bluetooth, vendorID == nil || vendorID == device.vendorID,
              productID == nil || productID == device.productID else { return false }
        guard usagePage != nil || usage != nil else { return true }
        return device.access?.collections.contains {
            (usagePage == nil || usagePage == $0.usagePage) && (usage == nil || usage == $0.usage)
        } ?? false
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

        /// The devices to list, each a serial port or everything that fits of one HID device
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

    private var current: (request: Request, webView: WKWebView, prompt: UUID)?

    func choose(_ request: Request, for webView: WKWebView) async -> [AttachedDevice] {
        // One at a time: a page can't stack them up.
        guard current == nil, let tab = (webView as? TuffWebView)?.tab else { return [] }
        let site = SitePermissions.displayName(request.site.origin)
        let prompt = Prompt(
            icon: tab.favicon,
            symbol: request.kind == .serial ? "cable.connector" : "keyboard",
            title: "\(site) wants to connect to a \(request.kind == .serial ? "serial port" : "device")",
            message: "The site can control the device you pick, and may change its settings or firmware. Only connect to sites you trust.",
            confirmTitle: "Connect",
            choices: Self.choices(options(for: request)),
            choicesPlaceholder: "No devices found. Plug one in and it appears here."
        )
        current = (request, webView, prompt.id)
        defer { current = nil }
        guard let answer = await tab.askForPage(prompt), answer.confirmed, let id = answer.selectedChoiceID else { return [] }
        return options(for: request).first { Self.id($0) == id } ?? []
    }

    /// A device came or went while the card is up.
    func refresh() {
        guard let current else { return }
        let choices = Self.choices(options(for: current.request))
        PromptPresenter.update(current.prompt) { prompt in
            prompt.choices = choices
            if !choices.contains(where: { $0.id == prompt.selectedChoiceID }) { prompt.selectedChoiceID = nil }
        }
    }

    func pageGone(_ webView: WKWebView) {
        if let current, current.webView === webView { PromptPresenter.withdraw(current.prompt) }
    }

    private func options(for request: Request) -> [[AttachedDevice]] {
        request.options(from: DeviceRegistry.shared.attached(request.kind))
    }

    private static func id(_ option: [AttachedDevice]) -> String {
        guard let first = option.first else { return "" }
        return String(first.kind == .serial ? first.id : first.physicalID)
    }

    private static func choices(_ options: [[AttachedDevice]]) -> [Prompt.Choice] {
        options.compactMap { option in
            guard let device = option.first else { return nil }
            return Prompt.Choice(
                id: id(option), symbol: device.kind == .serial ? "cable.connector" : "keyboard", title: device.name,
                // Two ports of one device have the same name.
                subtitle: device.kind == .serial ? String(device.path.dropFirst("/dev/".count)) : nil
            )
        }
    }
}
