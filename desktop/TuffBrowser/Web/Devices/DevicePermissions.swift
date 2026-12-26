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

        var id: String { "\(profileID?.uuidString ?? "")|\(origin)|\(kind.rawValue)|\(vendorID)|\(productID)|\(serialNumber)" + (service.map { "|\($0)" } ?? "") }

        func covers(_ device: AttachedDevice) -> Bool {
            kind == device.kind && serialNumber == device.serialNumber && service == device.bluetooth?.service
                && (service != nil || (vendorID == device.vendorID && productID == device.productID))
        }
    }

    /// An answer for a device as it is plugged in now.
    private struct Passing: Hashable {
        var site: Site
        var kind: DeviceKind
        var physicalID: UInt64
        var name: String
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
        if passing.contains(where: { $0.site == site && $0.kind == device.kind && $0.physicalID == device.physicalID }) { return true }
        guard !site.incognito else { return false }
        return saved.contains { $0.origin == site.origin && $0.profileID == site.profileID && $0.covers(device) }
    }

    func grant(_ site: Site, _ device: AttachedDevice) {
        guard !allows(site, device) else { return }
        let isBluetooth = device.bluetooth != nil
        guard !site.incognito, let vendorID = device.vendorID ?? (isBluetooth ? 0 : nil), let productID = device.productID ?? (isBluetooth ? 0 : nil),
              let serialNumber = device.serialNumber, !serialNumber.isEmpty else {
            passing.insert(Passing(site: site, kind: device.kind, physicalID: device.physicalID, name: device.name))
            return
        }
        saved.append(Grant(
            origin: site.origin, profileID: site.profileID, kind: device.kind, name: device.name,
            vendorID: vendorID, productID: productID, serialNumber: serialNumber,
            service: device.bluetooth?.service
        ))
        save()
    }

    /// Whether the site was given a serial port over Bluetooth, so it's worth looking for.
    func hasBluetoothPort(_ site: Site) -> Bool {
        !site.incognito && saved.contains { $0.service != nil && $0.origin == site.origin && $0.profileID == site.profileID }
    }

    /// The site gave the device up itself (`forget()`).
    func revoke(_ site: Site, _ device: AttachedDevice) {
        passing = passing.filter { !($0.site == site && $0.kind == device.kind && $0.physicalID == device.physicalID) }
        if !site.incognito {
            change { $0.removeAll { $0.origin == site.origin && $0.profileID == site.profileID && $0.covers(device) } }
        }
        onRevoke?()
    }

    /// Unplugged: nothing says the next device in its place is the same one.
    func deviceGone(_ device: AttachedDevice) {
        guard passing.contains(where: { $0.kind == device.kind && $0.physicalID == device.physicalID }) else { return }
        passing = passing.filter { !($0.kind == device.kind && $0.physicalID == device.physicalID) }
    }

    /// Back from a reset: the same device, under another ID.
    func deviceReturned(_ old: AttachedDevice, as new: AttachedDevice) {
        guard passing.contains(where: { $0.kind == old.kind && $0.physicalID == old.physicalID }) else { return }
        passing = Set(passing.map { answer in
            guard answer.kind == old.kind, answer.physicalID == old.physicalID else { return answer }
            var answer = answer
            answer.physicalID = new.physicalID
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
        let kept = saved.filter { $0.origin == origin && $0.profileID == profileID }
            .map { Listed(id: $0.id, name: $0.name, kind: $0.kind, remembered: true) }
        let brief = passing.filter { $0.site == Site(origin: origin, profileID: profileID, incognito: false) }
            .map { Listed(id: "\($0.kind.rawValue)|\($0.physicalID)", name: $0.name, kind: $0.kind, remembered: false) }
        return (kept + brief).sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    func remove(_ listed: Listed, origin: String, profileID: UUID?) {
        if listed.remembered {
            change { $0.removeAll { $0.id == listed.id } }
        } else {
            let site = Site(origin: origin, profileID: profileID, incognito: false)
            passing = passing.filter { !($0.site == site && "\($0.kind.rawValue)|\($0.physicalID)" == listed.id) }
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
