import SwiftUI

/// The bar at the bottom: a strip of its own under the page, with the tabs
/// button, + for a new search, and ^ for the page menu (which has the page's address). Loading
/// shows along its top edge. Swiping along it switches tabs; swiping up opens the tab view.
struct BottomBar: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        Group {
            if browser.barCollapsed, let tab = browser.selectedTab {
                CollapsedBar(tab: tab)
            } else {
                fullBar
            }
        }
        .frame(maxWidth: .infinity)
        .background { BarBackdrop().ignoresSafeArea(edges: .bottom) }
        .overlay(alignment: .top) { BarEdge() }
        .simultaneousGesture(swipe)
    }

    private var fullBar: some View {
        HStack(spacing: 0) {
            TabsButton()
                .frame(maxWidth: .infinity, alignment: .leading)
            NewSearchButton()
            MenuButton()
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 22)
        .frame(height: BarMetrics.height)
        .padding(.bottom, BarMetrics.bottomPadding)
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 24)
            .onEnded { value in
                let dx = value.translation.width, dy = value.translation.height
                if abs(dx) > abs(dy), abs(dx) > 60 {
                    if dx < 0 {
                        // Past the last tab: a new one, as in Safari.
                        if browser.selectedTab == nil || browser.tabs.last?.id == browser.selectedID {
                            browser.openSearch()
                        } else {
                            browser.selectAdjacent(1)
                        }
                    } else {
                        browser.selectAdjacent(-1)
                    }
                } else if dy < -50, abs(dy) > abs(dx) {
                    showTabs(browser)
                }
            }
    }
}

/// Opens the tab view, after taking a fresh picture of the showing page for it.
@MainActor
func showTabs(_ browser: Browser) {
    Task {
        await browser.selectedTab?.takeSnapshot()
        browser.showsTabs = true
    }
}

/// The bar's surface: opaque, so the page ends at its top edge, warmed a little towards the accent.
private struct BarBackdrop: View {
    var body: some View {
        let base = Color(.secondarySystemBackground)
        LinearGradient(colors: [base, base.mix(with: .accentColor, by: 0.12)], startPoint: .top, endPoint: .bottom)
    }
}

/// The hairline between page and bar, with the loading progress running along it.
private struct BarEdge: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(height: 0.5)
            if let tab = browser.selectedTab, tab.isLoading {
                ProgressLine(progress: tab.progress)
            }
        }
        .frame(height: 2.5, alignment: .top)
        .allowsHitTesting(false)
    }
}

private struct ProgressLine: View {
    let progress: Double

    var body: some View {
        GeometryReader { geometry in
            Capsule()
                .fill(Color.accentColor)
                .frame(width: max(8, geometry.size.width * progress), height: 2.5)
                .animation(.easeOut(duration: 0.2), value: progress)
        }
        .frame(height: 2.5)
    }
}

/// The tabs button: the two most recent tabs' pictures, fanned out.
private struct TabsButton: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        Button { showTabs(browser) } label: {
            ZStack {
                let recent = Array(browser.tabs.sorted { $0.lastActive > $1.lastActive }.prefix(2).reversed())
                if recent.isEmpty {
                    TabThumbnail(tab: nil).rotationEffect(.degrees(-6))
                }
                ForEach(Array(recent.enumerated()), id: \.element.id) { index, tab in
                    let front = index == recent.count - 1
                    TabThumbnail(tab: tab)
                        .rotationEffect(.degrees(front ? 9 : -9))
                        .offset(x: front ? 6 : -6, y: front ? -1 : 2)
                }
            }
            .frame(width: 60, height: BarMetrics.height)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScale())
        .accessibilityLabel("Tabs")
        .accessibilityValue("\(browser.tabs.count) open")
    }
}

/// A tab's picture, small, for the tabs button.
private struct TabThumbnail: View {
    let tab: WebTab?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        shape
            .fill(Color(.systemBackground))
            .overlay(alignment: .top) {
                if let image = tab?.snapshot {
                    Image(uiImage: image).resizable().scaledToFill()
                } else if let tab {
                    SiteIcon(url: tab.url, size: 16).frame(maxHeight: .infinity)
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.75))
            .frame(width: 27, height: 36)
            .shadow(color: .black.opacity(0.18), radius: 1.5, y: 1)
    }
}

/// +: a new search. Its capsule grows into the search panel's field (`searchMorph`), so it's
/// away from the bar while the panel is open.
private struct NewSearchButton: View {
    @Environment(Browser.self) private var browser
    @Environment(\.searchMorph) private var morph

    var body: some View {
        if browser.search == nil {
            Button { browser.openSearch() } label: {
                Image(systemName: "plus")
                    .font(.system(size: 20, weight: .medium))
                    .frame(width: 84, height: 40)
                    .background {
                        Capsule()
                            .fill(Color.primary.opacity(0.06))
                            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
                            .searchMorph(morph)
                    }
                    .contentShape(Capsule())
            }
            .buttonStyle(PressScale())
            .transition(.opacity)
            .accessibilityLabel("New Search")
        } else {
            Color.clear.frame(width: 84, height: 40)
        }
    }
}

/// ^: the page menu.
private struct MenuButton: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        let enabled = browser.selectedTab?.url != nil
        Button { browser.showsPageMenu = true } label: {
            Image(systemName: "chevron.up")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 40, height: 40)
                .barControl(in: Circle())
        }
        .buttonStyle(PressScale())
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .frame(width: 60, alignment: .trailing)
        .accessibilityLabel("Page Menu")
    }
}

private extension View {
    /// The bar's buttons: a faint fill with a thin edge.
    func barControl<S: InsettableShape>(in shape: S) -> some View {
        self
            .background(Color.primary.opacity(0.06), in: shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
            .contentShape(shape)
    }
}

/// Shrinks a button a little while it's held.
struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
    }
}

/// The bar tucked away while reading: just the site, small. Tapping brings the bar back.
private struct CollapsedBar: View {
    @Environment(Browser.self) private var browser
    let tab: WebTab

    var body: some View {
        HStack(spacing: 4) {
            if tab.isSecure {
                Image(systemName: "lock.fill").font(.system(size: 9, weight: .semibold))
            }
            Text(tab.url?.displayHost ?? tab.displayTitle)
                .lineLimit(1)
        }
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .frame(height: BarMetrics.collapsedHeight)
        .contentShape(Rectangle())
        .onTapGesture { browser.expandBar() }
    }
}
