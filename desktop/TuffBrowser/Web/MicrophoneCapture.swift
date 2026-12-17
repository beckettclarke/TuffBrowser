import AVFoundation
import AudioToolbox
import CoreAudio

/// Listens to one microphone for speech recognition (`PageSpeech`), straight from Core Audio.
///
/// WebKit's own speech recognition opens the microphone through Apple's voice-processing unit
/// (echo cancellation, made for calls): the first time in a run that took 0.9–1.4 s before the
/// page heard anything, turned every other sound on the Mac down to 18% while it listened, and
/// put AirPods into call mode. This is a plain input unit (AUHAL) on the device the user put first
/// in Settings, measured at 0.17 s to the first audio once Core Audio is up (0.8 s the first time
/// in a process), and it leaves other audio alone.
///
/// Audio comes out as 16 kHz mono Float32, whatever the device gives, so the recognizer sees one
/// format even when a Bluetooth headset changes its rate after it starts.
final class MicrophoneCapture: @unchecked Sendable {
    static let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    enum Failure: Error { case noDevice, unit(OSStatus) }

    let deviceID: AudioDeviceID
    /// Called on the capture queue with each converted buffer.
    private let onAudio: (AVAudioPCMBuffer) -> Void
    /// Called once on the capture queue if the device goes away (unplugged, disconnected).
    private let onLost: () -> Void

    private let queue = DispatchQueue(label: "Tuff.MicrophoneCapture", qos: .userInteractive)
    private var unit: AudioUnit?
    private var captureFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    /// Read on the audio thread; changed on `queue` while the unit is stopped.
    private var running = false
    private var muted = false
    private var lost = false
    /// The device-removal listener is registered.
    private var listening = false

    init(device: AudioDeviceID, onAudio: @escaping (AVAudioPCMBuffer) -> Void, onLost: @escaping () -> Void) {
        deviceID = device
        self.onAudio = onAudio
        self.onLost = onLost
    }

    deinit {
        // `stop()` has normally run; if not, nothing may call back into a freed object. Not
        // through `queue`: the last reference can go from a block running on it.
        teardown()
    }

    /// Opens the device and starts listening. Blocks for as long as Core Audio takes, so call it
    /// off the main thread.
    func start() throws {
        try queue.sync {
            do {
                try open()
            } catch {
                teardown()
                throw error
            }
        }
    }

    /// On `queue`.
    private func open() throws {
        do {
            var description = AudioComponentDescription(
                componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0
            )
            guard let component = AudioComponentFindNext(nil, &description) else { throw Failure.noDevice }
            var made: AudioUnit?
            try check(AudioComponentInstanceNew(component, &made))
            guard let unit = made else { throw Failure.noDevice }
            self.unit = unit
            var on: UInt32 = 1, off: UInt32 = 0
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, 4))
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, 4))
            var device = deviceID
            try check(AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, UInt32(MemoryLayout<AudioDeviceID>.size)
            ))
            var callback = AURenderCallbackStruct(inputProc: Self.inputCallback, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
            try check(AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)
            ))
            // A headset that switches into its microphone mode changes its rate after starting.
            AudioUnitAddPropertyListener(unit, kAudioUnitProperty_StreamFormat, Self.formatChanged, Unmanaged.passUnretained(self).toOpaque())
            var alive = Self.aliveAddress
            AudioObjectAddPropertyListener(deviceID, &alive, Self.deviceChanged, Unmanaged.passUnretained(self).toOpaque())
            listening = true
            try configureAndRun()
        }
    }

    func stop() {
        queue.sync { teardown() }
    }

    /// On `queue`. Safe after a failed `open`, whatever it got to.
    private func teardown() {
        guard let unit else { return }
        running = false
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioUnitRemovePropertyListenerWithUserData(unit, kAudioUnitProperty_StreamFormat, Self.formatChanged, Unmanaged.passUnretained(self).toOpaque())
        if listening {
            listening = false
            var alive = Self.aliveAddress
            AudioObjectRemovePropertyListener(deviceID, &alive, Self.deviceChanged, Unmanaged.passUnretained(self).toOpaque())
        }
        AudioComponentInstanceDispose(unit)
        self.unit = nil
    }

    /// Muted, the device stays open (the page still holds the microphone) but nothing is heard.
    func setMuted(_ muted: Bool) {
        queue.async { self.muted = muted }
    }

    // MARK: - Unit

    /// On `queue`: matches the client side to the device's current format and (re)starts.
    private func configureAndRun() throws {
        guard let unit else { return }
        if running {
            running = false
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
        }
        var device = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &device, &size))
        guard device.mSampleRate > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: device.mSampleRate, channels: 1, interleaved: false) else {
            throw Failure.noDevice
        }
        var client = format.streamDescription.pointee
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &client, size))
        captureFormat = format
        converter = AVAudioConverter(from: format, to: Self.outputFormat)
        try check(AudioUnitInitialize(unit))
        running = true
        let status = AudioOutputUnitStart(unit)
        if status != noErr {
            running = false
            AudioUnitUninitialize(unit)
            throw Failure.unit(status)
        }
    }

    private static let aliveAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsAlive, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
    )

    private static let inputCallback: AURenderCallback = { refCon, flags, timeStamp, bus, frames, _ in
        let capture = Unmanaged<MicrophoneCapture>.fromOpaque(refCon).takeUnretainedValue()
        guard capture.running, let unit = capture.unit, let format = capture.captureFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return noErr }
        buffer.frameLength = frames
        let status = AudioUnitRender(unit, flags, timeStamp, bus, frames, buffer.mutableAudioBufferList)
        guard status == noErr else { return status }
        capture.queue.async { capture.deliver(buffer) }
        return noErr
    }

    private static let formatChanged: AudioUnitPropertyListenerProc = { refCon, _, _, scope, element in
        guard scope == kAudioUnitScope_Input, element == 1 else { return }
        let capture = Unmanaged<MicrophoneCapture>.fromOpaque(refCon).takeUnretainedValue()
        capture.queue.async {
            guard capture.running, let unit = capture.unit else { return }
            var device = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            guard AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &device, &size) == noErr,
                  device.mSampleRate != capture.captureFormat?.sampleRate else { return }
            if (try? capture.configureAndRun()) == nil { capture.reportLost() }
        }
    }

    private static let deviceChanged: AudioObjectPropertyListenerProc = { device, _, _, refCon in
        guard let refCon else { return noErr }
        let capture = Unmanaged<MicrophoneCapture>.fromOpaque(refCon).takeUnretainedValue()
        var alive: UInt32 = 1
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = aliveAddress
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, &alive)
        if alive == 0 { capture.queue.async { capture.reportLost() } }
        return noErr
    }

    /// On `queue`.
    private func reportLost() {
        guard !lost else { return }
        lost = true
        onLost()
    }

    /// On `queue`: to 16 kHz and on to the recognizer.
    private func deliver(_ buffer: AVAudioPCMBuffer) {
        guard running, !muted, let converter, buffer.format == converter.inputFormat else { return }
        let ratio = Self.outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, output.frameLength > 0 { onAudio(output) }
    }

    private func check(_ status: OSStatus) throws {
        if status != noErr { throw Failure.unit(status) }
    }
}
