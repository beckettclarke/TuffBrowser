import SwiftUI

/// What the user picks on the card as an extension is added: only for those it means something for.
@Observable
final class ExtensionInstallChoices {
    /// For an extension with a side panel, whether that goes on working once closed.
    var keepsWorking: Bool?
    /// For one that can use the browser for the user, what it may do without asking.
    var trust: ExtensionTrust?

    init(manifest: [String: Any], existing: ExtensionRecord?) {
        if SidePanelManager.declared(by: manifest) != nil { keepsWorking = existing?.panelKeepsWorking ?? true }
        let wanted = ["permissions", "optional_permissions"].flatMap { (manifest[$0] as? [Any] ?? []).compactMap { $0 as? String } }
        if wanted.contains("debugger") { trust = existing?.trust ?? .ask }
    }

    /// What to show on the card, if there's anything to choose.
    var card: AnyView? { keepsWorking == nil && trust == nil ? nil : AnyView(ExtensionInstallOptions(choices: self)) }

    func apply(to record: inout ExtensionRecord) {
        record.panelKeepsWorking = keepsWorking
        record.trust = trust
    }
}

/// The choices as rows on the card. They can be changed later in the extension's settings.
struct ExtensionInstallOptions: View {
    @Bindable var choices: ExtensionInstallChoices

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let trust = choices.trust {
                row("Access", detail: trust.detail) {
                    TuffMenu(selection: Binding(get: { trust }, set: { choices.trust = $0 }), options: ExtensionTrust.allCases) { $0.title }
                }
            }
            if let keepsWorking = choices.keepsWorking {
                row("Keep working when closed", detail: "Its side panel goes on with what it’s doing after you close it.") {
                    TuffSwitch(isOn: Binding(get: { keepsWorking }, set: { choices.keepsWorking = $0 }))
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(.primary.opacity(0.06)))
    }

    private func row(_ title: String, detail: String, @ViewBuilder control: () -> some View) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium))
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            control()
        }
    }
}
