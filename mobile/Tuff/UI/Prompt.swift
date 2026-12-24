import GameController
import SwiftUI
import UIKit

/// A question or notice shown as a card over the app: Tuff's own dialog, as desktop's `Prompt` is, used
/// instead of a native alert for anything users see.
struct Prompt: Identifiable {
    /// A text box on the card (a page's `prompt()`, a sign-in form).
    struct Field {
        var placeholder: String
        var text = ""
        var secure = false
        var keyboard = UIKeyboardType.default
    }

    /// A line of a list on the card (what an extension may do).
    struct Item: Hashable {
        var symbol: String
        var text: String
    }

    let id = UUID()
    var icon: UIImage?
    /// SF Symbol drawn in a tile when there is no `icon`.
    var symbol = "exclamationmark.bubble.fill"
    /// Tints the symbol; nil for a neutral one.
    var symbolColor: Color?
    var title: String
    var message: String?
    /// Listed under the message.
    var items: [Item] = []
    /// A caveat shown in a highlighted box.
    var note: String?
    var confirmTitle: String
    /// nil for a notice with a single button.
    var cancelTitle: String? = "Cancel"
    /// A second way to go ahead, under the main one; nil for none.
    var alternateTitle: String?
    var destructive = false
    var fields: [Field] = []
    /// A choice above the buttons (e.g. "Don’t let this page ask again"); nil for none.
    var checkbox: String?
    var checked = false
}

struct PromptResult {
    var confirmed: Bool
    /// The prompt's other choice (`alternateTitle`) was picked; `confirmed` is false.
    var alternate = false
    /// The text of each of the prompt's `fields`, in order.
    var fields: [String]
    var checked: Bool
}

/// Shows prompts one at a time and reports the answer.
@MainActor
enum PromptPresenter {
    private static var queue: [(prompt: Prompt, continuation: CheckedContinuation<PromptResult, Never>)] = []
    private static var showing = false
    /// The card on screen.
    private(set) static weak var current: PromptController?

    /// True when the user confirms; false when they cancel (or dismiss a notice).
    @discardableResult
    static func present(_ prompt: Prompt) async -> Bool {
        await ask(prompt).confirmed
    }

    /// Like `present`, but also returns what was typed in the fields and the checkbox's state.
    static func ask(_ prompt: Prompt) async -> PromptResult {
        await withCheckedContinuation { continuation in
            queue.append((prompt, continuation))
            showNext()
        }
    }

    /// Takes a card back that something else has answered.
    static func withdraw(_ id: UUID) {
        if let index = queue.firstIndex(where: { $0.prompt.id == id }) {
            let (prompt, continuation) = queue.remove(at: index)
            continuation.resume(returning: PromptResult(confirmed: false, fields: prompt.fields.map(\.text), checked: false))
        } else if let current, current.promptID == id {
            current.answer(false)
        }
    }

    private static func showNext() {
        guard !showing, !queue.isEmpty else { return }
        let (prompt, continuation) = queue.removeFirst()
        guard let presenter = UIApplication.shared.topController else {
            // Nowhere to ask: the safe answer.
            continuation.resume(returning: PromptResult(confirmed: false, fields: prompt.fields.map(\.text), checked: prompt.checked))
            showNext()
            return
        }
        showing = true
        let controller = PromptController(prompt: prompt) { result in
            showing = false
            continuation.resume(returning: result)
            showNext()
        }
        current = controller
        presenter.present(controller, animated: false)
    }
}

/// Holds the card; it's presented over whatever is on screen, which stays visible.
final class PromptController: UIHostingController<PromptOverlay> {
    private let model: PromptModel

    init(prompt: Prompt, onAnswer: @escaping (PromptResult) -> Void) {
        model = PromptModel(prompt: prompt)
        super.init(rootView: PromptOverlay(model: model))
        modalPresentationStyle = .overFullScreen
        view.backgroundColor = .clear
        model.onAnswer = { [weak self] result in
            guard let self else { return onAnswer(result) }
            self.dismiss(animated: false) { onAnswer(result) }
        }
    }

    @MainActor required dynamic init?(coder: NSCoder) { fatalError("not used") }

    var promptID: UUID { model.prompt.id }
    func answer(_ confirmed: Bool) { model.answer(confirmed) }

    override func accessibilityPerformEscape() -> Bool {
        model.answer(false)
        return true
    }
}

@MainActor
@Observable
final class PromptModel {
    var prompt: Prompt
    /// Drawn in place; the card comes and goes with it.
    var shown = false
    @ObservationIgnored var onAnswer: (PromptResult) -> Void = { _ in }
    @ObservationIgnored private var answered = false

    init(prompt: Prompt) {
        self.prompt = prompt
    }

    func answer(_ confirmed: Bool, alternate: Bool = false) {
        guard !answered else { return }
        answered = true
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        let result = PromptResult(confirmed: confirmed, alternate: alternate, fields: prompt.fields.map(\.text), checked: prompt.checked)
        withAnimation(.easeOut(duration: 0.16)) { shown = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { self.onAnswer(result) }
    }
}

/// The app dimmed, and the card in the middle of what the keyboard leaves.
struct PromptOverlay: View {
    @Bindable var model: PromptModel

    var body: some View {
        ZStack {
            Color.black.opacity(model.shown ? 0.4 : 0)
                .ignoresSafeArea()
                .accessibilityHidden(true)
            if model.shown {
                PromptCard(model: model)
                    .frame(maxWidth: 360)
                    .padding(20)
                    .transition(.scale(scale: 0.94).combined(with: .opacity))
            }
        }
        .onAppear { withAnimation(.spring(duration: 0.28, bounce: 0.1)) { model.shown = true } }
    }
}

private struct PromptCard: View {
    @Bindable var model: PromptModel
    @FocusState private var focused: Int?

    private var prompt: Prompt { model.prompt }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // A page can put a very long text here: it scrolls, and the buttons stay in reach.
            ViewThatFits(in: .vertical) {
                text
                ScrollView { text }
            }
            ForEach(prompt.fields.indices, id: \.self) { index in field(index) }
            if let checkbox = prompt.checkbox { choice(checkbox) }
            buttons
        }
        .padding(20)
        .background(.regularMaterial, in: shape)
        .overlay(shape.strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.25), radius: 30, y: 12)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .onAppear { if !prompt.fields.isEmpty { focused = prompt.fields.firstIndex { $0.text.isEmpty } ?? 0 } }
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 30, style: .continuous) }
    private var fieldShape: RoundedRectangle { RoundedRectangle(cornerRadius: 14, style: .continuous) }

    private var text: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 13) {
                icon
                Text(prompt.title)
                    .font(.system(size: 18, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            if let message = prompt.message, !message.isEmpty {
                Text(message)
                    .font(.system(size: 15))
                    .foregroundStyle(.primary.opacity(0.75))
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(prompt.items, id: \.self) { item in
                HStack(alignment: .firstTextBaseline, spacing: 11) {
                    Image(systemName: item.symbol)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 22)
                    Text(item.text).font(.system(size: 15)).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
            if let note = prompt.note {
                Label(note, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var icon: some View {
        let tile = RoundedRectangle(cornerRadius: 12, style: .continuous)
        if let image = prompt.icon {
            Image(uiImage: image).resizable().scaledToFit().frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .frame(width: 44, height: 44)
                .background(Color.primary.opacity(0.08), in: tile)
        } else {
            Image(systemName: prompt.symbol)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(prompt.symbolColor ?? (prompt.destructive ? .red : .primary.opacity(0.8)))
                .frame(width: 44, height: 44)
                .background((prompt.symbolColor ?? (prompt.destructive ? .red : .primary)).opacity(0.1), in: tile)
        }
    }

    private func field(_ index: Int) -> some View {
        Group {
            if prompt.fields[index].secure {
                SecureField(prompt.fields[index].placeholder, text: $model.prompt.fields[index].text)
            } else {
                TextField(prompt.fields[index].placeholder, text: $model.prompt.fields[index].text)
            }
        }
        .keyboardType(prompt.fields[index].keyboard)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .focused($focused, equals: index)
        .submitLabel(index == prompt.fields.count - 1 ? .done : .next)
        .onSubmit {
            if index < prompt.fields.count - 1 { focused = index + 1 } else { confirm() }
        }
        .font(.system(size: 17))
        .padding(.horizontal, 14)
        .frame(height: 46)
        .background(Color.primary.opacity(0.08), in: fieldShape)
    }

    private func choice(_ title: String) -> some View {
        Button {
            Haptics.select()
            model.prompt.checked.toggle()
        } label: {
            HStack(spacing: 9) {
                Image(systemName: prompt.checked ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(prompt.checked ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                Text(title).font(.system(size: 15))
            }
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(prompt.checked ? "On" : "Off")
    }

    @ViewBuilder
    private var buttons: some View {
        if let alternate = prompt.alternateTitle {
            // Three don't fit side by side.
            VStack(spacing: 10) {
                confirmButton
                button(alternate, hint: "", fill: Color.primary.opacity(0.1), text: .primary) {
                    Haptics.tap()
                    model.answer(false, alternate: true)
                }
                cancelButton
            }
        } else {
            HStack(spacing: 10) {
                cancelButton
                confirmButton
            }
        }
    }

    @ViewBuilder
    private var cancelButton: some View {
        if let cancel = prompt.cancelTitle {
            button(cancel, hint: "esc", fill: Color.primary.opacity(0.1), text: .primary) {
                Haptics.select()
                model.answer(false)
            }
            .keyboardShortcut(.cancelAction)
        }
    }

    /// A destructive action takes ⌘↩, so a stray Return can't confirm it.
    private var confirmButton: some View {
        button(prompt.confirmTitle, hint: prompt.destructive ? "⌘↩" : "↩", fill: prompt.destructive ? .red : .accentColor,
               text: .white, action: confirm)
            .keyboardShortcut(prompt.destructive ? KeyboardShortcut(.return, modifiers: .command) : .defaultAction)
    }

    private func confirm() {
        if prompt.destructive { Haptics.thud() } else { Haptics.tap() }
        model.answer(true)
    }

    private func button(_ title: String, hint: String, fill: Color, text: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                // The keys are only worth showing with a keyboard to press them on.
                if !hint.isEmpty, GCKeyboard.coalesced != nil { KeyHint(keys: hint) }
            }
            .foregroundStyle(text)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(fill, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(PressScale(scale: 0.96))
    }
}

/// A keyboard shortcut, small, inside the button it presses.
struct KeyHint: View {
    let keys: String

    var body: some View {
        Text(keys)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(.primary.opacity(0.15), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .accessibilityHidden(true)
    }
}
