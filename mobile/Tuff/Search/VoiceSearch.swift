import AVFoundation
import Observation
import Speech

/// Searching by voice from the search sheet: what's heard goes into the field as it's said, and a
/// pause ends it. Recognition stays on the device when the language allows.
@MainActor
@Observable
final class VoiceSearch {
    private(set) var isListening = false
    /// Why listening couldn't start (no permission, no recognizer for the language).
    private(set) var problem: String?

    /// Made the first time the user searches by voice: even creating one, and asking for its input,
    /// sets up audio hardware.
    @ObservationIgnored private lazy var audio = AVAudioEngine()
    /// The audio session was switched on, so `stop()` has something to undo.
    @ObservationIgnored private var started = false
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private var silence: Task<Void, Never>?
    @ObservationIgnored private var heardText = ""
    @ObservationIgnored private var onText: ((String) -> Void)?
    @ObservationIgnored private var onFinish: ((String) -> Void)?

    /// Starts listening, or stops if already listening. `onText` gets the words so far;
    /// `onFinish` the final text once the user pauses.
    func toggle(onText: @escaping (String) -> Void, onFinish: @escaping (String) -> Void) async {
        if isListening {
            finish()
            return
        }
        problem = nil
        guard await Self.permitted() else {
            problem = "Allow Tuff to use the microphone and speech recognition in Settings to search by voice."
            return
        }
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
            problem = "Voice search isn’t available for your language right now."
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            started = true
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
            Self.feed(audio.inputNode, into: request)
            audio.prepare()
            try audio.start()
            self.request = request
            self.onText = onText
            self.onFinish = onFinish
            heardText = ""
            task = recognizer.recognitionTask(with: request, resultHandler: Self.resultHandler(for: self))
            isListening = true
            endAfterSilence(seconds: 5)
        } catch {
            problem = "The microphone couldn’t be started."
            stop()
        }
    }

    func stop() {
        // Closing the panel calls this every time; with nothing started there's nothing to do, and
        // touching the audio engine or session would block the main thread (the keyboard waited).
        guard started else { return }
        started = false
        silence?.cancel()
        silence = nil
        if audio.isRunning { audio.stop() }
        audio.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        isListening = false
        onText = nil
        onFinish = nil
        // Switching the session off waits on the audio server: not on the main thread.
        Task.detached(priority: .userInitiated) {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func heard(_ text: String?, isFinal: Bool, failed: Bool) {
        guard isListening else { return }
        if let text, !text.isEmpty {
            heardText = text
            onText?(text)
            endAfterSilence(seconds: 1.2)
        }
        if isFinal || failed { finish() }
    }

    private func finish() {
        let text = heardText
        let onFinish = self.onFinish
        stop()
        if !text.isEmpty { onFinish?(text) }
    }

    private func endAfterSilence(seconds: Double) {
        silence?.cancel()
        silence = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.finish()
        }
    }

    // Audio and recognition call back on their own threads: these are made outside the main actor.

    private nonisolated static func feed(_ input: AVAudioInputNode, into request: SFSpeechAudioBufferRecognitionRequest) {
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
    }

    private nonisolated static func resultHandler(for search: VoiceSearch) -> (SFSpeechRecognitionResult?, Error?) -> Void {
        { [weak search] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failed = error != nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated { search?.heard(text, isFinal: isFinal, failed: failed) }
            }
        }
    }

    private static func permitted() async -> Bool {
        let speech = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
        }
        guard speech else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }
}
