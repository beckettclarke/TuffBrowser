import SwiftUI
import UIKit

/// The extensions' buttons in the page menu, in a row that scrolls once there are more than fit. Touching and holding one
/// opens its menu.
struct ExtensionRow: View {
    @Environment(Browser.self) private var browser
    let tab: WebTab

    var body: some View {
        let buttons = ExtensionManager.shared.buttons(for: tab)
        if !buttons.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(buttons) { button in
                        ExtensionButtonView(button: button, iconSize: 24)
                            .frame(width: 54, height: 46)
                            .menuControl(in: controlShape)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .clipShape(controlShape)
            .frame(height: 46)
        }
    }
}

/// The extensions' buttons beside the address in a wide window: the first few, and the rest in a menu.
struct ExtensionStrip: View {
    @Environment(Browser.self) private var browser
    var limit = 4

    var body: some View {
        let buttons = ExtensionManager.shared.buttons(for: browser.selectedTab)
        if !buttons.isEmpty {
            HStack(spacing: 0) {
                ForEach(buttons.prefix(limit)) { button in
                    ExtensionButtonView(button: button, iconSize: 20)
                        .frame(width: ChromeButton.size, height: ChromeButton.size)
                        .hoverEffect(.highlight)
                }
                if buttons.count > limit {
                    Menu {
                        ForEach(buttons.dropFirst(limit)) { button in
                            Button { ExtensionManager.shared.performAction(id: button.id) } label: {
                                Label { Text(button.name) } icon: { button.icon.map { Image(uiImage: $0) } }
                            }
                            .disabled(!button.isEnabled)
                        }
                    } label: { ChromeIcon(symbol: "puzzlepiece.extension") }
                        .accessibilityLabel("More Extensions")
                }
            }
        }
    }
}

/// One extension's button, with its badge. UIKit's, as the menu of it is made of what WebKit gives, which is UIKit's too.
struct ExtensionButtonView: View {
    let button: ExtensionButton
    let iconSize: CGFloat

    var body: some View {
        Tappable(button: button, iconSize: iconSize)
            .overlay {
                if !button.badge.isEmpty {
                    Text(button.badge)
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 16, minHeight: 15)
                        .foregroundStyle(Color(button.badgeTextColor ?? .white))
                        .background(Color(button.badgeColor ?? .systemBlue), in: .capsule)
                        .fixedSize()
                        .offset(x: iconSize * 0.45, y: iconSize * 0.4)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .opacity(button.isEnabled ? 1 : 0.35)
    }

    private struct Tappable: UIViewRepresentable {
        let button: ExtensionButton
        let iconSize: CGFloat

        func makeUIView(context: Context) -> UIButton {
            let view = UIButton(type: .custom)
            let id = button.id
            view.addAction(UIAction { _ in
                Haptics.tap()
                ExtensionManager.shared.browser?.closePanel()
                ExtensionManager.shared.performAction(id: id)
            }, for: .primaryActionTriggered)
            view.menu = UIMenu(children: [UIDeferredMenuElement.uncached { done in done(ExtensionManager.shared.menu(id: id)) }])
            view.setContentHuggingPriority(.defaultLow, for: .horizontal)
            view.setContentHuggingPriority(.defaultLow, for: .vertical)
            return view
        }

        func updateUIView(_ view: UIButton, context: Context) {
            let image = button.icon ?? UIImage(systemName: "puzzlepiece.extension.fill")
            view.setImage(image.map(fitted), for: .normal)
            view.isEnabled = button.isEnabled
            view.accessibilityLabel = button.name
            view.accessibilityValue = button.badge.isEmpty ? nil : button.badge
        }

        /// Extensions' icons come in whatever size they like.
        private func fitted(_ image: UIImage) -> UIImage {
            guard image.size.width > 0, image.size.height > 0 else { return image }
            let scale = min(iconSize / image.size.width, iconSize / image.size.height)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            return UIGraphicsImageRenderer(size: size).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
                .withRenderingMode(image.isSymbolImage ? .alwaysTemplate : .alwaysOriginal)
        }
    }
}

/// On an extension's page in a store: the way to add it to Tuff, as the store's own button only knows its own browser.
struct StoreBar: View {
    let tab: WebTab

    var body: some View {
        let listing = tab.failure == nil && tab.reader == nil ? tab.url.flatMap(StoreListing.init) : nil
        ZStack {
            if let listing { StoreButton(listing: listing).transition(.opacity.combined(with: .move(edge: .bottom))) }
        }
        .animation(.spring(duration: 0.3), value: listing)
    }
}

/// Says that an extension has hold of the page, for as long as it does, with a way to stop it. Tapping the rest opens the
/// extension's side panel. While it's at work in another tab, it says so and leads there.
struct DebuggerBar: View {
    @Environment(Browser.self) private var browser
    let tab: WebTab

    /// The tab an extension is at work in: this one before any other.
    private var used: WebTab? { tab.debugger != nil ? tab : tab.isPrivate ? nil : browser.allTabs.first { $0.debugger != nil } }

    var body: some View {
        ZStack {
            if let used, let name = used.debugger {
                let isHere = used === tab
                HStack(spacing: 8) {
                    Button {
                        Haptics.tap()
                        if isHere { ExtensionDebugger.shared.openPanel(for: used) } else { browser.showPage(used) }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "cursorarrow.rays").foregroundStyle(.tint)
                            Text(isHere ? "\(name) is using this page" : "\(name) is using another tab").lineLimit(1)
                        }
                        .frame(minHeight: 40)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(isHere ? "Opens the extension’s side panel" : "Shows that tab")
                    Button(isHere ? "Stop" : "Show") {
                        Haptics.tap()
                        if isHere { ExtensionDebugger.shared.cancel(used) } else { browser.showPage(used) }
                    }
                    .buttonStyle(.plain)
                    .fontWeight(.semibold)
                    .foregroundStyle(.tint)
                    .frame(minWidth: 44, minHeight: 40)
                    .contentShape(.rect)
                    .accessibilityHint(isHere ? "The extension can no longer see or control the page" : "")
                }
                .font(.system(size: 14, weight: .medium))
                .padding(.leading, 14)
                .padding(.trailing, 6)
                .frame(height: 40)
                .glassEffect(.regular, in: .capsule)
                .padding(.horizontal, 24)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.spring(duration: 0.3), value: used?.id)
    }
}

/// The extension a store's page is about.
struct StoreListing: Equatable {
    let store: String
    let id: String

    init?(_ url: URL) {
        guard url.scheme == "https" else { return nil }
        switch ExtensionManager.source(from: url.absoluteString) {
        case .chrome(let id): (store, self.id) = ("chrome", id)
        case .edge(let id): (store, self.id) = ("edge", id)
        case .firefox(let slug): (store, id) = ("firefox", slug)
        default: return nil
        }
    }

    var source: ExtensionManager.InstallSource {
        switch store {
        case "chrome": .chrome(id: id)
        case "edge": .edge(id: id)
        default: .firefox(slug: id)
        }
    }
}

private struct StoreButton: View {
    @Environment(Browser.self) private var browser
    let listing: StoreListing
    @State private var adding = false

    var body: some View {
        let extensions = ExtensionManager.shared, record = extensions.record(store: listing.store, id: listing.id)
        Button {
            Haptics.tap()
            if let record {
                browser.openSettings(to: .extensions, .extensionDetail(record.id))
            } else {
                adding = true
                Task {
                    if await extensions.installNow(listing.source) { Haptics.success() }
                    adding = false
                }
            }
        } label: {
            HStack(spacing: 8) {
                if adding { ProgressView().controlSize(.small) } else { Image(systemName: record == nil ? "puzzlepiece.extension.fill" : "checkmark") }
                Text(adding ? extensions.status ?? "Adding…" : record == nil ? "Add to Tuff" : "In Tuff · Manage")
            }
            .font(.system(size: 16, weight: .semibold))
            .padding(.horizontal, 20)
            .frame(height: 48)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .foregroundStyle(record == nil && !adding ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .glassEffect(record == nil && !adding ? .regular.tint(.accentColor).interactive() : .regular.interactive(), in: .capsule)
        .disabled(adding)
    }
}
