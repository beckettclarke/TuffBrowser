import SwiftUI

/// The bar at the bottom: the tabs button, the page's address (or + with no
/// page), and the page menu. Swiping along it switches tabs; swiping up opens the tab view.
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
        .simultaneousGesture(swipe)
    }

    private var fullBar: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                TabsButton()
                if let tab = browser.selectedTab, tab.url != nil {
                    AddressPill(tab: tab)
                } else {
                    Spacer(minLength: 0)
                    NewSearchButton()
                    Spacer(minLength: 0)
                }
                MenuButton()
            }
            .frame(height: BarMetrics.height)
        }
        .padding(.horizontal, 14)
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
                            browser.openSearch(editingCurrent: false)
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

/// The tabs button: the two most recent tabs' pictures, stacked.
private struct TabsButton: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        Button { showTabs(browser) } label: {
            ZStack {
                let recent = Array(browser.tabs.sorted { $0.lastActive > $1.lastActive }.prefix(2).reversed())
                if recent.isEmpty {
                    card(nil).rotationEffect(.degrees(-4))
                }
                ForEach(Array(recent.enumerated()), id: \.element.id) { index, tab in
                    card(tab.snapshot)
                        .rotationEffect(.degrees(index == recent.count - 1 ? 4 : -6))
                        .offset(x: index == recent.count - 1 ? 3 : -3)
                }
            }
            .frame(width: 50, height: BarMetrics.height)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Tabs")
        .accessibilityValue("\(browser.tabs.count) open")
    }

    private func card(_ image: UIImage?) -> some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color(.secondarySystemBackground))
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.white.opacity(0.35), lineWidth: 1))
            .frame(width: 26, height: 34)
            .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
    }
}

/// The page's site, with a lock when it's all over https and the loading progress along its foot.
private struct AddressPill: View {
    @Environment(Browser.self) private var browser
    let tab: WebTab

    var body: some View {
        Button { browser.openSearch(editingCurrent: true) } label: {
            HStack(spacing: 6) {
                if tab.isSecure {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                Text(tab.url?.displayHost ?? "")
                    .font(.system(size: 16, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Capsule())
            .overlay(alignment: .bottom) {
                if tab.isLoading {
                    ProgressLine(progress: tab.progress)
                        .padding(.horizontal, 18)
                        .padding(.bottom, 4)
                }
            }
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityLabel("Address")
        .accessibilityValue(tab.url?.absoluteString ?? "")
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

/// + with no page showing: a new search.
private struct NewSearchButton: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        Button { browser.openSearch(editingCurrent: false) } label: {
            Image(systemName: "plus")
                .font(.system(size: 22, weight: .medium))
                .frame(width: 120, height: BarMetrics.height)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityLabel("New Search")
    }
}

/// ^: the page menu.
private struct MenuButton: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        Button { browser.showsPageMenu = true } label: {
            Image(systemName: "chevron.up")
                .font(.system(size: 18, weight: .semibold))
                .frame(width: BarMetrics.height, height: BarMetrics.height)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .disabled(browser.selectedTab?.url == nil)
        .opacity(browser.selectedTab?.url == nil ? 0.4 : 1)
        .accessibilityLabel("Page Menu")
    }
}

/// The bar tucked away while reading: just the site. Tapping brings the bar back.
private struct CollapsedBar: View {
    @Environment(Browser.self) private var browser
    let tab: WebTab

    var body: some View {
        Text(tab.url?.displayHost ?? tab.displayTitle)
            .font(.system(size: 13, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, 14)
            .frame(height: BarMetrics.collapsedHeight - 4)
            .glassEffect(.regular.interactive(), in: .capsule)
            .padding(.bottom, 2)
            .onTapGesture { browser.expandBar() }
    }
}
