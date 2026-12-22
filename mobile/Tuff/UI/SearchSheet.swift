import Observation
import SwiftUI
import UIKit

/// What's typed in the search panel and what's suggested for it. The field and the suggestions are
/// views of their own (`SearchPanelController` moves them separately) that share this.
@MainActor
@Observable
final class SearchModel {
    var text = ""
    /// The text field itself, so the panel can ask it for the keyboard at once: by way of SwiftUI's
    /// focus the request waits for another update or two, and the keyboard comes that much later.
    @ObservationIgnored weak var textField: UITextField?
    /// Where searches go. The chips that picked it (the engine, Google's AI Mode, Agent find) are
    /// out for now; git history has them (`ModeChips`).
    let mode: SearchMode = .engine
    let suggestions = SuggestionList()
    private(set) var voice = VoiceSearch()

    /// A new search: an empty field, and the suggestions for nothing typed.
    func start(browser: Browser) {
        text = ""
        textField?.text = ""
        voice.stop()
        voice = VoiceSearch()
        suggestions.update(for: "", browser: browser)
    }

    func stop() {
        voice.stop()
    }
}

/// What's in the field's capsule, after the magnifying glass, which `SearchPanelController` draws
/// (the bar's + turns into it).
struct SearchField: View {
    @Environment(Browser.self) private var browser
    let model: SearchModel

    static let height: CGFloat = 48
    /// The middle of the magnifying glass, from the field's left edge.
    static let iconCenter: CGFloat = 26

    var body: some View {
        HStack(spacing: 8) {
            AddressTextField(model: model, browser: browser, text: model.text)
            if !model.text.isEmpty {
                Button {
                    Haptics.select()
                    model.text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear")
            }
            let listening = model.voice.isListening
            Button(action: listen) {
                Image(systemName: listening ? "waveform" : "mic.fill")
                    .symbolEffect(.variableColor.iterative, isActive: listening)
                    .foregroundStyle(listening ? Color.accentColor : .primary)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(listening ? "Stop Listening" : "Search by Voice")
        }
        .padding(.leading, Self.iconCenter + 18)
        .padding(.trailing, 16)
        .frame(height: Self.height)
        .onChange(of: model.text) { _, new in model.suggestions.update(for: new, browser: browser) }
        .onChange(of: browser.recentSearches) {
            if model.text.isEmpty { model.suggestions.update(for: "", browser: browser) }
        }
    }

    private func listen() {
        Haptics.tap()
        let model = model, browser = browser
        Task {
            await model.voice.toggle(onText: { model.text = $0 }, onFinish: { heard in
                Haptics.success()
                model.text = heard
                browser.submit(heard, mode: model.mode)
            })
        }
    }
}

private struct AddressTextField: UIViewRepresentable {
    let model: SearchModel
    let browser: Browser
    let text: String

    func makeCoordinator() -> Coordinator { Coordinator(model: model, browser: browser) }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.placeholder = "Search or enter address"
        field.font = .systemFont(ofSize: 17)
        field.keyboardType = .webSearch
        field.returnKeyType = .go
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.required, for: .vertical)
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.edited(_:)), for: .editingChanged)
        model.textField = field
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        // Only when it was changed elsewhere (a suggestion, voice): the cursor goes to the end.
        if field.text != text { field.text = text }
    }

    @MainActor
    final class Coordinator: NSObject, UITextFieldDelegate {
        private let model: SearchModel
        private let browser: Browser

        init(model: SearchModel, browser: Browser) {
            self.model = model
            self.browser = browser
        }

        @objc func edited(_ field: UITextField) { model.text = field.text ?? "" }

        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            Haptics.tap()
            browser.submit(model.text, mode: model.mode)
            return false
        }

        func textFieldDidEndEditing(_ field: UITextField) {
            // The keyboard went away by itself (dismissed on an iPad, say): so does the panel.
            if browser.searchShown { browser.closeSearch() }
        }
    }
}

/// What's under the field: the suggestions, and why voice search couldn't start.
struct SuggestionArea: View {
    @Environment(Browser.self) private var browser
    let model: SearchModel

    /// Always this tall, however many suggestions there are, so the panel holds still while they
    /// change under the typing; more than fit scroll.
    static let height: CGFloat = 200
    /// Between the field and the suggestions.
    static let gap: CGFloat = 6

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let problem = model.voice.problem {
                Text(problem)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.top, 4)
            }
            SuggestionRows(items: model.suggestions.items, typed: model.text, onPick: open, onFill: fill)
        }
        .padding(.horizontal, 14)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func open(_ suggestion: Suggestion) {
        Haptics.tap()
        switch suggestion.kind {
        case .search: browser.submit(suggestion.text, mode: model.mode)
        case .page(let url): browser.open(url)
        case .tab(let id, _):
            if let tab = browser.tabs.first(where: { $0.id == id }) { browser.switchTo(tab) }
        }
    }

    /// The arrow on a suggestion: puts it in the field to keep typing.
    private func fill(_ suggestion: Suggestion) {
        Haptics.select()
        model.text = suggestion.text + " "
    }
}

/// The suggestions: what was typed in grey, the rest of the suggestion bold, as in the sketch.
private struct SuggestionRows: View {
    let items: [Suggestion]
    let typed: String
    let onPick: (Suggestion) -> Void
    let onFill: (Suggestion) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(items) { item in
                    row(item)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        // The panel sits on the keyboard: dragging the list mustn't take it away.
        .scrollDismissesKeyboard(.never)
    }

    private func row(_ item: Suggestion) -> some View {
        HStack(spacing: 14) {
            leadingIcon(item.kind)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                highlighted(item)
                    .lineLimit(1)
                if let detail = item.detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if item.kind == .search {
                Button { onFill(item) } label: {
                    Image(systemName: "arrow.up.left")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit “\(item.text)”")
            } else if case .tab = item.kind {
                Image(systemName: "square.on.square")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .frame(width: 36)
                    .accessibilityLabel("Open tab")
            }
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        .onTapGesture { onPick(item) }
        .accessibilityAddTraits(.isButton)
    }

    /// The site's icon for a page or tab, a magnifying glass for a search.
    @ViewBuilder
    private func leadingIcon(_ kind: Suggestion.Kind) -> some View {
        switch kind {
        case .search:
            Image(systemName: "magnifyingglass")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.secondary)
        case .page(let url), .tab(_, let url):
            SiteIcon(url: url, size: 24)
        }
    }

    private func highlighted(_ item: Suggestion) -> Text {
        let typed = self.typed.trimmed
        guard item.kind == .search, !typed.isEmpty, item.text.lowercased().hasPrefix(typed.lowercased()) else {
            // Recent searches, before anything is typed, are plain; the engine's are bold.
            return Text(item.text).font(.system(size: 17, weight: item.kind == .search && !typed.isEmpty ? .semibold : .regular))
        }
        let start = Text(item.text.prefix(typed.count)).foregroundStyle(.secondary)
        let rest = Text(item.text.dropFirst(typed.count)).fontWeight(.semibold)
        return Text("\(start)\(rest)").font(.system(size: 17))
    }
}
