import SwiftUI

/// The wide layout's search panel: a card over the page, with the same field and suggestions as the narrow one's.
struct CommandBar: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        ZStack(alignment: .top) {
            if browser.searchShown {
                Color.black.opacity(0.12)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { browser.closePanel() }
                    .accessibilityLabel("Close")
                    .accessibilityAddTraits(.isButton)
                    .transition(.opacity)
                Card()
                    .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
            }
        }
        .animation(.snappy(duration: 0.2), value: browser.searchShown)
    }

    private struct Card: View {
        @Environment(Browser.self) private var browser
        @State private var model = SearchModel()

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
            let rows = model.typed.isEmpty ? CGFloat(min(6, max(1, model.suggestions.items.count))) : 6
            GeometryReader { geometry in
                VStack(spacing: 0) {
                    SearchField(model: model)
                        .padding(.vertical, 6)
                    Divider().padding(.horizontal, 16)
                    SuggestionArea(model: model)
                        .padding(.vertical, 6)
                        // As tall whatever there is to suggest, so it holds still under the typing; less with a keyboard on screen.
                        .frame(height: min(rows * SuggestionArea.height / 4 + 12, max(180, geometry.size.height * 0.88 - 90)))
                }
                .background { shape.fill(.thickMaterial).shadow(color: .black.opacity(0.22), radius: 30, y: 12) }
                .overlay { shape.strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5) }
                .clipShape(shape)
                .frame(maxWidth: 660)
                .padding(.horizontal, 24)
                .padding(.top, geometry.size.height * 0.1)
                .frame(maxWidth: .infinity)
            }
            .onAppear {
                model.start(browser: browser)
                // The field is made with the view, by the end of this turn.
                DispatchQueue.main.async { model.focus() }
            }
            .onDisappear { model.stop() }
        }
    }
}
