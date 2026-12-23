import AVFoundation
import Foundation
import Observation

/// Reads a Reader Mode article aloud using `AVSpeechSynthesizer` with play/pause and speed control.
@Observable
final class ReaderSpeech: NSObject, AVSpeechSynthesizerDelegate {
    static let speedSteps: [Double] = [0.75, 1.0, 1.25, 1.5, 2.0]

    private(set) var isSpeaking = false
    private(set) var isPaused = false
    private(set) var speedIndex = 1 // 1.0x
    private(set) var currentChunkIndex = 0

    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private let chunks: [String]
    @ObservationIgnored private let language: String?
    @ObservationIgnored private var restarting = false

    var speed: Double { Self.speedSteps[min(max(speedIndex, 0), Self.speedSteps.count - 1)] }

    var speedLabel: String {
        let s = speed
        return s == floor(s) ? "\(Int(s))×" : String(format: "%.2g×", s)
    }

    init(article: ReaderArticle) {
        self.chunks = Self.extractChunks(title: article.title, html: article.html)
        let lang = article.lang.trimmingCharacters(in: .whitespacesAndNewlines)
        self.language = lang.isEmpty ? nil : lang
        super.init()
        synthesizer.delegate = self
    }

    deinit {
        synthesizer.delegate = nil
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
    }

    func togglePlayPause() {
        if isSpeaking && !isPaused {
            synthesizer.pauseSpeaking(at: .word)
            isPaused = true
        } else if isPaused {
            synthesizer.continueSpeaking()
            isPaused = false
        } else {
            start(from: currentChunkIndex < chunks.count ? currentChunkIndex : 0)
        }
    }

    func cycleSpeed() {
        speedIndex = (speedIndex + 1) % Self.speedSteps.count
        if isSpeaking {
            let wasPaused = isPaused
            start(from: currentChunkIndex)
            if wasPaused {
                synthesizer.pauseSpeaking(at: .word)
                isPaused = true
            }
        }
    }

    func stop() {
        restarting = true
        synthesizer.stopSpeaking(at: .immediate)
        restarting = false
        isSpeaking = false
        isPaused = false
        currentChunkIndex = 0
    }

    private func start(from index: Int) {
        guard !chunks.isEmpty else { return }
        restarting = true
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        restarting = false
        currentChunkIndex = min(max(0, index), chunks.count - 1)
        isSpeaking = true
        isPaused = false
        enqueueChunk(at: currentChunkIndex)
    }

    private func enqueueChunk(at index: Int) {
        guard chunks.indices.contains(index) else {
            isSpeaking = false
            isPaused = false
            currentChunkIndex = 0
            return
        }
        let utterance = AVSpeechUtterance(string: chunks[index])
        if let language, let voice = AVSpeechSynthesisVoice(language: language) {
            utterance.voice = voice
        }
        // AVSpeechUtteranceDefaultSpeechRate (~0.5) maps 1.0x; scale cleanly within Apple's range.
        let scaled = Float(Double(AVSpeechUtteranceDefaultSpeechRate) * speed)
        utterance.rate = min(max(scaled, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        synthesizer.speak(utterance)
    }

    // MARK: AVSpeechSynthesizerDelegate

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.restarting, self.isSpeaking else { return }
            self.currentChunkIndex += 1
            if self.currentChunkIndex < self.chunks.count {
                self.enqueueChunk(at: self.currentChunkIndex)
            } else {
                self.isSpeaking = false
                self.isPaused = false
                self.currentChunkIndex = 0
            }
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.restarting else { return }
            self.isSpeaking = false
            self.isPaused = false
        }
    }

    /// Converts Reader HTML into clean spoken paragraphs.
    static func extractChunks(title: String, html: String) -> [String] {
        var result: [String] = []
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTitle.isEmpty { result.append(cleanTitle) }
        let plain = htmlToPlainText(html)
        for paragraph in plain.components(separatedBy: "\n") {
            let trimmed = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { result.append(trimmed) }
        }
        return result
    }

    static func htmlToPlainText(_ html: String) -> String {
        // Insert paragraph breaks for block endings, strip tags, and decode common HTML entities.
        var text = html
            .replacingOccurrences(of: #"(?i)</(p|div|h[1-6]|li|blockquote|br\s*/?|tr|section|article)>"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"(?s)<(script|style)[^>]*>.*?</\1>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        let entities: [(String, String)] = [
            ("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&mdash;", "—"),
            ("&ndash;", "–"), ("&hellip;", "…"), ("&lsquo;", "‘"), ("&rsquo;", "’"),
            ("&ldquo;", "“"), ("&rdquo;", "”"),
        ]
        for (entity, replacement) in entities {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }
        // Collapse horizontal whitespace while preserving paragraph breaks.
        let lines = text.components(separatedBy: .newlines).map { line in
            line.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
        return lines.joined(separator: "\n")
    }
}
