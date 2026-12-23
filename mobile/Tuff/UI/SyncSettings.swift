import SwiftUI

/// Settings → Sync: turning on iCloud or signing in to a Mozilla account, what syncs, and the other devices.
struct SyncSettings: View {
    @Environment(Browser.self) private var browser
    /// Mozilla's.
    private let sync = SyncManager.shared
    private let cloud = SyncManager.icloud

    var body: some View {
        List {
            if TuffCloud.isAvailable || cloud.isSignedIn { cloudSection }
            mozillaSection
            if Sync.isSignedIn {
                kindsSection
                if Sync.lead.isEnabled(.tabs), !Sync.devices.isEmpty { devicesSection }
            }
            if cloud.isSignedIn {
                Section {
                    Button("Delete from iCloud", role: .destructive) { Task { await deleteCloudData() } }
                } footer: {
                    Text("Deletes everything Tuff synced from your iCloud storage. What’s on your devices stays.")
                }
            }
        }
        .navigationTitle("Sync")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: iCloud

    private var cloudSection: some View {
        Section {
            Toggle(isOn: Binding {
                cloud.isSignedIn || cloud.finishingSignIn
            } set: { on in
                if on { cloud.turnOnCloud() } else { Task { await turnOffCloud() } }
            }) {
                Label("Sync with iCloud", systemImage: "icloud.fill")
            }
            .disabled(cloud.finishingSignIn)
            if cloud.isSignedIn || cloud.finishingSignIn {
                StatusRow(sync: cloud)
            } else if case .failed(let message) = cloud.status {
                Problem(message: message)
            }
            if cloud.waitingForPasswordsKey {
                Problem(message: "Passwords are waiting for iCloud Keychain, which their key travels through. Turn on Passwords & Keychain in Settings → your name → iCloud on each device, then sync again.",
                        symbol: "key.slash")
            }
        } footer: {
            if !cloud.isSignedIn { Text("Keeps Tuff the same on all your Apple devices. Everything is encrypted and kept in your own iCloud storage.") }
        }
    }

    // MARK: Mozilla

    private var mozillaSection: some View {
        Section {
            if let account = sync.account {
                LabeledContent("Account", value: account.email.isEmpty ? account.displayName ?? "Mozilla account" : account.email)
                StatusRow(sync: sync)
                if sync.needsSignIn { Button("Sign In Again") { sync.beginSignIn() } }
                Button("Sign Out", role: .destructive) { Task { await signOut() } }
            } else {
                Button(sync.finishingSignIn ? "Signing In…" : "Sign In to a Mozilla Account") { sync.beginSignIn() }
                    .disabled(sync.finishingSignIn)
                if case .failed(let message) = sync.status { Problem(message: message) }
            }
        } header: { Text("Firefox and Zen") } footer: {
            if sync.account == nil {
                Text("Syncs with Firefox, Zen and other browsers built on Firefox. It works alongside iCloud, and only your devices can read what’s synced.")
            }
        }
    }

    // MARK: What syncs

    private var kindsSection: some View {
        // Read, so that this follows changes made elsewhere.
        let _ = (sync.revision, cloud.revision)
        let lead = Sync.lead, profiles = browser.profiles
        return Section {
            ForEach(SyncKind.allCases.filter(\.isSupported)) { kind in
                Toggle(isOn: Binding { lead.isEnabled(kind) } set: { Sync.setEnabled(kind, $0) }) {
                    Label(kind == .tabs ? "Tabs from Other Devices" : kind.title, systemImage: kind.symbol)
                }
                if kind == .spaces, lead.isEnabled(.spaces) {
                    Toggle(isOn: Binding { lead.includesOpenTabs } set: { Sync.setIncludesOpenTabs($0) }) {
                        Label("Same Open Tabs", systemImage: "square.on.square")
                    }
                }
            }
            if !profiles.isEmpty, Sync.needsProfile {
                Picker("Profile", selection: Binding<UUID?> { nil } set: { if let id = $0 { Sync.setProfile(id) } }) {
                    Text("Choose…").tag(UUID?.none)
                    ForEach(profiles) { Text($0.name).tag(Optional($0.id)) }
                }
            } else if profiles.count > 1, let first = profiles.first?.id {
                Picker("Profile", selection: Binding { lead.profileID ?? first } set: { Sync.setProfile($0) }) {
                    ForEach(profiles) { Text($0.name).tag($0.id) }
                }
            }
        } header: { Text("What Syncs") } footer: {
            Text((Sync.needsProfile ? "Choose the profile whose bookmarks and history sync. Sync waits until you do. " : "")
                 + "Spaces bring their pinned tabs and favourites. "
                 + (browser.hasOwnTabs ? "With the same open tabs, they bring the tabs open in them on your other devices too. This iPhone’s own tabs stay on it."
                    : "With the same open tabs, a tab opened or closed here is opened or closed on your other devices too.")
                 + " Each device has its own choices.")
        }
    }

    private var devicesSection: some View {
        Section("Your Other Devices") {
            ForEach(Sync.devices) { device in
                NavigationLink(value: SettingsPage.device(device.id)) {
                    LabeledContent { Text(device.tabs.count, format: .number) } label: { Label(device.name, systemImage: device.symbol) }
                }
                .disabled(device.tabs.isEmpty)
            }
        }
    }

    // MARK: Leaving

    private func signOut() async {
        guard await PromptPresenter.present(Prompt(
            symbol: "rectangle.portrait.and.arrow.right", title: "Sign out of sync?",
            message: "Tuff stops syncing with your Mozilla account. Your bookmarks, history and passwords stay on this \(UIDevice.current.localizedModel).",
            confirmTitle: "Sign Out")) else { return }
        sync.signOut()
    }

    private func turnOffCloud() async {
        guard await PromptPresenter.present(Prompt(
            symbol: "icloud.slash", title: "Turn off iCloud sync?",
            message: "This \(UIDevice.current.localizedModel) stops syncing with iCloud. What’s on it stays, and so does what’s in iCloud for your other devices.",
            confirmTitle: "Turn Off")) else { return }
        cloud.signOut()
    }

    private func deleteCloudData() async {
        guard await PromptPresenter.present(Prompt(
            symbol: "trash.fill", title: "Delete Tuff’s data from iCloud?",
            message: "Everything Tuff synced is deleted from your iCloud storage, and iCloud sync turns off on all your devices. What’s on each device stays there.",
            confirmTitle: "Delete", destructive: true)) else { return }
        do {
            try await cloud.deleteCloudData()
            Haptics.success()
        } catch {
            await PromptPresenter.present(Prompt(symbol: "exclamationmark.icloud", title: "Couldn’t delete it", message: error.localizedDescription, confirmTitle: "OK"))
        }
    }
}

/// How the last sync went, and a button for another.
private struct StatusRow: View {
    let sync: SyncManager

    var body: some View {
        if case .failed(let message) = sync.status { Problem(message: message) }
        HStack {
            Button("Sync Now") {
                Haptics.tap()
                sync.syncNow()
            }
            .disabled(sync.status == .syncing || sync.finishingSignIn || sync.needsSignIn)
            Spacer()
            if sync.finishingSignIn || sync.status == .syncing {
                ProgressView()
            } else if let date = sync.lastSynced {
                TimelineView(.periodic(from: .now, by: 30)) { _ in
                    Text(date, format: .relative(presentation: .named)).foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct Problem: View {
    let message: String
    var symbol = "exclamationmark.triangle.fill"

    var body: some View {
        Label { Text(message).font(.footnote) } icon: { Image(systemName: symbol).foregroundStyle(.orange) }
    }
}

/// The tabs open on another device.
struct DeviceTabs: View {
    @Environment(Browser.self) private var browser
    let id: String
    /// Closes the sheet this is in, once a page is picked.
    let done: () -> Void

    var body: some View {
        let device = Sync.devices.first { $0.id == id }
        List {
            ForEach(Array((device?.tabs ?? []).enumerated()), id: \.offset) { _, tab in
                Button {
                    Haptics.tap()
                    done()
                    browser.showPage(tab.url)
                } label: {
                    HStack(spacing: 12) {
                        SiteIcon(url: tab.url, size: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tab.title.isEmpty ? tab.url.displayHost : tab.title).font(.system(size: 16, weight: .medium)).lineLimit(1)
                            Text(tab.url.displayHost).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .overlay { if device?.tabs.isEmpty != false { Text("No open tabs").foregroundStyle(.secondary) } }
        .navigationTitle(device?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
    }
}
