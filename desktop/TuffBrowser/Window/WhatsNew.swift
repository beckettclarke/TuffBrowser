import AppKit
import Observation
import SwiftUI

/// The card that greets someone the first time they open a new major release: what the release
/// brings, each feature a tile (most open the place in Settings where it lives), then the smaller
/// things as chips. Shown once per Mac, only to people upgrading: a new profile gets the welcome
/// screen instead. Help › What’s New in Tuff brings it back.
@Observable
final class WhatsNew {
    static let shared = WhatsNew()

    /// The release these highlights are for. Someone whose last version was older sees them the
    /// first time they run this release or a later one.
    static let release = "1.0.0"
    /// What the release is called on the card.
    static let releaseName = "1.0"

    private(set) var isShowing = false
    /// The version they came from, for the "0.6.1 → 1.0" pill. Nil when opened from the Help menu.
    private(set) var previous: String?

    private static let lastVersionKey = "tuff.lastVersion"
    /// 0.6.1 was the last public release before Tuff remembered which version last ran, so an
    /// existing profile with no record came from it (or something older, updated straight here).
    private static let lastUnrecorded = "0.6.1"

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    /// Notes this launch's version, and shows the card if it is the first run of `release` (or later)
    /// after something older.
    func showIfNeeded() {
        guard Paths.testDataDirectory == nil, !WebAppMode.isActive else { return }
        let defaults = UserDefaults.standard
        let last = defaults.string(forKey: Self.lastVersionKey)
        let current = Self.currentVersion
        defaults.set(current, forKey: Self.lastVersionKey)
        // A new profile is shown the welcome screen, which covers all of this.
        guard !Onboarding.shared.isShowing,
              !Onboarding.needsSetup(fresh: BrowserState.shared.startedFresh, defaults: defaults) else { return }
        let from = last ?? Self.lastUnrecorded
        guard Self.isOlder(from, than: Self.release), !Self.isOlder(current, than: Self.release) else { return }
        // Let the window settle first, so the card arrives on its own rather than with everything else.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.show(from: from) }
    }

    func show(from previous: String? = nil) {
        guard !Onboarding.shared.isShowing else { return }
        self.previous = previous
        let state = BrowserState.shared
        animate(.easeOut(duration: 0.3)) { isShowing = true }
        state.closeCommandBar()
        // Return goes to the card's button, not the page.
        state.window?.makeFirstResponder(nil)
    }

    func dismiss() {
        guard isShowing else { return }
        animate(.easeOut(duration: 0.25)) { isShowing = false }
        let state = BrowserState.shared
        if state.selectedTab == nil { state.openNewTab() } else { state.focusWebView() }
    }

    /// Puts the card away and opens Settings at `tab`.
    func open(_ tab: SettingsTab, mod: ModSection? = nil) {
        dismiss()
        AppDelegate.shared?.showSettings(tab: tab, mod: mod)
    }

    func openReleaseNotes() {
        guard let url = URL(string: "https://github.com/beckettclarke/TuffBrowser/releases/tag/v\(Self.release)") else { return }
        animate(.easeOut(duration: 0.25)) { isShowing = false }
        BrowserState.shared.newTab(url: url)
    }

    /// Compares dotted versions by their numbers; a suffix (`-nightly.20261220`) is ignored, so a
    /// nightly of a release counts as that release.
    static func isOlder(_ a: String, than b: String) -> Bool {
        func numbers(_ version: String) -> [Int] {
            let core = version.split(separator: "-", maxSplits: 1).first ?? ""
            return core.split(separator: ".").map { Int($0) ?? 0 }
        }
        let x = numbers(a), y = numbers(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l < r }
        }
        return false
    }

    private func animate(_ animation: Animation, _ body: () -> Void) {
        if AppSettings.shared.animationsEnabled { withAnimation(animation, body) } else { body() }
    }
}

// MARK: - What the release brings

private struct Feature: Identifiable {
    let symbol: String
    let color: Color
    let title: String
    let text: String
    var tab: SettingsTab?
    var mod: ModSection?
    var id: String { title }
}

private enum ReleaseHighlights {
    static let features: [Feature] = [
        Feature(symbol: "music.note", color: .pink, title: "Media card",
                text: "What’s playing, right in the sidebar: the cover, controls and a little visualizer.",
                tab: .mods, mod: .mediaPlayer),
        Feature(symbol: "square.and.arrow.down.fill", color: .blue, title: "Bring everything over",
                text: "Passwords, cards, cookies and open tabs from Chrome, Arc, Firefox and more.",
                tab: .importData),
        Feature(symbol: "macwindow.on.rectangle", color: .indigo, title: "More than one window",
                text: "Drag tabs from one window to another, and reopen the ones you closed."),
        Feature(symbol: "app.badge.fill", color: .orange, title: "Web apps",
                text: "Install any site as an app with its own window, Dock icon and badges."),
        Feature(symbol: "creditcard.fill", color: .green, title: "Addresses & cards",
                text: "Fill in a checkout in one go. Saved cards unlock with Touch ID.",
                tab: .passwords),
        Feature(symbol: "signature", color: .red, title: "Mark up PDFs",
                text: "Highlight, add notes and sign your name, right in the viewer."),
        Feature(symbol: "eye.fill", color: .teal, title: "Peek",
                text: "Shift-click a link to see it in a card over the page. Esc puts it away."),
        Feature(symbol: "externaldrive.fill", color: .gray, title: "Backup & Restore",
                text: "Everything in one file, password-protected if you like, made daily or weekly.",
                tab: .backup),
        Feature(symbol: "puzzlepiece.extension.fill", color: .purple, title: "More extensions",
                text: "Install from the Edge store too, and choose which sites each one can see.",
                tab: .extensions),
        Feature(symbol: "sparkles", color: .yellow, title: "Animations",
                text: "Pick what shows while a page loads, and how fast and bouncy everything moves.",
                tab: .animations),
    ]

    static let more = [
        "Bookmarks page", "Image viewer", "Screenshot cropping", "Your own shortcuts", "Unified tab area",
        "Tab groups in the tab strip", "Link Routing", "Close Duplicate Tabs", "Your own ad-block rules",
        "Regional filter lists", "Global Privacy Control", "Faster speech to text", "AppleScript",
        "Dock menu", "Translate keeps up with pages", "Sign-ins kept across a quit",
    ]
}

// MARK: - Overlay and card

/// Dims the window and holds the What’s New card in the middle of it.
struct WhatsNewOverlay: View {
    @State private var appeared = false

    var body: some View {
        ZStack {
            Color.black.opacity(appeared ? 0.3 : 0)
                .contentShape(Rectangle())
                .onTapGesture {}
            WhatsNewCard()
                .scaleEffect(appeared ? 1 : 0.96)
                .opacity(appeared ? 1 : 0)
        }
        // The scrim covers the title bar area; keep the window draggable there.
        .overlay(alignment: .top) { WindowDragArea().frame(height: 36) }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if AppSettings.shared.animationsEnabled {
                withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) { appeared = true }
            } else {
                appeared = true
            }
        }
    }
}

private struct WhatsNewCard: View {
    @Environment(BrowserState.self) private var state
    /// Drives the hero's text and the tiles coming in, one after another.
    @State private var shown = false

    static let width: CGFloat = 680
    static let height: CGFloat = 620
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: 2)

    var body: some View {
        let accent = Color(nsColor: state.baseTint.derivedAccent)
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    WhatsNewHero(shown: shown)
                        .padding(.top, 34)
                        .padding(.bottom, 26)

                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(Array(ReleaseHighlights.features.enumerated()), id: \.1.id) { index, feature in
                            FeatureTile(feature: feature)
                                .opacity(shown ? 1 : 0)
                                .offset(y: shown ? 0 : 14)
                                .animation(entrance(delay: 0.5 + Double(index) * 0.045), value: shown)
                        }
                    }

                    MoreChips()
                        .padding(.top, 22)
                        .opacity(shown ? 1 : 0)
                        .animation(entrance(delay: 1.0), value: shown)
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 24)
            }
            .scrollIndicators(.never)
            // The list fades out under the footer instead of being cut off.
            .mask(
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 28)
                }
            )

            WhatsNewFooter()
        }
        .frame(width: Self.width, height: Self.height)
        .background(
            ZStack(alignment: .top) {
                VisualEffect(material: .hudWindow, blending: .withinWindow)
                Color(nsColor: state.baseTint).opacity(0.55)
                // A wash of the space's colour behind the logo.
                RadialGradient(colors: [accent.opacity(0.32), accent.opacity(0)],
                               center: .top, startRadius: 0, endRadius: 340)
                    .frame(height: 300)
                    .offset(y: -60)
            }
        )
        .clipShape(shape)
        .overlay(shape.strokeBorder(.primary.opacity(0.14), lineWidth: 1))
        .modifier(CardShadow(cornerRadius: 22, opacity: 0.4, radius: 44, y: 20, hollow: true))
        .task {
            guard AppSettings.shared.animationsEnabled else { shown = true; return }
            try? await Task.sleep(for: .milliseconds(120))
            shown = true
        }
    }

    private func entrance(delay: Double) -> Animation? {
        AppSettings.shared.animationsEnabled ? .spring(response: 0.55, dampingFraction: 0.86).delay(delay) : nil
    }
}

/// The logo, the version they came from and the one they're on, and the headline.
private struct WhatsNewHero: View {
    let shown: Bool

    var body: some View {
        let springIn: (Double) -> Animation? = { delay in
            AppSettings.shared.animationsEnabled ? .spring(response: 0.6, dampingFraction: 0.85).delay(delay) : nil
        }
        VStack(spacing: 0) {
            AnimatedLogoTile(size: 84)

            VersionPill(previous: WhatsNew.shared.previous)
                .padding(.top, 20)
                .opacity(shown ? 1 : 0)
                .offset(y: shown ? 0 : 8)
                .animation(springIn(0.25), value: shown)

            Text("Tuff \(WhatsNew.releaseName) is here")
                .font(.system(size: 30, weight: .semibold, design: .rounded))
                .padding(.top, 12)
                .opacity(shown ? 1 : 0)
                .offset(y: shown ? 0 : 10)
                .animation(springIn(0.32), value: shown)

            Text("The biggest update yet. Here’s what’s new.")
                .font(.system(size: 13.5))
                .foregroundStyle(.primary.opacity(0.6))
                .padding(.top, 6)
                .opacity(shown ? 1 : 0)
                .offset(y: shown ? 0 : 10)
                .animation(springIn(0.38), value: shown)
        }
        .frame(maxWidth: .infinity)
    }
}

/// "0.6.1 → 1.0", or just "Version 1.0" when there's nothing to come from.
private struct VersionPill: View {
    @Environment(\.accent) private var accent
    let previous: String?

    var body: some View {
        HStack(spacing: 7) {
            if let previous {
                Text(previous)
                    .foregroundStyle(.primary.opacity(0.45))
                    .strikethrough(true, color: .primary.opacity(0.3))
                Image(systemName: "arrow.right")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.primary.opacity(0.4))
            } else {
                Text("Version").foregroundStyle(.primary.opacity(0.5))
            }
            Text(WhatsNew.releaseName).foregroundStyle(.primary.opacity(0.9))
        }
        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
        .monospacedDigit()
        .padding(.horizontal, 11)
        .frame(height: 24)
        .background(Capsule().fill(.primary.opacity(0.07)))
        .overlay(Capsule().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
        .accessibilityElement()
        .accessibilityLabel(previous.map { "Updated from \($0) to \(WhatsNew.releaseName)" } ?? "Version \(WhatsNew.releaseName)")
    }
}

/// One feature: a coloured badge, its name and a line about it. Those with a page in Settings
/// open it on a click.
private struct FeatureTile: View {
    let feature: Feature
    @State private var hovering = false

    var body: some View {
        if let tab = feature.tab {
            Button { WhatsNew.shared.open(tab, mod: feature.mod) } label: { content(clickable: true) }
                .buttonStyle(SquishButtonStyle(scale: 0.98))
                .onHover { hovering = $0 }
                .animation(Motion.quick, value: hovering)
                .help("Open in Settings")
        } else {
            content(clickable: false)
        }
    }

    private func content(clickable: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        return HStack(alignment: .top, spacing: 12) {
            FeatureBadge(symbol: feature.symbol, color: feature.color)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(feature.title).font(.system(size: 13, weight: .semibold))
                    if clickable {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.primary.opacity(hovering ? 0.55 : 0))
                            .offset(x: hovering ? 1 : -3)
                    }
                }
                Text(feature.text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary.opacity(0.55))
                    .lineSpacing(1.5)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(shape.fill(.primary.opacity(hovering ? 0.075 : 0.04)))
        .overlay(shape.strokeBorder(.primary.opacity(0.07), lineWidth: 0.5))
        .contentShape(shape)
    }
}

/// A rounded square in the feature's colour with its symbol in white, lit from above.
private struct FeatureBadge: View {
    let symbol: String
    let color: Color

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .background(
                shape.fill(color.gradient)
                    .overlay(shape.fill(LinearGradient(colors: [.white.opacity(0.22), .white.opacity(0)],
                                                       startPoint: .top, endPoint: .center)))
            )
            .overlay(shape.strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
            .accessibilityHidden(true)
    }
}

/// The smaller things, as a cloud of chips.
private struct MoreChips: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("And lots more")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.5))
            ChipFlow(spacing: 6) {
                ForEach(ReleaseHighlights.more, id: \.self) { item in
                    Text(item)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.7))
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(Capsule().fill(.primary.opacity(0.06)))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Release Notes on the left, Start Browsing (↩) on the right; Esc puts the card away too.
private struct WhatsNewFooter: View {
    @Environment(BrowserState.self) private var state
    @State private var notesHovering = false

    var body: some View {
        let accent = state.baseTint.derivedAccent
        let text: Color = accent.luminance > 0.45 ? Color.black.opacity(0.85) : .white
        // A card on top takes Return and Esc.
        let free = state.prompt == nil
        HStack(spacing: 8) {
            Button { WhatsNew.shared.openReleaseNotes() } label: {
                HStack(spacing: 5) {
                    Text("Release Notes")
                    Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .bold))
                }
            }
            .buttonStyle(PromptButtonStyle(fill: .primary.opacity(notesHovering ? 0.12 : 0.08), text: .primary.opacity(0.8)))
            .onHover { notesHovering = $0 }
            .animation(Motion.quick, value: notesHovering)
            .help("Every change in this release, on GitHub")

            Spacer()

            Button { WhatsNew.shared.dismiss() } label: { EmptyView() }
                .keyboardShortcut(free ? .cancelAction : nil)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)

            Button { WhatsNew.shared.dismiss() } label: {
                HStack(spacing: 8) {
                    Text("Start Browsing")
                    KeyHint("↩", color: text)
                }
            }
            .buttonStyle(PromptButtonStyle(fill: Color(nsColor: accent), text: text, trailingPadding: 6))
            .keyboardShortcut(free ? .defaultAction : nil)
        }
        .padding(.horizontal, 24)
        .frame(height: 66)
        .overlay(alignment: .top) { Rectangle().fill(.primary.opacity(0.08)).frame(height: 0.5) }
    }
}
