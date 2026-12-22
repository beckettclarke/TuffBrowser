import AppKit
import Observation
import SwiftUI
#if canImport(FoundationModels)
import FoundationModels
#endif

/// On-device page summary and "ask about this page" powered by Apple's `FoundationModels`
/// framework (macOS 26+). Runs strictly locally over the text extracted by Reader — nothing
/// is ever sent to any server.
@Observable
final class PageAssistant {
    struct Message: Identifiable, Equatable {
        enum Role: Equatable { case user, assistant }
        let id = UUID()
        let role: Role
        var text: String
    }

    let pageTitle: String
    let pageURL: URL?
    let pageText: String
    var messages: [Message] = []
    var isWorking = false
    var errorMessage: String?

    @ObservationIgnored private var backingSession: AnyObject?

    init(title: String, url: URL?, text: String) {
        self.pageTitle = title
        self.pageURL = url
        // Keep context comfortably inside on-device token limits (~12,000 chars).
        self.pageText = String(text.prefix(12_000))
    }

    /// Whether on-device FoundationModels is available on this Mac right now.
    static var availabilityNote: String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return nil
            case .unavailable(let reason):
                switch reason {
                case .appleIntelligenceNotEnabled:
                    return "Turn on Apple Intelligence in System Settings to summarize pages on device."
                case .deviceNotEligible:
                    return "On-device summaries require a Mac that supports Apple Intelligence."
                case .modelNotReady:
                    return "The on-device model is still downloading in macOS. Try again shortly."
                @unknown default:
                    return "The on-device language model isn’t available right now."
                }
            }
        }
        #endif
        return "On-device page summaries require macOS 26 with Apple Intelligence."
    }

    static var isAvailable: Bool { availabilityNote == nil }

    @MainActor
    func summarize() {
        ask("Summarize this page clearly in 3 to 5 concise bullet points.", showUserPrompt: false)
    }

    @MainActor
    func ask(_ question: String, showUserPrompt: Bool = true) {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isWorking else { return }
        if showUserPrompt {
            messages.append(Message(role: .user, text: trimmed))
        }
        if let note = Self.availabilityNote {
            errorMessage = note
            return
        }
        errorMessage = nil
        isWorking = true

        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.isWorking = false }
                do {
                    let session = self.getOrCreateSession()
                    let reply = try await session.respond(to: trimmed)
                    self.messages.append(Message(role: .assistant, text: reply.content.trimmingCharacters(in: .whitespacesAndNewlines)))
                } catch {
                    self.errorMessage = error.localizedDescription
                }
            }
            return
        }
        #endif
        isWorking = false
        errorMessage = Self.availabilityNote
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private func getOrCreateSession() -> LanguageModelSession {
        if let existing = backingSession as? LanguageModelSession { return existing }
        let instructions = """
        You are Tuff's private, on-device reading assistant. Answer strictly from the web page text below. \
        Be concise, factual, and direct. If the page does not contain the answer, say so clearly.

        Page title: \(pageTitle)
        Page text:
        \(pageText)
        """
        let session = LanguageModelSession(instructions: instructions)
        backingSession = session
        return session
    }
    #endif
}

// MARK: - Tab integration

extension Tab {
    /// Opens the on-device Page Assistant for this tab using Reader's extracted article text
    /// (falling back to the page's visible body text if Reader doesn't match the layout).
    @MainActor
    func openPageAssistant() {
        if pageAssistant != nil { return }
        if let reader {
            let text = ReaderSpeech.htmlToPlainText(reader.article.html)
            let assistant = PageAssistant(title: reader.article.title.isEmpty ? displayTitle : reader.article.title, url: url, text: text)
            withAnimation(Motion.snappy) { pageAssistant = assistant }
            assistant.summarize()
            return
        }
        guard let webView, isAwake else { return }
        webView.callAsyncJavaScript(ReaderScript.extract, arguments: [:], in: nil, in: .defaultClient) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.webView === webView else { return }
                if case .success(let value) = result, let article = ReaderArticle(value) {
                    let text = ReaderSpeech.htmlToPlainText(article.html)
                    let assistant = PageAssistant(title: article.title.isEmpty ? self.displayTitle : article.title, url: self.url, text: text)
                    withAnimation(Motion.snappy) { self.pageAssistant = assistant }
                    assistant.summarize()
                    return
                }
                // Fallback for non-article pages: extract visible innerText cleanly in isolated world.
                webView.callAsyncJavaScript(
                    "return (document.body && document.body.innerText) ? document.body.innerText.slice(0, 12000) : ''",
                    arguments: [:], in: nil, in: .defaultClient
                ) { [weak self] textResult in
                    Task { @MainActor [weak self] in
                        guard let self, self.webView === webView else { return }
                        let bodyText = (try? textResult.get() as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        guard !bodyText.isEmpty else {
                            self.browser?.show(Toast(symbol: "text.line.2.summary", text: "Nothing readable on this page"))
                            return
                        }
                        let assistant = PageAssistant(title: self.displayTitle, url: self.url, text: bodyText)
                        withAnimation(Motion.snappy) { self.pageAssistant = assistant }
                        assistant.summarize()
                    }
                }
            }
        }
    }

    func closePageAssistant() {
        guard pageAssistant != nil else { return }
        withAnimation(Motion.quick) { pageAssistant = nil }
    }
}

// MARK: - Panel UI

struct PageAssistantCard: View {
    @Environment(BrowserState.self) private var state
    @Environment(\.accent) private var accent
    let tab: Tab
    let assistant: PageAssistant
    @State private var question = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "text.line.2.summary")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Page Summary")
                        .font(.system(size: 13, weight: .semibold))
                    Text("On-device · Nothing leaves your Mac")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.primary.opacity(0.5))
                }
                Spacer(minLength: 4)
                IconButton(symbol: "xmark", size: 10, weight: .bold, side: 24, help: "Close") {
                    tab.closePageAssistant()
                }
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let error = assistant.errorMessage {
                        Text(error)
                            .font(.system(size: 12))
                            .foregroundStyle(.primary.opacity(0.7))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(assistant.messages) { msg in
                        VStack(alignment: .leading, spacing: 4) {
                            if msg.role == .user {
                                Text(msg.text)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(accent)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else {
                                MarkdownText(msg.text)
                                    .foregroundStyle(.primary.opacity(0.9))
                                    .environment(\.openURL, OpenURLAction { url in
                                        // The answer can repeat links from the page: web pages only.
                                        guard ["http", "https"].contains(url.scheme?.lowercased()) else { return .discarded }
                                        state.newTab(url: url, after: tab)
                                        return .handled
                                    })
                                HStack {
                                    Spacer()
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(msg.text, forType: .string)
                                        state.show(Toast(symbol: "doc.on.doc", text: "Copied response"))
                                    } label: {
                                        Label("Copy", systemImage: "doc.on.doc")
                                            .font(.system(size: 10.5, weight: .medium))
                                            .foregroundStyle(.primary.opacity(0.55))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(msg.role == .user ? accent.opacity(0.1) : .primary.opacity(0.05))
                        )
                    }
                    if assistant.isWorking {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Thinking on device…")
                                .font(.system(size: 12))
                                .foregroundStyle(.primary.opacity(0.6))
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .frame(maxHeight: 320)

            HStack(spacing: 6) {
                TextField("Ask about this page…", text: $question)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.primary.opacity(0.08)))
                    .onSubmit { submit() }
                Button(action: submit) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 19))
                        .foregroundStyle(question.trimmed.isEmpty || assistant.isWorking ? .primary.opacity(0.25) : accent)
                }
                .buttonStyle(.plain)
                .disabled(question.trimmed.isEmpty || assistant.isWorking)
            }
        }
        .padding(12)
        .frame(width: 340)
        .background(
            ZStack {
                VisualEffect(material: .popover, blending: .withinWindow)
                Color(nsColor: state.currentTint).opacity(0.25)
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.primary.opacity(0.14), lineWidth: 0.5))
        .modifier(CardShadow(cornerRadius: 14, opacity: 0.28, radius: 16, y: 6, hollow: true))
        .environment(\.colorScheme, AppSettings.shared.chromeScheme(for: state.currentTint))
    }

    private func submit() {
        let q = question.trimmed
        guard !q.isEmpty else { return }
        question = ""
        assistant.ask(q)
    }
}
