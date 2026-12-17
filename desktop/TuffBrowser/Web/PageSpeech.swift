import AVFoundation
import Speech
import WebKit

/// Tuff's own `SpeechRecognition` / `webkitSpeechRecognition` for pages and extension pages
/// (TuffAgent's voice input, dictation buttons on sites).
///
/// WebKit's opens the microphone through the voice-processing unit (see `MicrophoneCapture`):
/// slow to start the first time in a run (0.9–1.4 s before the page heard anything), other audio
/// turned down while it listens, AirPods switched into call mode, and always the Mac's default
/// input. This one listens with the microphone the user ranks first in Settings → Websites →
/// Speech to text, through a plain input unit, and hands the audio to Apple's recognizer
/// (`SFSpeechRecognizer`, on the Mac when the language allows, as WebKit's was).
///
/// A small script in the page's world (main frames only, secure pages only, at document start)
/// puts a stand-in class in place of WebKit's. It adds no listeners until a page starts listening,
/// and talks to Tuff through the `tuffSpeech` message handler; Tuff answers by calling a function
/// whose name changes every launch. Frames other than the main one keep WebKit's.
///
/// Results follow Chrome's shape: in continuous mode each phrase (ended by a pause) becomes a
/// result of its own, final once the recognizer has settled it, with interim ones in between when
/// the page asks for them.
enum PageSpeech {
    static let handlerName = "tuffSpeech"
    /// The page-world function Tuff calls with each event.
    static let key = "__tuffSpeech" + String(UInt64.random(in: 0...UInt64.max), radix: 36)

    private static let userScript = WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
    private static let handler = Handler()
    /// Controllers already given the script (extension pages share their extension's).
    private static let installed = NSHashTable<WKUserContentController>.weakObjects()

    static func install(into controller: WKUserContentController) {
        guard !installed.contains(controller) else { return }
        installed.add(controller)
        controller.addUserScript(userScript)
        controller.add(handler, contentWorld: .page, name: handlerName)
    }

    private final class Handler: NSObject, WKScriptMessageHandler {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let webView = message.webView,
                  let body = message.body as? [String: Any], let op = body["op"] as? String else { return }
            let origin = message.frameInfo.securityOrigin
            MainActor.assumeIsolated {
                SpeechSessions.shared.handle(op: op, body: body, origin: origin, in: webView)
            }
        }
    }

    // MARK: - Page script

    private static let script = #"""
    (function () {
      if (!window.isSecureContext || window.top !== window) return;
      var handlers = window.webkit && window.webkit.messageHandlers;
      var bridge = handlers && handlers.tuffSpeech;
      if (!bridge || typeof EventTarget !== 'function') return;
      var post = function (message) { try { bridge.postMessage(message); } catch (e) {} };
      var Grammars = window.webkitSpeechGrammarList || window.SpeechGrammarList;
      var TYPES = ['audiostart', 'soundstart', 'speechstart', 'speechend', 'soundend', 'audioend', 'result', 'nomatch', 'error', 'start', 'end'];
      var state = new WeakMap(), running = Object.create(null);
      var prefix = Math.random().toString(36).slice(2), count = 0, warmed = false, watching = false;

      function define(target, name, value) {
        Object.defineProperty(target, name, { value: value, enumerable: true, configurable: true });
      }
      function ListOf(items) {
        for (var i = 0; i < items.length; i++) this[i] = items[i];
        define(this, 'length', items.length);
      }
      ListOf.prototype.item = function item(index) { return this[index] === undefined ? null : this[index]; };
      ListOf.prototype[Symbol.iterator] = Array.prototype[Symbol.iterator];

      function SpeechRecognitionAlternative(alternative) {
        define(this, 'transcript', String(alternative.transcript || ''));
        define(this, 'confidence', Number(alternative.confidence) || 0);
      }
      function SpeechRecognitionResult(alternatives, isFinal) {
        ListOf.call(this, alternatives.map(function (a) { return new SpeechRecognitionAlternative(a); }));
        define(this, 'isFinal', !!isFinal);
      }
      SpeechRecognitionResult.prototype = Object.create(ListOf.prototype);
      function SpeechRecognitionResultList(results) { ListOf.call(this, results); }
      SpeechRecognitionResultList.prototype = Object.create(ListOf.prototype);

      class SpeechRecognition extends EventTarget {
        constructor() {
          super();
          var own = { id: null, handlers: Object.create(null), results: [], slots: Object.create(null) };
          state.set(this, own);
          this.lang = '';
          this.continuous = false;
          this.interimResults = false;
          this.maxAlternatives = 1;
          this.grammars = typeof Grammars === 'function' ? new Grammars() : null;
          var self = this;
          TYPES.forEach(function (type) {
            self.addEventListener(type, function (event) {
              var fn = own.handlers[type];
              if (typeof fn === 'function') fn.call(self, event);
            });
          });
          if (!warmed) { warmed = true; post({ op: 'warm', lang: String(navigator.language || '') }); }
        }
        start() {
          var own = state.get(this);
          if (!own) throw new TypeError('Illegal invocation');
          if (own.id) throw new DOMException('Recognition has already started.', 'InvalidStateError');
          own.id = prefix + '-' + (++count);
          own.results = [];
          own.slots = Object.create(null);
          running[own.id] = this;
          if (!watching) {
            watching = true;
            window.addEventListener('pagehide', function () {
              for (var id in running) post({ op: 'abort', id: id });
            });
          }
          var most = Math.floor(Number(this.maxAlternatives)) || 1;
          post({
            op: 'start', id: own.id,
            lang: String(this.lang || navigator.language || 'en-US'),
            continuous: !!this.continuous, interimResults: !!this.interimResults,
            maxAlternatives: Math.max(1, Math.min(most, 10))
          });
        }
        stop() { var own = state.get(this); if (own && own.id) post({ op: 'stop', id: own.id }); }
        abort() { var own = state.get(this); if (own && own.id) post({ op: 'abort', id: own.id }); }
      }
      TYPES.forEach(function (type) {
        Object.defineProperty(SpeechRecognition.prototype, 'on' + type, {
          configurable: true, enumerable: true,
          get: function () { var own = state.get(this); return (own && own.handlers[type]) || null; },
          set: function (fn) { var own = state.get(this); if (own) own.handlers[type] = typeof fn === 'function' ? fn : null; }
        });
      });

      function dispatch(id, type, data) {
        var target = running[id];
        if (!target) return;
        var own = state.get(target), event;
        if (type === 'result') {
          var slot = own.slots[data.segment];
          if (slot === undefined) { slot = own.results.length; own.slots[data.segment] = slot; }
          own.results[slot] = new SpeechRecognitionResult(data.alternatives || [], data.final);
          event = new Event('result');
          define(event, 'resultIndex', slot);
          define(event, 'results', new SpeechRecognitionResultList(own.results));
          define(event, 'interpretation', null);
          define(event, 'emma', null);
        } else if (type === 'error') {
          event = new Event('error');
          define(event, 'error', String(data.error || 'aborted'));
          define(event, 'message', String(data.message || ''));
        } else {
          event = new Event(type);
        }
        if (type === 'end') { delete running[id]; own.id = null; }
        target.dispatchEvent(event);
      }
      Object.defineProperty(window, '\#(key)', { value: dispatch });
      ['SpeechRecognition', 'webkitSpeechRecognition'].forEach(function (name) {
        Object.defineProperty(window, name, { value: SpeechRecognition, writable: true, configurable: true, enumerable: false });
      });
    })();
    """#
}

/// The recognitions running in pages. One at a time, as in Chrome: starting one ends any other.
final class SpeechSessions {
    static let shared = SpeechSessions()

    private var sessions: [String: SpeechSession] = [:]
    /// Core Audio and the recognizer take a moment to wake the first time in a run.
    private var warmed = false
    let setupQueue = DispatchQueue(label: "Tuff.PageSpeech", qos: .userInitiated)

    func handle(op: String, body: [String: Any], origin: WKSecurityOrigin, in webView: WKWebView) {
        guard let id = body["id"] as? String ?? (op == "warm" ? "" : nil), id.count <= 64 else { return }
        let key = Self.key(webView, id)
        switch op {
        case "warm":
            warm(language: body["lang"] as? String)
        case "start":
            guard sessions[key] == nil else { return }
            for session in sessions.values { session.abort() }
            let options = SpeechSession.Options(
                language: (body["lang"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? Locale.preferredLanguages.first ?? "en-US",
                continuous: body["continuous"] as? Bool ?? false,
                interimResults: body["interimResults"] as? Bool ?? false,
                maxAlternatives: max(1, min(body["maxAlternatives"] as? Int ?? 1, 10))
            )
            let session = SpeechSession(id: id, webView: webView, options: options) { [weak self] in
                self?.sessions.removeValue(forKey: key)
                self?.updateIndicator(for: webView)
            }
            sessions[key] = session
            updateIndicator(for: webView)
            session.start(origin: origin)
        case "stop":
            sessions[key]?.stop()
        case "abort":
            sessions[key]?.abort()
        default:
            break
        }
    }

    // MARK: - The tab's microphone indicator

    func isListening(in webView: WKWebView) -> Bool {
        sessions.values.contains { $0.webView === webView }
    }

    func isMuted(in webView: WKWebView) -> Bool {
        let mine = sessions.values.filter { $0.webView === webView }
        return !mine.isEmpty && mine.allSatisfy(\.muted)
    }

    func stopAll(in webView: WKWebView) {
        for session in sessions.values where session.webView === webView { session.abort() }
    }

    func setMuted(_ muted: Bool, in webView: WKWebView) {
        for session in sessions.values where session.webView === webView { session.setMuted(muted) }
    }

    private func updateIndicator(for webView: WKWebView) {
        (webView as? TuffWebView)?.tab?.speechStateChanged()
    }

    // MARK: - Warming

    private func warm(language: String?) {
        guard !warmed else { return }
        warmed = true
        setupQueue.async {
            _ = Microphones.inputs()
            var description = AudioComponentDescription(
                componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0
            )
            _ = AudioComponentFindNext(nil, &description)
            if SFSpeechRecognizer.authorizationStatus() == .authorized {
                _ = SFSpeechRecognizer(locale: Locale(identifier: language ?? "en-US"))?.isAvailable
            }
        }
    }

    private static func key(_ webView: WKWebView, _ id: String) -> String {
        "\(ObjectIdentifier(webView).hashValue)|\(id)"
    }
}

/// One `start()` to `end`.
final class SpeechSession {
    struct Options {
        let language: String
        let continuous: Bool
        let interimResults: Bool
        let maxAlternatives: Int
    }

    private enum Phase { case starting, listening, stopping, ended }

    let id: String
    private(set) weak var webView: WKWebView?
    private let options: Options
    private let onEnd: () -> Void
    private var phase = Phase.starting
    private(set) var muted = false

    private var recognizer: SFSpeechRecognizer?
    private var capture: MicrophoneCapture?
    /// The phrase being heard now; audio goes to its request (from the capture queue).
    private let audioLock = NSLock()
    private var liveRequest: SFSpeechAudioBufferRecognitionRequest?
    private var heardAudio = false
    private var segment = 0
    private var tasks: [Int: SFSpeechRecognitionTask] = [:]
    private var lastText: [Int: [[String: Any]]] = [:]
    private var settled: Set<Int> = []
    /// Phrases in a row the recognizer ended at once, with nothing heard: it isn't working.
    private var emptyEnds = 0
    private var segmentStarted = Date()
    private var audioStarted = false
    private var speechStarted = false
    private var pauseTimer: Timer?
    private var noSpeechTimer: Timer?
    private var watchTimer: Timer?
    private var stopDeadline: Timer?

    /// A phrase ends after this long without the recognizer hearing anything new.
    private static let pause: TimeInterval = 1.0
    /// As in Chrome, a one-shot recognition that hears nothing gives up.
    private static let noSpeechTimeout: TimeInterval = 8

    init(id: String, webView: WKWebView, options: Options, onEnd: @escaping () -> Void) {
        self.id = id
        self.webView = webView
        self.options = options
        self.onEnd = onEnd
    }

    // MARK: - Starting

    func start(origin: WKSecurityOrigin) {
        guard Self.isSecure(origin) else { fail("not-allowed", "Speech recognition needs a secure page."); return }
        askSite(origin: origin) { [weak self] allowed in
            guard let self, self.phase == .starting else { return }
            guard allowed else { self.fail("not-allowed", "Microphone access was not allowed."); return }
            self.askMac()
        }
        watchTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                // The tab closed or went to sleep: nobody is left to hear the result.
                if let self, self.webView == nil { self.abort() }
            }
        }
    }

    /// The site's permission, as for any other use of the microphone.
    private func askSite(origin: WKSecurityOrigin, then decide: @escaping (Bool) -> Void) {
        guard let webView else { decide(false); return }
        if let tab = (webView as? TuffWebView)?.tab {
            tab.askPermission(origin: origin, kind: .microphone) { decide($0 == true) }
        } else if let panel = webView.uiDelegate as? SidePanelHost {
            panel.askPermission(origin: origin, kind: .microphone, then: decide)
        } else {
            decide(false)
        }
    }

    /// macOS's own permissions for Tuff: the microphone and speech recognition.
    private func askMac() {
        SpeechSessions.shared.setupQueue.async {
            let microphone = AVCaptureDevice.authorizationStatus(for: .audio)
            let speech = SFSpeechRecognizer.authorizationStatus()
            let finish: (Bool, Bool) -> Void = { microphoneAllowed, speechAllowed in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard self.phase == .starting else { return }
                        if !microphoneAllowed {
                            self.fail("not-allowed", "Tuff isn't allowed to use the microphone (System Settings → Privacy & Security → Microphone).")
                        } else if !speechAllowed {
                            self.fail("service-not-allowed", "Tuff isn't allowed to use speech recognition (System Settings → Privacy & Security → Speech Recognition).")
                        } else {
                            self.begin()
                        }
                    }
                }
            }
            let askSpeech: (Bool) -> Void = { microphoneAllowed in
                guard microphoneAllowed else { finish(false, false); return }
                if speech == .notDetermined {
                    SFSpeechRecognizer.requestAuthorization { finish(true, $0 == .authorized) }
                } else {
                    finish(true, speech == .authorized)
                }
            }
            if microphone == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio, completionHandler: askSpeech)
            } else {
                askSpeech(microphone == .authorized)
            }
        }
    }

    /// Both permissions in hand: the recognizer starts here while the microphone opens on the
    /// setup queue.
    private func begin() {
        let locale = Locale(identifier: options.language.replacingOccurrences(of: "_", with: "-"))
        guard let recognizer = SFSpeechRecognizer(locale: locale) else {
            fail("language-not-supported", "Speech recognition doesn't support \(options.language).")
            return
        }
        guard recognizer.isAvailable else {
            fail("network", "Speech recognition isn't available right now.")
            return
        }
        self.recognizer = recognizer
        phase = .listening
        startSegment()
        #if DEBUG
        // TUFF_SPEECH_TEST_FILE: hear an audio file, at its own pace, instead of the microphone.
        if let path = ProcessInfo.processInfo.environment["TUFF_SPEECH_TEST_FILE"] {
            playTestFile(path)
            return
        }
        #endif
        let order = AppSettings.shared.privacy.speechMicrophones
        SpeechSessions.shared.setupQueue.async { [weak self] in
            guard let device = Microphones.preferred(order: order) else {
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.fail("audio-capture", "No microphone was found.") } }
                return
            }
            let capture = MicrophoneCapture(device: device.id) { [weak self] buffer in
                self?.hear(buffer)
            } onLost: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.fail("audio-capture", "The microphone was disconnected.") }
                }
            }
            do {
                try capture.start()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.phase == .listening || self.phase == .stopping else {
                            capture.stop()
                            return
                        }
                        self.capture = capture
                        if self.muted { capture.setMuted(true) }
                        if self.phase == .stopping { self.closeMicrophone() }
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.fail("audio-capture", "The microphone couldn't be opened.") }
                }
            }
        }
    }

    #if DEBUG
    private func playTestFile(_ path: String) {
        SpeechSessions.shared.setupQueue.async { [weak self] in
            guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
                  let converter = AVAudioConverter(from: file.processingFormat, to: MicrophoneCapture.outputFormat) else { return }
            let chunk = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
            // A second of quiet before and after, as when someone starts and stops talking.
            let silence = AVAudioPCMBuffer(pcmFormat: MicrophoneCapture.outputFormat, frameCapacity: 1600)!
            silence.frameLength = 1600
            for _ in 0..<10 { self?.hear(silence); Thread.sleep(forTimeInterval: 0.1) }
            while let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk),
                  (try? file.read(into: input, frameCount: chunk)) != nil, input.frameLength > 0 {
                let output = AVAudioPCMBuffer(pcmFormat: MicrophoneCapture.outputFormat, frameCapacity: 1700)!
                var given = false
                converter.convert(to: output, error: nil) { _, status in
                    if given { status.pointee = .noDataNow; return nil }
                    given = true
                    status.pointee = .haveData
                    return input
                }
                self?.hear(output)
                Thread.sleep(forTimeInterval: 0.1)
            }
            for _ in 0..<40 { self?.hear(silence); Thread.sleep(forTimeInterval: 0.1) }
        }
    }
    #endif

    // MARK: - Audio and phrases

    /// Capture queue.
    private func hear(_ buffer: AVAudioPCMBuffer) {
        audioLock.lock()
        liveRequest?.append(buffer)
        let first = !heardAudio
        heardAudio = true
        audioLock.unlock()
        if first {
            DispatchQueue.main.async { MainActor.assumeIsolated { self.audioBegan() } }
        }
    }

    private func audioBegan() {
        guard phase == .listening, !audioStarted else { return }
        audioStarted = true
        send("start")
        send("audiostart")
        if !options.continuous {
            noSpeechTimer = Timer.scheduledTimer(withTimeInterval: Self.noSpeechTimeout, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.speechStarted, self.phase == .listening else { return }
                    self.fail("no-speech", "No speech was heard.")
                }
            }
        }
    }

    /// A new phrase: its own request, which the audio goes to from now on.
    private func startSegment() {
        guard let recognizer else { return }
        segment += 1
        segmentStarted = Date()
        let number = segment
        let request = SFSpeechAudioBufferRecognitionRequest()
        // Always partial: they are how a pause is noticed, even when the page doesn't want them.
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        audioLock.lock()
        liveRequest = request
        audioLock.unlock()
        tasks[number] = recognizer.recognitionTask(with: request) { [weak self] result, error in
            MainActor.assumeIsolated { self?.recognized(result, error: error, segment: number) }
        }
    }

    private func recognized(_ result: SFSpeechRecognitionResult?, error: Error?, segment number: Int) {
        guard phase != .ended, !settled.contains(number) else { return }
        if let result {
            let alternatives = result.transcriptions.prefix(options.maxAlternatives).map { transcription -> [String: Any] in
                let confidences = transcription.segments.map(\.confidence).filter { $0 > 0 }
                let confidence = confidences.isEmpty ? 0 : confidences.reduce(0, +) / Float(confidences.count)
                return ["transcript": transcription.formattedString, "confidence": Double(confidence)]
            }
            let text = result.bestTranscription.formattedString
            if !text.isEmpty {
                emptyEnds = 0
                if !speechStarted {
                    speechStarted = true
                    noSpeechTimer?.invalidate()
                    send("soundstart")
                    send("speechstart")
                }
                lastText[number] = alternatives
            }
            if result.isFinal {
                settle(number)
            } else if !text.isEmpty {
                if options.interimResults { send("result", ["segment": number, "final": false, "alternatives": alternatives]) }
                if number == segment, phase == .listening { waitForPause() }
            }
            return
        }
        if error != nil { settle(number) }
    }

    private func waitForPause() {
        pauseTimer?.invalidate()
        pauseTimer = Timer.scheduledTimer(withTimeInterval: Self.pause, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.phraseEnded() }
        }
    }

    /// The speaker paused: the phrase is finished. One-shot recognition stops here; continuous
    /// recognition goes on listening with a new phrase while this one settles.
    private func phraseEnded() {
        guard phase == .listening else { return }
        guard options.continuous else { stop(); return }
        let finished = tasks[segment]
        let request = liveRequestNow()
        startSegment()
        request?.endAudio()
        if finished == nil { settle(segment - 1) }
    }

    /// A phrase is done (final result, or the recognizer gave up on it): its words go to the page.
    private func settle(_ number: Int) {
        guard !settled.contains(number) else { return }
        settled.insert(number)
        tasks.removeValue(forKey: number)
        if let alternatives = lastText[number] {
            send("result", ["segment": number, "final": true, "alternatives": alternatives])
        }
        switch phase {
        case .listening:
            if lastText[number] == nil, number == segment, Date().timeIntervalSince(segmentStarted) < 2 {
                emptyEnds += 1
                if emptyEnds >= 3 { fail("network", "Speech recognition stopped working."); return }
            }
            if !options.continuous, lastText[number] != nil {
                stop()
            } else if number == segment {
                // The recognizer ended the live phrase itself (its time limit): keep listening.
                startSegment()
            }
        case .stopping:
            if tasks.isEmpty { finish(error: nil) }
        default:
            break
        }
    }

    private func liveRequestNow() -> SFSpeechAudioBufferRecognitionRequest? {
        audioLock.lock()
        defer { audioLock.unlock() }
        return liveRequest
    }

    // MARK: - Stopping

    /// `stop()`: stop listening, and give the page what was heard.
    func stop() {
        guard phase == .listening || phase == .starting else { return }
        if phase == .starting { finish(error: nil); return }
        phase = .stopping
        pauseTimer?.invalidate()
        let request = liveRequestNow()
        closeMicrophone()
        request?.endAudio()
        if tasks.isEmpty { finish(error: nil); return }
        stopDeadline = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish(error: nil) }
        }
    }

    /// `abort()`, another recognition starting, the page going away: stop with no more results.
    func abort() {
        guard phase != .ended else { return }
        finish(error: ("aborted", "Recognition was aborted."))
    }

    func setMuted(_ muted: Bool) {
        self.muted = muted
        capture?.setMuted(muted)
    }

    private func fail(_ error: String, _ message: String) {
        guard phase != .ended else { return }
        finish(error: (error, message))
    }

    private func closeMicrophone() {
        audioLock.lock()
        liveRequest = nil
        audioLock.unlock()
        if let capture {
            self.capture = nil
            SpeechSessions.shared.setupQueue.async { capture.stop() }
        }
    }

    private func finish(error: (String, String)?) {
        guard phase != .ended else { return }
        let wasListening = audioStarted
        phase = .ended
        for timer in [pauseTimer, noSpeechTimer, watchTimer, stopDeadline] { timer?.invalidate() }
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        closeMicrophone()
        if let error { send("error", ["error": error.0, "message": error.1]) }
        if speechStarted {
            send("speechend")
            send("soundend")
        }
        if wasListening { send("audioend") }
        send("end")
        onEnd()
    }

    // MARK: - To the page

    private func send(_ type: String, _ data: [String: Any] = [:]) {
        guard let webView else { return }
        webView.callAsyncJavaScript(
            "const f = window[k]; if (typeof f === 'function') f(id, type, data);",
            arguments: ["k": PageSpeech.key, "id": id, "type": type, "data": data],
            in: nil, in: .page, completionHandler: nil
        )
    }

    /// As WebKit requires for the microphone: https, the Mac itself, or an extension's page.
    private static func isSecure(_ origin: WKSecurityOrigin) -> Bool {
        let scheme = origin.protocol.lowercased()
        if scheme == "https" || scheme.hasSuffix("-extension") { return true }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(origin.host.lowercased())
    }
}
