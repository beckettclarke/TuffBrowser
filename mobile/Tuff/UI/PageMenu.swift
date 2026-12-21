import SwiftUI

/// The page menu (^), from the left sketch in mobile/PLAN.md: getting around, what to do with the
/// page, and how this site is shown. Reader, Translate, Pin, Bookmark and the blocking switches
/// join it in later steps.
struct PageMenu: View {
    @Environment(Browser.self) private var browser
    let onFind: () -> Void

    var body: some View {
        if let tab = browser.selectedTab {
            VStack(spacing: 18) {
                NavigationRow(tab: tab)
                HStack(alignment: .top, spacing: 0) {
                    ActionTile(title: "Find", symbol: "doc.text.magnifyingglass") {
                        Haptics.tap()
                        onFind()
                    }
                    ActionTile(title: "Copy Link", symbol: "link") {
                        Haptics.success()
                        UIPasteboard.general.url = tab.url
                        browser.showsPageMenu = false
                    }
                    if let url = tab.url {
                        ShareLink(item: url) { TileLabel(title: "Share", symbol: "square.and.arrow.up") }
                            .buttonStyle(.plain)
                            .frame(maxWidth: .infinity)
                    }
                }
                HStack(spacing: 10) {
                    DesktopSwitch(tab: tab)
                    ZoomControl(tab: tab)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 22)
            .presentationDetents([.height(330)])
            .presentationDragIndicator(.visible)
        }
    }
}

/// Back, forward, the page and its site, reload. Tapping the page makes the row its address, all
/// of it selected, to edit or replace (the search panel always starts empty, for a new tab).
private struct NavigationRow: View {
    @Environment(Browser.self) private var browser
    let tab: WebTab
    @State private var editing = false
    @State private var address = ""
    @State private var selection: TextSelection?
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 4) {
            if editing {
                addressField
            } else {
                roundButton("chevron.left", label: "Back", enabled: tab.canGoBack) { tab.loadedWebView?.goBack() }
                roundButton("chevron.right", label: "Forward", enabled: tab.canGoForward) { tab.loadedWebView?.goForward() }
                Button(action: startEditing) { pageLabel }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Address, \(tab.url?.absoluteString ?? "")")
                    .accessibilityHint("Edit")
                roundButton(tab.isLoading ? "xmark" : "arrow.clockwise", label: tab.isLoading ? "Stop" : "Reload", enabled: true) {
                    tab.reloadOrStop()
                }
            }
        }
        .padding(6)
        .glassEffect(.regular, in: .capsule)
        .animation(.snappy(duration: 0.2), value: editing)
    }

    private var pageLabel: some View {
        VStack(spacing: 1) {
            Text(tab.displayTitle)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(1)
            HStack(spacing: 4) {
                if tab.isSecure {
                    Image(systemName: "lock.fill").font(.system(size: 9, weight: .semibold))
                }
                Text(tab.url?.displayHost ?? "")
                    .lineLimit(1)
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(Rectangle())
    }

    private var addressField: some View {
        HStack(spacing: 8) {
            TextField("Search or enter address", text: $address, selection: $selection)
                .focused($focused)
                .keyboardType(.webSearch)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .onSubmit {
                    if !browser.go(to: address, in: tab) { stopEditing() }
                }
                .font(.system(size: 16))
                .padding(.leading, 14)
            roundButton("xmark", label: "Cancel", enabled: true, action: stopEditing)
        }
        // Focused once it's on screen; losing focus (the keyboard dismissed) ends the edit.
        .onAppear { focused = true }
        .onChange(of: focused) { _, now in
            if !now { stopEditing() }
        }
    }

    private func startEditing() {
        Haptics.tap()
        address = tab.url?.absoluteString ?? ""
        selection = TextSelection(range: address.startIndex..<address.endIndex)
        editing = true
    }

    private func stopEditing() {
        focused = false
        editing = false
    }

    private func roundButton(_ symbol: String, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.3)
        .accessibilityLabel(label)
    }
}

private struct ActionTile: View {
    let title: String
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { TileLabel(title: title, symbol: symbol) }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
    }
}

private struct TileLabel: View {
    let title: String
    let symbol: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 21, weight: .medium))
                .frame(width: 58, height: 58)
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 16))
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }
}

/// Asks this site for its desktop version (remembered per site).
private struct DesktopSwitch: View {
    let tab: WebTab
    @State private var on = false

    var body: some View {
        Toggle(isOn: $on) {
            Label("Desktop", systemImage: "desktopcomputer")
                .font(.system(size: 15, weight: .semibold))
        }
        .padding(.horizontal, 14)
        .frame(height: 50)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .onAppear { on = SiteOptions.shared.wantsDesktop(tab.url) }
        .onChange(of: on) { _, new in
            guard new != SiteOptions.shared.wantsDesktop(tab.url) else { return }
            Haptics.select()
            SiteOptions.shared.setDesktop(new, for: tab.url)
            tab.reloadFromOrigin()
        }
    }
}

/// This site's zoom, a step at a time (remembered per site).
private struct ZoomControl: View {
    let tab: WebTab
    @State private var zoom = 1.0

    var body: some View {
        HStack(spacing: 0) {
            Label {
                Text(zoom, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit()
            } icon: {
                Image(systemName: "magnifyingglass")
            }
            .font(.system(size: 15, weight: .semibold))
            .frame(maxWidth: .infinity)
            Divider().frame(height: 26)
            step("minus", zoomIn: false)
            Divider().frame(height: 26)
            step("plus", zoomIn: true)
        }
        .frame(height: 50)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .onAppear { zoom = SiteOptions.shared.zoom(for: tab.url) }
    }

    private func step(_ symbol: String, zoomIn: Bool) -> some View {
        Button {
            Haptics.select()
            zoom = SiteOptions.shared.stepZoom(for: tab.url, in: zoomIn)
            tab.applyZoom()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .bold))
                .frame(width: 44, height: 50)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(zoomIn ? "Zoom In" : "Zoom Out")
    }
}
