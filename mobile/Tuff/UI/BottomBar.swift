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
        BarRow()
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
                            Haptics.tap()
                            browser.openSearch()
                        } else {
                            switchTab(1)
                        }
                    } else {
                        switchTab(-1)
                    }
                } else if dy < -50, abs(dy) > abs(dx) {
                    Haptics.tap()
                    showTabs(browser)
                }
            }
    }
}

extension BottomBar {
    /// A swipe's tab change, felt only if there was a tab that way.
    fileprivate func switchTab(_ offset: Int) {
        let before = browser.selectedID
        browser.selectAdjacent(offset)
        if browser.selectedID != before { Haptics.select() }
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

/// The bar's buttons: tabs, + and ^. The search panel carries a copy of the row (`plusSlot: false`:
/// it draws its own +) up with it as it opens, fading.
struct BarRow: View {
    var plusSlot = true

    var body: some View {
        HStack(spacing: 0) {
            TabsButton()
                .frame(maxWidth: .infinity, alignment: .leading)
            if plusSlot {
                NewSearchButton()
            } else {
                Color.clear.frame(width: NewSearchButton.size.width, height: NewSearchButton.size.height)
            }
            MenuButton()
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 22)
        .frame(height: BarMetrics.height)
    }
}

/// The bar's surface: opaque, so the page ends at its top edge, warmed a little towards the accent.
struct BarBackdrop: View {
    private static let topColor = Color(.secondarySystemBackground)
    static let bottomColor = topColor.mix(with: .accentColor, by: 0.12)

    var body: some View {
        LinearGradient(colors: [Self.topColor, Self.bottomColor], startPoint: .top, endPoint: .bottom)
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
        Button {
            Haptics.tap()
            showTabs(browser)
        } label: {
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

/// +: a new search. The search panel draws its own copy of this capsule and grows it into the
/// field, so this one is hidden while the panel is on screen, and says where it is. (Taps on it while
/// the panel is on its way back down are the panel's: `SearchPanelController.catches`.)
private struct NewSearchButton: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        Button {
            Haptics.tap()
            browser.openSearch()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 20, weight: .medium))
                .frame(width: NewSearchButton.size.width, height: NewSearchButton.size.height)
                .barControl(in: Capsule())
        }
        .buttonStyle(PressScale())
        .opacity(browser.search == nil ? 1 : 0)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            // Not while the panel is using it: it lands where it took off.
            if browser.search == nil { browser.plusFrame = frame }
        }
        .accessibilityLabel("New Search")
    }

    static let size = CGSize(width: 84, height: 40)
}

/// ^: the page menu.
private struct MenuButton: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        let enabled = browser.selectedTab?.url != nil
        Button {
            Haptics.tap()
            browser.showsPageMenu = true
        } label: {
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
    var scale: CGFloat = 0.9

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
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
        .onTapGesture {
            Haptics.select()
            browser.expandBar()
        }
    }
}
