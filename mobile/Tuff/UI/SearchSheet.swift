import Observation
import SwiftUI
import UIKit

/// What's typed in the search panel and what's suggested for it. The field and the suggestions are
/// views of their own (`BarPanelController` moves them separately) that share this.
@MainActor
@Observable
final class SearchModel {
    var text = "" {
        didSet { if text.isEmpty { startedOver = true } }
    }
    /// The page's address, or the search it shows, when that's what the field started with. Untouched, it counts as nothing
    /// typed: the suggestions are the ones an empty field has, and deleting it changes only the field.
    private(set) var original: String?
    var typed: String { chip == nil && text == original ? "" : text }
    /// A `!bang` finished with a space, shown as a chip before the field; `text` is then just the search.
    private(set) var chip: Bang?
    /// Nothing typed, and no bang either.
    var isEmpty: Bool { typed.isEmpty && chip == nil }
    /// All of what's typed, the chip as text again.
    var input: String { chip.map { "!\($0.trigger) " + text } ?? text }
    /// What the field started with was deleted or typed over, all at once: this is another search, not that one changed.
    @ObservationIgnored var startedOver = false
    private var isEditing: Bool { original != nil && !startedOver }
    /// The text field itself, so the panel can ask it for the keyboard at once: by way of SwiftUI's
    /// focus the request waits for another update or two, and the keyboard comes that much later.
    @ObservationIgnored weak var textField: UITextField?
    /// Where searches go. The chips that picked it (the engine, Google's AI Mode, Agent find) are
    /// out for now; git history has them (`ModeChips`).
    let mode: SearchMode = .engine
    let suggestions = SuggestionList()
    private(set) var voice = VoiceSearch()
    /// The suggestion the arrow keys are on: Return opens it.
    private(set) var highlighted: Suggestion.ID?

    /// The arrow keys: down and up the suggestions, and past the first, back to the field.
    func moveHighlight(by offset: Int) {
        let items = suggestions.items
        guard !items.isEmpty else { return }
        let index = (items.firstIndex { $0.id == highlighted } ?? -1) + offset
        highlighted = index < 0 ? nil : items[min(index, items.count - 1)].id
    }

    /// The bang this search goes to: the chip, one at the end ("cats !yt"), or one at the start that hasn't had its space yet.
    func bang(browser: Browser) -> BangMatch? {
        if let chip { return BangMatch(bang: chip, query: text.trimmed, position: .leading) }
        guard browser.settings.bangs, !typed.isEmpty else { return nil }
        return BangStore.shared.match(typed)
    }

    /// The field was typed in: "!yt " becomes a chip. True when it did, and `text` isn't what's in the field any more.
    @discardableResult
    func edited(_ new: String, browser: Browser) -> Bool {
        guard chip == nil, browser.settings.bangs, let token = BangStore.shared.leadingToken(new) else {
            text = new
            return false
        }
        chip = token.bang
        text = token.rest
        return true
    }

    /// ⌫ at the start of the field: an empty one gets the bang back as text to edit, else what's typed stays.
    /// False when there's no chip to take away.
    func removeChip() -> Bool {
        guard let bang = chip else { return false }
        chip = nil
        if text.isEmpty { text = "!" + bang.trigger }
        return true
    }

    func clear() {
        chip = nil
        text = ""
    }

    /// Puts a suggested search in the field to go on typing. A bang typed after the search stays, as a chip.
    func fill(_ suggestion: Suggestion, browser: Browser) {
        if isEmpty { startedOver = true }
        chip = bang(browser: browser)?.bang
        text = suggestion.text + " "
    }

    func submit(browser: Browser) {
        if let item = suggestions.items.first(where: { $0.id == highlighted }) { pick(item, browser: browser) } else { browser.submit(input, mode: mode, inSearchedTab: isEditing) }
    }

    func pick(_ suggestion: Suggestion, browser: Browser) {
        // With the field untouched, the suggestions have nothing to do with what's in it.
        let isEditing = isEditing && (text != original || chip != nil)
        switch suggestion.kind {
        case .search, .typed:
            if let url = bang(browser: browser)?.bang.url(for: suggestion.text) {
                browser.open(url, inSearchedTab: isEditing)
            } else {
                browser.submit(suggestion.text, mode: mode, inSearchedTab: isEditing)
            }
        case .page(let url), .bookmark(let url): browser.open(url, inSearchedTab: isEditing)
        case .tab(let id, _):
            if let tab = browser.tabs.first(where: { $0.id == id }) { browser.switchTo(tab) }
        }
    }

    func typedChanged(browser: Browser) {
        highlighted = nil
        suggestions.update(for: typed, bang: bang(browser: browser), browser: browser)
    }

    /// A new search: a field that's empty or has the address or search to edit, and the suggestions for
    /// nothing typed.
    func start(browser: Browser) {
        chip = nil
        original = browser.addressToEdit
        text = original ?? ""
        startedOver = false
        textField?.text = text
        voice.stop()
        voice = VoiceSearch()
        highlighted = nil
        suggestions.update(for: "", browser: browser)
    }

    /// The private tabs were turned on or off with the panel up: what was typed stays, an untouched address goes
    /// (its tab isn't there any more).
    func incognitoChanged(browser: Browser) {
        if chip == nil, text == original { text = "" }
        original = nil
        suggestions.update(for: typed, bang: bang(browser: browser), browser: browser)
    }

    /// The keyboard, and all of what's in the field selected.
    func focus() {
        guard let textField else { return }
        textField.becomeFirstResponder()
        textField.selectedTextRange = textField.textRange(from: textField.beginningOfDocument, to: textField.endOfDocument)
    }

    func stop() {
        voice.stop()
    }
}

/// The panel's greys: the text colour let through, more or less, so they take on the colour of the
/// glass behind them. (The system's secondary colours are a fixed grey, dull on it.)
enum PanelInk {
    /// What was typed, repeated in a suggestion; details.
    static let typed = Color.primary.opacity(0.55)
    static let icon = Color.primary.opacity(0.8)
}

/// What's in the field's capsule.
struct SearchField: View {
    @Environment(Browser.self) private var browser
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let model: SearchModel

    static let height: CGFloat = 48
    static let textInset: CGFloat = 24

    var body: some View {
        let chip = model.chip
        let trailing = model.bang(browser: browser).flatMap { $0.position == .trailing ? $0.bang : nil }
        let icons = browser.isIncognito ? Favicons.incognito : .shared
        HStack(spacing: 8) {
            if let chip {
                BangChip(bang: chip, icons: icons)
                    .id(chip.trigger)
                    .transition(BangChip.transition(edge: .leading))
            }
            AddressTextField(model: model, browser: browser, text: model.text,
                             placeholder: chip.map { "Search \($0.name)" } ?? "Search or enter address")
            if let trailing {
                BangChip(bang: trailing, icons: icons)
                    .id(trailing.trigger)
                    .transition(BangChip.transition(edge: .trailing))
            }
            if !model.text.isEmpty || chip != nil {
                Button {
                    Haptics.select()
                    model.clear()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(PanelInk.typed)
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear")
            }
            // Once there's something typed, there's nothing to say.
            let listening = model.voice.isListening
            if model.text.isEmpty && chip == nil || listening {
                Button(action: listen) {
                    Image(systemName: listening ? "waveform" : "mic")
                        .font(.system(size: 18, weight: .medium))
                        .symbolEffect(.variableColor.iterative, isActive: listening)
                        .foregroundStyle(listening ? Color.accentColor : PanelInk.icon)
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(listening ? "Stop Listening" : "Search by Voice")
            }
            Button {
                Haptics.tap()
                browser.setIncognito(!browser.isIncognito)
            } label: {
                Image(systemName: browser.isIncognito ? "sunglasses.fill" : "sunglasses")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(browser.isIncognito ? Color.primary : PanelInk.icon)
                    .frame(width: 34, height: 30)
                    .background(Color.primary.opacity(browser.isIncognito ? 0.22 : 0), in: Capsule())
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Incognito")
            .accessibilityValue(browser.isIncognito ? "On" : "Off")
        }
        .padding(.leading, Self.textInset)
        .padding(.trailing, 15)
        .frame(height: Self.height)
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.7), value: chip)
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.7), value: trailing)
        .onChange(of: browser.voiceAsked, initial: true) { _, asked in
            guard asked else { return }
            browser.voiceAsked = false
            Task {
                // Once the panel is up, and has started a new search.
                try? await Task.sleep(for: .seconds(0.6))
                if !model.voice.isListening { listen() }
            }
        }
        .onChange(of: model.typed) { model.typedChanged(browser: browser) }
        .onChange(of: chip) { model.typedChanged(browser: browser) }
        .onChange(of: browser.isIncognito) { model.incognitoChanged(browser: browser) }
        .onChange(of: browser.recentSearches) {
            if model.isEmpty { model.suggestions.update(for: "", browser: browser) }
        }
    }

    private func listen() {
        Haptics.tap()
        let model = model, browser = browser
        Task {
            await model.voice.toggle(onText: { model.text = $0 }, onFinish: { heard in
                Haptics.success()
                model.text = heard
                browser.submit(model.input, mode: model.mode)
            })
        }
    }
}

private struct AddressTextField: UIViewRepresentable {
    let model: SearchModel
    let browser: Browser
    let text: String
    let placeholder: String

    func makeCoordinator() -> Coordinator { Coordinator(model: model, browser: browser) }

    func makeUIView(context: Context) -> UITextField {
        let field = KeyedTextField()
        field.onArrow = { [model] in model.moveHighlight(by: $0) }
        field.onEscape = { [browser] in browser.closePanel() }
        field.onDeleteAtStart = { [model] in model.removeChip() }
        field.font = Self.font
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

    private static let font = UIFont.systemFont(ofSize: 20, weight: .medium)

    func updateUIView(_ field: UITextField, context: Context) {
        if field.attributedPlaceholder?.string != placeholder {
            field.attributedPlaceholder = NSAttributedString(string: placeholder, attributes: [
                .font: Self.font, .foregroundColor: UIColor.label.withAlphaComponent(0.4)])
        }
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

        func textField(_ field: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
            if range.length > 0, range.length == (field.text ?? "").utf16.count { model.startedOver = true }
            return true
        }

        @objc func edited(_ field: UITextField) {
            let new = field.text ?? ""
            // Not while a keyboard is still composing a word.
            guard field.markedTextRange == nil else { return model.text = new }
            guard model.edited(new, browser: browser) else { return }
            // At once, for the next letter; the cursor stays where it was in what's left.
            let fromEnd = field.selectedTextRange.map { field.offset(from: field.endOfDocument, to: $0.end) } ?? 0
            field.text = model.text
            if let cursor = field.position(from: field.endOfDocument, offset: max(fromEnd, -model.text.utf16.count)) {
                field.selectedTextRange = field.textRange(from: cursor, to: cursor)
            }
        }

        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            Haptics.tap()
            model.submit(browser: browser)
            return false
        }

        func textFieldDidEndEditing(_ field: UITextField) {
            // The keyboard went away by itself (dismissed on an iPad, say): so does the panel.
            if browser.searchShown { browser.closePanel() }
        }
    }
}

/// Hears a keyboard's up, down and Esc, and ⌫ with the cursor at the very start.
private final class KeyedTextField: UITextField {
    var onArrow: (Int) -> Void = { _ in }
    var onEscape: () -> Void = {}
    /// Whether it did something, and there's nothing left to delete.
    var onDeleteAtStart: () -> Bool = { false }

    override func deleteBackward() {
        if markedTextRange == nil, let selected = selectedTextRange, selected.isEmpty,
           compare(selected.start, to: beginningOfDocument) == .orderedSame, onDeleteAtStart() { return }
        super.deleteBackward()
    }

    override var keyCommands: [UIKeyCommand]? {
        let commands = [UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(down)),
                        UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(up)),
                        UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(escape))]
        commands.forEach { $0.wantsPriorityOverSystemBehavior = true }
        return commands
    }

    @objc private func down() { onArrow(1) }
    @objc private func up() { onArrow(-1) }
    @objc private func escape() { onEscape() }
}

/// What's under the field: the suggestions, and why voice search couldn't start.
struct SuggestionArea: View {
    @Environment(Browser.self) private var browser
    let model: SearchModel

    /// Always this tall, however many suggestions there are, so the panel holds still while they
    /// change under the typing; more than fit scroll.
    /// Four rows exactly, so none is cut in half by the keyboard.
    static let height = 4 * SuggestionRows.rowHeight
    /// Between the field and the suggestions.
    static let gap: CGFloat = 6

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let problem = model.voice.problem {
                Text(problem)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
                    .padding(.top, 4)
            }
            // The wide layout has them in sight already.
            if model.isEmpty, !browser.quickSites.isEmpty, !browser.isWide { FavouritesRow() }
            SuggestionRows(items: model.suggestions.items, typed: model.bang(browser: browser)?.query ?? model.typed, highlighted: model.highlighted, onPick: open, onFill: fill)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func open(_ suggestion: Suggestion) {
        Haptics.tap()
        model.pick(suggestion, browser: browser)
    }

    /// Touching and holding a suggested search puts it in the field to keep typing.
    private func fill(_ suggestion: Suggestion) {
        Haptics.select()
        model.fill(suggestion, browser: browser)
    }
}

/// A phone's own pins, or an iPad's favourites (`Browser.quickSites`), for going straight to one, or holding for its menu. It takes the room of one suggestion.
private struct FavouritesRow: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        ScrollView(.horizontal) {
            HStack(spacing: 10) {
                ForEach(browser.quickSites) { site in
                    Button {
                        Haptics.tap()
                        browser.show(site)
                    } label: {
                        SiteIcon(url: site.url, size: 24)
                            .frame(width: 56, height: 44)
                            .background(Color.primary.opacity(0.1), in: shape)
                            .contentShape(shape)
                    }
                    .buttonStyle(PressScale())
                    .savedSite(site, in: browser.place(of: site.id) ?? .favourites, tab: browser.openTab(of: site), shape: shape)
                    .accessibilityLabel(site.displayTitle)
                }
            }
            .padding(.horizontal, 16)
            .animation(.snappy(duration: 0.24), value: browser.quickSites.map(\.id))
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.never)
        .frame(height: SuggestionRows.rowHeight - 4)
    }
}

/// The suggestions. One size and weight throughout: what was typed is told from the
/// rest by how bright it is, not by a heavier type.
private struct SuggestionRows: View {
    @Environment(Browser.self) private var browser
    let items: [Suggestion]
    let typed: String
    let highlighted: Suggestion.ID?
    let onPick: (Suggestion) -> Void
    let onFill: (Suggestion) -> Void

    static let rowHeight: CGFloat = 56
    private static let font = Font.system(size: 17, weight: .medium)

    var body: some View {
        ScrollViewReader { scroller in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(items) { item in
                        row(item)
                    }
                }
            }
            .onChange(of: highlighted) { _, id in if let id { scroller.scrollTo(id) } }
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        // The panel sits on the keyboard: dragging the list mustn't take it away.
        .scrollDismissesKeyboard(.never)
    }

    @ViewBuilder
    private func row(_ item: Suggestion) -> some View {
        let content = HStack(spacing: 9) {
            leadingIcon(item.kind)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                highlighted(item)
                    .font(Self.font)
                    .lineLimit(1)
                if let detail = item.detail {
                    Text(detail)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(PanelInk.typed)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if case .tab = item.kind {
                Image(systemName: "square.on.square")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(PanelInk.typed)
                    .accessibilityLabel("Open tab")
            } else if case .bookmark = item.kind {
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(PanelInk.typed)
                    .accessibilityLabel("Bookmark")
            }
        }
        .padding(.leading, 19)
        .padding(.trailing, 20)
        .frame(height: Self.rowHeight)
        .background(Color.primary.opacity(item.id == highlighted ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 16, style: .continuous).inset(by: 6))
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 16, style: .continuous).inset(by: 6))
        .hoverEffect(.highlight)
        .contentShape(Rectangle())
        .onTapGesture { onPick(item) }
        .accessibilityAddTraits(.isButton)
        if item.kind == .search {
            content
                .onLongPressGesture { onFill(item) }
                .accessibilityAction(named: "Edit") { onFill(item) }
        } else {
            content
        }
    }

    /// The site's icon for a page or tab, a magnifying glass for a search.
    @ViewBuilder
    private func leadingIcon(_ kind: Suggestion.Kind) -> some View {
        switch kind {
        case .search, .typed:
            Image(systemName: "magnifyingglass")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(PanelInk.icon)
        case .page(let url), .bookmark(let url):
            SiteIcon(url: url, size: 20)
        case .tab(_, let url):
            SiteIcon(url: url, size: 20, icons: browser.isIncognito ? .incognito : .shared)
        }
    }

    private func highlighted(_ item: Suggestion) -> Text {
        let typed = self.typed.trimmed
        guard item.kind == .search, !typed.isEmpty, item.text.lowercased().hasPrefix(typed.lowercased()) else {
            return Text(item.text)
        }
        let start = Text(item.text.prefix(typed.count)).foregroundStyle(PanelInk.typed)
        return Text("\(start)\(Text(item.text.dropFirst(typed.count)))")
    }
}
