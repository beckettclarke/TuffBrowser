import SwiftUI

/// The start screen's toys, all made of Tuff's mark. Rough versions, to find the one that stays.
enum LogoToyKind: String, CaseIterable {
    case toss, spin, smash

    var title: String {
        switch self {
        case .toss: "Throw"
        case .spin: "Spin"
        case .smash: "Smash"
        }
    }
}

/// Shown when no tab is open: a toy to fidget with. A tap beside it opens the search.
struct StartScreen: View {
    /// The top of its background, for the strip under the status bar.
    static let topColor = Color(white: 0.105)

    @Environment(Browser.self) private var browser
    @AppStorage("tuff.startToy") private var kind = LogoToyKind.toss
    /// The bottom bar's height: the toys' floor is its top edge.
    let barHeight: CGFloat

    var body: some View {
        ZStack(alignment: .bottom) {
            LinearGradient(colors: [Self.topColor, Color(white: 0.03)], startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [.white.opacity(0.09), .clear], center: .center, startRadius: 0, endRadius: 260)
            LogoToyHost(kind: kind, barHeight: barHeight) { browser.openSearch() }
                .id(kind)
            picker.padding(.bottom, barHeight + 14)
        }
        .environment(\.colorScheme, .dark)
        .ignoresSafeArea()
    }

    private var picker: some View {
        HStack(spacing: 2) {
            ForEach(LogoToyKind.allCases, id: \.self) { choice in
                Button {
                    Haptics.select()
                    kind = choice
                } label: {
                    Text(choice.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(choice == kind ? 0.9 : 0.4))
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(.white.opacity(choice == kind ? 0.12 : 0), in: .capsule)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(choice == kind ? .isSelected : [])
            }
        }
        .padding(3)
        .background(.white.opacity(0.05), in: .capsule)
    }
}

private struct LogoToyHost: UIViewRepresentable {
    let kind: LogoToyKind
    let barHeight: CGFloat
    let search: () -> Void

    func makeUIView(context: Context) -> LogoToy {
        let toy: LogoToy = switch kind {
        case .toss: TossToy()
        case .spin: SpinToy()
        case .smash: SmashToy()
        }
        toy.isAccessibilityElement = true
        toy.accessibilityLabel = "Search or enter an address"
        toy.accessibilityTraits = .button
        return toy
    }

    func updateUIView(_ toy: LogoToy, context: Context) {
        toy.barHeight = barHeight
        toy.search = search
    }
}
