import SwiftUI

/// The search panel (mobile/PLAN.md): frosted glass on the keyboard, with the
/// page shrunk into a card above it (`RootView`; tapping it closes the panel). Inside are the field,
/// with voice search, the suggestions in a list of fixed height, and chips over the keyboard that
/// pick where a search goes (the engine, Google's AI Mode, Agent find later).
///
/// Opening, the bar itself rises with the keyboard and becomes the panel's top:
/// its + widens into the field, its tabs and ^ ride up and fade, and the suggestions come up under
/// it; closing runs it backwards. The panel stays solid the whole way (nothing fades over the page).
/// It's laid out in its final place above the keyboard (`Keyboard`), never moved by the keyboard's
/// safe area, and everything is animated by one spring (`Motion.keyboard`) from
/// `Browser.searchShown`, started with the keyboard, so field, panel, page and keyboard move together.
struct SearchSheet: View {
    @Environment(Browser.self) private var browser

    @State private var text = ""
    @State private var selection: TextSelection?
    @State private var mode: SearchMode = .engine
    @State private var suggestions = SuggestionList()
    @State private var voice = VoiceSearch()
    /// The panel's height above the keyboard, less its top padding, measured; a close guess until then.
    @State private var bodyHeight: CGFloat = 298
    @FocusState private var focused: Bool

    private static let inset: CGFloat = 14
    private static let fieldHeight: CGFloat = 48

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let shown = browser.searchShown
            let plus = browser.plusFrame ?? CGRect(x: (size.width - 84) / 2, y: size.height - 82, width: 84, height: 40)
            // Open, the field sits `inset` below the panel's top; down at the bar, the panel's top is
            // the bar's and the field row is centred on +.
            let topPadding = shown ? Self.inset : (BarMetrics.height - Self.fieldHeight) / 2
            let openTop = size.height - Keyboard.shared.height - bodyHeight - Self.inset
            let top = shown ? openTop : plus.midY - BarMetrics.height / 2
            let field = CGRect(x: Self.inset, y: openTop + Self.inset,
                               width: size.width - 2 * Self.inset, height: Self.fieldHeight)
            ZStack(alignment: .topLeading) {
                // Tapping the page above closes the panel.
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { browser.closeSearch() }
                    .accessibilityLabel("Close Search")
                    .accessibilityAddTraits(.isButton)
                PanelBackdrop(asBar: !shown, barHeight: size.height - (plus.midY - BarMetrics.height / 2))
                    .frame(width: size.width, height: size.height + 40)
                    .offset(y: top)
                MorphingField(frame: shown ? field : plus, shown: shown)
                panel
                    .frame(width: size.width)
                    .padding(.top, topPadding)
                    .offset(y: top)
                // The bar's tabs and ^, carried up and fading out.
                BarRow(plusSlot: false)
                    .frame(width: size.width)
                    .offset(y: top + topPadding + Self.fieldHeight / 2 - BarMetrics.height / 2)
                    .opacity(shown ? 0 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .allowsHitTesting(shown)
        }
        .ignoresSafeArea()
        .accessibilityAction(.escape) { browser.closeSearch() }
        .onAppear {
            // The keyboard and the panel start up in the same moment, on the same spring.
            focused = true
            browser.showSearch()
            suggestions.update(for: text, browser: browser)
        }
        .onChange(of: focused) { _, now in
            // The keyboard went away by itself (dismissed on an iPad, say): so does the panel.
            if !now, browser.searchShown { browser.closeSearch() }
        }
        .onChange(of: text) { _, new in suggestions.update(for: new, browser: browser) }
        .onChange(of: browser.recentSearches) {
            if text.isEmpty { suggestions.update(for: text, browser: browser) }
        }
        .onDisappear { voice.stop() }
    }

    /// The field and what's under it. Their top padding is the caller's (it changes as the panel
    /// opens); the height measured is without it.
    private var panel: some View {
        let shown = browser.searchShown
        return VStack(alignment: .leading, spacing: 4) {
            field
                .opacity(shown ? 1 : 0)
            VStack(alignment: .leading, spacing: 4) {
                if let problem = voice.problem {
                    Text(problem)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.top, 4)
                }
                SuggestionRows(items: suggestions.items, typed: text, onPick: open, onFill: fill)
                    .padding(.top, 2)
                ModeChips(mode: $mode, onPick: pick)
                    .padding(.top, 4)
            }
            // Down at the bar, only the bar shows.
            .opacity(shown ? 1 : 0)
        }
        .padding(.horizontal, Self.inset)
        .padding(.bottom, 8)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bodyHeight = $0 }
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
        .padding(.horizontal, 16)
        .frame(height: Self.fieldHeight)
    }

    private func pick(_ picked: SearchMode) {
        mode = picked
        if !text.trimmed.isEmpty { browser.submit(text, mode: picked) }
    }

    private func open(_ suggestion: Suggestion) {
        switch suggestion.kind {
        case .search: browser.submit(suggestion.text, mode: mode)
        case .page(let url): browser.open(url)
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

/// The field's capsule, drawn apart from its contents so it can be the bar's + (same size, fill
/// and edge, with the + in it) and grow into the field.
private struct MorphingField: View {
    let frame: CGRect
    let shown: Bool

    var body: some View {
        Capsule()
            .fill(Color.primary.opacity(shown ? 0.08 : 0.06))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(shown ? 0 : 0.14), lineWidth: 1))
            .overlay {
                Image(systemName: "plus")
                    .font(.system(size: 20, weight: .medium))
                    .opacity(shown ? 0 : 1)
            }
            .frame(width: frame.width, height: frame.height)
            .offset(x: frame.minX, y: frame.minY)
            .allowsHitTesting(false)
    }
}

/// Where the search goes.
private struct ModeChips: View {
    @Environment(Browser.self) private var browser
    @Binding var mode: SearchMode
    let onPick: (SearchMode) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(SearchMode.allCases) { chip($0) }
            }
        }
        .scrollClipDisabled()
    }

    private func chip(_ chipMode: SearchMode) -> some View {
        let selected = mode == chipMode
        return Button { onPick(chipMode) } label: {
            HStack(spacing: 6) {
                icon(chipMode)
                Text(label(chipMode))
                    .font(.system(size: 14, weight: .semibold))
                if !chipMode.isAvailable {
                    Text("Coming soon")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(selected ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.06), in: .capsule)
            .overlay(Capsule().strokeBorder(selected ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.1), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(PressScale())
        .disabled(!chipMode.isAvailable)
        .opacity(chipMode.isAvailable ? 1 : 0.5)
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
                    .frame(width: 16, height: 16)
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
    /// Always this tall, however many suggestions there are, so the panel holds still while they
    /// change under the typing; more than fit scroll.
    static let height: CGFloat = 200

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(items) { item in
                    row(item)
                }
            }
        }
        .frame(height: Self.height, alignment: .top)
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

/// The panel's surface: a thick frosted blur of the page, warmed towards the accent lower down,
/// with a faint light edge along the top.
private struct PanelBackdrop: View {
    /// Down at the bar it looks like the bar: square, the bar's colour over the bar's height.
    let asBar: Bool
    let barHeight: CGFloat

    var body: some View {
        let radius: CGFloat = asBar ? 0 : 30
        let shape = UnevenRoundedRectangle(topLeadingRadius: radius, topTrailingRadius: radius, style: .continuous)
        shape
            .fill(.regularMaterial)
            .overlay {
                shape.fill(LinearGradient(colors: [.clear, Color.accentColor.opacity(0.12)], startPoint: .top, endPoint: .bottom))
            }
            .overlay(alignment: .top) {
                BarBackdrop()
                    .frame(height: barHeight)
                    .overlay(alignment: .top) {
                        Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 0.5)
                    }
                    .opacity(asBar ? 1 : 0)
            }
            .clipShape(shape)
            .overlay { shape.stroke(Color.white.opacity(asBar ? 0 : 0.14), lineWidth: 0.5) }
    }
}
