import SwiftUI

/// The first launch: how Tuff looks, what it searches with, what it blocks and whether it syncs, a page each.
/// Everything here is in Settings too.
struct WelcomeView: View {
    @Environment(Browser.self) private var browser
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var step = Step.hello
    @State private var drawn = false

    private enum Step: Int, CaseIterable { case hello, look, search, blocking, sync }

    var body: some View {
        ZStack {
            background
            VStack(spacing: 0) {
                // A phone on its side hasn't the height for all of it.
                ViewThatFits(in: .vertical) {
                    page
                    ScrollView { page.padding(.vertical, 20) }.scrollIndicators(.hidden)
                }
                    .id(step)
                    .transition(reduceMotion ? .opacity : .asymmetric(
                        insertion: .offset(x: 60).combined(with: .opacity), removal: .offset(x: -60).combined(with: .opacity)))
                    .frame(maxWidth: 460, maxHeight: .infinity)
                footer
            }
            .padding(.horizontal, 26)
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .onAppear { withAnimation(.easeOut(duration: 0.9)) { drawn = true } }
    }

    private var background: some View {
        ZStack {
            Color(PanelGlass.surround)
            LinearGradient(colors: [.clear, Color(browser.space.shade(saturation: 0.75, brightness: 0.5) ?? .clear)],
                           startPoint: .init(x: 0.5, y: 0.35), endPoint: .bottom)
                .opacity(drawn ? 1 : 0)
        }
        .ignoresSafeArea()
        .animation(.easeOut(duration: 0.35), value: browser.space.colorHex)
    }

    @ViewBuilder
    private var page: some View {
        switch step {
        case .hello: hello
        case .look: look
        case .search: search
        case .blocking: blocking
        case .sync: sync
        }
    }

    // MARK: Pages

    private var hello: some View {
        VStack(spacing: 26) {
            LogoMark()
                .fill(.white)
                .frame(width: 112, height: 112 * LogoMark.size.height / LogoMark.size.width)
                .scaleEffect(drawn || reduceMotion ? 1 : 0.8)
                .opacity(drawn ? 1 : 0)
            VStack(spacing: 10) {
                Text("Welcome to Tuff").font(.system(size: 34, weight: .bold))
                Text("A few choices and you’re browsing.").font(.system(size: 18)).opacity(0.7)
            }
            .multilineTextAlignment(.center)
        }
    }

    private var look: some View {
        ask("Make it yours", "The colour is your first space’s. You can have a space for each part of your life.") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 6), spacing: 14) {
                ForEach(Array(SpaceLook.palette.prefix(18).enumerated()), id: \.element) { index, hex in
                    let selected = hex == browser.space.colorHex
                    Button {
                        Haptics.select()
                        var space = browser.space
                        space.colorHex = hex
                        browser.save(SpaceDraft(space: space, isNew: false))
                    } label: {
                        Circle()
                            .fill(Color(PageColor.color(hex: hex) ?? .gray))
                            .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1))
                            .padding(4)
                            .overlay(Circle().strokeBorder(.white, lineWidth: selected ? 2.5 : 0))
                            .frame(maxWidth: 48)
                    }
                    .buttonStyle(PressScale())
                    .accessibilityLabel("Colour \(index + 1)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            choices(Appearance.allCases, selected: browser.settings.appearance, title: \.title) { browser.settings.appearance = $0 }
        }
    }

    private var search: some View {
        ask("Search with", "The + at the bottom searches and opens addresses.") {
            choices(SearchEngine.allCases.filter { $0 != .custom }, selected: browser.settings.searchEngine, title: \.label) {
                browser.settings.searchEngine = $0
            }
        }
    }

    private var blocking: some View {
        let settings = Bindable(browser.settings)
        return ask("Fewer ads, less tracking", "Pages load faster without them. Turn blocking off for any site in its page menu.") {
            VStack(spacing: 0) {
                Toggle("Block Ads", isOn: settings.blockAds).padding(.vertical, 13)
                Divider()
                Toggle("Block Trackers", isOn: settings.blockTrackers).padding(.vertical, 13)
                Divider()
                Toggle("Hide Cookie Notices", isOn: settings.hideCookieBanners).padding(.vertical, 13)
            }
            .font(.system(size: 17, weight: .medium))
            .padding(.horizontal, 18)
            .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
    }

    private var sync: some View {
        let cloud = SyncManager.icloud
        return ask("On all your devices", "Your spaces, bookmarks, history and passwords, the same in Tuff on your Mac. They’re encrypted.") {
            VStack(spacing: 10) {
                if TuffCloud.isAvailable {
                    choice("Sync with iCloud", symbol: "icloud.fill", selected: cloud.isSignedIn || cloud.finishingSignIn) {
                        if !cloud.isSignedIn { cloud.turnOnCloud() }
                    }
                    if case .failed(let message) = cloud.status { Text(message).font(.footnote).opacity(0.8) }
                }
                choice("Sign In to a Mozilla Account", symbol: "person.crop.circle", selected: SyncManager.shared.isSignedIn) {
                    finish(searching: false)
                    SyncManager.shared.beginSignIn()
                }
                Text("A Mozilla account syncs with Firefox and Zen too.").font(.system(size: 14)).opacity(0.6)
            }
        }
    }

    // MARK: Pieces

    private func ask(_ title: String, _ detail: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 26) {
            VStack(alignment: .leading, spacing: 9) {
                Text(title).font(.system(size: 31, weight: .bold)).accessibilityAddTraits(.isHeader)
                Text(detail).font(.system(size: 17)).opacity(0.7).fixedSize(horizontal: false, vertical: true)
            }
            content()
        }
    }

    private func choices<T: Hashable>(_ all: [T], selected: T, title: KeyPath<T, String>, pick: @escaping (T) -> Void) -> some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
            ForEach(all, id: \.self) { item in choice(item[keyPath: title], selected: item == selected) { pick(item) } }
        }
    }

    private func choice(_ title: String, symbol: String? = nil, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.select()
            action()
        } label: {
            HStack(spacing: 10) {
                if let symbol { Image(systemName: symbol) }
                Text(title).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                if selected { Image(systemName: "checkmark").font(.system(size: 15, weight: .bold)) }
            }
            .font(.system(size: 17, weight: .medium))
            .padding(.horizontal, 17)
            .frame(height: 54)
            .background(.white.opacity(selected ? 0.24 : 0.1), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScale(scale: 0.97))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var footer: some View {
        VStack(spacing: 18) {
            if step != .hello {
                HStack(spacing: 7) {
                    ForEach(Step.allCases.dropFirst(), id: \.self) { other in
                        Capsule().fill(.white.opacity(other == step ? 0.9 : 0.25)).frame(width: other == step ? 20 : 7, height: 7)
                    }
                }
                .accessibilityHidden(true)
            }
            Button {
                Haptics.tap()
                next()
            } label: {
                Text(step == .hello ? "Get Started" : step == .sync ? "Start Browsing" : "Continue")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.black)
                    .frame(maxWidth: 460)
                    .frame(height: 56)
                    .background(.white, in: Capsule())
            }
            .buttonStyle(PressScale(scale: 0.97))
        }
        .padding(.bottom, 14)
        .overlay(alignment: .topLeading) {
            if step != .hello {
                Button("Back", systemImage: "chevron.left") {
                    Haptics.tap()
                    go(-1)
                }
                .labelStyle(.iconOnly)
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .offset(y: -19)
            }
        }
    }

    private func next() {
        if step == .sync { finish(searching: true) } else { go(1) }
    }

    private func go(_ by: Int) {
        guard let to = Step(rawValue: step.rawValue + by) else { return }
        withAnimation(.snappy(duration: 0.35)) { step = to }
    }

    private func finish(searching: Bool) {
        withAnimation(.easeOut(duration: 0.3)) { browser.finishWelcome(searching: searching) }
    }
}
