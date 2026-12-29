import SwiftUI
import UIKit
import WebKit

/// The showing space's ordinary tabs, or an iPhone's own (`Browser.hasOwnTabs`), as a row of overlapping cards, the most recent on the right,
/// over the row of spaces (`SwitcherControls`), which slides from one space's cards to another's.
///
/// Opening, the showing page itself shrinks and slides off to the right, and the tabs button's little
/// pictures fly up out of the bar and grow into the cards. Picking a card grows it into the page, while
/// its neighbours slide off to the sides and the bar comes back over it. It opens on the tab used before the
/// showing one, so two taps go back and forth between two pages.
///
/// Swiping up, except on a card (which closes it), raises the shelf: the sidebar (`TabShelf`), whose favourites and
/// pinned tabs are never cards. A page of theirs goes down to it and comes up from it.
///
/// UIKit animations, for the same reason as `BarPanelController`'s.
struct TabSwitcherView: UIViewControllerRepresentable {
    let browser: Browser
    let statusBarHeight: CGFloat

    func makeUIViewController(context: Context) -> TabSwitcherController {
        TabSwitcherController(browser: browser)
    }

    func updateUIViewController(_ controller: TabSwitcherController, context: Context) {
        controller.statusBarHeight = statusBarHeight
    }
}

/// Tuned frame by frame; critically damped, like the panel's.
private enum SwitcherMotion {
    /// The page shrinking out of the way…
    static let shrink: TimeInterval = 0.24
    /// …and the other cards rising out of the bar, a little slower.
    static let fan: TimeInterval = 0.32
    /// A card growing into the page.
    static let grow: TimeInterval = 0.27
    /// When it has got there, to within a fraction of a point.
    static let landed: TimeInterval = 0.36
    /// The row coming to rest on a card after a swipe. Ours, not the scroll view's: that creeps onto a card
    /// for a second or two.
    static let settle: TimeInterval = 0.36
    /// The card's picture giving way to the page itself.
    static let handOver: TimeInterval = 0.12
}

final class TabSwitcherController: UIViewController {
    private let browser: Browser
    var statusBarHeight: CGFloat = 0

    /// Everything, hidden while the tab view is closed.
    private let stage = UIView()
    private let backdrop = UIView()
    /// The cards, and the bar's glass among them.
    private let deck = UIView()
    private let glass = PanelGlass()
    private let scroller = UIScrollView()
    private let closePull = UIPanGestureRecognizer()
    /// The bar as it is over a page, and what its buttons turn into here.
    private lazy var barSurface = host(BarShade())
    private lazy var barRow = host(BarRow(tabsSlot: false))
    private lazy var pictures = host(TabsButton())
    /// The blank picture behind a lone tab's in the tabs button, which stays there as that one flies out.
    private lazy var blank = host(TabPlaceholder(front: false))
    private lazy var controls = host(SwitcherControls())
    /// Under the shelf, which comes up over them as over the cards.
    private lazy var pins = host(OwnPinsRow())
    /// Said in place of the cards.
    private let emptyLabel = UILabel()

    /// Rises from the bottom, over the cards and behind the spaces and buttons.
    private let shelf = UIView()
    private let shelfShade = UIView()
    /// Its contents' frame, whose mask fades what scrolls out of it.
    private let shelfWindow = UIView()
    private let shelfFade = EdgeFade()
    /// The space's colour, over the shelf's glass.
    private let shelfTint = UIView()
    private lazy var shelfContent = host(TabShelf())
    private let shelfPull = UIPanGestureRecognizer()
    /// How far up it is, from 0 to 1, and where it was when a finger took hold of it.
    private var shelfProgress: CGFloat = 0
    private var shelfStart: CGFloat = 0
    private(set) var shelfUp = false {
        didSet { if browser.showsShelf != shelfUp { browser.showsShelf = shelfUp } }
    }
    private let shelfHandle = UIView()
    /// The page of a pinned tab or favourite, on its way down to the shelf.
    private var strayCard: TabCard?

    private(set) var cards: [TabCard] = []
    private(set) var isOpen = false
    private var pulledCard: TabCard?
    private var laidOutSize: CGSize = .zero
    /// Counts openings and closings, so what one of them left for later knows if it's out of date.
    private var turn = 0
    private let fullRate = FullFrameRate()
    private let settling = SpringRun()

    init(browser: Browser) {
        self.browser = browser
        super.init(nibName: nil, bundle: nil)
        browser.tabSwitcher = self
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: Building

    override func viewDidLoad() {
        super.viewDidLoad()
        stage.isHidden = true
        view.addSubview(stage)
        backdrop.backgroundColor = browser.backdrop
        stage.addSubview(backdrop)
        emptyLabel.font = .systemFont(ofSize: 17, weight: .medium)
        emptyLabel.textColor = .white.withAlphaComponent(0.45)
        emptyLabel.textAlignment = .center
        emptyLabel.alpha = 0
        stage.addSubview(emptyLabel)
        stage.addSubview(deck)
        deck.addSubview(glass)
        deck.addSubview(barSurface)
        glass.follow(browser) { [weak self] style in
            guard let self else { return }
            for piece in [barSurface, barRow, pictures] { piece.overrideUserInterfaceStyle = style }
        }

        scroller.delegate = self
        scroller.showsHorizontalScrollIndicator = false
        scroller.alwaysBounceHorizontal = true
        scroller.contentInsetAdjustmentBehavior = .never
        scroller.scrollsToTop = false
        for effect in [scroller.topEdgeEffect, scroller.bottomEdgeEffect] { effect.isHidden = true }
        stage.addSubview(scroller)
        scroller.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        closePull.addTarget(self, action: #selector(pulling))
        closePull.delegate = self
        scroller.addGestureRecognizer(closePull)
        scroller.panGestureRecognizer.require(toFail: closePull)
        pins.overrideUserInterfaceStyle = .dark
        pins.alpha = 0
        stage.addSubview(pins)
        buildShelf()

        barRow.isUserInteractionEnabled = false
        barRow.accessibilityElementsHidden = true
        pictures.isUserInteractionEnabled = false
        pictures.accessibilityElementsHidden = true
        blank.isUserInteractionEnabled = false
        blank.accessibilityElementsHidden = true
        blank.alpha = 0
        controls.overrideUserInterfaceStyle = .dark
        for piece in [barRow, pictures, controls] { stage.addSubview(piece) }
    }

    private func buildShelf() {
        shelfShade.backgroundColor = .black
        shelfShade.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tappedBesideShelf)))
        stage.addSubview(shelfShade)
        shelf.overrideUserInterfaceStyle = .dark
        shelf.clipsToBounds = true
        shelf.layer.cornerRadius = PanelGlass.radius
        shelf.layer.cornerCurve = .continuous
        shelf.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        shelf.layer.borderWidth = 0.5
        shelf.layer.borderColor = PanelGlass.edgeColor.cgColor
        stage.addSubview(shelf)
        let glass = PanelGlass(frame: shelf.bounds)
        glass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        shelf.addSubview(glass)
        shelfTint.frame = shelf.bounds
        shelfTint.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        shelf.addSubview(shelfTint)
        shelfWindow.mask = shelfFade
        shelf.addSubview(shelfWindow)
        shelfWindow.addSubview(shelfContent)
        shelfHandle.backgroundColor = .white.withAlphaComponent(0.35)
        shelfHandle.layer.cornerRadius = 2.5
        shelf.addSubview(shelfHandle)
        shelfPull.addTarget(self, action: #selector(pullingShelf))
        shelfPull.delegate = self
        stage.addGestureRecognizer(shelfPull)
        scroller.panGestureRecognizer.require(toFail: shelfPull)
    }

    private func host<Content: View>(_ content: Content) -> UIView {
        let controller = UIHostingController(rootView: content.environment(browser))
        controller.safeAreaRegions = []
        controller.view.backgroundColor = .clear
        addChild(controller)
        controller.didMove(toParent: self)
        return controller.view
    }

    // MARK: Placing

    private var barHeight: CGFloat { browser.barHeight ?? BarMetrics.full(safeBottom: view.window?.safeAreaInsets.bottom ?? 0) }
    private var barTop: CGFloat { view.bounds.height - barHeight }

    /// A page's own size: all of the screen under the status bar.
    private var pageSize: CGSize { CGSize(width: view.bounds.width, height: max(1, view.bounds.height - statusBarHeight)) }

    /// The top of the row of spaces.
    private var controlsTop: CGFloat { barTop - SwitcherControls.spacesHeight }
    private var showsPins: Bool { !browser.isIncognito && !browser.ownPins.isEmpty }

    /// The cards have what's between these two: under the status bar, and over the row of spaces, or a phone's own pins.
    private var cardsTop: CGFloat { statusBarHeight }
    private var cardsBottom: CGFloat { controlsTop - (showsPins ? OwnPinsRow.height : 0) }

    /// Read the view geometry, pins and scroll position once for the whole row on each frame.
    private var cardLayout: CardLayout {
        CardLayout(pageSize: pageSize, top: cardsTop, bottom: cardsBottom, count: cards.count, offset: scroller.contentOffset.x)
    }

    @MainActor
    private struct CardLayout {
        let pageSize: CGSize
        let count: Int
        let scale, width, step, progress: CGFloat
        let front, middle, rightLimit: CGFloat

        init(pageSize: CGSize, top: CGFloat, bottom: CGFloat, count: Int, offset: CGFloat) {
            self.pageSize = pageSize
            self.count = count
            let room = bottom - top - TabCard.headerHeight - 24
            scale = max(0.1, min(0.694, room / pageSize.height))
            width = pageSize.width * scale
            step = width * 0.806
            progress = step > 0 ? offset / step : 0
            front = (pageSize.width - width) * (count > 1 && pageSize.width < 600 ? 0.68 : 0.5)
            middle = (top + bottom + TabCard.headerHeight) / 2
            rightLimit = max(2.5, pageSize.width / max(1, step) + 1)
        }

        /// Hide cards past the right edge or bunched up behind three others. Returns whether to draw the card.
        @discardableResult
        func updateVisibility(of card: TabCard, at index: Int) -> Bool {
            let distance = CGFloat(index) - progress
            let isFront = abs(distance) < 0.5
            if card.isFront != isFront { card.isFront = isFront }
            let hidden = !(distance > -3.6 && distance < rightLimit)
            if card.isHidden != hidden { card.isHidden = hidden }
            return !hidden
        }

        /// The cards after the front one lie over it, each a step on. The ones before it bunch up
        /// to the left, smaller and darker.
        func resting(_ index: Int) -> TabCard.Placement {
            let distance = CGFloat(index) - progress
            let behind = max(0, -distance)
            let x = front + (distance >= 0 ? distance * step : -width * 0.366 * (1 - pow(0.3, behind)))
            let shrink = 1 - 0.022 * min(behind, 3)
            return TabCard.Placement(center: CGPoint(x: x + width * shrink / 2, y: middle), size: pageSize,
                                     scale: scale * shrink, radius: 22 / scale, dim: min(0.6, 0.22 * behind),
                                     covered: index < count - 1)
        }
    }

    /// The page, filling the screen, with the strip of its colour under the status bar.
    private var filling: TabCard.Placement {
        TabCard.Placement(center: CGPoint(x: view.bounds.midX, y: view.bounds.midY), size: view.bounds.size,
                          contentTop: statusBarHeight, header: 0)
    }

    /// Out of sight under the bottom edge, where the shelf is.
    private var shelved: TabCard.Placement {
        let scale = cardLayout.scale * 0.6
        return TabCard.Placement(center: CGPoint(x: view.bounds.midX, y: view.bounds.height + pageSize.height * scale / 2 + TabCard.headerHeight),
                                 size: pageSize, scale: scale, radius: 22 / scale, header: 0)
    }

    private var tabsButtonX: CGFloat { BarRow.tabsCentre(in: view.bounds.width, swapped: browser.settings.barSwapped) }

    /// One of the tabs button's pictures, the first or second (`TabsButton` draws them there). Those
    /// further back start from behind the second.
    private func picture(_ rank: Int) -> TabCard.Placement {
        let front = rank == 0, scale = TabsButton.picture.width / pageSize.width
        return TabCard.Placement(center: CGPoint(x: tabsButtonX + (front ? 6 : -6), y: barTop + BarMetrics.height / 2 + (front ? -1 : 2)),
                                 size: CGSize(width: pageSize.width, height: TabsButton.picture.height / scale), scale: scale,
                                 angle: (front ? 9 : -9) * .pi / 180, radius: 5 / scale, header: 0, alpha: rank < 2 ? 1 : 0)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard laidOutSize != view.bounds.size else { return }
        let front = cardLayout.progress.rounded()
        laidOutSize = view.bounds.size
        placeFixed()
        guard isOpen else { return }
        sizeScroller(front: front)
        placeCards()
    }

    private func placeFixed() {
        let size = view.bounds.size
        stage.frame = view.bounds
        for piece in [backdrop, deck, scroller] { piece.frame = stage.bounds }
        glass.frame = CGRect(x: 0, y: barTop, width: size.width, height: barHeight)
        let row = CGRect(x: 0, y: barTop, width: size.width, height: BarMetrics.height)
        barSurface.frame = glass.frame
        barRow.frame = row
        controls.frame = CGRect(x: 0, y: controlsTop, width: size.width, height: SwitcherControls.spacesHeight + BarMetrics.height)
        pins.frame = CGRect(x: 0, y: controlsTop - OwnPinsRow.height, width: size.width, height: OwnPinsRow.height)
        placeShelf()
        placeEmptyLabel()
        pictures.bounds.size = CGSize(width: 60, height: BarMetrics.height)
        pictures.center = CGPoint(x: tabsButtonX, y: row.midY)
        blank.bounds.size = pictures.bounds.size
        blank.center = pictures.center
    }

    private func placeEmptyLabel() {
        emptyLabel.frame = CGRect(x: 0, y: (cardsTop + cardsBottom) / 2 - 20, width: view.bounds.width, height: 40)
    }

    private func showPins() {
        pins.alpha = showsPins ? 1 : 0
        placeEmptyLabel()
    }

    private func sizeScroller(front: CGFloat) {
        let last = CGFloat(max(0, cards.count - 1))
        let step = cardLayout.step
        scroller.contentSize = CGSize(width: view.bounds.width + last * step, height: view.bounds.height)
        scroller.contentOffset = CGPoint(x: min(max(0, front), last) * step, y: 0)
    }

    private func placeCards() {
        let layout = cardLayout
        for (index, card) in cards.enumerated() where card !== pulledCard {
            if layout.updateVisibility(of: card, at: index) { card.place(layout.resting(index)) }
        }
        managePictures(around: layout.progress)
    }

    /// Check even distant cards on every pass: a picture may have finished loading or saving since the last one.
    private func managePictures(around progress: CGFloat) {
        for (index, card) in cards.enumerated() {
            let distance = abs(CGFloat(index) - progress)
            if distance < 5 { card.tab.loadPicture() } else if distance > 8 { card.tab.releasePicture() }
        }
    }

    // MARK: Opening and closing

    func open() {
        guard !isOpen, view.window != nil, view.bounds.height > 0 else { return }
        turn += 1
        let turn = turn, selected = browser.selectedTab
        isOpen = true
        view.window?.endEditing(true)
        fullRate.run(for: 0.8)
        // The page's own picture for its card, drawn by the render server: there at once, and sharp.
        let page = selected?.shownWebView.flatMap { $0.window == nil ? nil : $0.snapshotView(afterScreenUpdates: false) }
        let barShown = !browser.barCollapsed
        UIView.performWithoutAnimation {
            cards.forEach { $0.removeFromSuperview() }
            cards = orderedTabs.map { makeCard($0) }
            stage.isHidden = false
            stage.alpha = 1
            backdrop.alpha = 1
            colour()
            showEmptyLabel()
            placeFixed()
            // The tab used before this one is in front.
            sizeScroller(front: CGFloat(cards.last?.tab === selected ? cards.count - 2 : cards.count - 1))
            deck.transform = .identity
            shelfUp = false
            shelfProgress = 0
            placeShelf()
            // Under the glass of the bar, which the others start from on top of.
            var ranked = cards
            if let selected {
                // Not one of the cards: it goes down to the shelf.
                let isCard = cards.last?.tab === selected
                let card = isCard ? ranked.popLast() : makeCard(selected)
                if !isCard { strayCard = card }
                if let card {
                    card.show(page)
                    card.place(filling)
                    deck.addSubview(card)
                }
            }
            glass.isClear = !barShown
            deck.addSubview(glass)
            deck.addSubview(barSurface)
            deck.addSubview(blank)
            blank.alpha = barShown && ranked.count == 1 ? 1 : 0
            for (index, card) in ranked.enumerated() {
                card.place(picture(ranked.count - 1 - index))
                deck.addSubview(card)
            }
            for piece in [barSurface, barRow] { piece.alpha = barShown ? 1 : 0 }
            controls.alpha = 0
            pins.alpha = 0
            // The cards stand in for them; with no other tabs they're both blank, and only fade.
            pictures.transform = .identity
            pictures.alpha = barShown && ranked.isEmpty ? 1 : 0
            stage.layoutIfNeeded()
        }
        stage.accessibilityViewIsModal = true
        stage.isUserInteractionEnabled = true

        if UIAccessibility.isReduceMotionEnabled {
            UIView.performWithoutAnimation {
                placeCards()
                glass.isClear = true
                for piece in [barSurface, barRow] { piece.alpha = 0 }
                pictures.alpha = 0
                blank.alpha = 0
                strayCard?.alpha = 0
                controls.alpha = 1
                showPins()
                stage.alpha = 0
            }
            UIView.animate(withDuration: 0.2) { self.stage.alpha = 1 }
        } else {
            let layout = cardLayout
            let resting = cards.indices.map { layout.resting($0) }
            for (index, card) in cards.enumerated() {
                layout.updateVisibility(of: card, at: index)
                animate(card.tab === selected ? SwitcherMotion.shrink : SwitcherMotion.fan) { card.place(resting[index]) }
            }
            if let strayCard {
                let place = shelved
                animate(SwitcherMotion.fan) { strayCard.place(place) }
            }
            UIView.animate(withDuration: 0.16) {
                self.glass.isClear = true
                for piece in [self.barSurface, self.barRow] { piece.alpha = 0 }
                self.pictures.alpha = 0
                self.blank.alpha = 0
                self.controls.alpha = 1
                self.showPins()
            }
        }
        managePictures(around: cardLayout.progress)
        // With only those there, they're what it was opened for.
        if cards.isEmpty, !showsPins, !browser.pinned.isEmpty || !browser.favourites.isEmpty || !browser.openTabs(in: browser.sidebarID).isEmpty { setShelf(up: true) }
        // The page goes over the cards before it, where it belongs, once it's clear of them all.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, self.turn == turn else { return }
            self.stackCards()
        }
        // For later: the card as it grows back into the page, and the tabs button.
        selected?.takeSnapshot()
        UIAccessibility.post(notification: .screenChanged, argument: cards.last { $0.isFront })
    }

    /// By last use, the showing one at the end.
    private var orderedTabs: [WebTab] {
        let selected = browser.selectedTab
        let tabs = browser.openTabs.sorted { $0.lastActive < $1.lastActive }
        return tabs.filter { $0 !== selected } + tabs.filter { $0 === selected }
    }

    private func showEmptyLabel() {
        emptyLabel.text = browser.isIncognito ? "No private tabs" : "No open tabs"
        emptyLabel.alpha = cards.isEmpty ? 1 : 0
    }

    private func stackCards() {
        for card in cards { deck.bringSubviewToFront(card) }
    }

    /// Back to a page: `tab`, or without one the page that was showing. With the search on its way up, that
    /// draws the bar.
    func close(to tab: WebTab? = nil, searching: Bool = false) {
        guard isOpen else { return }
        turn += 1
        let turn = turn
        let target = tab ?? browser.selectedTab
        isOpen = false
        pulledCard = nil
        // Stops it where it is.
        settling.stop()
        scroller.setContentOffset(scroller.contentOffset, animated: false)
        stage.accessibilityViewIsModal = false
        stage.isUserInteractionEnabled = false
        fullRate.run(for: 0.8)
        if shelfUp || shelfProgress > 0 { setShelf(up: false) }
        // Not one of the cards: it comes up from the shelf.
        if let target, !UIAccessibility.isReduceMotionEnabled, !cards.contains(where: { $0.tab === target }) {
            strayCard?.removeFromSuperview()
            strayCard = nil
            let card = makeCard(target)
            cards.append(card)
            UIView.performWithoutAnimation {
                deck.addSubview(card)
                card.place(shelved)
            }
            target.loadPicture()
        }

        guard let chosen = cards.firstIndex(where: { $0.tab === target }), !UIAccessibility.isReduceMotionEnabled else {
            if let target { browser.select(target) }
            browser.tabsClosed()
            UIView.animate(withDuration: 0.2) { self.stage.alpha = 0 } completion: { _ in self.finish(turn) }
            return
        }
        UIView.performWithoutAnimation {
            stackCards()
            if cards[chosen].isHidden {
                cards[chosen].isHidden = false
                cards[chosen].place(cardLayout.resting(chosen))
            }
            deck.bringSubviewToFront(glass)
            deck.bringSubviewToFront(barSurface)
            pictures.transform = CGAffineTransform(translationX: 0, y: barHeight)
            pictures.alpha = searching ? 0 : 1
        }
        animate(SwitcherMotion.grow) {
            let layout = self.cardLayout
            for (index, card) in self.cards.enumerated() {
                var place = index == chosen ? self.filling : layout.resting(index)
                if index != chosen {
                    place.center.x += index < chosen ? -self.view.bounds.width : self.view.bounds.width
                    place.header = 0
                }
                card.place(place)
            }
        }
        UIView.animate(withDuration: 0.18, delay: 0.04) {
            self.controls.alpha = 0
            self.pins.alpha = 0
            if !searching {
                self.glass.isClear = false
                for piece in [self.barSurface, self.barRow] { piece.alpha = 1 }
            }
        }
        if !searching {
            animate(SwitcherMotion.fan, delay: 0.06) { self.pictures.transform = .identity }
        }
        // Handed over before the page is put in place: making a web view holds up the main thread.
        CATransaction.flush()
        if let target { browser.select(target) }
        browser.tabsClosed()

        DispatchQueue.main.asyncAfter(deadline: .now() + SwitcherMotion.landed) { [weak self] in
            guard let self, self.turn == turn else { return }
            // Now the page itself is right behind its picture. The bar's copy stands in until that's gone.
            self.backdrop.alpha = 0
            for (index, card) in self.cards.enumerated() where index != chosen { card.isHidden = true }
            if !self.browser.panelOnScreen { self.browser.bottomBar?.isCovered = true }
            UIView.animate(withDuration: SwitcherMotion.handOver) {
                self.cards[chosen].alpha = 0
            } completion: { _ in self.finish(turn) }
        }
    }

    private func finish(_ turn: Int) {
        guard self.turn == turn else { return }
        stage.isHidden = true
        cards.forEach { $0.removeFromSuperview() }
        cards = []
        strayCard?.removeFromSuperview()
        strayCard = nil
        let kept = Set(browser.tabs.sorted { $0.lastActive > $1.lastActive }.prefix(6).map(\.id))
        for tab in browser.allTabs where !kept.contains(tab.id) { tab.releasePicture() }
        if !browser.panelOnScreen { browser.bottomBar?.isCovered = false }
    }

    private func animate(_ duration: TimeInterval, delay: TimeInterval = 0, _ changes: @escaping () -> Void) {
        UIView.animate(springDuration: duration, bounce: 0, delay: delay, options: [.allowUserInteraction, .beginFromCurrentState],
                       animations: changes)
    }

    // MARK: Tabs coming and going

    private func makeCard(_ tab: WebTab) -> TabCard {
        let card = TabCard(tab: tab)
        card.onOpen = { [weak self] in self?.pick(tab) }
        card.onClose = { [weak self] in self?.closeTab(tab) }
        return card
    }

    private func pick(_ tab: WebTab) {
        Haptics.tap()
        close(to: tab)
    }

    private func closeTab(_ tab: WebTab) {
        Haptics.thud()
        browser.close(tab)
    }

    /// The browser's tabs changed: closed from here, or by a page itself.
    func tabsChanged() {
        guard isOpen else { return }
        let tabs = browser.openTabs
        settling.stop()
        var front = cardLayout.progress.rounded()
        for (index, card) in cards.enumerated().reversed() where !tabs.contains(where: { $0 === card.tab }) {
            cards.remove(at: index)
            if pulledCard === card { pulledCard = nil }
            if CGFloat(index) < front { front -= 1 }
            UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                card.center.y -= card.placement.center.y + self.view.bounds.height / 2
                card.alpha = 0
            } completion: { _ in card.removeFromSuperview() }
        }
        for tab in tabs where !cards.contains(where: { $0.tab === tab }) {
            let card = makeCard(tab)
            cards.append(card)
            deck.addSubview(card)
            UIView.performWithoutAnimation { card.place(cardLayout.resting(cards.count - 1)) }
        }
        guard !browser.hasNoTabsToShow else {
            close()
            return
        }
        fullRate.run(for: 0.8)
        animate(SwitcherMotion.fan) {
            self.sizeScroller(front: front)
            self.placeCards()
            self.showEmptyLabel()
            self.showPins()
        }
    }

    // MARK: The shelf

    /// The same whatever is in it, so it holds still while folders open and close and spaces change.
    private var shelfHeight: CGFloat { max(1, view.bounds.height - statusBarHeight - 24) }

    /// Over and under what's in it: as far as the edges' fades reach.
    private let shelfTop = TabShelf.top, shelfFoot: CGFloat = 32

    private func placeShelf() {
        let size = view.bounds.size, height = shelfHeight
        // Further down than it need be, so that nothing shows under it if it's pulled past its height.
        shelf.frame = CGRect(x: 0, y: size.height - height * shelfProgress, width: size.width, height: height + 60)
        shelfHandle.frame = CGRect(x: size.width / 2 - 19, y: 9, width: 38, height: 5)
        shelfWindow.frame = CGRect(x: 0, y: 0, width: size.width, height: max(1, height - (size.height - controlsTop)))
        shelfContent.frame = shelfWindow.bounds
        // Nothing shows behind the handle.
        // On its way up, nor behind the row of spaces and the buttons, which stay where they are.
        let showing = CGRect(x: 0, y: 0, width: size.width, height: max(0, controlsTop - shelf.frame.minY))
        shelfFade.place(in: showing, clearTop: 20, top: shelfTop, bottom: shelfFoot)
        shelfShade.frame = stage.bounds
        shelfShade.alpha = 0.45 * min(1, shelfProgress)
        let scale = 1 - 0.05 * min(1, shelfProgress)
        deck.transform = CGAffineTransform(scaleX: scale, y: scale)
        shelf.accessibilityElementsHidden = !shelfUp
        deck.accessibilityElementsHidden = shelfUp
    }

    func setShelf(up: Bool) {
        guard isOpen && !browser.isIncognito || !up else { return }
        shelfUp = up
        shelfProgress = up ? 1 : 0
        fullRate.run(for: 0.8)
        animate(SwitcherMotion.fan) { self.placeShelf() }
        if isOpen { UIAccessibility.post(notification: .layoutChanged, argument: nil) }
    }

    func toggleShelf() { setShelf(up: !shelfUp) }

    @objc private func tappedBesideShelf() {
        Haptics.select()
        setShelf(up: false)
    }

    @objc private func pullingShelf() {
        let distance = -shelfPull.translation(in: stage).y / max(1, shelfHeight)
        switch shelfPull.state {
        case .began:
            shelfStart = shelfProgress
            fullRate.run(for: 0.3)
        case .changed:
            fullRate.run(for: 0.3)
            let progress = shelfStart + distance
            // Past its height it gives a little.
            shelfProgress = max(0, progress > 1 ? 1 + (progress - 1) * 0.1 : progress)
            placeShelf()
        case .ended, .cancelled, .failed:
            guard isOpen else { return }
            let speed = -shelfPull.velocity(in: stage).y / max(1, shelfHeight)
            let up = shelfPull.state == .ended ? shelfProgress + speed * 0.2 > (shelfUp ? 0.7 : 0.3) : shelfUp
            if up != shelfUp { Haptics.select() }
            setShelf(up: up)
        default: break
        }
    }

    // MARK: Spaces

    /// The cards of the space that was showing slide off to one side, and the new one's come in from the other,
    /// its latest tab in front.
    func spaceChanged(forward: Bool) {
        guard isOpen else { return }
        settling.stop()
        fullRate.run(for: 0.8)
        // Private tabs have none.
        if browser.isIncognito, shelfUp { setShelf(up: false) }
        let width = view.bounds.width * (forward ? 1 : -1)
        pulledCard = nil
        let leaving = cards
        UIView.performWithoutAnimation {
            cards = orderedTabs.map { makeCard($0) }
            sizeScroller(front: CGFloat(cards.count - 1))
            let layout = cardLayout
            for (index, card) in cards.enumerated() {
                var place = layout.resting(index)
                place.center.x += width
                card.place(place)
                deck.addSubview(card)
            }
        }
        let still = UIAccessibility.isReduceMotionEnabled
        UIView.animate(springDuration: SwitcherMotion.fan, bounce: 0, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            for card in leaving {
                if still { card.alpha = 0; continue }
                var place = card.placement
                place.center.x -= width
                card.place(place)
            }
            self.placeCards()
            self.colour()
            self.showEmptyLabel()
            self.showPins()
            self.placeShelf()
        } completion: { _ in
            leaving.forEach { $0.removeFromSuperview() }
        }
    }

    /// The showing space's tint, maybe, was changed.
    func spaceEdited() {
        UIView.animate(withDuration: 0.25) { self.colour() }
    }

    private func colour() {
        backdrop.backgroundColor = browser.backdrop
        shelfTint.backgroundColor = browser.space.backdrop.withAlphaComponent(0.7)
    }

    // MARK: Touches

    private func card(at point: CGPoint) -> TabCard? {
        cards.last { !$0.isHidden && $0.contains(point) }
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        let point = tap.location(in: stage)
        guard let card = card(at: point) else {
            Haptics.select()
            close()
            return
        }
        if card.closeButtonContains(point) { closeTab(card.tab) } else { pick(card.tab) }
    }

    /// A card flicked up is closed, as in the iPhone's app switcher.
    @objc private func pulling() {
        switch closePull.state {
        case .began:
            let now = closePull.location(in: stage), moved = closePull.translation(in: stage)
            pulledCard = card(at: CGPoint(x: now.x - moved.x, y: now.y - moved.y))
        case .changed:
            guard let card = pulledCard, let index = cards.firstIndex(where: { $0 === card }) else { return }
            let distance = closePull.translation(in: stage).y
            var place = cardLayout.resting(index)
            place.center.y += distance < 0 ? distance : distance * 0.15
            place.alpha = 1 - 0.5 * min(1, max(0, -distance) / 400)
            card.place(place)
        case .ended, .cancelled, .failed:
            guard let card = pulledCard else { return }
            pulledCard = nil
            let distance = closePull.translation(in: stage).y, speed = closePull.velocity(in: stage).y
            if closePull.state == .ended, distance < 0, distance + speed * 0.2 < -180 {
                closeTab(card.tab)
            } else {
                animate(SwitcherMotion.fan) { self.placeCards() }
            }
        default: break
        }
    }

    override func accessibilityPerformEscape() -> Bool {
        guard isOpen else { return false }
        if shelfUp { setShelf(up: false) } else { close() }
        return true
    }
}

extension TabSwitcherController: UIScrollViewDelegate, UIGestureRecognizerDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard isOpen, scrollView.isTracking || scrollView.isDecelerating || scrollView.isDragging || settling.isRunning
        else { return }
        fullRate.run(for: 0.3)
        placeCards()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        settling.stop()
    }

    /// Always comes to rest with a card in front: as far as the swipe would have carried it, and with any
    /// flick at least the next one.
    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset target: UnsafeMutablePointer<CGPoint>) {
        let layout = cardLayout, step = layout.step
        guard step > 0 else { return }
        let last = CGFloat(max(0, cards.count - 1))
        let from = layout.progress
        var card = (target.pointee.x / step).rounded()
        if velocity.x > 0.2 { card = max(card, from.rounded(.up)) }
        if velocity.x < -0.2 { card = min(card, from.rounded(.down)) }
        // The scroll view stays put, and the spring takes over at the finger's speed.
        target.pointee = scrollView.contentOffset
        settling.run(from: scrollView.contentOffset.x, to: min(max(0, card), last) * step, speed: velocity.x * 1000,
                     duration: SwitcherMotion.settle) { [weak scrollView] x in
            scrollView?.contentOffset = CGPoint(x: x, y: 0)
        }
    }

    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard let pan = gesture as? UIPanGestureRecognizer, pan === closePull || pan === shelfPull else { return true }
        let speed = pan.velocity(in: view), now = pan.location(in: stage), moved = pan.translation(in: stage)
        let start = CGPoint(x: now.x - moved.x, y: now.y - moved.y)
        guard isOpen, abs(speed.y) > abs(speed.x) else { return false }
        if shelfUp {
            // Down, from anywhere but the middle of a list that can scroll that way.
            return pan === shelfPull && speed.y > 0 && !isScrolledDown(at: start)
        }
        // Up: a card goes away, and anywhere else the shelf comes.
        let onCard = start.y < cardsBottom && card(at: start) != nil
        return speed.y < 0 && onCard == (pan === closePull) && (onCard || !browser.isIncognito)
    }

    /// SwiftUI makes the shelf's scroll views as they're needed: each waits to see whether the shelf is being pulled down.
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        gesture === shelfPull && other is UIPanGestureRecognizer && other.view is UIScrollView && other.view?.isDescendant(of: shelf) == true
    }

    /// Whether the list under a finger on the shelf has further up to go.
    private func isScrolledDown(at point: CGPoint) -> Bool {
        var view = shelf.hitTest(stage.convert(point, to: shelf), with: nil)
        while let current = view, current !== shelf {
            if let list = current as? UIScrollView, list.contentOffset.y > 0.5 - list.adjustedContentInset.top { return true }
            view = current.superview
        }
        return false
    }
}

/// Moves a number along a critically damped spring, frame by frame, until it's there or stopped.
@MainActor
final class SpringRun: NSObject {
    private var link: CADisplayLink?
    private var update: (CGFloat) -> Void = { _ in }
    private var target: CGFloat = 0, distance: CGFloat = 0, speed: CGFloat = 0, rate: CGFloat = 0
    private var start: CFTimeInterval = 0

    var isRunning: Bool { link != nil }

    /// `speed` is in points a second; `duration` as in `UIView.animate(springDuration:)`.
    func run(from: CGFloat, to: CGFloat, speed: CGFloat, duration: TimeInterval, update: @escaping (CGFloat) -> Void) {
        stop()
        target = to
        distance = from - to
        self.speed = speed
        rate = 2 * .pi / duration
        self.update = update
        start = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        let time = max(0, link.targetTimestamp - start)
        let left = (distance + (speed + rate * distance) * time) * exp(-rate * time)
        if time * rate > 4, abs(left) < 0.3 {
            // Still running for the last step, so that it's followed.
            update(target)
            stop()
        } else {
            update(target + left)
        }
    }
}

/// A mask that lets less and less through towards the top and bottom.
///
/// Of three pieces, whose frames can be animated: the stops of one gradient would jump while its size moved.
private final class EdgeFade: UIView {
    private let top = Gradient(), middle = UIView(), bottom = Gradient()

    private final class Gradient: UIView {
        override class var layerClass: AnyClass { CAGradientLayer.self }

        func set(_ colors: [UIColor], _ locations: [CGFloat]) {
            guard let gradient = layer as? CAGradientLayer else { return }
            gradient.colors = colors.map(\.cgColor)
            gradient.locations = locations.map { NSNumber(value: $0) }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        middle.backgroundColor = .black
        [top, middle, bottom].forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Nothing for `clearTop`, all of it from `topEnd` on, and nothing again at the end of the last `foot` points.
    func place(in bounds: CGRect, clearTop: CGFloat, top topEnd: CGFloat, bottom foot: CGFloat) {
        frame = bounds
        top.set([.clear, .clear, .black], [0, clearTop / topEnd, 1])
        bottom.set([.black, .clear], [0, 1])
        let end = max(topEnd, bounds.height - foot)
        top.frame = CGRect(x: 0, y: 0, width: bounds.width, height: topEnd)
        middle.frame = CGRect(x: 0, y: topEnd, width: bounds.width, height: end - topEnd)
        bottom.frame = CGRect(x: 0, y: end, width: bounds.width, height: foot)
    }
}

/// One tab: its page's picture, and above that its icon and title. It covers the whole screen, so that its two
/// parts go under and over other cards together.
final class TabCard: UIView {
    static let headerHeight: CGFloat = 30

    /// Where a card is, by its page. The page is always laid out at its full size and scaled down.
    struct Placement {
        var center: CGPoint
        /// How much of the page shows, before scaling.
        var size: CGSize
        var scale: CGFloat = 1
        var angle: CGFloat = 0
        var radius: CGFloat = 0
        /// Room above the page for the strip under the status bar.
        var contentTop: CGFloat = 0
        var dim: CGFloat = 0
        var header: CGFloat = 1
        var alpha: CGFloat = 1
        /// The next card lies over its right side.
        var covered = true
    }

    let tab: WebTab
    var onOpen: () -> Void = {}
    var onClose: () -> Void = {}
    private(set) var placement = Placement(center: .zero, size: .zero)
    /// Only the card in front has a close button: the others' are covered.
    var isFront = false {
        didSet { if isFront != oldValue { closeButton.alpha = isFront ? 1 : 0 } }
    }

    private let body = ActivatedView()
    private let picture = UIImageView()
    /// Stands in for the picture while there's only this one of the page.
    private var livePicture: UIView?
    private let shade = UIView()
    private let emptyIcon = UIImageView()
    private let header = UIView()
    private let icon = UIImageView()
    private let title = UILabel()
    private let closeButton = UIImageView(image: UIImage(systemName: "xmark", withConfiguration:
        UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)))

    init(tab: WebTab) {
        self.tab = tab
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        body.clipsToBounds = true
        body.layer.cornerCurve = .continuous
        body.backgroundColor = tab.topColor ?? .systemBackground
        addSubview(body)
        for piece in [emptyIcon, picture, shade] { body.addSubview(piece) }
        shade.backgroundColor = .black
        emptyIcon.contentMode = .scaleAspectFit
        emptyIcon.tintColor = .tertiaryLabel

        addSubview(header)
        for piece in [icon, title, closeButton] { header.addSubview(piece) }
        icon.contentMode = .scaleAspectFit
        icon.tintColor = .white.withAlphaComponent(0.7)
        icon.clipsToBounds = true
        icon.layer.cornerRadius = 5
        icon.layer.cornerCurve = .continuous
        title.font = .systemFont(ofSize: 14, weight: .medium)
        title.textColor = .white
        title.text = tab.displayTitle
        closeButton.contentMode = .center
        closeButton.tintColor = .white.withAlphaComponent(0.6)
        closeButton.alpha = 0
        showIcon()
        showPicture()

        body.isAccessibilityElement = true
        body.accessibilityLabel = tab.displayTitle
        body.accessibilityTraits = .button
        body.onActivate = { [weak self] in self?.onOpen() }
        body.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Close Tab") { [weak self] _ in
            self?.onClose()
            return true
        }]
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func showIcon() {
        // Icons come from disk or the site a moment after they're first asked for.
        let image = withObservationTracking { tab.favicons.icon(for: tab.url) } onChange: { [weak self] in
            DispatchQueue.main.async { self?.showIcon() }
        }
        for view in [icon, emptyIcon] { view.image = image ?? UIImage(systemName: "globe") }
    }

    private func showPicture() {
        let image = withObservationTracking { tab.snapshot } onChange: { [weak self] in
            DispatchQueue.main.async { self?.showPicture() }
        }
        picture.image = image
        if image != nil {
            livePicture?.removeFromSuperview()
            livePicture = nil
        }
        emptyIcon.isHidden = image != nil || livePicture != nil
        layoutPicture()
    }

    /// Shows `view`, of the page as it is right now, over the picture taken some time ago.
    func show(_ view: UIView?) {
        guard let view else { return }
        livePicture = view
        body.insertSubview(view, belowSubview: shade)
        emptyIcon.isHidden = true
    }

    private func layoutPicture() {
        guard let size = picture.image?.size, size.width > 0 else { return }
        let width = placement.size.width
        picture.frame = CGRect(x: 0, y: placement.contentTop, width: width, height: width * size.height / size.width)
    }

    func place(_ new: Placement) {
        placement = new
        alpha = new.alpha
        body.transform = .identity
        body.bounds = CGRect(origin: .zero, size: new.size)
        body.center = new.center
        body.transform = CGAffineTransform(rotationAngle: new.angle).scaledBy(x: new.scale, y: new.scale)
        body.layer.cornerRadius = new.radius
        shade.frame = body.bounds
        shade.alpha = new.dim
        layoutPicture()
        livePicture?.frame.origin = CGPoint(x: 0, y: new.contentTop)
        emptyIcon.bounds.size = CGSize(width: 72, height: 72)
        emptyIcon.center = CGPoint(x: new.size.width / 2, y: new.size.height * 0.42)

        // As wide as shows of the card in front, beside the next one. The last card's all shows: its × (6 pt inside its
        // frame) ends as far from the right edge as the icon starts from the left.
        let width = new.size.width * new.scale, height = new.size.height * new.scale
        let room = max(60, new.covered ? width * 0.806 - 24 : width - 2 * 17 + 6)
        header.bounds = CGRect(x: 0, y: 0, width: room, height: Self.headerHeight)
        header.center = CGPoint(x: new.center.x - width / 2 + 17 + room / 2, y: new.center.y - height / 2 - Self.headerHeight / 2 - 2)
        header.alpha = new.header
        icon.frame = CGRect(x: 0, y: 5, width: 20, height: 20)
        closeButton.frame = CGRect(x: room - 24, y: 0, width: 24, height: Self.headerHeight)
        title.frame = CGRect(x: 27, y: 0, width: max(0, room - 27 - 28), height: Self.headerHeight)
        // The cards bunched up behind the front one show only their icons.
        title.alpha = 1 - min(1, new.dim / 0.15)
    }

    func contains(_ point: CGPoint) -> Bool {
        body.frame.contains(point) || (isFront && header.frame.insetBy(dx: -8, dy: -8).contains(point))
    }

    func closeButtonContains(_ point: CGPoint) -> Bool {
        isFront && closeButton.convert(closeButton.bounds, to: self).insetBy(dx: -10, dy: -10).contains(point)
    }
}

/// Does its work itself on VoiceOver's double tap, which would otherwise be a tap wherever its middle is,
/// maybe under another card.
private final class ActivatedView: UIView {
    var onActivate: () -> Void = {}

    override func accessibilityActivate() -> Bool {
        onActivate()
        return true
    }
}
