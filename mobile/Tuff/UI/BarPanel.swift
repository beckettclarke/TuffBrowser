import SwiftUI
import UIKit

/// How the panel moves, tuned frame by frame. Every
/// spring is critically damped (no bounce).
enum Motion {
    /// Up: the panel's own rise, the + growing into the field, the page's crop.
    static let rise: TimeInterval = 0.3
    /// The keyboard's own motion, to within a few points; the panel is lifted by it…
    static let lift: TimeInterval = 0.3
    /// …from this long after the tap, while the panel is still on its way: one push, not two.
    static let liftDelay: TimeInterval = 0.055
    /// Down: the panel settles a little slower than the keyboard falls away from under it…
    static let drop: TimeInterval = 0.36
    /// …while the field, the crop and the fades go with the keyboard.
    static let shrink: TimeInterval = 0.3
    /// The page menu, with no keyboard to go with: a little quicker up, and all together down.
    static let menuRise: TimeInterval = 0.26
    static let menuDrop: TimeInterval = 0.3
}

/// The panel the bar rises into, and how it moves. It has two faces (`BarPanel`): the search
/// (`SearchSheet.swift`) and the page menu (`PageMenu.swift`).
///
/// Opening, the bar itself rises and becomes the panel's top: its + widens into the
/// address bar, its tabs and ^ ride up and fade, and the rest comes up under it. Closing runs it
/// backwards, and it can be turned round at any point. Tapping the address in the menu swaps one face
/// for the other, in place. Behind the search the page is cropped into a card; behind the menu it's
/// only dimmed. For the search two movements add up:
/// - the panel's own, by its height, starting the moment + is tapped (`panel`);
/// - the keyboard's, which lifts everything by its height (`lift`). It's started on a schedule, by the
///   height the keyboard had last time, not when the keyboard comes: how long that takes varies, and
///   whenever it was late the panel stopped half way and set off again.
/// So the panel is always ahead of the keyboard, never covered by it.
///
/// All of it is UIKit animation, not SwiftUI's: the system's render server draws it, at the screen's
/// full rate, whatever the app is doing. SwiftUI works each frame out on the main thread, which missed
/// 120 Hz, and calling the keyboard up holds that thread for ~90 ms just as the panel starts.
struct BarPanelView: UIViewControllerRepresentable {
    let browser: Browser
    let statusBarHeight: CGFloat

    func makeUIViewController(context: Context) -> BarPanelController {
        BarPanelController(browser: browser)
    }

    func updateUIViewController(_ controller: BarPanelController, context: Context) {
        controller.statusBarHeight = statusBarHeight
    }
}

final class BarPanelController: UIViewController {
    private let browser: Browser
    private let model = SearchModel()
    var statusBarHeight: CGFloat = 0 {
        didSet { if statusBarHeight != oldValue, isViewLoaded { view.setNeedsLayout() } }
    }

    private static let inset: CGFloat = 16
    /// The search's field, its list, and the room around them.
    private static let searchHeight = inset + SearchField.height + SuggestionArea.gap + SuggestionArea.height + 8

    /// Everything, hidden while the bar is down. Always built: building it as it opened cost the
    /// animation its first frames.
    private let stage = UIView()
    private let crop = PageCrop()
    /// Catches taps beside the panel (closing it), and on the bar's buttons while they fall.
    private let catcher = TouchCatcher()
    private let lift = PassthroughView()
    private let panel = UIView()
    private let edge = UIView()
    private let capsule = UIView()
    private let capsuleEdge = UIView()
    private let pull = UIPanGestureRecognizer()
    private let plus = UIImageView(image: UIImage(systemName: "plus", withConfiguration:
        UIImage.SymbolConfiguration(pointSize: 20, weight: .medium)))
    private lazy var field = host(SearchField(model: model))
    private lazy var list = host(SuggestionArea(model: model))
    private lazy var menuRow = host(NavigationRow())
    private lazy var menuBodyController = hosting(PageMenuBody())
    private var menuBody: UIView { menuBodyController.view }
    private var menuBodyHeight: CGFloat = 0
    private lazy var barSurface = host(BarSurface())
    private lazy var barRow = host(BarRow(plusSlot: false))

    /// What it's showing, or on its way to; nil down at the bar.
    private var face: BarPanel?
    private var isUp: Bool { face != nil }
    /// How far the menu has been pulled down by a finger.
    private var pulled: CGFloat = 0
    /// How much of the screen's bottom the keyboard covers.
    private var keyboard: CGFloat = 0
    /// The keyboard has come up since the panel last opened.
    private var keyboardCame = false
    /// Counts openings and closings, so what one of them left for later knows if it's out of date.
    private var turn = 0
    private let fullRate = FullFrameRate()

    init(browser: Browser) {
        self.browser = browser
        super.init(nibName: nil, bundle: nil)
        browser.barPanel = self
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: Building

    override func loadView() {
        let root = PanelRootView()
        root.catches = { [weak self] point in self?.catches(point) ?? false }
        root.falling = { [weak self] in self.flatMap { $0.isUp ? nil : $0.catcher } }
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        stage.isHidden = true
        view.addSubview(stage)
        crop.isUserInteractionEnabled = false
        stage.addSubview(crop)

        catcher.isAccessibilityElement = true
        catcher.accessibilityLabel = "Close"
        catcher.accessibilityTraits = .button
        catcher.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tappedBeside)))
        catcher.onTouchDown = { [weak self] in self?.catchFalling() ?? false }
        stage.addSubview(catcher)
        stage.addSubview(lift)

        panel.clipsToBounds = true
        panel.layer.cornerCurve = .continuous
        panel.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        lift.addSubview(panel)
        // The bar is made of it too, so it's there the whole way.
        let glass = PanelGlass(frame: panel.bounds)
        glass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        glass.follow(browser) { [weak self] in self?.panel.overrideUserInterfaceStyle = $0 }
        panel.addSubview(glass)
        barSurface.isUserInteractionEnabled = false
        panel.addSubview(barSurface)
        panel.addSubview(list)
        panel.addSubview(menuBody)
        barRow.isUserInteractionEnabled = false
        barRow.accessibilityElementsHidden = true
        panel.addSubview(barRow)

        capsule.clipsToBounds = true
        panel.addSubview(capsule)
        capsule.addSubview(field)
        capsule.layer.cornerCurve = .continuous
        plus.contentMode = .center
        plus.tintColor = .label
        capsule.addSubview(plus)
        capsuleEdge.layer.cornerCurve = .continuous
        capsuleEdge.isUserInteractionEnabled = false
        capsuleEdge.layer.borderWidth = 1
        capsule.addSubview(capsuleEdge)
        panel.addSubview(menuRow)
        pull.addTarget(self, action: #selector(pulling))
        pull.delegate = self
        panel.addGestureRecognizer(pull)

        edge.isUserInteractionEnabled = false
        edge.layer.cornerCurve = .continuous
        edge.layer.maskedCorners = panel.layer.maskedCorners
        edge.layer.borderWidth = 0.5
        edge.layer.borderColor = PanelGlass.edgeColor.cgColor
        panel.addSubview(edge)

        colorSurfaces()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _: UITraitCollection) in
            self.colorSurfaces()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanges(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    }

    /// A SwiftUI piece in a view of its own, laid out in the frame it's given and nothing else (no
    /// safe area, no keyboard), so moving it never lays it out again.
    private func host<Content: View>(_ content: Content) -> UIView { hosting(content).view }

    private func hosting<Content: View>(_ content: Content) -> UIViewController & SizedByContent {
        let controller = UIHostingController(rootView: content.environment(browser))
        controller.safeAreaRegions = []
        controller.view.backgroundColor = .clear
        addChild(controller)
        controller.didMove(toParent: self)
        return controller
    }

    private func colorSurfaces() {
        capsuleEdge.layer.borderColor = UIColor.label.withAlphaComponent(0.14)
            .resolvedColor(with: traitCollection).cgColor
    }

    // MARK: Placing

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        placeAll()
        openIfAsked()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        openIfAsked()
    }

    /// A panel asked for before there was a screen to open on (at launch, or from the tab view).
    private func openIfAsked() {
        if browser.panel != nil, !isUp, view.window != nil, view.bounds.height > 0 { open() }
    }

    /// The keyboard's height the last time it came up, for the screen as it's turned now; 0 if none
    /// did (a hardware one). The first time, a guess.
    private var expectedKeyboard: CGFloat {
        get { (UserDefaults.standard.object(forKey: keyboardKey) as? Double).map { CGFloat($0) } ?? 336 }
        set { UserDefaults.standard.set(Double(newValue), forKey: keyboardKey) }
    }

    private var keyboardKey: String {
        view.bounds.width > view.bounds.height ? "tuff.keyboardHeight.landscape" : "tuff.keyboardHeight"
    }

    private var plusFrame: CGRect {
        let size = view.bounds.size
        return browser.plusFrame ?? CGRect(x: (size.width - 84) / 2, y: size.height - 64, width: 84, height: 40)
    }

    private func placeAll() {
        stage.frame = view.bounds
        catcher.frame = view.bounds
        placeLift()
        placePanel()
        placePieces()
        for piece in [plus, barRow] { piece.alpha = isUp ? 0 : 1 }
    }

    private func placeLift() {
        lift.frame = view.bounds.offsetBy(dx: 0, dy: face == .search ? -keyboard : 0)
    }

    /// The panel, down on the bar or up by its own height. Its size never changes: it reaches past
    /// the bottom of the screen, far enough for the keyboard to lift it.
    private func placePanel() {
        let size = view.bounds.size
        let top = switch face {
        case .search: size.height - Self.searchHeight
        case .menu: size.height - menuHeight + pulled
        case nil: plusFrame.midY - BarMetrics.height / 2
        }
        panel.frame = CGRect(x: 0, y: top, width: size.width, height: size.height + 40)
    }

    private var menuHeight: CGFloat {
        Self.inset + SearchField.height + 16 + menuBodyHeight + 12 + (view.window?.safeAreaInsets.bottom ?? 0)
    }

    /// The width the address bar has, open: all there is for the search, up to a point for the menu.
    private func barWidth(_ face: BarPanel?) -> CGFloat {
        let available = view.bounds.width - 2 * Self.inset
        return face == .menu ? min(520, available) : available
    }

    /// The crop, and everything that changes inside the panel.
    private func placePieces() {
        let size = view.bounds.size
        let plusFrame = plusFrame
        let barTop = plusFrame.midY - BarMetrics.height / 2

        crop.place(in: view.bounds, top: statusBarHeight, cropped: face == .search, dimmed: isUp, surround: browser.surround)
        panel.layer.cornerRadius = isUp ? PanelGlass.radius : 0
        edge.frame = panel.bounds
        edge.layer.cornerRadius = panel.layer.cornerRadius
        edge.alpha = isUp ? 1 : 0
        barSurface.frame = panel.bounds
        barSurface.alpha = isUp ? 0 : 1

        let width = barWidth(face)
        let slot = isUp
            ? CGRect(x: (size.width - width) / 2, y: Self.inset, width: width, height: SearchField.height)
            : plusFrame.offsetBy(dx: 0, dy: -barTop)
        capsule.frame = slot
        capsule.layer.cornerRadius = slot.height / 2
        capsule.backgroundColor = .label.withAlphaComponent(isUp ? 0.1 : 0.06)
        capsuleEdge.frame = capsule.bounds
        capsuleEdge.layer.cornerRadius = slot.height / 2
        capsuleEdge.alpha = isUp ? 0.7 : 1
        // The field's contents keep to the capsule's left end at their full width, and the capsule
        // uncovers them as it widens. The + slides there too, fading as the text comes.
        field.frame = CGRect(x: 0, y: (slot.height - SearchField.height) / 2, width: barWidth(.search), height: SearchField.height)
        field.alpha = face == .search ? 1 : 0
        plus.bounds = CGRect(x: 0, y: 0, width: 30, height: 30)
        plus.center = CGPoint(x: face == .search ? SearchField.textInset : slot.width / 2, y: slot.height / 2)

        list.frame = CGRect(x: 0, y: slot.midY + SearchField.height / 2 + SuggestionArea.gap,
                            width: size.width, height: SuggestionArea.height)
        list.alpha = face == .search ? 1 : 0
        // The menu is laid out where it will be from the start; the capsule widens behind its row.
        let menuWidth = barWidth(.menu), menuX = (size.width - menuWidth) / 2
        menuRow.frame = CGRect(x: menuX, y: slot.midY - SearchField.height / 2, width: menuWidth, height: SearchField.height)
        menuBody.frame = CGRect(x: menuX, y: slot.midY + SearchField.height / 2 + 16, width: menuWidth, height: menuBodyHeight)
        for piece in [menuRow, menuBody] { piece.alpha = face == .menu ? 1 : 0 }
        barRow.frame = CGRect(x: 0, y: slot.midY - BarMetrics.height / 2, width: size.width, height: BarMetrics.height)
    }

    /// The bar's buttons and its + are gone before the field widens over them, and come back once
    /// it has made room.
    private func fadeBar() {
        let shown = !isUp
        guard plus.alpha != (shown ? 1 : 0) else { return }
        animate(shown ? 0.2 : 0.18, delay: shown ? 0.08 : 0) {
            for piece in [self.plus, self.barRow] { piece.alpha = shown ? 1 : 0 }
        }
    }

    // MARK: Moving

    /// Raises the panel, or turns it from one face to the other, as `browser.panel` says. For the
    /// search it then calls the keyboard up, which lifts it the rest of the way.
    func open() {
        guard let wanted = browser.panel, view.window != nil, view.bounds.height > 0 else { return }  // `openIfAsked` will.
        turn += 1
        let turn = turn
        UIView.performWithoutAnimation {
            if wanted == .menu {
                menuBodyHeight = menuBodyController.sizeThatFits(in: CGSize(width: barWidth(.menu), height: 1000)).height
            } else {
                model.start(browser: browser)
            }
            if stage.isHidden { placeAll() }
            stage.isHidden = false
            stage.alpha = 1
            browser.bottomBar?.isCovered = true
            stage.layoutIfNeeded()
        }
        face = wanted
        pulled = 0
        view.accessibilityViewIsModal = true
        fullRate.run(for: 1)
        animate(wanted == .menu ? Motion.menuRise : Motion.rise) {
            self.placePanel()
            self.placePieces()
        }
        fadeBar()
        guard wanted == .search else {
            animate(Motion.menuRise) { self.placeLift() }
            return
        }
        keyboardCame = false
        keyboard = expectedKeyboard
        animate(Motion.lift, delay: Motion.liftDelay) { self.placeLift() }
        // All of that has to be with the render server before the keyboard is asked for: that holds
        // up the main thread, and what's been handed over carries on meanwhile.
        CATransaction.flush()
        model.focus()
        // With no keyboard coming (a hardware one is connected), clear of the home indicator.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.turn == turn, !self.keyboardCame else { return }
            self.expectedKeyboard = 0
            self.keyboard = self.view.window?.safeAreaInsets.bottom ?? 0
            self.animate(Motion.rise) { self.placeLift() }
        }
    }

    /// Takes the panel down, back into the bar, and the keyboard with it. `completion` runs once it
    /// has landed, unless it's opened again first.
    func close(completion: @escaping () -> Void) {
        turn += 1
        let turn = turn, drop = face == .menu ? Motion.menuDrop : Motion.drop
        face = nil
        pulled = 0
        view.accessibilityViewIsModal = false
        model.stop()
        fullRate.run(for: 1.2)
        // The keyboard's own notification brings `lift` down with it, on its curve.
        view.window?.endEditing(true)
        animate(Motion.shrink) {
            self.placeLift()
            self.placePieces()
        }
        fadeBar()
        animate(drop, { self.placePanel() }) { [weak self] in
            guard let self, self.turn == turn else { return }
            self.keyboard = 0
            // In one go, or there'd be a frame with both, or neither.
            self.browser.bottomBar?.isCovered = false
            self.stage.isHidden = true
            completion()
        }
    }

    /// The tab view is opening while the panel still falls: it gets out of the way.
    func fadeIfFalling() {
        guard !isUp, !stage.isHidden else { return }
        UIView.animate(withDuration: 0.12, delay: 0, options: .beginFromCurrentState) { self.stage.alpha = 0 }
    }

    private func animate(_ duration: TimeInterval, delay: TimeInterval = 0, _ changes: @escaping () -> Void,
                         completion: (() -> Void)? = nil) {
        UIView.animate(springDuration: duration, bounce: 0, delay: delay, options: [.allowUserInteraction, .beginFromCurrentState],
                       animations: changes) { _ in completion?() }
    }

    @objc private func keyboardChanges(_ note: Notification) {
        guard !stage.isHidden, let window = view.window,
              let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        let frame = view.convert(window.convert(end, from: window.screen.coordinateSpace), from: window)
        // Only a keyboard along the bottom edge lifts the panel: not a floating one, nor one on its way out.
        let docked = !end.isEmpty && frame.minY < view.bounds.maxY && frame.maxY >= view.bounds.maxY - 1
        keyboard = docked ? view.bounds.maxY - frame.minY : 0
        if docked {
            keyboardCame = true
            // As expected, this moves nothing: the lift is already on its way there.
            if expectedKeyboard != keyboard { expectedKeyboard = keyboard }
        }
        let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
        let curve = note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt ?? 7
        UIView.animate(withDuration: duration, delay: 0,
                       options: [UIView.AnimationOptions(rawValue: curve << 16), .allowUserInteraction, .beginFromCurrentState]) {
            self.placeLift()
        }
    }

    // MARK: Taps

    private enum Target { case plus, tabs, menu, slot(PageAction) }
    private var caught: Target?

    /// Whether a touch at `point` is the panel's. Up, all of them are. On the way down, only those on
    /// the bar's buttons are, where they're drawn right now or where they'll land: tests against the
    /// views themselves only know where they'll end up.
    private func catches(_ point: CGPoint) -> Bool {
        guard !stage.isHidden else { return false }
        if isUp { return true }
        caught = nil
        let reach = BarMetrics.height / 2 + 8
        guard let plus = [drawnFrame(of: capsule), plusFrame].first(where: { abs(point.y - $0.midY) < reach })
        else { return false }
        if plus.insetBy(dx: -10, dy: 0).contains(CGPoint(x: point.x, y: plus.midY)) {
            caught = .plus
        } else {
            let settings = browser.settings, onLeft = point.x < plus.minX
            let fromEdge = onLeft ? point.x : view.bounds.width - point.x
            if fromEdge > BarRow.margin + BarRow.outerWidth, let action = onLeft ? settings.barLeft : settings.barRight {
                caught = .slot(action)
            } else {
                caught = onLeft != settings.barSwapped ? .tabs : .menu
            }
        }
        return true
    }

    private func drawnFrame(of piece: UIView) -> CGRect {
        guard let drawn = piece.layer.presentation(), let root = view.layer.presentation() else { return plusFrame }
        return drawn.convert(drawn.bounds, to: root)
    }

    @objc private func tappedBeside() {
        // The end of a touch that caught the panel falling, which has done its work.
        guard isUp, !catcher.touchUsed else { return }
        Haptics.select()
        browser.closePanel()
    }

    /// Does what the button caught on the way down does, as the finger lands: by the time it lifts,
    /// the panel would be somewhere else. True if the touch was for that.
    private func catchFalling() -> Bool {
        guard !isUp else { return false }
        switch caught {
        case .plus:
            Haptics.tap()
            browser.openSearchFromBar()
        case .tabs:
            browser.showTabs()
        case .menu where browser.selectedTab?.url != nil:
            Haptics.tap()
            browser.openPageMenu()
        case .slot(let action) where action.isEnabled(in: browser):
            Haptics.tap()
            action.run(in: browser)
        default: break
        }
        return true
    }

    override func accessibilityPerformEscape() -> Bool {
        guard isUp else { return false }
        browser.closePanel()
        return true
    }

    // MARK: Pulling the menu down

    @objc private func pulling() {
        switch pull.state {
        case .changed:
            pulled = max(0, pull.translation(in: view).y)
            placePanel()
        case .ended, .cancelled, .failed:
            let speed = pull.velocity(in: view).y
            // Closed already, by something else, while the finger was down.
            guard face == .menu else { return }
            if pull.state == .ended, pulled > 90 || pulled + speed * 0.2 > 220 {
                Haptics.select()
                browser.closePanel()
            } else {
                pulled = 0
                animate(Motion.menuRise) { self.placePanel() }
            }
        default: break
        }
    }
}

extension BarPanelController: UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard gesture === pull else { return true }
        let speed = pull.velocity(in: view)
        return face == .menu && speed.y > abs(speed.x)
    }
}

/// A hosting controller, whatever it hosts.
protocol SizedByContent {
    func sizeThatFits(in size: CGSize) -> CGSize
}

extension UIHostingController: SizedByContent {}

/// Takes only the touches the panel wants; while it falls they go to the catcher, never to what's
/// in the panel.
private final class PanelRootView: UIView {
    var catches: (CGPoint) -> Bool = { _ in false }
    /// Who gets every touch while the panel falls.
    var falling: () -> UIView? = { nil }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard catches(point) else { return nil }
        if let catcher = falling() { return catcher }
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

/// Offers a touch the moment it lands, and remembers whether it was used.
private final class TouchCatcher: UIView {
    var onTouchDown: () -> Bool = { false }
    private(set) var touchUsed = false

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchUsed = onTouchDown()
        super.touchesBegan(touches, with: event)
    }
}

/// Covers the screen without taking touches meant for what's behind it.
private final class PassthroughView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }

    // The panel is drawn past this view's edges.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { true }
}

/// The page cropped into a card while the search is up (the menu only dims it): near-black around a
/// rounded hole, and the page a little dimmed. The page itself stays exactly where it is. The surround is
/// one very thick border, its inner edge the hole, so only a frame and a corner radius have to be animated.
private final class PageCrop: UIView {
    private static let border: CGFloat = 200

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.borderWidth = Self.border
        layer.cornerCurve = .continuous
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func place(in bounds: CGRect, top: CGFloat, cropped: Bool, dimmed: Bool, surround: UIColor) {
        layer.borderColor = surround.cgColor
        let side: CGFloat = cropped ? 10 : 0
        let top = cropped ? top : 0
        let card = CGRect(x: side, y: top, width: bounds.width - 2 * side, height: bounds.height - top + 60)
        frame = card.insetBy(dx: -Self.border, dy: -Self.border)
        layer.cornerRadius = Self.border + (cropped ? 32 : 0)
        backgroundColor = .black.withAlphaComponent(dimmed ? PanelGlass.pageDim : 0)
    }
}

/// What sets the bar's glass apart from the panel's, carried up on the panel and fading: its
/// shade, the tint over the bar's own height (on at full strength below), and the hairline along its top.
private struct BarSurface: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        let look = browser.barLook, wash = Color(look.wash)
        VStack(spacing: 0) {
            if look.fill == nil {
                LinearGradient(colors: [wash.opacity(0), wash.opacity(look.washStrength)], startPoint: .top, endPoint: .bottom)
                    .frame(height: browser.barHeight ?? BarMetrics.full(safeBottom: 34))
                wash.opacity(look.washStrength)
            } else {
                Color.clear
            }
        }
        .background(look.fill == nil ? PanelGlass.barShade : .clear)
        .overlay(alignment: .top) {
            Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 0.5)
        }
    }
}

/// Keeps a ProMotion screen at its full rate for as long as the panel or the bar moves. Left to itself, iOS may
/// draw an app's animations at a lower one.
@MainActor
final class FullFrameRate: NSObject {
    private var link: CADisplayLink?
    private var end: CFTimeInterval = 0

    func run(for seconds: TimeInterval) {
        end = CACurrentMediaTime() + seconds
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick() {
        guard CACurrentMediaTime() >= end else { return }
        link?.invalidate()
        link = nil
    }
}
