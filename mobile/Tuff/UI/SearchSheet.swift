import SwiftUI

/// The search sheet (mobile/PLAN.md): where a search goes (the engine, Google's AI Mode, Agent find
/// later), the field with voice search, and suggestions.
struct SearchSheet: View {
    @Environment(Browser.self) private var browser
    let request: SearchRequest

    @State private var text: String
    @State private var selection: TextSelection?
    @State private var mode: SearchMode = .engine
    @State private var suggestions = SuggestionList()
    @State private var voice = VoiceSearch()
    @FocusState private var focused: Bool

    init(request: SearchRequest) {
        self.request = request
        _text = State(initialValue: request.text)
        // An address to edit starts selected, so typing replaces it.
        _selection = State(initialValue: request.text.isEmpty ? nil
                           : TextSelection(range: request.text.startIndex..<request.text.endIndex))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ModeChips(mode: $mode, onPick: pick)
            field
            if let problem = voice.problem {
                Text(problem)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
            }
            SuggestionRows(items: suggestions.items, typed: text, onPick: open, onFill: fill)
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(.systemBackground).ignoresSafeArea())
        .onAppear {
            focused = true
            suggestions.update(for: text, browser: browser)
        }
        .onChange(of: text) { _, new in suggestions.update(for: new, browser: browser) }
        .onDisappear { voice.stop() }
    }

    private var field: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search or enter address", text: $text, selection: $selection)
                .focused($focused)
                .keyboardType(.webSearch)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .onSubmit { browser.submit(text, mode: mode) }
                .font(.system(size: 17))
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear")
            }
            Button(action: listen) {
                Image(systemName: voice.isListening ? "waveform" : "mic.fill")
                    .symbolEffect(.variableColor.iterative, isActive: voice.isListening)
                    .foregroundStyle(voice.isListening ? Color.accentColor : .primary)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(voice.isListening ? "Stop Listening" : "Search by Voice")
        }
        .padding(.horizontal, 14)
        .frame(height: 50)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private func pick(_ picked: SearchMode) {
        mode = picked
        if !text.trimmed.isEmpty { browser.submit(text, mode: picked) }
    }

    private func open(_ suggestion: Suggestion) {
        switch suggestion.kind {
        case .search: browser.submit(suggestion.text, mode: mode)
        case .page(let url): browser.open(url, replacingCurrent: request.replacesCurrent)
        case .tab(let id, _):
            if let tab = browser.tabs.first(where: { $0.id == id }) { browser.switchTo(tab) }
        }
    }

    /// The arrow on a suggestion: puts it in the field to keep typing.
    private func fill(_ suggestion: Suggestion) {
        text = suggestion.text + " "
        selection = TextSelection(insertionPoint: text.endIndex)
    }

    private func listen() {
        Task {
            await voice.toggle(onText: { text = $0 }, onFinish: { heard in
                text = heard
                browser.submit(heard, mode: mode)
            })
        }
    }
}

/// Where the search goes, and the way out of the sheet.
private struct ModeChips: View {
    @Environment(Browser.self) private var browser
    @Binding var mode: SearchMode
    let onPick: (SearchMode) -> Void

    var body: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(SearchMode.allCases) { chip($0) }
                }
                .padding(.vertical, 2)
            }
            .scrollClipDisabled()
            Button { browser.search = nil } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 38, height: 38)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel("Close")
        }
    }

    private func chip(_ chipMode: SearchMode) -> some View {
        let selected = mode == chipMode
        return Button { onPick(chipMode) } label: {
            HStack(spacing: 6) {
                icon(chipMode)
                Text(label(chipMode))
                    .font(.system(size: 15, weight: .semibold))
                if !chipMode.isAvailable {
                    Text("Coming soon")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!chipMode.isAvailable)
        .opacity(chipMode.isAvailable ? 1 : 0.55)
        .glassEffect(selected ? .regular.tint(.accentColor.opacity(0.35)).interactive() : .regular.interactive(), in: .capsule)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func label(_ chipMode: SearchMode) -> String {
        switch chipMode {
        case .engine: browser.settings.searchEngine == .custom ? "Search" : browser.settings.searchEngine.label
        case .aiMode: "AI Mode"
        case .agentFind: "Agent find"
        }
    }

    @ViewBuilder
    private func icon(_ chipMode: SearchMode) -> some View {
        switch chipMode {
        case .engine:
            let engine = browser.settings.searchEngine
            if engine == .custom {
                Image(systemName: "magnifyingglass")
            } else {
                Image("SearchEngine-\(engine.rawValue)")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 18, height: 18)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
        case .aiMode:
            Image(systemName: "sparkle")
                .foregroundStyle(LinearGradient(colors: [.blue, .purple, .pink], startPoint: .topLeading, endPoint: .bottomTrailing))
        case .agentFind:
            Image(systemName: "sparkle.magnifyingglass")
        }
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
                    if item.id != items.last?.id {
                        Divider().padding(.leading, 46)
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func row(_ item: Suggestion) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol(item.kind))
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 24)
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
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        .onTapGesture { onPick(item) }
        .accessibilityAddTraits(.isButton)
    }

    private func symbol(_ kind: Suggestion.Kind) -> String {
        switch kind {
        case .search: "magnifyingglass"
        case .page: "clock.arrow.circlepath"
        case .tab: "square.on.square"
        }
    }

    private func highlighted(_ item: Suggestion) -> Text {
        let typed = self.typed.trimmed
        guard item.kind == .search, !typed.isEmpty, item.text.lowercased().hasPrefix(typed.lowercased()) else {
            return Text(item.text).font(.system(size: 17, weight: item.kind == .search ? .semibold : .regular))
        }
        let start = Text(item.text.prefix(typed.count)).foregroundStyle(.secondary)
        let rest = Text(item.text.dropFirst(typed.count)).fontWeight(.semibold)
        return Text("\(start)\(rest)").font(.system(size: 17))
    }
}
