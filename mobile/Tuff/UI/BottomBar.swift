import SwiftUI
import UIKit
import WebKit

/// The bar at the bottom: a strip of its own under the page, with the tabs
/// button, + for a new search, and ^ for the page menu (which has the page's address). Loading
/// shows along its top edge. Swiping along it switches tabs; swiping up opens the tab view.
///
/// Scrolling down the page slides it down until only a bare strip is left, and scrolling up brings it
/// back. It's one solid piece the whole way, only its buttons fade: under a finger it moves as far as
/// the page does, and it glides the rest of the way when the finger lifts or is quick. That's UIKit, like
/// `BarPanelController`, so it keeps to the screen's full rate.
struct BottomBar: UIViewControllerRepresentable {
    let browser: Browser
    /// How much of it stays when it's tucked away.
    let tuckedHeight: CGFloat

    func makeUIViewController(context: Context) -> BottomBarController {
        BottomBarController(browser: browser, tuckedHeight: tuckedHeight)
    }

    func updateUIViewController(_ controller: BottomBarController, context: Context) {
        controller.tuckedHeight = tuckedHeight
    }
}

final class BottomBarController: UIViewController {
    private let browser: Browser
    var tuckedHeight: CGFloat {
        didSet { if tuckedHeight != oldValue, isViewLoaded { view.setNeedsLayout() } }
    }

    /// Surface and buttons, moved as one.
    private let slider = UIView()
    private let glass = PanelGlass()
    private lazy var surface = host(BarStrip())
    private lazy var row = host(BarRow().contentShape(Rectangle()).barSwipes())
    /// How far down it is, from 0 to `range`.
    private var tucked: CGFloat = 0
    private var gliding = false
    private let fullRate = FullFrameRate()

    private var range: CGFloat { max(0, view.bounds.height - tuckedHeight) }

    init(browser: Browser, tuckedHeight: CGFloat) {
        self.browser = browser
        self.tuckedHeight = tuckedHeight
        super.init(nibName: nil, bundle: nil)
        browser.bottomBar = self
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() { view = BarRootView() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.addSubview(slider)
        slider.addSubview(glass)
        glass.follow(browser) { [weak self] in self?.slider.overrideUserInterfaceStyle = $0 }
        slider.addSubview(surface)
        slider.addSubview(row)
    }

    private func host<Content: View>(_ content: Content) -> UIView {
        let controller = UIHostingController(rootView: content.environment(browser))
        controller.safeAreaRegions = []
        controller.view.backgroundColor = .clear
        addChild(controller)
        controller.didMove(toParent: self)
        return controller.view
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size
        slider.bounds.size = size
        glass.frame = slider.bounds
        surface.frame = slider.bounds
        row.frame = CGRect(x: 0, y: 0, width: size.width, height: BarMetrics.height)
        // Turned on its side, say: still tucked away, or still not.
        if !gliding { tucked = browser.barCollapsed ? range : min(tucked, range) }
        place()
        if browser.barHeight != size.height { browser.barHeight = size.height }
    }

    /// Where + is with the bar up, wherever the bar is now.
    var plusFrame: CGRect? {
        guard isViewLoaded, view.window != nil, view.bounds.width > 0 else { return nil }
        let size = NewSearchButton.size
        return view.convert(CGRect(x: (view.bounds.width - size.width) / 2, y: (BarMetrics.height - size.height) / 2,
                                   width: size.width, height: size.height), to: nil)
    }

    private func place() {
        slider.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY + tucked)
        row.alpha = range > 0 ? 1 - tucked / range : 1
    }

    /// The panel, which starts and ends as a copy of the bar, is standing in for it. Both are glass:
    /// one over the other would be darker than either.
    var isCovered = false {
        didSet { slider.isHidden = isCovered }
    }

    // MARK: Moving

    /// The fastest the bar follows a finger, in points a second: about as fast as it gets in a glide.
    private static let topSpeed: CGFloat = 400

    /// The page moved `distance` under a finger going at `speed` points a second (down the page is
    /// positive): the bar goes with it. A quick swipe would only make it flash past, so that starts
    /// the glide instead, which takes its time however quick the swipe.
    func follow(_ distance: CGFloat, speed: CGFloat) {
        guard browser.settings.barScrolling != .stay else { return }
        if abs(speed) > Self.topSpeed {
            browser.setBarCollapsed(speed > 0)
            return
        }
        if gliding {
            // On its way there already.
            if distance == 0 || (distance > 0) == (tucked > 0) { return }
            // Turned round: carry on from where it's drawn.
            gliding = false
            if let drawn = slider.layer.presentation() { tucked = drawn.position.y - view.bounds.midY }
            for piece in [slider, row] { piece.layer.removeAllAnimations() }
        }
        tucked = min(max(tucked + distance, 0), range)
        UIView.performWithoutAnimation { place() }
        if tucked == 0 { browser.barCollapsed = false }
        if tucked == range { browser.barCollapsed = true }
    }

    /// The finger lifted, moving down the page at `speed` points a second: goes all the way, the way
    /// it was heading.
    func release(speed: CGFloat) {
        guard tucked > 0, tucked < range else { return }
        browser.setBarCollapsed(abs(speed) > 80 ? speed > 0 : tucked > range / 2)
    }

    func glide(tucked away: Bool) {
        let target = away ? range : 0
        guard tucked != target else { return }
        tucked = target
        gliding = true
        fullRate.run(for: 0.7)
        UIView.animate(springDuration: 0.32, bounce: 0, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.place()
        } completion: { finished in
            if finished { self.gliding = false }
        }
    }
}

/// Only what's drawn of the bar takes touches: above it while it's tucked away, they're the page's.
private final class BarRootView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

/// The bar without its buttons, over its glass, which is all that shows of it tucked away. Tapping it then brings the
/// bar back.
private struct BarStrip: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        BarShade()
            .contentShape(Rectangle())
            .onTapGesture {
                guard browser.barCollapsed else { return }
                Haptics.select()
                browser.setBarCollapsed(false)
            }
            .barSwipes()
            .accessibilityElement()
            .accessibilityLabel("Show Toolbar")
            .accessibilityAddTraits(.isButton)
            .accessibilityHidden(!browser.barCollapsed)
    }
}

/// What the bar has over its glass, besides the buttons.
struct BarShade: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        (browser.settings.barStyle == .glass ? PanelGlass.barShade : .clear)
            .overlay(alignment: .top) { BarEdge() }
    }
}

private struct BarSwipes: ViewModifier {
    @Environment(Browser.self) private var browser

    func body(content: Content) -> some View {
        content.simultaneousGesture(swipe)
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 24)
            .onEnded { value in
                let dx = value.translation.width, dy = value.translation.height
                if abs(dx) > abs(dy), abs(dx) > 60 {
                    switch browser.settings.swipeAcross {
                    case .tabs: break
                    case .history:
                        let step = dx > 0 ? PageAction.back : .forward
                        guard step.isEnabled(in: browser) else { return }
                        Haptics.select()
                        return step.run(in: browser)
                    case .nothing: return
                    }
                    if dx < 0 {
                        // Past the last tab: a new one, as in Safari.
                        if browser.isOnLastTab {
                            Haptics.tap()
                            browser.openSearch()
                        } else {
                            switchTab(1)
                        }
                    } else {
                        switchTab(-1)
                    }
                } else if dy < -50, abs(dy) > abs(dx) {
                    switch browser.settings.swipeUp {
                    case .tabs: browser.showTabs()
                    case .search:
                        Haptics.tap()
                        browser.openSearchFromBar()
                    case .menu:
                        guard browser.selectedTab?.url != nil else { return }
                        Haptics.tap()
                        browser.openPageMenu()
                    case .nothing: break
                    }
                }
            }
    }

    /// A swipe's tab change, felt only if there was a tab that way.
    private func switchTab(_ offset: Int) {
        let before = browser.selectedID
        browser.selectAdjacent(offset)
        if browser.selectedID != before { Haptics.select() }
    }
}

private extension View {
    func barSwipes() -> some View { modifier(BarSwipes()) }
}

/// The bar's buttons: tabs, + and ^. The panel carries a copy of the row (`plusSlot: false`:
/// it draws its own +) up with it as it opens, fading. The tab view fades one
/// too (`tabsSlot: false`: its cards come out of the tabs button).
struct BarRow: View {
    @Environment(Browser.self) private var browser
    var plusSlot = true
    var tabsSlot = true

    var body: some View {
        HStack(spacing: 0) {
            side {
                if swapped { MenuButton() } else { tabs }
                slot(browser.settings.barLeft)
            }
            if plusSlot {
                NewSearchButton()
            } else {
                Color.clear.frame(width: NewSearchButton.size.width, height: NewSearchButton.size.height)
            }
            side {
                slot(browser.settings.barRight)
                if swapped { tabs } else { MenuButton() }
            }
        }
        .padding(.horizontal, Self.margin)
        .frame(height: BarMetrics.height)
    }

    private var swapped: Bool { browser.settings.barSwapped }

    private var tabs: some View {
        Group {
            if tabsSlot { TabsButton() } else { Color.clear }
        }
        .frame(width: Self.outerWidth)
    }

    /// The middle of the tabs button, in a bar this wide.
    static func tabsCentre(in width: CGFloat, swapped: Bool) -> CGFloat {
        let x = margin + outerWidth / 2
        return swapped ? width - x : x
    }

    static let margin: CGFloat = 22
    /// Of the buttons at its ends.
    static let outerWidth: CGFloat = 60

    private func side(@ViewBuilder _ buttons: () -> some View) -> some View {
        HStack(spacing: 0) { buttons() }.frame(maxWidth: .infinity)
    }

    /// The user's own button, in the middle of the room there is beside the +.
    @ViewBuilder
    private func slot(_ action: PageAction?) -> some View {
        ZStack {
            if let action { SlotButton(action: action) }
        }
        .frame(maxWidth: .infinity)
    }
}

/// One of the user's own buttons on the bar. Holding back or forward lists the pages that way.
private struct SlotButton: View {
    @Environment(Browser.self) private var browser
    let action: PageAction

    var body: some View {
        let enabled = action.isEnabled(in: browser)
        Group {
            if action == .back || action == .forward {
                Menu { pages } label: { label } primaryAction: { run() }
            } else {
                Button { run() } label: { label }
            }
        }
        .buttonStyle(PressScale())
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .accessibilityLabel(action.title)
    }

    private var label: some View {
        Image(systemName: action.symbol(in: browser))
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(action.isOn(in: browser) ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
            .contentTransition(.symbolEffect(.replace))
            .frame(width: 40, height: 40)
            .barControl(in: Circle())
    }

    @ViewBuilder
    private var pages: some View {
        if let view = browser.selectedTab?.loadedWebView {
            let list = view.backForwardList
            ForEach((action == .back ? list.backList.reversed() : list.forwardList).prefix(12), id: \.self) { item in
                Button(item.title.flatMap { $0.isEmpty ? nil : $0 } ?? item.url.displayHost) { view.go(to: item) }
            }
        }
    }

    private func run() {
        Haptics.tap()
        action.run(in: browser)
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

/// The tabs button: the pictures of the two tabs used before the showing one, fanned out. The tab view's
/// cards fly out of them (`TabSwitcherController.picture`). With no tabs, two blank ones, which shake when tapped.
struct TabsButton: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        HoldButton(hold: browser.settings.holdTabs) {
            browser.showTabs()
        } label: {
            ZStack {
                let recent = Array(browser.recentTabs.reversed())
                // Always two: blank ones stand in for tabs there aren't.
                if recent.count < 2 { TabPlaceholder(front: false) }
                if recent.isEmpty { TabPlaceholder(front: true) }
                ForEach(Array(recent.enumerated()), id: \.element.id) { index, tab in
                    let front = index == recent.count - 1
                    TabThumbnail(tab: tab)
                        .fanned(front: front)
                }
            }
            .frame(width: 60, height: BarMetrics.height)
            .keyframeAnimator(initialValue: 0, trigger: browser.refusedTabs) { view, x in
                view.offset(x: x)
            } keyframes: { _ in
                for x in [-7.0, 6, -5, 3.5, -2, 0] { CubicKeyframe(x, duration: 0.065) }
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Tabs")
        .accessibilityValue("\(browser.openTabs.count) open")
    }

    static let picture = CGSize(width: 27, height: 36)
}

private extension View {
    /// Where the tabs button's two pictures go.
    func fanned(front: Bool) -> some View {
        rotationEffect(.degrees(front ? 9 : -9)).offset(x: front ? 6 : -6, y: front ? -1 : 2)
    }
}

/// Stands in for a tab in the tabs button when there aren't two to show.
struct TabPlaceholder: View {
    let front: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        shape
            .fill(Color(front ? .systemGray3 : .systemGray4))
            .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
            .frame(width: TabsButton.picture.width, height: TabsButton.picture.height)
            .shadow(color: .black.opacity(0.18), radius: 1.5, y: 1)
            .fanned(front: front)
    }
}

/// A tab's picture, small, for the tabs button.
private struct TabThumbnail: View {
    let tab: WebTab

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        shape
            .fill(Color(.systemBackground))
            .overlay(alignment: .top) {
                if let image = tab.snapshot {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    SiteIcon(url: tab.url, size: 16, icons: tab.favicons).frame(maxHeight: .infinity)
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.75))
            .frame(width: TabsButton.picture.width, height: TabsButton.picture.height)
            .shadow(color: .black.opacity(0.18), radius: 1.5, y: 1)
    }
}

/// +: a new search. The panel draws its own copy of this capsule and grows it into the address bar,
/// from where this one is. (Taps on it while the panel is on its way back down are the panel's:
/// `BarPanelController.catches`.)
struct NewSearchButton: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        HoldButton(hold: browser.settings.holdPlus) {
            Haptics.tap()
            browser.openSearchFromBar()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 20, weight: .medium))
                .frame(width: NewSearchButton.size.width, height: NewSearchButton.size.height)
                .barControl(in: Capsule())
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
        HoldButton(hold: browser.settings.holdMenu) {
            Haptics.tap()
            browser.openPageMenu()
        } label: {
            Image(systemName: "chevron.up")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 40, height: 40)
                .barControl(in: Circle())
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .frame(width: BarRow.outerWidth, alignment: browser.settings.barSwapped ? .leading : .trailing)
        .accessibilityLabel("Page Menu")
    }
}

/// A button that does something else when it's held, if the user has chosen what (Settings).
private struct HoldButton<Label: View>: View {
    @Environment(Browser.self) private var browser
    let hold: PageAction?
    let action: () -> Void
    @ViewBuilder let label: Label
    @State private var pressed = false

    var body: some View {
        if let hold {
            // Not a button: that would also take the tap when a hold ends.
            label
                .scaleEffect(pressed ? 0.9 : 1)
                .animation(.snappy(duration: 0.18), value: pressed)
                .onTapGesture(perform: action)
                .onLongPressGesture(minimumDuration: 0.4) { run(hold) } onPressingChanged: { pressed = $0 }
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { action() }
                .accessibilityAction(named: Text(hold.title)) { run(hold) }
        } else {
            Button(action: action) { label }.buttonStyle(PressScale())
        }
    }

    private func run(_ hold: PageAction) {
        guard hold.isEnabled(in: browser) else { return Haptics.refuse() }
        Haptics.thud()
        hold.run(in: browser)
    }
}

extension View {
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
