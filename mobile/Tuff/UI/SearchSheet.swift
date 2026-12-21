import SwiftUI

/// The search panel (mobile/PLAN.md): frosted glass on the keyboard, over the
/// page, which stays where it is but is cropped into a card (`RootView`; tapping it closes the
/// panel). Inside are the field, with voice search, and the suggestions in a list of fixed height.
///
/// Opening, the bar itself rises and becomes the panel's top: its + widens into
/// the field, its tabs and ^ ride up and fade, and the suggestions come up under it; closing runs it
/// backwards. The panel stays solid the whole way (nothing fades over the page). It's laid out in its
/// final place above the keyboard (`Keyboard`), never moved by the keyboard's safe area, and animated
/// by one spring (`Motion.panel`) from `Browser.searchShown`.
///
/// It's always built (hidden by `RootView` while there's no search) and starts afresh for each new
/// `Browser.search`.
struct SearchSheet: View {
    @Environment(Browser.self) private var browser

    @State private var text = ""
    @State private var selection: TextSelection?
    /// Where searches go. The chips that picked it (the engine, Google's AI Mode, Agent find) are
    /// out for now; git history has them (`ModeChips`).
    private let mode: SearchMode = .engine
    @State private var suggestions = SuggestionList()
    @State private var voice = VoiceSearch()
    /// The panel's height above the keyboard, less its top padding, measured; a close guess until then.
    @State private var bodyHeight: CGFloat = 260
    @FocusState private var focused: Bool
    /// Where the + capsule is drawn right now, frame by frame, for catching it on its way down.
    @State private var flight = Flight()

    private static let inset: CGFloat = 14
    private static let fieldHeight: CGFloat = 48

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let shown = browser.searchShown
            // Everything below moves on this one number, 0 at the bar to 1 open: each piece animates
            // its own copy of it (and of `openTop`) on the same spring, in the same way, so nothing
            // gets ahead of the rest, even when a rise is interrupted (by a close, or the keyboard).
            let progress: CGFloat = shown ? 1 : 0
            let plus = browser.plusFrame ?? CGRect(x: (size.width - 84) / 2, y: size.height - 82, width: 84, height: 40)
            let openTop = size.height - Keyboard.shared.height - bodyHeight - Self.inset
            let barTop = plus.midY - BarMetrics.height / 2
            // Open, the field sits `inset` below the panel's top; down at the bar, the panel's top is
            // the bar's and the field row is centred on +.
            let closedPadding = (BarMetrics.height - Self.fieldHeight) / 2
            let top = { (p: CGFloat, openTop: CGFloat) in lerp(barTop, openTop, p) }
            let fieldTop = { (p: CGFloat, openTop: CGFloat) in top(p, openTop) + lerp(closedPadding, Self.inset, p) }
            ZStack(alignment: .topLeading) {
                // Tapping the page above closes the panel.
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        Haptics.select()
                        browser.closeSearch()
                    }
                    .accessibilityLabel("Close Search")
                    .accessibilityAddTraits(.isButton)
                    .allowsHitTesting(shown)
                PanelBackdrop(progress: progress, barHeight: size.height - barTop,
                              live: browser.search != nil)
                    .frame(width: size.width, height: size.height + 40)
                    .modifier(Rising(progress: progress, openTop: openTop, y: top))
                    .allowsHitTesting(shown)
                MorphingField(progress: progress, openTop: openTop, plus: plus,
                              width: size.width - 2 * Self.inset, inset: Self.inset,
                              height: Self.fieldHeight, top: fieldTop, flight: flight)
                // Down at the bar, only the bar shows.
                panel
                    .frame(width: size.width)
                    .modifier(Rising(progress: progress, openTop: openTop, y: fieldTop, opacity: { $0 }))
                    .allowsHitTesting(shown)
                // The bar's tabs and ^, carried up and fading out.
                BarRow(plusSlot: false)
                    .frame(width: size.width)
                    .modifier(Rising(progress: progress, openTop: openTop,
                                     y: { fieldTop($0, $1) + Self.fieldHeight / 2 - BarMetrics.height / 2 },
                                     opacity: { 1 - $0 }))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                // On the way down. SwiftUI tests taps against where things will end up, not where
                // they're drawn, and the bar's own (hidden) + took none either, so this catches taps
                // on the falling + (and the tabs and ^ riding with it) where they are now, and on the
                // bar where they'll land.
                if browser.search != nil, !shown {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture(coordinateSpace: .local) { point in
                            catchFalling(at: point, landing: plus)
                        }
                        .accessibilityHidden(true)
                }
            }
        }
        .ignoresSafeArea()
        .accessibilityAction(.escape) { browser.closeSearch() }
        .onAppear { if browser.search != nil { start() } }
        .onChange(of: browser.search?.id) { _, id in
            if id != nil { start() } else { voice.stop() }
        }
        .onChange(of: focused) { _, now in
            // The keyboard went away by itself (dismissed on an iPad, say): so does the panel.
            if !now, browser.searchShown { browser.closeSearch() }
        }
        .onChange(of: browser.searchShown) { _, shown in
            // Closing takes the keyboard away through UIKit, at once; SwiftUI's idea of the focus
            // is put right in the same moment, so the next search's request for it is a change.
            if !shown { focused = false }
        }
        .onChange(of: text) { _, new in suggestions.update(for: new, browser: browser) }
        .onChange(of: browser.recentSearches) {
            if text.isEmpty { suggestions.update(for: text, browser: browser) }
        }
        .onDisappear { voice.stop() }
    }

    /// A tap while the panel goes down: on the + (falling, or where it lands in the bar) it's a new
    /// search; beside it, on the tabs or ^, it's theirs. Elsewhere, nothing.
    private func catchFalling(at point: CGPoint, landing: CGRect) {
        let reach = BarMetrics.height / 2 + 8
        guard let plus = [flight.frame, landing].first(where: { !$0.isNull && abs(point.y - $0.midY) < reach })
        else { return }
        if plus.insetBy(dx: -10, dy: 0).contains(CGPoint(x: point.x, y: plus.midY)) {
            Haptics.tap()
            browser.openSearch()
        } else if point.x < plus.minX {
            Haptics.tap()
            showTabs(browser)
        } else if browser.selectedTab?.url != nil {
            Haptics.tap()
            browser.showsPageMenu = true
        }
    }

    /// A new search: an empty field with the keyboard asked for, and the suggestions for nothing typed.
    private func start() {
        text = ""
        selection = nil
        voice.stop()
        voice = VoiceSearch()
        focused = true
        suggestions.update(for: "", browser: browser)
    }

    /// The field and what's under it. Their top padding is the caller's (it changes as the panel
    /// opens); the height measured is without it.
    private var panel: some View {
        VStack(alignment: .leading, spacing: 4) {
            field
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
            }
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
                .onSubmit {
                    Haptics.tap()
                    browser.submit(text, mode: mode)
                }
                .font(.system(size: 17))
            if !text.isEmpty {
                Button {
                    Haptics.select()
                    text = ""
                } label: {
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

    private func open(_ suggestion: Suggestion) {
        Haptics.tap()
        switch suggestion.kind {
        case .search: browser.submit(suggestion.text, mode: mode)
        case .page(let url): browser.open(url)
        case .tab(let id, _):
            if let tab = browser.tabs.first(where: { $0.id == id }) { browser.switchTo(tab) }
        }
    }

    /// The arrow on a suggestion: puts it in the field to keep typing.
    private func fill(_ suggestion: Suggestion) {
        Haptics.select()
        text = suggestion.text + " "
        selection = TextSelection(insertionPoint: text.endIndex)
    }

    private func listen() {
        Haptics.tap()
        Task {
            await voice.toggle(onText: { text = $0 }, onFinish: { heard in
                Haptics.success()
                text = heard
                browser.submit(heard, mode: mode)
            })
        }
    }
}

/// The field's capsule, drawn apart from its contents so it can be the bar's + (same size, fill
/// and edge, with the + in it) and grow into the field.
private struct MorphingField: View, Animatable {
    var progress: CGFloat
    var openTop: CGFloat
    let plus: CGRect
    let width: CGFloat
    let inset: CGFloat
    let height: CGFloat
    let top: (CGFloat, CGFloat) -> CGFloat
    let flight: Flight

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(progress, openTop) }
        set { progress = newValue.first; openTop = newValue.second }
    }

    var body: some View {
        let p = progress
        let frame = CGRect(x: lerp(plus.minX, inset, p), y: lerp(plus.minY, top(1, openTop), p),
                           width: lerp(plus.width, width, p), height: lerp(plus.height, height, p))
        // Run every frame of the animation, with the frame of that moment.
        flight.frame = frame
        return Capsule()
            .fill(Color.primary.opacity(lerp(0.06, 0.08, p)))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14 * (1 - p)), lineWidth: 1))
            .overlay {
                Image(systemName: "plus")
                    .font(.system(size: 20, weight: .medium))
                    .opacity(1 - p)
            }
            .frame(width: frame.width, height: frame.height)
            .offset(x: frame.minX, y: frame.minY)
            .allowsHitTesting(false)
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
private struct PanelBackdrop: View, Animatable {
    /// At 0, down at the bar, it looks like the bar: square, the bar's colour over the bar's height.
    var progress: CGFloat
    let barHeight: CGFloat
    /// Hidden, it blurs nothing: the panel is kept built over the bar all the time.
    let live: Bool

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let radius = 30 * progress
        let shape = UnevenRoundedRectangle(topLeadingRadius: radius, topTrailingRadius: radius, style: .continuous)
        shape
            .fill(live ? AnyShapeStyle(.regularMaterial) : AnyShapeStyle(Color.clear))
            .overlay {
                shape.fill(LinearGradient(colors: [.clear, Color.accentColor.opacity(0.12)], startPoint: .top, endPoint: .bottom))
            }
            .overlay(alignment: .top) {
                BarBackdrop()
                    .frame(height: barHeight)
                    .overlay(alignment: .top) {
                        Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 0.5)
                    }
                    .opacity(1 - progress)
            }
            .clipShape(shape)
            .overlay { shape.stroke(Color.white.opacity(0.14 * progress), lineWidth: 0.5) }
    }
}

/// Where the + capsule is drawn this frame (`MorphingField` writes it as it animates). Not observed:
/// nothing redraws for it; a tap reads it.
private final class Flight {
    var frame = CGRect.null
}

/// Moves (and fades) a piece of the panel by its own copy of the panel's progress and open top, so
/// every piece is animated the same way (see `SearchSheet.body`).
private struct Rising: ViewModifier, Animatable {
    var progress: CGFloat
    var openTop: CGFloat
    let y: (CGFloat, CGFloat) -> CGFloat
    var opacity: ((CGFloat) -> CGFloat)?

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(progress, openTop) }
        set { progress = newValue.first; openTop = newValue.second }
    }

    func body(content: Content) -> some View {
        content
            .offset(y: y(progress, openTop))
            .opacity(opacity.map { Double($0(progress)) } ?? 1)
    }
}

private func lerp(_ from: CGFloat, _ to: CGFloat, _ t: CGFloat) -> CGFloat { from + (to - from) * t }
