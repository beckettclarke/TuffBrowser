import Foundation
import Observation

/// Which serial ports, HID devices and USB devices each site may use, per origin and per profile. A site only
/// ever learns of a device the user picked for it (`DeviceChooser`).
///
/// As in Chrome, a device with a serial number is remembered, so the site finds it again next
/// time; one without can't be told from another of its model, so that answer lasts until it is
/// unplugged or Tuff quits. Incognito's are kept in memory only.
@Observable
final class DevicePermissions {
    struct Grant: Codable, Hashable, Identifiable {
        var origin: String
        var profileID: UUID?
        var kind: DeviceKind
        var name: String
        var vendorID: Int
        var productID: Int
        /// For a port over Bluetooth, the device's address.
        var serialNumber: String
        /// A Bluetooth port's service. Such a port has no maker or model.
        var service: String?
        /// Distinguishes serial ports on a multi-port USB adapter (`bInterfaceNumber`).
        var portID: String?

        var id: String {
            "\(profileID?.uuidString ?? "")|\(origin)|\(kind.rawValue)|\(vendorID)|\(productID)|\(serialNumber)"
                + (service.map { "|\($0)" } ?? "")
                + (portID.map { "|p:\($0)" } ?? "")
        }

        func covers(_ device: AttachedDevice) -> Bool {
            guard kind == device.kind, serialNumber == device.serialNumber, service == device.bluetooth?.service,
                  service != nil || (vendorID == device.vendorID && productID == device.productID) else { return false }
            if kind == .serial, let portID, let devicePort = device.portID, portID != devicePort { return false }
            return true
        }
    }

    /// An answer for a device as it is plugged in now.
    private struct Passing: Hashable {
        var site: Site
        var kind: DeviceKind
        /// Serial ports match by `device.id` so multi-port adapters stay separate; HID/USB match by `physicalID`.
        var matchID: UInt64
        var name: String
    }

    private static func matchID(for device: AttachedDevice) -> UInt64 {
        device.kind == .serial ? device.id : device.physicalID
    }

    /// Who is asking.
    struct Site: Hashable {
        var origin: String
        var profileID: UUID?
        var incognito: Bool
    }

    /// A device in a site's settings.
    struct Listed: Identifiable, Hashable {
        let id: String
        let name: String
        let kind: DeviceKind
        let remembered: Bool
    }

    static let shared = DevicePermissions()

    private(set) var saved: [Grant] = []
    private var passing: Set<Passing> = []
    /// Told when a site may have lost a device.
    @ObservationIgnored var onRevoke: (() -> Void)?
    @ObservationIgnored private let file: URL

    init(file: URL = Paths.appSupport.appendingPathComponent("site-devices.json")) {
        self.file = file
        saved = DataFile.loadList(Grant.self, from: file).value ?? []
    }

    func allows(_ site: Site, _ device: AttachedDevice) -> Bool {
        let key = Self.matchID(for: device)
        if passing.contains(where: { $0.site == site && $0.kind == device.kind && $0.matchID == key }) { return true }
        guard !site.incognito else { return false }
        return saved.contains { $0.origin == site.origin && $0.profileID == site.profileID && $0.covers(device) }
    }

    func grant(_ site: Site, _ device: AttachedDevice) {
        guard !allows(site, device) else { return }
        let isBluetooth = device.bluetooth != nil
        guard !site.incognito, let vendorID = device.vendorID ?? (isBluetooth ? 0 : nil), let productID = device.productID ?? (isBluetooth ? 0 : nil),
              let serialNumber = device.serialNumber, !serialNumber.isEmpty else {
            passing.insert(Passing(site: site, kind: device.kind, matchID: Self.matchID(for: device), name: device.name))
            return
        }
        saved.append(Grant(
            origin: site.origin, profileID: site.profileID, kind: device.kind, name: device.name,
            vendorID: vendorID, productID: productID, serialNumber: serialNumber,
            service: device.bluetooth?.service, portID: device.portID
        ))
        save()
    }

    /// Whether the site was given a serial port over Bluetooth, so it's worth looking for.
    func hasBluetoothPort(_ site: Site) -> Bool {
        !site.incognito && saved.contains { $0.service != nil && $0.origin == site.origin && $0.profileID == site.profileID }
    }

    /// The site gave the device up itself (`forget()`).
    func revoke(_ site: Site, _ device: AttachedDevice) {
        let key = Self.matchID(for: device)
        passing = passing.filter { !($0.site == site && $0.kind == device.kind && $0.matchID == key) }
        if !site.incognito {
            change { $0.removeAll { $0.origin == site.origin && $0.profileID == site.profileID && $0.covers(device) } }
        }
        onRevoke?()
    }

    /// Unplugged: nothing says the next device in its place is the same one.
    func deviceGone(_ device: AttachedDevice) {
        let key = Self.matchID(for: device)
        guard passing.contains(where: { $0.kind == device.kind && $0.matchID == key }) else { return }
        passing = passing.filter { !($0.kind == device.kind && $0.matchID == key) }
    }

    /// Back from a reset: the same device, under another ID.
    func deviceReturned(_ old: AttachedDevice, as new: AttachedDevice) {
        let oldKey = Self.matchID(for: old), newKey = Self.matchID(for: new)
        guard passing.contains(where: { $0.kind == old.kind && $0.matchID == oldKey }) else { return }
        passing = Set(passing.map { answer in
            guard answer.kind == old.kind, answer.matchID == oldKey else { return answer }
            var answer = answer
            answer.matchID = newKey
            return answer
        })
    }

    // MARK: Settings

    func origins(for profileID: UUID?) -> [String] {
        let all = saved.filter { profileID == nil || $0.profileID == profileID }.map(\.origin)
            + passing.filter { !$0.site.incognito && (profileID == nil || $0.site.profileID == profileID) }.map(\.site.origin)
        return Array(Set(all)).sorted()
    }

    func list(origin: String, profileID: UUID?) -> [Listed] {
        let kept = saved.filter { $0.origin == origin && (profileID == nil || $0.profileID == profileID) }
            .map { Listed(id: $0.id, name: $0.name, kind: $0.kind, remembered: true) }
        let brief = passing.filter { !$0.site.incognito && $0.site.origin == origin && (profileID == nil || $0.site.profileID == profileID) }
            .map { Listed(id: "\($0.kind.rawValue)|\($0.matchID)", name: $0.name, kind: $0.kind, remembered: false) }
        return (kept + brief).sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    func remove(_ listed: Listed, origin: String, profileID: UUID?) {
        if listed.remembered {
            change { $0.removeAll { $0.id == listed.id } }
        } else {
            passing = passing.filter {
                !(!$0.site.incognito && $0.site.origin == origin && (profileID == nil || $0.site.profileID == profileID)
                    && "\($0.kind.rawValue)|\($0.matchID)" == listed.id)
            }
        }
        onRevoke?()
    }

    /// Forgets one site's devices, in one profile or (nil) all of them.
    func removeAll(origin: String, profileID: UUID?) {
        passing = passing.filter { $0.site.incognito || $0.site.origin != origin || (profileID != nil && $0.site.profileID != profileID) }
        forgetBluetooth { !$0.incognito && $0.origin == origin && (profileID == nil || $0.profileID == profileID) }
        change { $0.removeAll { $0.origin == origin && (profileID == nil || $0.profileID == profileID) } }
        onRevoke?()
    }

    /// Forgets a whole profile's, or (nil) everyone's.
    func removeAll(for profileID: UUID?) {
        passing = passing.filter { $0.site.incognito || (profileID != nil && $0.site.profileID != profileID) }
        forgetBluetooth { !$0.incognito && (profileID == nil || $0.profileID == profileID) }
        change { $0.removeAll { profileID == nil || $0.profileID == profileID } }
        onRevoke?()
    }

    /// Called when the last Incognito window closes.
    func forgetIncognito() {
        passing = passing.filter { !$0.site.incognito }
        forgetBluetooth { $0.incognito }
    }

    private func forgetBluetooth(_ gone: (Site) -> Bool) { MainActor.assumeIsolated { BluetoothGrants.shared.remove(where: gone) } }

    private func change(_ edit: (inout [Grant]) -> Void) {
        let before = saved
        edit(&saved)
        if saved != before { save() }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(saved) else { return }
        DataFile.write(data, to: file, item: .sites, retry: { [weak self] in self?.save() })
    }
}
