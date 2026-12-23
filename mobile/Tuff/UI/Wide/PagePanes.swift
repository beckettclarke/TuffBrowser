import SwiftUI

/// The page as a card, or two of them side by side. A tab dragged to either edge opens there.
struct PagePanes: View {
    @Environment(Browser.self) private var browser
    /// Where the divider was as a finger took hold of it.
    @State private var grabbed: Double?

    /// The cards' corners go round with the screen's, as far in as they are (`CornerProbe`).
    @State private var radius = CornerProbe.minimum

    static let gap: CGFloat = 10

    var body: some View {
        let shown = browser.shownSplit
        GeometryReader { geometry in
            let room = geometry.size.width - Self.gap
            let panes = shown.map { [Pane(tab: $0.leading), Pane(tab: $0.trailing)] } ?? [Pane(tab: browser.shownTab)]
            HStack(spacing: 0) {
                // By tab, so that a page stays in the view it's in as the panes come, go and change sides: moved to
                // another, it could be taken back by the one on its way out.
                ForEach(panes) { item in
                    let isTrailing = shown != nil && item.id == shown?.trailing.id
                    if let shown, isTrailing { divider(fraction: shown.split.fraction, room: room) }
                    pane(item.tab, inSplit: shown != nil)
                        .frame(width: shown.map { room * (isTrailing ? 1 - $0.split.fraction : $0.split.fraction) })
                }
            }
        }
        .background { CornerProbe { radius = $0 } }
        .overlay { if browser.isDraggingTab, browser.selectedTab?.url != nil { zones } }
    }

    private struct Pane: Identifiable {
        let tab: WebTab?
        var id: UUID { tab?.id ?? Browser.incognitoID }
    }

    private func pane(_ tab: WebTab?, inSplit: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: browser.pageFillsWindow ? 0 : radius, style: .continuous)
        let selected = inSplit && tab?.id == browser.selectedID
        return PageArea(tab: tab, obscuredBottom: 0, minimumBottom: 0, maximumBottom: 0)
            .clipShape(shape)
            .overlay {
                // The one the address bar and the menus are for.
                shape.strokeBorder(Color(browser.isIncognito ? .systemGray : browser.space.tint), lineWidth: 2)
                    .opacity(selected ? 0.9 : 0)
                    .allowsHitTesting(false)
            }
            // Of the shape, not of the page: that would be worked out from its pixels in every frame.
            .background { shape.fill(Color(.systemBackground)).shadow(color: .black.opacity(0.14), radius: 6, y: 1) }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(inSplit ? tab?.displayTitle ?? "" : "")
    }

    private func divider(fraction: Double, room: CGFloat) -> some View {
        Capsule()
            .fill(Color.primary.opacity(grabbed == nil ? 0.25 : 0.6))
            .frame(width: 4, height: 44)
            .frame(width: Self.gap)
            .frame(maxHeight: .infinity)
            // Easier to take hold of than it looks.
            .contentShape(Rectangle().inset(by: -8))
            .hoverEffect(.highlight)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = grabbed ?? fraction
                        grabbed = start
                        browser.resizeSplit(to: start + value.translation.width / max(room, 1))
                    }
                    .onEnded { _ in grabbed = nil }
            )
            .onTapGesture(count: 2) {
                Haptics.select()
                browser.resizeSplit(to: 0.5)
            }
            .contextMenu { SplitMenuItems().environment(browser) }
            .zIndex(1)
            .accessibilityLabel("Split view divider")
            .accessibilityValue("\(Int(fraction * 100)) percent")
            .accessibilityAdjustableAction { browser.resizeSplit(to: fraction + ($0 == .increment ? 0.1 : -0.1)) }
    }

    private var zones: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                DropZone(leading: true, radius: radius).frame(width: geometry.size.width * 0.3)
                Spacer(minLength: 0)
                DropZone(leading: false, radius: radius).frame(width: geometry.size.width * 0.3)
            }
        }
    }

    private struct DropZone: View {
        @Environment(Browser.self) private var browser
        let leading: Bool
        let radius: CGFloat
        @State private var targeted = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            shape
                .fill(.thinMaterial)
                .overlay { shape.strokeBorder(Color(browser.space.tint), lineWidth: 2) }
                .overlay { Image(systemName: leading ? "rectangle.leadinghalf.inset.filled" : "rectangle.trailinghalf.inset.filled").font(.system(size: 34, weight: .medium)) }
                .opacity(targeted ? 1 : 0)
                .animation(.easeOut(duration: 0.15), value: targeted)
                .contentShape(Rectangle())
                .takesTabs { browser.dropBesidePage($0, leading: leading) } isTargeted: { targeted = $0 }
                // Left over from a drag: out of the way.
                .onTapGesture { browser.isDraggingTab = false }
        }
    }
}

/// Finds the radius that makes the corner it's in concentric with the screen's (or the window's, when it isn't the
/// whole screen). Only the system knows those, and it tells views, not shapes that can be stroked.
private struct CornerProbe: UIViewRepresentable {
    let found: (CGFloat) -> Void
    static let minimum: CGFloat = 14

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.isUserInteractionEnabled = false
        view.cornerConfiguration = .uniformCorners(radius: .containerConcentric(minimum: Self.minimum))
        return view
    }

    func updateUIView(_ view: Probe, context: Context) { view.found = found }

    final class Probe: UIView {
        var found: ((CGFloat) -> Void)?
        private var last = CornerProbe.minimum

        override func layoutSubviews() {
            super.layoutSubviews()
            // Asked for here, it's asked for again whenever it changes.
            let radius = max(effectiveRadius(corner: .bottomRight), CornerProbe.minimum).rounded()
            guard radius != last else { return }
            last = radius
            // Not while SwiftUI is laying out.
            DispatchQueue.main.async { [weak self] in self?.found?(radius) }
        }
    }
}

/// What can be done with the split that's showing.
struct SplitMenuItems: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        Button("Swap Sides", systemImage: "arrow.left.arrow.right") { browser.swapSplit() }
        Button("Leave Split View", systemImage: "rectangle") { browser.leaveSplit() }
    }
}
