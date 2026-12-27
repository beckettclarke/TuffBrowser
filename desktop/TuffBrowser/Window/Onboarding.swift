import AppKit
import Observation
import SwiftUI

/// The welcome screen on a new profile: the logo, then the choices worth making before the first
/// page (what to bring over from another browser, tab layout, spaces, window style, search engine,
/// privacy, passwords, extensions, sync), then the default browser and a few tips. Every choice is
/// the real setting, applied as it is picked, so the window behind changes with it. Steps that
/// don't apply on this Mac are left out (`steps`).
@Observable
final class Onboarding {
    static let shared = Onboarding()

    enum Step: Int, CaseIterable {
        case welcome, importData, tabs, spaces, appearance, search, privacy, passwords, extensions, sync, finish

        var title: String {
            switch self {
            case .welcome: "Welcome to Tuff"
            case .importData: "Bring Your Things Over"
            case .tabs: "Tabs"
            case .spaces: "Spaces"
            case .appearance: "Appearance"
            case .search: "Search Engine"
            case .privacy: "Privacy"
            case .passwords: "Passwords & Autofill"
            case .extensions: "Extensions"
            case .sync: "Sync"
            case .finish: "You’re All Set"
            }
        }
    }

    private(set) var isShowing = false
    private(set) var step: Step = .welcome
    /// The steps shown this time, in order: those that apply on this Mac.
    private(set) var steps: [Step] = Step.allCases
    /// Other browsers on this Mac, looked for when the welcome screen opens.
    private(set) var browsers: [BrowserSource] = []
    /// Spaces added from the Spaces step, by preset name, so picking one again takes it away.
    var addedSpaces: [String: UUID] = [:]
    /// Open Mozilla's sign-in page when setup ends (the Sync step), rather than a new tab.
    var signInToSync = false
    /// The last step change went forward: the new page comes in from the right.
    private(set) var forward = true

    private static let doneKey = "tuff.onboarded"
    private static let pendingKey = "tuff.onboardingInProgress"
    private var sawPrivacy = false

    /// A quit during setup can leave a session file, so startedFresh alone isn't enough.
    static func needsSetup(fresh: Bool, defaults: UserDefaults = .standard) -> Bool {
        !defaults.bool(forKey: doneKey) && (fresh || defaults.bool(forKey: pendingKey))
    }

    /// Shows the welcome screen on the first launch of a new profile.
    func showIfNeeded() {
        guard Paths.testDataDirectory == nil, Self.needsSetup(fresh: BrowserState.shared.startedFresh) else { return }
        UserDefaults.standard.set(true, forKey: Self.pendingKey)
        show()
    }

    func show() {
        let state = BrowserState.shared
        browsers = BrowserImporter.detect()
        steps = Step.allCases.filter(applies)
        step = .welcome
        sawPrivacy = false
        forward = true
        animate(.easeOut(duration: 0.3)) { isShowing = true }
        state.closeCommandBar()
        // Return goes to the card's buttons, not the page.
        state.window?.makeFirstResponder(nil)
    }

    private func applies(_ step: Step) -> Bool {
        switch step {
        case .importData: !browsers.isEmpty
        // Only for people with a Firefox or Zen to sync with, who aren't signed in already.
        case .sync: browsers.contains { $0.engine == .firefox } && MainActor.assumeIsolated { !SyncManager.shared.isSignedIn }
        default: true
        }
    }

    /// Where `step` is among the steps after the welcome (1 for the first), for the dots.
    func number(of step: Step) -> Int { steps.firstIndex(of: step) ?? 0 }

    var isLast: Bool { step == steps.last }

    func next() {
        let following = steps.first { $0.rawValue > step.rawValue }
        if let following { go(to: following) } else { finish() }
    }

    func back() {
        if let previous = steps.last(where: { $0.rawValue < step.rawValue }) { go(to: previous) }
    }

    func go(to target: Step) {
        guard target != step else { return }
        let ahead = target.rawValue > step.rawValue
        if ahead == forward {
            animate(Motion.smooth) { step = target }
        } else {
            // The page going out takes its transition from the last update it was in, so the
            // direction has to change in an update of its own first.
            forward = ahead
            DispatchQueue.main.async { self.animate(Motion.smooth) { self.step = target } }
        }
    }

    func privacyShown() { sawPrivacy = true }

    /// Skipping before Privacy must not enable sharing sight unseen.
    func skip() { finish() }

    func finish() {
        if Paths.testDataDirectory == nil {
            let defaults = UserDefaults.standard
            if defaults.bool(forKey: Self.pendingKey) {
                if !sawPrivacy { AppSettings.shared.privacy.shareUsageStats = false }
                AppSettings.shared.saveNow()
            }
            defaults.set(true, forKey: Self.doneKey)
            defaults.removeObject(forKey: Self.pendingKey)
        }
        animate(.easeOut(duration: 0.25)) { isShowing = false }
        MainActor.assumeIsolated { Analytics.start() }
        let state = BrowserState.shared
        if signInToSync, MainActor.assumeIsolated({ !SyncManager.shared.isSignedIn }) {
            signInToSync = false
            MainActor.assumeIsolated { SyncManager.shared.beginSignIn() }
        } else if state.selectedTab == nil {
            // Straight on to the first page.
            state.openNewTab()
        } else {
            state.focusWebView()
        }
    }

    private func animate(_ animation: Animation, _ body: () -> Void) {
        if AppSettings.shared.animationsEnabled { withAnimation(animation, body) } else { body() }
    }
}

// MARK: - Overlay and card

/// Dims the window and holds the welcome card in the middle of it.
struct OnboardingOverlay: View {
    @State private var appeared = false

    var body: some View {
        ZStack {
            Color.black.opacity(appeared ? 0.3 : 0)
                .contentShape(Rectangle())
                .onTapGesture {}
            OnboardingCard()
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

private struct OnboardingCard: View {
    @Environment(BrowserState.self) private var state

    static let width: CGFloat = 600
    static let height: CGFloat = 500

    var body: some View {
        let onboarding = Onboarding.shared
        let step = onboarding.step
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        VStack(spacing: 0) {
            ZStack {
                page(step)
                    .id(step)
                    .transition(slide(forward: onboarding.forward))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            if step != .welcome {
                OnboardingFooter(step: step)
                    .transition(.opacity)
            }
        }
        .frame(width: Self.width, height: Self.height)
        .background(
            ZStack {
                VisualEffect(material: .hudWindow, blending: .withinWindow)
                Color(nsColor: state.baseTint).opacity(0.55)
            }
        )
        .clipShape(shape)
        .overlay(shape.strokeBorder(.primary.opacity(0.14), lineWidth: 1))
        .modifier(CardShadow(cornerRadius: 22, opacity: 0.4, radius: 44, y: 20, hollow: true))
    }

    @ViewBuilder private func page(_ step: Onboarding.Step) -> some View {
        switch step {
        case .welcome: WelcomePage()
        case .importData:
            OnboardingPage(step: step) {
                // Many browsers, profiles and a long outcome together are taller than the card.
                ScrollView { ImportChoice().padding(.top, 8).padding(.bottom, 12) }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(.never)
                    .padding(.top, -8)
            }
        case .tabs: OnboardingPage(step: step) { TabsChoice() }
        case .spaces: OnboardingPage(step: step) { SpacesChoice() }
        case .appearance: OnboardingPage(step: step) { AppearanceChoice() }
        case .search: OnboardingPage(step: step) { SearchChoice() }
        case .privacy: OnboardingPage(step: step) { PrivacyChoice() }
        case .passwords: OnboardingPage(step: step) { PasswordsChoice() }
        case .extensions: OnboardingPage(step: step) { ExtensionsChoice() }
        case .sync: OnboardingPage(step: step) { SyncChoice() }
        case .finish: OnboardingPage(step: step) { FinishChoice() }
        }
    }

    private func slide(forward: Bool) -> AnyTransition {
        let distance: CGFloat = 44
        return .asymmetric(
            insertion: .modifier(active: SlideFade(x: forward ? distance : -distance), identity: SlideFade(x: 0)),
            removal: .modifier(active: SlideFade(x: forward ? -distance : distance), identity: SlideFade(x: 0))
        )
    }
}

private struct SlideFade: ViewModifier {
    let x: CGFloat
    func body(content: Content) -> some View {
        content.offset(x: x).opacity(x == 0 ? 1 : 0)
    }
}

/// A step's title over its choices.
private struct OnboardingPage<Content: View>: View {
    let step: Onboarding.Step
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(step.title)
                .font(.system(size: 24, weight: .semibold, design: .rounded))
            content
        }
        .padding(.horizontal, 32)
        .padding(.top, 30)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Back, where you are, and Continue (↩).
private struct OnboardingFooter: View {
    @Environment(BrowserState.self) private var state
    let step: Onboarding.Step

    var body: some View {
        let accent = state.baseTint.derivedAccent
        let text: Color = accent.luminance > 0.45 ? Color.black.opacity(0.85) : .white
        let onboarding = Onboarding.shared
        let last = onboarding.isLast
        // A card on top (an extension's permissions, say) takes Return and Esc.
        let free = state.prompt == nil
        HStack(spacing: 8) {
            if onboarding.number(of: step) > 1 {
                Button("Back") { Onboarding.shared.back() }
                    .buttonStyle(PromptButtonStyle(fill: .primary.opacity(0.1), text: .primary))
                    .transition(.opacity)
            }
            if !last {
                SkipButton().keyboardShortcut(free ? .cancelAction : nil)
            }
            Spacer()
            Button { Onboarding.shared.next() } label: {
                HStack(spacing: 8) {
                    Text(last ? "Start Browsing" : "Continue")
                        .contentTransition(.opacity)
                    KeyHint("↩", color: text)
                }
            }
            .buttonStyle(PromptButtonStyle(fill: Color(nsColor: accent), text: text, trailingPadding: 6))
            .keyboardShortcut(free ? .defaultAction : nil)
        }
        .overlay { StepDots(current: step) }
        .padding(.horizontal, 24)
        .frame(height: 66)
    }
}

/// Ends setup early (Esc), keeping the defaults for whatever is left.
private struct SkipButton: View {
    @State private var hovering = false

    var body: some View {
        Button { Onboarding.shared.skip() } label: {
            HStack(spacing: 7) {
                Text("Skip")
                KeyHint("esc")
            }
        }
        .buttonStyle(PromptButtonStyle(fill: .primary.opacity(hovering ? 0.08 : 0), text: .primary.opacity(0.6), trailingPadding: 6))
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .help("Skip the rest of setup. Everything can be changed later in Settings.")
    }
}

/// One dot per step after the welcome; the current one is drawn long.
private struct StepDots: View {
    let current: Onboarding.Step

    var body: some View {
        let steps = Onboarding.shared.steps
        HStack(spacing: 6) {
            ForEach(steps.dropFirst(), id: \.self) { step in
                let on = step == current
                Capsule()
                    .fill(.primary.opacity(on ? 0.75 : (step.rawValue < current.rawValue ? 0.35 : 0.16)))
                    .frame(width: on ? 18 : 6, height: 6)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Step \(Onboarding.shared.number(of: current)) of \(steps.count - 1)")
    }
}

// MARK: - Welcome

private struct WelcomePage: View {
    @Environment(BrowserState.self) private var state
    @State private var titleShown = false
    @State private var buttonShown = false

    var body: some View {
        let accent = state.baseTint.derivedAccent
        let text: Color = accent.luminance > 0.45 ? Color.black.opacity(0.85) : .white
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            AnimatedLogoTile(size: 112)
            Text("Welcome to Tuff")
                .font(.system(size: 30, weight: .semibold, design: .rounded))
                .padding(.top, 30)
                .opacity(titleShown ? 1 : 0)
                .offset(y: titleShown ? 0 : 10)
            Spacer(minLength: 0)
            Button { Onboarding.shared.next() } label: {
                HStack(spacing: 8) {
                    Text("Get Started")
                    KeyHint("↩", color: text)
                }
            }
            .buttonStyle(PromptButtonStyle(fill: Color(nsColor: accent), text: text, trailingPadding: 6))
            .keyboardShortcut(.defaultAction)
            .opacity(buttonShown ? 1 : 0)
            .offset(y: buttonShown ? 0 : 8)
            SkipButton()
                .keyboardShortcut(.cancelAction)
                .opacity(buttonShown ? 1 : 0)
                .padding(.top, 10)
                .padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            guard AppSettings.shared.animationsEnabled else {
                titleShown = true
                buttonShown = true
                return
            }
            try? await Task.sleep(for: .milliseconds(650))
            withAnimation(.spring(response: 0.6, dampingFraction: 0.85)) { titleShown = true }
            try? await Task.sleep(for: .milliseconds(200))
            withAnimation(.spring(response: 0.6, dampingFraction: 0.85)) { buttonShown = true }
        }
    }
}

/// The app icon, built up: the tile springs in, the mark's outline is traced, then it fills and
/// a light passes over it.
struct AnimatedLogoTile: View {
    let size: CGFloat
    @State private var tileIn = false
    @State private var traced: CGFloat = 0
    @State private var filled = false
    @State private var sheen: CGFloat = -1

    var body: some View {
        let radius = size * 0.225
        let tile = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let markWidth = size * 0.56
        ZStack {
            tile.fill(Color(white: 0.098))
            ZStack {
                TuffLogoShape()
                    .trim(from: 0, to: traced)
                    .stroke(.white, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                    .opacity(filled ? 0 : 1)
                TuffLogoShape()
                    .fill(.white)
                    .opacity(filled ? 1 : 0)
            }
            .frame(width: markWidth, height: markWidth * TuffLogoShape.aspect)
            .scaleEffect(filled ? 1 : 0.97)
            // A soft band of light crossing the tile once the mark is in.
            LinearGradient(
                colors: [.white.opacity(0), .white.opacity(0.13), .white.opacity(0)],
                startPoint: .leading, endPoint: .trailing
            )
            .frame(width: size * 0.5)
            .rotationEffect(.degrees(18))
            .offset(x: sheen * size * 1.1)
            .blendMode(.plusLighter)
        }
        .frame(width: size, height: size)
        .clipShape(tile)
        .overlay(tile.strokeBorder(.white.opacity(0.12), lineWidth: 1))
        .modifier(CardShadow(cornerRadius: radius, opacity: 0.35, radius: 22, y: 10))
        .scaleEffect(tileIn ? 1 : 0.82)
        .opacity(tileIn ? 1 : 0)
        .accessibilityHidden(true)
        .task {
            guard AppSettings.shared.animationsEnabled else {
                tileIn = true
                traced = 1
                filled = true
                return
            }
            withAnimation(.spring(response: 0.55, dampingFraction: 0.7)) { tileIn = true }
            try? await Task.sleep(for: .milliseconds(160))
            withAnimation(.easeInOut(duration: 0.95)) { traced = 1 }
            try? await Task.sleep(for: .milliseconds(820))
            withAnimation(.spring(response: 0.4, dampingFraction: 0.75)) { filled = true }
            try? await Task.sleep(for: .milliseconds(250))
            withAnimation(.easeInOut(duration: 0.9)) { sheen = 1 }
        }
    }
}

/// Tuff's mark (assets/TuffBrowser Logo.svg), scaled to fit.
struct TuffLogoShape: Shape {
    /// Height over width of the artwork.
    static let aspect: CGFloat = 158 / 175

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width / 175, rect.height / 158)
        let ox = rect.midX - 175 * scale / 2
        let oy = rect.midY - 158 * scale / 2
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * scale, y: oy + y * scale) }
        var path = Path()
        path.move(to: p(174.69, 41.6091))
        path.addCurve(to: p(172.774, 44.1818), control1: p(175.073, 42.8919), control2: p(174.113, 44.1818))
        path.addLine(to: p(113.122, 44.1818))
        path.addCurve(to: p(111.372, 45.2128), control1: p(112.394, 44.1818), control2: p(111.725, 44.5766))
        path.addLine(to: p(49.4915, 156.938))
        path.addCurve(to: p(45.8275, 156.548), control1: p(48.6347, 158.485), control2: p(46.3393, 158.24))
        path.addLine(to: p(29.4942, 102.522))
        path.addCurve(to: p(29.6617, 100.969), control1: p(29.3373, 102.003), control2: p(29.3978, 101.443))
        path.addLine(to: p(59.6587, 47.1556))
        path.addCurve(to: p(57.9118, 44.1818), control1: p(60.4018, 45.8225), control2: p(59.438, 44.1818))
        path.addLine(to: p(13.7204, 44.1818))
        path.addCurve(to: p(11.8003, 42.7418), control1: p(12.8315, 44.1818), control2: p(12.0492, 43.5952))
        path.addLine(to: p(0.0806519, 2.56))
        path.addCurve(to: p(2.00065, 0), control1: p(-0.292681, 1.28), control2: p(0.667318, 0))
        path.addLine(to: p(160.765, 0))
        path.addCurve(to: p(162.681, 1.42729), control1: p(161.649, 0), control2: p(162.428, 0.580327))
        path.closeSubpath()
        return path
    }
}

// MARK: - Shared pieces

/// A choice drawn as a picture with its name under it, ringed in the accent when picked.
struct ChoiceTile<Preview: View>: View {
    @Environment(\.accent) private var accent
    let title: String
    var symbol: String?
    let selected: Bool
    let action: () -> Void
    @ViewBuilder var preview: Preview
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Button(action: action) {
            VStack(spacing: 10) {
                preview
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                HStack(spacing: 6) {
                    if let symbol {
                        Image(systemName: symbol).font(.system(size: 11.5, weight: .semibold))
                    }
                    Text(title).font(.system(size: 13, weight: selected ? .semibold : .medium))
                }
                .foregroundStyle(.primary.opacity(selected ? 0.95 : 0.65))
                .padding(.bottom, 2)
            }
            .padding(8)
            .background(shape.fill(.primary.opacity(selected ? 0.08 : (hovering ? 0.06 : 0.035))))
            .overlay(shape.strokeBorder(selected ? accent : .primary.opacity(0.08), lineWidth: selected ? 2 : 0.5))
            .contentShape(shape)
        }
        .buttonStyle(SquishButtonStyle(scale: 0.98))
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.snappy, value: selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Colours for the miniature browser drawings.
private struct MiniPalette {
    let tint: Color
    /// Chrome marks: light on a dark tint, dark on a light one.
    let ink: Color

    init(_ tint: NSColor) {
        self.tint = Color(nsColor: tint)
        ink = tint.luminance < 0.55 ? .white : .black
    }

    static let lights: [Color] = [
        Color(red: 1, green: 0.37, blue: 0.34), Color(red: 1, green: 0.74, blue: 0.18), Color(red: 0.16, green: 0.79, blue: 0.25),
    ]
    /// A different page per tab, so changing tab shows.
    static let pages: [Color] = [
        Color(red: 0.33, green: 0.52, blue: 0.95), Color(red: 0.96, green: 0.55, blue: 0.29),
        Color(red: 0.27, green: 0.72, blue: 0.52), Color(red: 0.62, green: 0.44, blue: 0.90),
    ]

    static func trafficLights(_ side: CGFloat) -> some View {
        HStack(spacing: side * 0.6) {
            ForEach(0..<3, id: \.self) { Circle().fill(lights[$0]).frame(width: side, height: side) }
        }
    }
}

/// A web page in miniature: a coloured header and lines of text.
private struct MiniPage: View {
    let accent: Color
    var heroHeight: CGFloat = 34

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(accent.gradient)
                .frame(height: heroHeight)
            Capsule().fill(Color(white: 0.55)).frame(width: 70, height: 5)
            ForEach(0..<4, id: \.self) { i in
                Capsule().fill(Color(white: 0.82)).frame(width: i == 3 ? 60 : nil, height: 3.5)
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(white: 0.98))
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

// MARK: - Import

/// Another browser's bookmarks, history, sign-ins and spaces, brought over without leaving the
/// card. The same import as Settings › Import (`BrowserImporter.run`).
private struct ImportChoice: View {
    @Environment(BrowserState.self) private var state
    @State private var source: BrowserSource?
    @State private var profiles: [BrowserProfile] = []
    @State private var chosenProfiles: Set<BrowserProfile> = []
    @State private var kinds: Set<ImportKind> = Set(ImportKind.allCases)
    @State private var importing = false
    /// What happened, per browser, so going back to one shows it again.
    @State private var outcomes: [String: ImportOutcome] = [:]

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 6)

    var body: some View {
        let browsers = Onboarding.shared.browsers
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Text("Bookmarks, history, passwords, sign-ins and spaces from the browser you use now. Tuff reads a copy and never changes it.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.primary.opacity(0.55))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                SupportedBrowsersButton()
            }
            .padding(.top, -8)

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(browsers.prefix(12)) { browser in
                    ImportSourceTile(source: browser, selected: browser == source) { pick(browser) }
                }
            }

            if let source {
                SettingsGroup(footer: footer(for: source)) {
                    if profiles.count > 1 {
                        ImportProfilePicker(
                            profiles: profiles,
                            chosen: Binding(get: { chosenProfiles }, set: { chosenProfiles = $0; outcomes[source.id] = nil }),
                            destination: state.currentProfile.name
                        )
                        .disabled(importing)
                    }
                    HStack(spacing: 6) {
                        // Chromium browsers and Zen offer five or six kinds: they wrap.
                        ChipFlow(spacing: 6) {
                            ForEach(ImportKind.allCases.filter { source.kinds.contains($0) }) { kind in
                                KindChip(title: chipTitle(kind), symbol: kind.symbol, on: kinds.contains(kind)) {
                                    if kinds.contains(kind) { kinds.remove(kind) } else { kinds.insert(kind) }
                                    outcomes[source.id] = nil
                                }
                                .help(chipHelp(kind, source: source))
                            }
                        }
                        Spacer(minLength: 8)
                        importButton(source)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(minHeight: 46)
                    if let outcome = outcomes[source.id] { outcomeRow(outcome, source: source) }
                }
                .id(source.id)
            }
        }
        .onAppear {
            // Start on the browser that opens links now: it's most likely the one in use.
            let current = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!)
                .flatMap { Bundle(url: $0)?.bundleIdentifier }
            if source == nil, let first = browsers.first(where: { $0.bundleIDs.contains(current ?? "") }) ?? browsers.first {
                pick(first)
            }
        }
    }

    @ViewBuilder private func importButton(_ source: BrowserSource) -> some View {
        let chosen = kinds.intersection(source.kinds)
        if importing {
            ProgressView().controlSize(.small).frame(width: 60)
        } else if case .done = outcomes[source.id] {
            Label("Imported", systemImage: "checkmark.circle.fill")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary.opacity(0.6))
        } else {
            Button("Import") { run(source) }
                .buttonStyle(TuffButtonStyle(kind: .prominent))
                .disabled(chosen.isEmpty || chosenProfiles.isEmpty)
        }
    }

    @ViewBuilder private func outcomeRow(_ outcome: ImportOutcome, source: BrowserSource) -> some View {
        switch outcome {
        case .done(let text):
            SettingsRow(title: text, symbol: "checkmark.circle.fill")
        case .failed(let text, let needsAccess):
            SettingsRow(title: needsAccess ? "Tuff needs access" : "Couldn’t import", detail: text, symbol: "exclamationmark.triangle.fill") {
                if needsAccess {
                    Button("Open Settings") { BrowserImporter.openFullDiskAccess() }
                        .buttonStyle(TuffButtonStyle())
                }
            }
        }
    }

    private func chipTitle(_ kind: ImportKind) -> String {
        switch kind {
        case .history: "History"
        case .bookmarks: "Bookmarks"
        case .passwords: "Passwords"
        case .cookies: "Sign-ins"
        case .autofill: "Autofill"
        case .tabs: "Tabs"
        case .spaces: "Spaces"
        }
    }

    private func chipHelp(_ kind: ImportKind, source: BrowserSource) -> String {
        switch kind {
        case .history: "The \(BrowserImporter.historyLimit.formatted()) most recent pages you visited."
        case .bookmarks: "Bookmarks and their folders. The bookmarks bar goes on Tuff’s bar."
        case .passwords: source.engine == .firefox
            ? "Saved passwords. If \(source.name) has a Primary Password, Tuff asks for it."
            : "Saved passwords. macOS asks for your Mac’s login password once, to let Tuff unlock them."
        case .cookies: "Cookies, so you stay signed in to sites."
        case .tabs: "Your open tabs. Each tab group becomes a folder, and the rest join your tabs."
        case .autofill: source.engine == .firefox ? "Saved addresses." : "Saved addresses and payment cards (never their security code)."
        case .spaces: "Each \(source.id == "arc" ? "space" : "workspace") with its pinned tabs and folders."
        }
    }

    private func footer(for source: BrowserSource) -> String? {
        if source.engine == .safari {
            return "Safari keeps its data private: Tuff needs Full Disk Access (System Settings › Privacy & Security) to read it. "
                + "For passwords and cards, choose File › Export Browsing Data… in Safari, then import the ZIP in Settings › Import."
        }
        if source.engine == .chromium, kinds.intersection(source.kinds).contains(where: \.needsChromiumKey) {
            return "\(source.name) keeps passwords, cookies and cards encrypted with a key in your Keychain. When macOS asks for your login password, choose Allow."
        }
        return nil
    }

    private func pick(_ browser: BrowserSource) {
        guard browser != source else { return }
        withAnimation(Motion.snappy) { source = browser }
        profiles = BrowserImporter.profiles(for: browser)
        chosenProfiles = Set(profiles.prefix(1))
    }

    private func run(_ source: BrowserSource) {
        let from = profiles.filter(chosenProfiles.contains), all = profiles
        guard let profile = from.first, !importing else { return }
        let chosen = kinds.intersection(source.kinds)
        guard !chosen.isEmpty else { return }
        withAnimation(Motion.snappy) { importing = true }
        Task { @MainActor in
            let outcome = from.count == 1
                ? await BrowserImporter.run(source, profile: profile, kinds: chosen, into: state)
                : await BrowserImporter.run(source, profiles: from, of: all, kinds: chosen, into: state)
            withAnimation(Motion.snappy) {
                outcomes[source.id] = outcome
                importing = false
            }
        }
    }
}

/// Lays chips out in rows, starting a new row when the next one doesn't fit.
struct ChipFlow: Layout {
    var spacing: CGFloat

    private func rows(_ subviews: Subviews, width: CGFloat) -> [[(Int, CGSize)]] {
        var rows: [[(Int, CGSize)]] = [[]]
        var x: CGFloat = 0
        for (i, view) in subviews.enumerated() {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                rows.append([])
                x = 0
            }
            rows[rows.count - 1].append((i, size))
            x += size.width + spacing
        }
        return rows
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let laid = rows(subviews, width: width)
        let widest = laid.map { row in row.reduce(0) { $0 + $1.1.width } + spacing * CGFloat(max(0, row.count - 1)) }.max() ?? 0
        let height = laid.map { $0.map(\.1.height).max() ?? 0 }.reduce(0, +) + spacing * CGFloat(max(0, laid.count - 1))
        return CGSize(width: min(widest, width), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(subviews, width: bounds.width) {
            var x = bounds.minX
            let height = row.map(\.1.height).max() ?? 0
            for (i, size) in row {
                subviews[i].place(at: CGPoint(x: x, y: y + (height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += height + spacing
        }
    }
}

/// One kind of thing to import, switched on and off like a tag.
struct KindChip: View {
    @Environment(\.accent) private var accent
    let title: String
    let symbol: String
    let on: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: on ? "checkmark" : symbol)
                    .font(.system(size: 10, weight: .bold))
                    .contentTransition(.symbolEffect(.replace))
                Text(title).font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(.primary.opacity(on ? 0.95 : 0.55))
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(Capsule().fill(on ? AnyShapeStyle(accent.opacity(0.22)) : AnyShapeStyle(.primary.opacity(0.06))))
            .overlay(Capsule().strokeBorder(on ? accent.opacity(0.8) : .primary.opacity(0.08), lineWidth: on ? 1 : 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(SquishButtonStyle(scale: 0.95))
        .animation(Motion.snappy, value: on)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

// MARK: - Tabs

private struct TabsChoice: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                ForEach(TabLayout.allCases) { layout in
                    let selected = settings.tabs.layout == layout
                    ChoiceTile(title: layout.label, symbol: layout.symbol, selected: selected) {
                        withAnimation(Motion.snappy) { settings.tabs.layout = layout }
                    } preview: {
                        LayoutPreview(layout: layout, running: selected)
                            .frame(height: 112)
                    }
                }
            }
            TabAreaPicker()
            SettingsGroup {
                // What goes with the layout picked: which side the sidebar is on, or horizontal strip options.
                if settings.tabs.layout == .vertical {
                    SettingsRow(title: "Sidebar on the", symbol: settings.tabs.sidebarSide.symbol) {
                        TuffSegmented(selection: $settings.tabs.sidebarSide, options: SidebarSide.allCases) { $0.label }
                    }
                } else {
                    SettingsRow(title: "Folders open", symbol: "folder") {
                        TuffSegmented(selection: $settings.tabs.horizontalFolderStyle, options: HorizontalFolderStyle.allCases) { $0.label }
                    }
                    SwitchRow(title: "Show the bookmarks bar", symbol: "bookmark", isOn: $settings.tabs.showBookmarksBar)
                }
                SettingsRow(title: "Close tabs I haven’t viewed in", symbol: "archivebox") {
                    TuffMenu(selection: $settings.tabs.closeIdleAfterHours, options: TabsPage.idleOptions, label: TabsPage.idleLabel)
                }
            }
        }
    }
}

/// The two ways a space's tabs can be arranged (`unifiedTabArea`): favourites, a pinned
/// section and today's tabs, as in Arc and Zen, or one list of tabs and folders, as in
/// Chrome and Firefox.
enum TabAreaStyle: CaseIterable, Identifiable {
    case sectioned, unified
    var id: Self { self }
    var isUnified: Bool { self == .unified }
    var label: String { isUnified ? "Unified" : "Sectioned" }
    var detail: String { isUnified ? "Pins and Tabs" : "Pins, Favourites and Tabs" }
    var symbol: String { isUnified ? "rectangle.stack" : "rectangle.split.1x2" }
    /// Browsers that work this way, as `BrowserSource` ids, with the names shown.
    var browsers: [(id: String, name: String)] {
        isUnified ? [("chrome", "Chrome"), ("firefox", "Firefox")] : [("arc", "Arc"), ("zen", "Zen")]
    }
}

/// Unified or sectioned tabs as two tiles, each with a drawing of the sidebar and the
/// browsers it's like. Used by onboarding and Settings → Layout.
struct TabAreaPicker: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        HStack(spacing: 14) {
            ForEach(TabAreaStyle.allCases) { style in
                TabAreaTile(style: style, selected: settings.tabs.unifiedTabArea == style.isUnified) {
                    withAnimation(Motion.snappy) { settings.tabs.unifiedTabArea = style.isUnified }
                }
            }
        }
    }
}

private struct TabAreaTile: View {
    @Environment(\.accent) private var accent
    let style: TabAreaStyle
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Button(action: action) {
            HStack(spacing: 10) {
                TabAreaPreview(style: style)
                    .frame(width: 60, height: 70)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: style.symbol).font(.system(size: 11.5, weight: .semibold))
                        Text(style.label).font(.system(size: 13, weight: selected ? .semibold : .medium))
                    }
                    .foregroundStyle(.primary.opacity(selected ? 0.95 : 0.65))
                    Text(style.detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary.opacity(0.55))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    HStack(spacing: 3) {
                        Text("Like")
                            .font(.system(size: 11))
                            .foregroundStyle(.primary.opacity(0.45))
                            .fixedSize()
                        ForEach(style.browsers, id: \.id) { browser in
                            BrowserBadge(id: browser.id, name: browser.name)
                                .fixedSize()
                        }
                    }
                    .padding(.top, 2)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .background(shape.fill(.primary.opacity(selected ? 0.08 : (hovering ? 0.06 : 0.035))))
            .overlay(shape.strokeBorder(selected ? accent : .primary.opacity(0.08), lineWidth: selected ? 2 : 0.5))
            .contentShape(shape)
        }
        .buttonStyle(SquishButtonStyle(scale: 0.98))
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.snappy, value: selected)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(style.label): \(style.detail), like \(style.browsers.map(\.name).joined(separator: " and "))")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A browser's name in a capsule, with its app icon.
private struct BrowserBadge: View {
    let id: String
    let name: String

    var body: some View {
        HStack(spacing: 3) {
            if let icon = NSImage(named: "Browser-\(id)") {
                Image(nsImage: icon).resizable().interpolation(.high).frame(width: 14, height: 14)
            }
            Text(name).font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(.primary.opacity(0.8))
        .padding(.leading, 3)
        .padding(.trailing, 6)
        .frame(height: 18)
        .background(Capsule().fill(.primary.opacity(0.07)))
    }
}

/// A sidebar drawn small: favourites, then either a pinned section above a divider and
/// today's tabs, or one list of tabs and folders.
private struct TabAreaPreview: View {
    @Environment(BrowserState.self) private var state
    let style: TabAreaStyle

    private static let folderBlue = Color(red: 0.25, green: 0.56, blue: 0.98)

    var body: some View {
        let palette = MiniPalette(state.baseTint)
        ZStack(alignment: .topLeading) {
            palette.tint
            LinearGradient(colors: [.white.opacity(0.07), .clear], startPoint: .top, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 4) {
                // Favourites: a row of icon tiles.
                HStack(spacing: 3) {
                    ForEach(0..<3, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(palette.ink.opacity(0.1))
                            .frame(height: 12)
                            .overlay {
                                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                    .fill(MiniPalette.pages[i + 1])
                                    .frame(width: 5, height: 5)
                            }
                    }
                }
                VStack(alignment: .leading, spacing: 2.5) {
                    if style.isUnified {
                        row(0, palette, width: 30, selected: true)
                        row(1, palette, width: 22, folder: true)
                        row(2, palette, width: 34)
                        row(3, palette, width: 20)
                    } else {
                        row(0, palette, width: 30)
                        row(1, palette, width: 22)
                        Rectangle()
                            .fill(palette.ink.opacity(0.2))
                            .frame(height: 1)
                            .padding(.horizontal, 2)
                            .padding(.vertical, 1)
                        row(2, palette, width: 34, selected: true)
                        row(3, palette, width: 20)
                    }
                }
            }
            .padding(.horizontal, 6)
            .padding(.top, 6)
        }
    }

    private func row(_ i: Int, _ palette: MiniPalette, width: CGFloat, selected: Bool = false, folder: Bool = false) -> some View {
        HStack(spacing: 4) {
            if folder {
                Image(systemName: "folder.fill")
                    .font(.system(size: 6.5, weight: .semibold))
                    .foregroundStyle(Self.folderBlue)
                    .frame(width: 7, height: 7)
            } else {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(MiniPalette.pages[i])
                    .frame(width: 7, height: 7)
            }
            Capsule()
                .fill(palette.ink.opacity(selected ? 0.6 : 0.32))
                .frame(width: min(width, 26), height: 3)
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 10)
        .background(
            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                .fill(palette.ink.opacity(selected ? 0.16 : 0))
        )
    }
}

/// The browser with its tabs down the side or across the top. On the picked layout the
/// selection moves from tab to tab, and the page changes with it.
struct LayoutPreview: View {
    @Environment(BrowserState.self) private var state
    let layout: TabLayout
    let running: Bool
    @State private var active = 0

    private static let tabCount = 4

    var body: some View {
        let palette = MiniPalette(state.baseTint)
        ZStack {
            palette.tint
            LinearGradient(colors: [.white.opacity(0.07), .clear], startPoint: .top, endPoint: .bottom)
            if layout == .vertical { vertical(palette) } else { horizontal(palette) }
        }
        .task(id: running) {
            guard running, AppSettings.shared.animationsEnabled else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.5))
                if Task.isCancelled { break }
                withAnimation(Motion.smooth) { active = (active + 1) % Self.tabCount }
            }
        }
    }

    private func vertical(_ palette: MiniPalette) -> some View {
        let right = AppSettings.shared.tabs.sidebarSide == .right
        return HStack(spacing: 0) {
            if right {
                MiniPage(accent: MiniPalette.pages[active])
                    .padding([.top, .leading, .bottom], 6)
                sidebar(palette)
            } else {
                sidebar(palette)
                MiniPage(accent: MiniPalette.pages[active])
                    .padding([.top, .trailing, .bottom], 6)
            }
        }
    }

    private func sidebar(_ palette: MiniPalette) -> some View {
        let unified = AppSettings.shared.tabs.unifiedTabArea
        let rowHeight: CGFloat = 15, rowGap: CGFloat = 4
        let dividerExtra: CGFloat = unified ? 0 : 6
        let widths: [CGFloat] = [34, 26, 38, 22]
        let highlightOffset = CGFloat(active) * (rowHeight + rowGap) + (active > 0 ? dividerExtra : 0)
        return VStack(alignment: .leading, spacing: 7) {
            // On the right the window's buttons stay at the top left, over the page.
            MiniPalette.trafficLights(6)
                .padding(.top, 2)
                .opacity(AppSettings.shared.tabs.sidebarSide == .right ? 0 : 1)
            Capsule().fill(palette.ink.opacity(0.13)).frame(height: 12)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .fill(palette.ink.opacity(0.16))
                    .frame(height: rowHeight)
                    .offset(y: highlightOffset)
                VStack(alignment: .leading, spacing: rowGap) {
                    ForEach(0..<Self.tabCount, id: \.self) { i in
                        HStack(spacing: 5) {
                            if unified, i == 1 {
                                Image(systemName: "folder.fill")
                                    .font(.system(size: 7.5, weight: .semibold))
                                    .foregroundStyle(Color(red: 0.25, green: 0.56, blue: 0.98))
                                    .frame(width: 8, height: 8)
                            } else {
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(MiniPalette.pages[i])
                                    .frame(width: 8, height: 8)
                            }
                            Capsule()
                                .fill(palette.ink.opacity(i == active ? 0.6 : 0.32))
                                .frame(width: widths[i], height: 3.5)
                        }
                        .padding(.horizontal, 5)
                        .frame(height: rowHeight)
                        if !unified, i == 0 {
                            Rectangle()
                                .fill(palette.ink.opacity(0.16))
                                .frame(height: 1)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 0.5)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 9)
        .padding(.trailing, 5)
        .padding(.top, 7)
        .frame(width: 78)
        .animation(Motion.snappy, value: unified)
    }

    private func horizontal(_ palette: MiniPalette) -> some View {
        let sideways = AppSettings.shared.tabs.horizontalFolderStyle == .sideways
        let unified = AppSettings.shared.tabs.unifiedTabArea
        let groupColor = Color(red: 0.25, green: 0.56, blue: 0.98)
        let tabGap: CGFloat = 3
        return ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    MiniPalette.trafficLights(6)
                    if sideways {
                        if unified {
                            // Unified Chrome-style strip: regular tab, then inline group, then regular tab.
                            miniHorizontalTab(index: 0, width: 31, palette: palette, groupColor: nil)
                            HStack(spacing: 2) {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(groupColor)
                                    .frame(width: 20, height: 12)
                                    .overlay {
                                        Capsule().fill(.white.opacity(0.9)).frame(width: 11, height: 2.5)
                                    }
                                ForEach(1..<3, id: \.self) { i in
                                    miniHorizontalTab(index: i, width: 31, palette: palette, groupColor: groupColor)
                                }
                            }
                            .overlay(alignment: .bottom) {
                                Capsule()
                                    .fill(groupColor)
                                    .frame(height: 2)
                                    .offset(y: 2.5)
                            }
                            miniHorizontalTab(index: 3, width: 31, palette: palette, groupColor: nil)
                        } else {
                            // Pinned group on the left, divider, then regular tabs.
                            HStack(spacing: 2) {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(groupColor)
                                    .frame(width: 20, height: 12)
                                    .overlay {
                                        Capsule().fill(.white.opacity(0.9)).frame(width: 11, height: 2.5)
                                    }
                                ForEach(0..<2, id: \.self) { i in
                                    miniHorizontalTab(index: i, width: 30, palette: palette, groupColor: groupColor)
                                }
                            }
                            .overlay(alignment: .bottom) {
                                Capsule()
                                    .fill(groupColor)
                                    .frame(height: 2)
                                    .offset(y: 2.5)
                            }
                            Capsule()
                                .fill(palette.ink.opacity(0.2))
                                .frame(width: 1, height: 10)
                            ForEach(2..<Self.tabCount, id: \.self) { i in
                                miniHorizontalTab(index: i, width: 30, palette: palette, groupColor: nil)
                            }
                        }
                    } else {
                        // Dropdown folder tile with regular tabs (mixed inline when unified, separated when pinned).
                        HStack(spacing: tabGap) {
                            if unified {
                                miniHorizontalTab(index: 1, width: 34, palette: palette, groupColor: nil)
                            }
                            HStack(spacing: 2.5) {
                                Image(systemName: "folder.fill")
                                    .font(.system(size: 6.5, weight: .semibold))
                                    .foregroundStyle(groupColor)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 5, weight: .bold))
                                    .foregroundStyle(palette.ink.opacity(0.55))
                            }
                            .frame(width: 24, height: 15)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(palette.ink.opacity(active == 0 ? 0.16 : 0.08))
                            )
                            if !unified {
                                Capsule()
                                    .fill(palette.ink.opacity(0.2))
                                    .frame(width: 1, height: 10)
                                    .padding(.horizontal, 1)
                                miniHorizontalTab(index: 1, width: 34, palette: palette, groupColor: nil)
                            }
                            ForEach(2..<Self.tabCount, id: \.self) { i in
                                miniHorizontalTab(index: i, width: 34, palette: palette, groupColor: nil)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 9)
                .frame(height: 26)
                HStack(spacing: 5) {
                    ForEach(["chevron.left", "chevron.right"], id: \.self) { symbol in
                        Image(systemName: symbol)
                            .font(.system(size: 6, weight: .bold))
                            .foregroundStyle(palette.ink.opacity(0.4))
                    }
                    Capsule().fill(palette.ink.opacity(0.13)).frame(height: 12)
                }
                .padding(.horizontal, 10)
                .frame(height: 18)
                if AppSettings.shared.tabs.showBookmarksBar {
                    HStack(spacing: 6) {
                        ForEach([18, 26, 14, 22], id: \.self) { width in
                            HStack(spacing: 3) {
                                Image(systemName: "bookmark.fill").font(.system(size: 5))
                                Capsule().frame(width: CGFloat(width), height: 3)
                            }
                            .foregroundStyle(palette.ink.opacity(0.35))
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 12)
                    .transition(.opacity)
                }
                MiniPage(accent: MiniPalette.pages[active], heroHeight: 22)
                    .padding(6)
            }

            if !sideways, active == 0 {
                // Miniature dropdown menu hanging from the folder tile.
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(0..<2, id: \.self) { i in
                        HStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                .fill(MiniPalette.pages[i])
                                .frame(width: 5, height: 5)
                            Capsule()
                                .fill(palette.ink.opacity(i == 0 ? 0.7 : 0.35))
                                .frame(width: i == 0 ? 32 : 24, height: 3)
                        }
                        .padding(.horizontal, 5)
                        .frame(height: 11)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                                .fill(i == 0 ? groupColor.opacity(0.28) : .clear)
                        )
                    }
                }
                .padding(4)
                .frame(width: 58)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(palette.tint.opacity(0.95))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.ink.opacity(0.16), lineWidth: 0.5)
                        )
                )
                .offset(x: unified ? 71 : 34, y: 24)
                .transition(.scale(scale: 0.9, anchor: .top).combined(with: .opacity))
            }
        }
        .animation(Motion.snappy, value: sideways)
        .animation(Motion.snappy, value: unified)
    }

    private func miniHorizontalTab(index: Int, width: CGFloat, palette: MiniPalette, groupColor: Color?) -> some View {
        let isActive = index == active
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        return HStack(spacing: 3.5) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(MiniPalette.pages[index])
                .frame(width: 6, height: 6)
            Capsule()
                .fill(palette.ink.opacity(isActive ? 0.65 : 0.32))
                .frame(height: 3)
        }
        .padding(.horizontal, 4.5)
        .frame(width: width, height: 15)
        .background(shape.fill(palette.ink.opacity(isActive ? 0.16 : 0.05)))
        .overlay {
            if isActive, let groupColor {
                shape.strokeBorder(groupColor.opacity(0.6), lineWidth: 0.75)
            }
        }
    }
}

// MARK: - Spaces

/// A few ready-made spaces to start with, beside the one every profile has.
private struct SpacesChoice: View {
    @Environment(BrowserState.self) private var state

    struct Preset: Identifiable {
        let name: String
        let icon: String
        let colorHex: String
        var id: String { name }
    }

    static let presets: [Preset] = [
        Preset(name: "Work", icon: "briefcase.fill", colorHex: "#0B2233"),
        Preset(name: "School", icon: "graduationcap.fill", colorHex: "#2E1A3A"),
        Preset(name: "Personal", icon: "heart.fill", colorHex: "#2A1020"),
        Preset(name: "Projects", icon: "hammer.fill", colorHex: "#163028"),
        Preset(name: "Reading", icon: "book.fill", colorHex: "#2D2416"),
        Preset(name: "Hobbies", icon: "paintbrush.fill", colorHex: "#1F2A44"),
    ]

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 3)

    var body: some View {
        let profileID = state.currentSpace.profileID
        let spaces = state.spaces.filter { $0.profileID == profileID }
        VStack(alignment: .leading, spacing: 16) {
            Text(intro)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, -8)

            // The spaces as the sidebar will have them.
            HStack(spacing: 6) {
                ForEach(spaces.prefix(6)) { space in
                    SpacePill(name: space.name, icon: space.icon, color: Color(nsColor: space.color))
                        .transition(.scale(scale: 0.8).combined(with: .opacity))
                }
                if spaces.count > 6 {
                    Text("+\(spaces.count - 6)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.5))
                }
                Spacer(minLength: 0)
            }
            .frame(height: 30)

            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(Self.presets) { preset in
                    let existing = spaces.first { $0.name == preset.name }
                    PresetTile(preset: preset, selected: existing != nil) { toggle(preset, existing: existing) }
                        .disabled(existing != nil && Onboarding.shared.addedSpaces[preset.name] != existing?.id)
                }
            }
        }
    }

    private var intro: String {
        let keys = MenuShortcuts.numberedText(#selector(AppDelegate.selectSpaceByNumber(_:)))
        let how = keys.isEmpty ? "from the bottom of the sidebar" : "with \(keys)"
        let contents = AppSettings.shared.tabs.unifiedTabArea ? "tabs, folders and colour" : "tabs, pinned tabs and colour"
        return "Keep work, school and the rest apart. Each space has its own \(contents); switch between them \(how). Add more any time."
    }

    private func toggle(_ preset: Preset, existing: Space?) {
        let onboarding = Onboarding.shared
        if let existing {
            guard onboarding.addedSpaces[preset.name] == existing.id else { return }
            onboarding.addedSpaces[preset.name] = nil
            state.delete(existing)
            state.scheduleSave()
        } else {
            let space = Space(name: preset.name, icon: preset.icon, colorHex: preset.colorHex, profileID: state.currentSpace.profileID)
            onboarding.addedSpaces[preset.name] = space.id
            withAnimation(Motion.snappy) { state.spaces.append(space) }
            state.scheduleSave()
        }
    }
}

/// A space as a coloured capsule: its icon and name.
private struct SpacePill: View {
    let name: String
    let icon: String
    let color: Color

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 10.5, weight: .semibold))
            Text(name).font(.system(size: 12, weight: .medium)).lineLimit(1)
        }
        .foregroundStyle(.white.opacity(0.92))
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(Capsule().fill(color.gradient))
        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
    }
}

private struct PresetTile: View {
    @Environment(\.accent) private var accent
    @Environment(\.isEnabled) private var isEnabled
    let preset: SpacesChoice.Preset
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: preset.icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(width: 30, height: 30)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(nsColor: NSColor(hex: preset.colorHex)).gradient))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
                Text(preset.name)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .foregroundStyle(.primary.opacity(selected ? 0.95 : 0.7))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: selected ? "checkmark.circle.fill" : "plus.circle")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(selected ? accent : .primary.opacity(0.35))
                    .contentTransition(.symbolEffect(.replace))
            }
            .padding(.horizontal, 10)
            .frame(height: 50)
            .background(shape.fill(selected ? AnyShapeStyle(accent.opacity(0.14)) : AnyShapeStyle(.primary.opacity(hovering ? 0.07 : 0.04))))
            .overlay(shape.strokeBorder(selected ? accent : .primary.opacity(0.08), lineWidth: selected ? 1.5 : 0.5))
            .opacity(isEnabled ? 1 : 0.6)
            .contentShape(shape)
        }
        .buttonStyle(SquishButtonStyle(scale: 0.97))
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.snappy, value: selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Appearance

private struct AppearanceChoice: View {
    @Environment(AppSettings.self) private var settings
    @Environment(BrowserState.self) private var state

    /// Light or dark here is the colour itself: each comes with its own swatches, and the text
    /// follows the colour (Match Tint). Settings › Theme can still set the text on its own, but
    /// dark text on a dark colour (or light on light) isn't a choice to offer on the way in.
    private enum Mode: Hashable, CaseIterable {
        case light, dark
        var label: String { self == .light ? "Light" : "Dark" }
        var swatches: [String] { self == .light ? Space.presetPages[3] : Array(Space.palette.prefix(8)) }
    }

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 4)

    private var colorHex: String {
        settings.theme.useSpaceColors ? state.currentSpace.colorHex : settings.theme.tintHex
    }

    private var mode: Mode { NSColor(hex: colorHex).luminance < 0.55 ? .dark : .light }

    var body: some View {
        let mode = mode
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup(title: "Background", footer: settings.theme.style.summary) {
                LazyVGrid(columns: columns, spacing: 6) {
                    ForEach(BackgroundStyle.allCases) { StyleTile(style: $0) }
                }
                .padding(8)
            }
            SettingsGroup {
                SettingsRow(title: "Light or dark") {
                    TuffSegmented(selection: Binding(get: { mode }, set: { switchTo($0) }), options: Mode.allCases) { $0.label }
                }
                SettingsRow(title: "Colour") {
                    SwatchPicker(selected: colorHex, colors: mode.swatches) { setColor($0) }
                }
            }
        }
    }

    /// Takes the same place in the other set of swatches (the third light for the third dark).
    private func switchTo(_ target: Mode) {
        guard target != mode else { return }
        let from = Space.presetPages[target == .light ? 0 : 3]
        let to = Space.presetPages[target == .light ? 3 : 0]
        let index = from.firstIndex { $0.caseInsensitiveCompare(colorHex) == .orderedSame } ?? 0
        setColor(to[min(index, to.count - 1)])
    }

    private func setColor(_ hex: String) {
        // The text follows the colour, so the two always go together.
        settings.theme.appearance = .auto
        if settings.theme.useSpaceColors {
            withAnimation(Motion.smooth) { state.currentSpace.colorHex = hex }
            state.scheduleSave()
        } else {
            withAnimation(Motion.smooth) { settings.theme.tintHex = hex }
        }
    }
}

// MARK: - Search

private struct SearchChoice: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.accent) private var accent

    private let engines = SearchEngine.allCases.filter { $0 != .custom }
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 4)

    var body: some View {
        let current = settings.general.searchEngine
        VStack(alignment: .leading, spacing: 18) {
            // What typing in the address bar will do.
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.5))
                Text("Search with \(current == .custom ? SearchEngine.google.label : current.label)")
                    .font(.system(size: 15))
                    .foregroundStyle(.primary.opacity(0.55))
                    .contentTransition(.opacity)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .frame(height: 46)
            .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(.primary.opacity(0.07)))
            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(.primary.opacity(0.1), lineWidth: 0.5))

            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(engines) { engine in
                    EngineTile(engine: engine, selected: engine == current) {
                        withAnimation(Motion.snappy) { settings.general.searchEngine = engine }
                    }
                }
            }
        }
    }
}

private struct EngineTile: View {
    @Environment(\.accent) private var accent
    let engine: SearchEngine
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        Button(action: action) {
            VStack(spacing: 8) {
                EngineLogo(engine: engine, size: 30)
                Text(engine.label)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(.primary.opacity(selected ? 0.95 : 0.7))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 84)
            .background(shape.fill(selected ? AnyShapeStyle(accent.opacity(0.18)) : AnyShapeStyle(.primary.opacity(hovering ? 0.07 : 0.04))))
            .overlay(shape.strokeBorder(selected ? accent : .primary.opacity(0.08), lineWidth: selected ? 2 : 0.5))
            .contentShape(shape)
        }
        .buttonStyle(SquishButtonStyle(scale: 0.97))
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// An engine's logo on a rounded tile; bare marks (Google's G) get a white one.
private struct EngineLogo: View {
    let engine: SearchEngine
    let size: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        Group {
            if let logo = engine.logo {
                Image(nsImage: logo)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .padding(engine.logoIsBareMark ? size * 0.16 : 0)
            } else {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: size * 0.45, weight: .semibold))
                    .foregroundStyle(.black.opacity(0.6))
            }
        }
        .frame(width: size, height: size)
        .background(engine.logo == nil || engine.logoIsBareMark ? Color.white : .clear)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.black.opacity(0.1), lineWidth: 0.5))
        .accessibilityHidden(true)
    }
}

// MARK: - Privacy

private struct PrivacyChoice: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        VStack(alignment: .leading, spacing: 14) {
            AdBlockPreview(blocking: settings.privacy.blockAds, hidingBanners: settings.mods.hideCookieBanners)
                .frame(height: 116)
            SettingsGroup {
                SwitchRow(title: "Block ads and trackers", symbol: "shield.lefthalf.filled", isOn: $settings.privacy.blockAds)
                SwitchRow(title: "Hide cookie banners", symbol: "list.bullet.rectangle", isOn: $settings.mods.hideCookieBanners)
                SwitchRow(title: "Ask sites not to sell or share my data", symbol: "hand.raised", isOn: $settings.privacy.globalPrivacyControl)
                SwitchRow(title: "Clear history when Tuff quits", symbol: "clock.arrow.circlepath", isOn: $settings.privacy.clearHistoryOnQuit)
                SwitchRow(title: "Share anonymous usage statistics", symbol: "chart.bar", isOn: $settings.privacy.shareUsageStats)
                    .onAppear { Onboarding.shared.privacyShown() }
                    .help("Helps improve Tuff. No browsing history, addresses, or personal data are ever sent.")
            }
        }
    }
}

/// A news page in miniature, with its ads folding away while blocking is on and its cookie
/// banner dropping away while banners are hidden.
private struct AdBlockPreview: View {
    let blocking: Bool
    let hidingBanners: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Capsule().fill(Color(white: 0.2)).frame(width: 46, height: 7)
                Spacer()
                ForEach(0..<3, id: \.self) { _ in Capsule().fill(Color(white: 0.75)).frame(width: 22, height: 4) }
            }
            .frame(height: 10)

            Advert(kind: .banner)
                .frame(height: blocking ? 0 : 24)
                .opacity(blocking ? 0 : 1)
                .padding(.bottom, blocking ? -8 : 0)

            HStack(alignment: .top, spacing: blocking ? 0 : 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Capsule().fill(Color(white: 0.25)).frame(width: 190, height: 6)
                    Capsule().fill(Color(white: 0.25)).frame(width: 130, height: 6)
                    ForEach(0..<4, id: \.self) { i in
                        Capsule().fill(Color(white: 0.8)).frame(width: i == 3 ? 150 : nil, height: 4)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Advert(kind: .box)
                    .frame(width: blocking ? 0 : 118, height: 58)
                    .opacity(blocking ? 0 : 1)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(white: 0.98))
        .overlay(alignment: .bottom) {
            if !hidingBanners {
                CookieBanner()
                    .padding(8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(alignment: .topTrailing) {
            Image(systemName: blocking ? "checkmark.shield.fill" : "shield.slash")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(blocking ? Color(red: 0.2, green: 0.68, blue: 0.4) : Color(white: 0.55))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 26, height: 26)
                .background(Circle().fill(.white))
                .overlay(Circle().strokeBorder(.black.opacity(0.08), lineWidth: 0.5))
                .padding(.top, 28)
                .padding(.trailing, 10)
                .opacity(blocking ? 1 : 0.9)
        }
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.primary.opacity(0.1), lineWidth: 0.5))
        .animation(AppSettings.shared.animationsEnabled ? .spring(response: 0.5, dampingFraction: 0.82) : nil, value: blocking)
        .animation(AppSettings.shared.animationsEnabled ? .spring(response: 0.5, dampingFraction: 0.82) : nil, value: hidingBanners)
    }
}

/// A cookie-consent bar, as most sites put along the bottom.
private struct CookieBanner: View {
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "birthday.cake")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color(white: 0.4))
            VStack(alignment: .leading, spacing: 4) {
                Capsule().fill(Color(white: 0.55)).frame(width: 150, height: 3.5)
                Capsule().fill(Color(white: 0.75)).frame(width: 110, height: 3.5)
            }
            Spacer(minLength: 0)
            Text("Accept all")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .frame(height: 16)
                .background(Capsule().fill(Color(red: 0.2, green: 0.45, blue: 0.95)))
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.white))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(.black.opacity(0.14), lineWidth: 0.5))
    }
}

private struct Advert: View {
    enum Kind { case banner, box }
    let kind: Kind

    var body: some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(
                colors: kind == .banner
                    ? [Color(red: 1, green: 0.62, blue: 0.25), Color(red: 0.96, green: 0.33, blue: 0.47)]
                    : [Color(red: 0.36, green: 0.42, blue: 0.98), Color(red: 0.7, green: 0.36, blue: 0.95)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            Text("Ad")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.black.opacity(0.6))
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 2).fill(.white.opacity(0.85)))
                .padding(5)
        }
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

// MARK: - Passwords and autofill

private struct PasswordsChoice: View {
    @Environment(AppSettings.self) private var settings
    @Environment(BrowserState.self) private var state
    @State private var csvStatus: String?

    var body: some View {
        @Bindable var settings = settings
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup(footer: "Saved passwords, addresses and cards are encrypted on this Mac. Cards are filled only after Touch ID, and never their security code.") {
                SwitchRow(title: "Save and fill passwords", symbol: "key.fill", isOn: $settings.privacy.passwords)
                SettingsRow(
                    title: "Import passwords from a file",
                    detail: csvStatus ?? "A CSV export from another browser, 1Password or Bitwarden.",
                    symbol: csvStatus == nil ? "square.and.arrow.down" : "checkmark.circle.fill"
                ) {
                    Button("Choose File…") {
                        if let status = ImportPage.importPasswordsCSV(into: state) { withAnimation(Motion.snappy) { csvStatus = status } }
                    }
                    .buttonStyle(TuffButtonStyle())
                }
                SwitchRow(
                    title: "Fill in addresses",
                    detail: "Your name, email, phone and address in forms, from the ones you save and your Me card.",
                    symbol: "person.crop.circle",
                    isOn: Binding(
                        get: { settings.privacy.contactAutofill },
                        set: { enabled in
                            settings.privacy.contactAutofill = enabled
                            if enabled, settings.privacy.contactsMeCard, ContactAutofill.shared.authorizationStatus == .notDetermined {
                                ContactAutofill.shared.requestAccess { granted in settings.privacy.contactsMeCard = granted }
                            }
                        }
                    )
                )
            }

            SettingsGroup(title: "Use a password manager?") {
                HStack(spacing: 8) {
                    ForEach(ExtensionOffer.passwordManagers.sorted { $0.appInstalled && !$1.appInstalled }) { offer in
                        ExtensionOfferTile(offer: offer)
                    }
                }
                .padding(8)
            }
        }
    }
}

// MARK: - Extensions

/// An extension from the Chrome Web Store that the welcome screen can add in one click.
struct ExtensionOffer: Identifiable {
    let name: String
    /// Its Chrome Web Store ID.
    let chromeID: String
    /// Its icon in the asset catalog (`Extension-<name>`), as the Chrome Web Store shows it.
    let icon: String
    /// Its Mac app: people who have it are offered its extension first.
    var appBundleID: String?
    var id: String { chromeID }

    var appInstalled: Bool { appBundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) } != nil }

    static let passwordManagers: [ExtensionOffer] = [
        ExtensionOffer(name: "1Password", chromeID: "aeblfdkhhhdcdjpifhhbdiojplfjncoa", icon: "Extension-1password", appBundleID: "com.1password.1password"),
        ExtensionOffer(name: "Bitwarden", chromeID: "nngceckbapebfimnlniiiahkandclblb", icon: "Extension-bitwarden", appBundleID: "com.bitwarden.desktop"),
        ExtensionOffer(name: "Proton Pass", chromeID: "ghmbeldphafepmbegfdlkpapadhbakde", icon: "Extension-protonpass", appBundleID: "me.proton.pass.electron"),
    ]

    /// Well-liked extensions that work well in Tuff, with what each does.
    static let popular: [(offer: ExtensionOffer, detail: String)] = [
        (ExtensionOffer(name: "Dark Reader", chromeID: "eimadpbcbfnmbkopoojfekhnkhdbieeh", icon: "Extension-darkreader"), "A dark theme for every site"),
        (ExtensionOffer(name: "Grammarly", chromeID: "kbfnbcaeplbcioakkpcpgfkobkghlhen", icon: "Extension-grammarly"), "Checks your writing as you type"),
        (ExtensionOffer(name: "SponsorBlock", chromeID: "mnjggcdmjocbbbhaepdhchncahnbgone", icon: "Extension-sponsorblock"), "Skips sponsor segments on YouTube"),
        (ExtensionOffer(name: "YouTube Dislikes", chromeID: "gebbhagfogifgggkldgodflihgfeippi", icon: "Extension-ytdislikes"), "Brings back dislike counts"),
        (ExtensionOffer(name: "Refined GitHub", chromeID: "hlepfoohegkhhmjieoechaddaejaokhf", icon: "Extension-refinedgithub"), "Small improvements all over GitHub"),
        (ExtensionOffer(name: "Wayback Machine", chromeID: "fpnmgdkabkmnadcjpehmlllkndpkmiak", icon: "Extension-wayback"), "Saved copies of pages that are gone"),
    ]
}

/// A few popular extensions to add in one click, and where to find the rest.
private struct ExtensionsChoice: View {
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Tuff runs extensions from the Chrome Web Store, Edge Add-ons and Firefox Add-ons. A few favourites to start with; the rest are a click away in Settings › Extensions.")
                .font(.system(size: 12.5))
                .foregroundStyle(.primary.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, -8)
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(ExtensionOffer.popular, id: \.offer.id) { item in
                    ExtensionOfferTile(offer: item.offer, detail: item.detail)
                }
            }
        }
    }
}

/// An extension's icon and name with an Add button, which becomes a tick once it's installed.
private struct ExtensionOfferTile: View {
    let offer: ExtensionOffer
    var detail: String?
    @State private var adding = false
    @State private var hovering = false

    var body: some View {
        let installed = ExtensionManager.shared.record(store: "chrome", id: offer.chromeID) != nil
        VStack(spacing: 6) {
            icon
            Text(offer.name)
                .font(.system(size: 12.5, weight: .semibold))
                .lineLimit(1)
            if let detail {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.primary.opacity(0.5))
                    .multilineTextAlignment(.center)
                    .lineLimit(2, reservesSpace: true)
            }
            Group {
                if installed {
                    Label("Added", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.55))
                } else if adding {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Add") { add() }
                        .buttonStyle(TuffButtonStyle())
                }
            }
            .frame(height: 26)
            .padding(.top, 2)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(.primary.opacity(hovering ? 0.06 : 0.035)))
        .onHover { hovering = $0 }
        .animation(Motion.snappy, value: installed)
        .animation(Motion.snappy, value: adding)
    }

    @ViewBuilder private var icon: some View {
        if let image = NSImage(named: offer.icon) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: 30, height: 30)
        } else {
            Image(systemName: "puzzlepiece.extension.fill")
                .font(.system(size: 18))
                .foregroundStyle(.primary.opacity(0.5))
                .frame(width: 30, height: 30)
        }
    }

    private func add() {
        adding = true
        Task { @MainActor in
            // Asks first, on Tuff's card, with what the extension can do.
            await ExtensionManager.shared.installNow(.chrome(id: offer.chromeID))
            adding = false
        }
    }
}

// MARK: - Sync

/// Firefox Sync, for people who also use Firefox or Zen. Signing in happens on Mozilla's page in a
/// tab, so it waits until the welcome screen is done.
private struct SyncChoice: View {
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)

    var body: some View {
        let onboarding = Onboarding.shared
        let names = onboarding.browsers.filter { $0.engine == .firefox }.map(\.name)
        // Spaces are Zen's sidebar; Firefox has none.
        let kinds: [SyncKind] = [.bookmarks, .history, .passwords, .tabs] + (names.contains("Zen") ? [.spaces] : [])
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Color.orange.gradient))
                VStack(alignment: .leading, spacing: 3) {
                    Text("Keep Tuff and \(names.joined(separator: " and ")) in step")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Sign in with a Mozilla account and the same things show up in both, and on your other Macs. It’s end-to-end encrypted: Mozilla can’t read it.")
                        .font(.system(size: 12))
                        .foregroundStyle(.primary.opacity(0.55))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                ForEach(kinds) { kind in
                    Label(kind.title, systemImage: kind.symbol)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.75))
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.primary.opacity(0.045)))
                }
            }

            SettingsGroup(footer: "Mozilla’s sign-in page opens in a tab when you finish. Make an account there if you don’t have one.") {
                SwitchRow(
                    title: "Sign in when setup is done",
                    symbol: "person.crop.circle.badge.checkmark",
                    isOn: Binding(get: { onboarding.signInToSync }, set: { onboarding.signInToSync = $0 })
                )
            }
        }
    }
}

// MARK: - Finish

private struct FinishChoice: View {
    @Environment(\.accent) private var accent
    @State private var isDefault = GeneralPage.checkDefault()

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 2)

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup {
                SettingsRow(title: "Default browser", symbol: isDefault ? "checkmark.seal.fill" : "globe") {
                    if isDefault {
                        Text("Tuff")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.5))
                    } else {
                        Button("Make Default") {
                            GeneralPage.makeDefaultBrowser { isDefault = GeneralPage.checkDefault() }
                        }
                        .buttonStyle(TuffButtonStyle(kind: .prominent))
                    }
                }
            }

            SettingsGroup(title: "Good to know") {
                LazyVGrid(columns: columns, spacing: 8) {
                    TipTile(
                        symbol: "magnifyingglass", title: "Command bar", keys: MenuShortcuts.keys(#selector(AppDelegate.newTab(_:))),
                        text: "Search, go to a page, find an open tab or run a command, all from one box."
                    )
                    TipTile(
                        symbol: "macwindow.on.rectangle", title: "Peek", keys: nil,
                        text: "Shift-click a link to see it in a card over the page. Esc puts it away."
                    )
                    TipTile(
                        symbol: "rectangle.split.2x1", title: "Split view", keys: MenuShortcuts.keys(#selector(AppDelegate.toggleSplit(_:))),
                        text: "Two to four pages side by side, in one tab."
                    )
                    TipTile(
                        symbol: "app.badge", title: "Web apps", keys: MenuShortcuts.keys(#selector(AppDelegate.installAsApp(_:))),
                        text: "File › Install Page as App gives a site its own window and Dock icon."
                    )
                }
                .padding(8)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            isDefault = GeneralPage.checkDefault()
        }
    }
}

/// One thing worth knowing about, with its shortcut when it has one.
private struct TipTile: View {
    let symbol: String
    let title: String
    let keys: String?
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.7))
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.primary.opacity(0.08)))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title).font(.system(size: 12.5, weight: .semibold))
                    if let keys { KeyHint(keys) }
                }
                .frame(height: 20)
                Text(text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary.opacity(0.5))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(.primary.opacity(0.035)))
    }
}

/// "Supported browsers": every browser Tuff imports from, with its icon, in a popover.
private struct SupportedBrowsersButton: View {
    @State private var showing = false
    @State private var hovering = false

    var body: some View {
        Button { showing.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: "list.bullet").font(.system(size: 10, weight: .semibold))
                Text("Supported browsers").font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(.primary.opacity(hovering || showing ? 0.9 : 0.65))
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(Capsule().fill(.primary.opacity(hovering || showing ? 0.1 : 0.06)))
            .contentShape(Capsule())
            .fixedSize()
        }
        .buttonStyle(SquishButtonStyle(scale: 0.95))
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .popover(isPresented: $showing, arrowEdge: .bottom) { SupportedBrowsersList() }
    }
}

private struct SupportedBrowsersList: View {
    /// One entry per browser, with its other channels ("Beta", "Canary") beside it.
    private static let families: [(source: BrowserSource, channels: [String])] = {
        let known = BrowserImporter.known
        return known.filter { $0.familyID == $0.id }.map { family in
            let channels = known.filter { $0.familyID == family.id && $0.id != family.id }
                .compactMap { $0.name.split(separator: " ").last.map(String.init) }
            return (family, channels)
        }
    }()

    private let columns = Array(repeating: GridItem(.fixed(122), spacing: 8, alignment: .leading), count: 4)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Tuff can import from")
                .font(.system(size: 13, weight: .semibold))
            LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                ForEach(Self.families, id: \.source.id) { family in
                    HStack(spacing: 8) {
                        Group {
                            if let icon = family.source.bundledIcon {
                                Image(nsImage: icon).resizable().interpolation(.high)
                            } else {
                                Image(systemName: "globe")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(.primary.opacity(0.5))
                            }
                        }
                        .frame(width: 26, height: 26)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(family.source.shortName)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.primary.opacity(0.9))
                            if !family.channels.isEmpty {
                                Text(family.channels.joined(separator: ", "))
                                    .font(.system(size: 10))
                                    .foregroundStyle(.primary.opacity(0.5))
                            }
                        }
                        .lineLimit(1)
                    }
                }
            }
            Text("Exported files (a Safari export, passwords as CSV, bookmarks as HTML) import from Settings › Import.")
                .font(.system(size: 11))
                .foregroundStyle(.primary.opacity(0.5))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 4 * 122 + 3 * 8 + 32)
    }
}

private struct ImportSourceTile: View {
    @Environment(\.accent) private var accent
    let source: BrowserSource
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(nsImage: source.icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 36, height: 36)
                Text(source.shortName)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(selected ? AnyShapeStyle(accent.opacity(0.18)) : AnyShapeStyle(.primary.opacity(hovering ? 0.07 : 0.035)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(selected ? accent : .primary.opacity(0.07), lineWidth: selected ? 1.5 : 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(SquishButtonStyle(scale: 0.96))
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.snappy, value: selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help("Import from \(source.name)")
    }
}
