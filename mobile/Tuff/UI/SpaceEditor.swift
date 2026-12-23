import SwiftUI

/// Names a space and picks its icon, tint and profile.
struct SpaceEditor: View {
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @State var draft: SpaceDraft
    @FocusState private var focus: Field?

    private enum Field { case name, profile }
    private let columns = [GridItem(.adaptive(minimum: 46), spacing: 10)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    name
                    section("Icon") { icons }
                    section("Colour") { colours }
                    section("Profile") { profiles }
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(draft.isNew ? "New Space" : "Edit Space")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", role: .confirm) {
                        Haptics.success()
                        browser.save(draft)
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.large])
        .onAppear { if draft.isNew { focus = .name } }
    }

    private var name: some View {
        HStack(spacing: 14) {
            Image(systemName: draft.space.icon)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 54, height: 54)
                .background(Color(draft.space.backdrop), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .contentTransition(.symbolEffect(.replace))
            TextField("Name", text: $draft.space.name)
                .font(.system(size: 20, weight: .semibold))
                .focused($focus, equals: .name)
                .submitLabel(.done)
                .editorField()
        }
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private var icons: some View {
        LazyVGrid(columns: columns, spacing: 10) {
            ForEach(SpaceLook.icons, id: \.self) { icon in
                let selected = icon == draft.space.icon
                Button {
                    Haptics.select()
                    draft.space.icon = icon
                } label: {
                    Image(systemName: icon)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary.opacity(0.75)))
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary.opacity(0.07)),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(PressScale())
                .accessibilityLabel(icon.replacingOccurrences(of: ".fill", with: "").replacingOccurrences(of: ".", with: " "))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private var colours: some View {
        LazyVGrid(columns: columns, spacing: 10) {
            ForEach(Array(SpaceLook.palette.enumerated()), id: \.element) { index, hex in
                let selected = hex == draft.space.colorHex
                Button {
                    Haptics.select()
                    draft.space.colorHex = hex
                } label: {
                    Circle()
                        .fill(Color(PageColor.color(hex: String(hex.dropFirst())) ?? .gray))
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.18), lineWidth: 1))
                        .frame(width: 36, height: 36)
                        .padding(4)
                        .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: selected ? 2.5 : 0))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PressScale())
                .accessibilityLabel("Colour \(index + 1)")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private var profiles: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(spacing: 0) {
                ForEach(browser.profiles) { profile in
                    row(profile.name, selected: draft.newProfile == nil && draft.space.profileID == profile.id) {
                        draft.newProfile = nil
                        draft.space.profileID = profile.id
                    }
                    .contextMenu {
                        if browser.canDelete(profile), draft.space.profileID != profile.id {
                            Button("Delete Profile…", systemImage: "trash", role: .destructive) {
                                Task { await browser.askToDelete(profile) }
                            }
                        }
                    }
                    Divider().padding(.leading, 16)
                }
                row("New Profile", selected: draft.newProfile != nil) {
                    if draft.newProfile == nil { draft.newProfile = "" }
                    focus = .profile
                }
            }
            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            if draft.newProfile != nil {
                TextField("Profile name", text: Binding { draft.newProfile ?? "" } set: { draft.newProfile = $0 })
                    .font(.system(size: 17))
                    .focused($focus, equals: .profile)
                    .submitLabel(.done)
                    .editorField()
            }
            Text("Each profile has its own cookies, sign-ins and history. Spaces on the same profile share them.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func row(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.select()
            action()
        } label: {
            HStack {
                Text(title).lineLimit(1)
                Spacer()
                Image(systemName: "checkmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .opacity(selected ? 1 : 0)
            }
            .font(.system(size: 17))
            .padding(.horizontal, 16)
            .frame(height: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private extension View {
    func editorField() -> some View {
        padding(.horizontal, 16)
            .frame(height: 54)
            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
