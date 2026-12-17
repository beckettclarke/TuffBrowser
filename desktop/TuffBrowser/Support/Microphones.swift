import CoreAudio
import Foundation
import Observation

/// One entry in Settings → Websites → Speech to text: a microphone (by its Core Audio UID, which
/// stays the same across reconnects and restarts) or the Mac's own input choice.
struct SpeechMicrophone: Codable, Equatable, Hashable {
    /// A device's `kAudioDevicePropertyDeviceUID`, or `SpeechMicrophone.systemID`.
    var id: String
    /// Kept so a microphone that isn't plugged in still has a name in the list.
    var name: String

    static let systemID = "system"
    static let system = SpeechMicrophone(id: systemID, name: "System input")
    var isSystem: Bool { id == Self.systemID }
}

/// The Mac's microphones, from Core Audio, and which one speech recognition (`PageSpeech`)
/// listens with.
///
/// Nothing here runs until something asks: Core Audio's first use in a process takes 0.3–0.4 s
/// to set up, so it is never touched at launch.
enum Microphones {
    struct Device: Equatable {
        let id: AudioDeviceID
        let uid: String
        let name: String
    }

    /// Input devices people would pick: hidden ones (the private aggregates apps make) left out.
    static func inputs() -> [Device] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap(device)
    }

    /// The input device the Mac is set to use (System Settings → Sound → Input).
    static func systemDefault() -> Device? {
        var address = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
              id != kAudioObjectUnknown else { return nil }
        return device(id)
    }

    /// The first connected microphone in the user's order, or the Mac's input when that comes
    /// first, or when none of the ones listed is connected.
    static func preferred(order: [SpeechMicrophone]) -> Device? {
        let connected = inputs()
        for choice in order {
            if choice.isSystem { return systemDefault() ?? connected.first }
            if let device = connected.first(where: { $0.uid == choice.id }) { return device }
        }
        return systemDefault() ?? connected.first
    }

    /// The order to show: the saved one (System input first if nothing was saved), then any
    /// connected microphone it doesn't list yet.
    static func displayOrder(saved: [SpeechMicrophone], connected: [Device]) -> [SpeechMicrophone] {
        var list = saved.isEmpty ? [SpeechMicrophone.system] : saved
        if !list.contains(where: \.isSystem) { list.insert(.system, at: 0) }
        for device in connected where !list.contains(where: { $0.id == device.uid }) {
            list.append(SpeechMicrophone(id: device.uid, name: device.name))
        }
        return list
    }

    private static func device(_ id: AudioDeviceID) -> Device? {
        var streams = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &size) == noErr, size > 0 else { return nil }
        if uint32(id, kAudioDevicePropertyIsHidden) == 1 { return nil }
        guard let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
        return Device(id: id, uid: uid, name: string(id, kAudioObjectPropertyName) ?? uid)
    }

    private static func address(
        _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }
}

/// The connected microphones, kept up to date while Settings shows them. Core Audio is read off
/// the main thread (its first use in a process is slow), and again whenever a device comes or goes
/// or the Mac's input changes.
@Observable
final class MicrophoneList {
    static let shared = MicrophoneList()

    private(set) var connected: [Microphones.Device] = []
    private(set) var systemDefault: Microphones.Device?
    @ObservationIgnored private var listening = false
    @ObservationIgnored private let queue = DispatchQueue(label: "Tuff.Microphones", qos: .userInitiated)

    /// Main thread. Reads the devices now, and starts following changes the first time.
    func refresh() {
        queue.async { [weak self] in
            let inputs = Microphones.inputs()
            let fallback = Microphones.systemDefault()
            DispatchQueue.main.async {
                guard let self else { return }
                if self.connected != inputs { self.connected = inputs }
                if self.systemDefault != fallback { self.systemDefault = fallback }
            }
        }
        guard !listening else { return }
        listening = true
        let changed: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.refresh() }
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, changed)
        }
    }
}
