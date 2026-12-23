import SwiftUI

/// A `!bang` the search field recognised, as desktop's command bar shows it: the site's icon and name in an accent
/// capsule. It pops in, then a single sheen runs across it.
struct BangChip: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let bang: Bang
    var icons = Favicons.shared
    @State private var sheen: CGFloat = -0.6

    var body: some View {
        HStack(spacing: 5) {
            Group {
                if let icon = icons.icon(for: bang.homeURL) {
                    Image(uiImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                } else {
                    Text(verbatim: "!")
                        .font(.system(size: 15, weight: .heavy, design: .rounded))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .frame(width: 17, height: 17)
            Text(bang.name)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(1)
                .frame(maxWidth: 120, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.leading, 8)
        .padding(.trailing, 11)
        .frame(height: 30)
        .background(Color.accentColor.opacity(0.22), in: Capsule())
        .overlay { Capsule().strokeBorder(Color.accentColor.opacity(0.5), lineWidth: 0.75) }
        .overlay {
            GeometryReader { geometry in
                LinearGradient(colors: [.white.opacity(0), .white.opacity(0.32), .white.opacity(0)], startPoint: .leading, endPoint: .trailing)
                    .frame(width: geometry.size.width * 0.45)
                    .offset(x: sheen * geometry.size.width)
            }
            .clipShape(Capsule())
            .blendMode(.plusLighter)
            .allowsHitTesting(false)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Searching \(bang.name)")
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.75).delay(0.12)) { sheen = 1.2 }
        }
    }

    static func transition(edge: UnitPoint) -> AnyTransition {
        .asymmetric(insertion: .modifier(active: Pop(scale: 0.55, blur: 5, opacity: 0, anchor: edge), identity: Pop(anchor: edge)),
                    removal: .modifier(active: Pop(scale: 0.8, blur: 3, opacity: 0, anchor: edge), identity: Pop(anchor: edge)))
    }

    private struct Pop: ViewModifier {
        var scale: CGFloat = 1
        var blur: CGFloat = 0
        var opacity: Double = 1
        let anchor: UnitPoint

        func body(content: Content) -> some View {
            content.scaleEffect(scale, anchor: anchor).blur(radius: blur).opacity(opacity)
        }
    }
}
