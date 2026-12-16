import AppKit
import SwiftUI

/// Settings → Privacy & Security → Lists for other languages: the regional filter lists, all off
/// until switched on. The ones for the Mac's languages come first, marked; the rest are a click away.
struct RegionalListsGroup: View {
    @Environment(AppSettings.self) private var settings
    @State private var showAll = false

    var body: some View {
        let suggested = ContentBlocker.suggestedRegionalLists()
        let on = Set(settings.privacy.regionalFilterLists)
        let others = ContentBlocker.regionalLists.filter { list in !suggested.contains { $0.id == list.id } }
        let shown = suggested + others.filter { showAll || on.contains($0.id) }
        let hidden = others.count - others.filter { on.contains($0.id) }.count
        SettingsGroup(
            title: "Lists for other languages",
            footer: "Extra rules for sites in other languages, kept by the people named. Off until you switch one on; each is fetched and updated like the lists above."
        ) {
            ForEach(shown, id: \.id) { list in
                SwitchRow(title: list.name, detail: detail(list, suggested: suggested.contains { $0.id == list.id }), isOn: binding(list.id))
            }
            if !showAll, hidden > 0 {
                SettingsRow(title: "\(hidden) more \(hidden == 1 ? "language" : "languages")") {
                    Button("Show All") { withAnimation(Motion.snappy) { showAll = true } }
                        .buttonStyle(TuffButtonStyle(kind: .plain))
                }
            }
        }
    }

    private func detail(_ list: ContentBlocker.FilterList, suggested: Bool) -> String {
        let status = RegionalListsStatus.shared
        if status.building.contains(list.id) { return "\(list.source) · fetching and compiling…" }
        if status.failed.contains(list.id) { return "\(list.source) · couldn’t be fetched; trying again later" }
        return suggested ? "\(list.source) · for your Mac’s language" : list.source
    }

    private func binding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { settings.privacy.regionalFilterLists.contains(id) },
            set: { on in
                var privacy = settings.privacy
                privacy.regionalFilterLists.removeAll { $0 == id }
                if on { privacy.regionalFilterLists.append(id) }
                settings.privacy = privacy
            }
        )
    }
}

/// Settings → Privacy & Security → My filter rules: the user's own rules (`UserFilters`), typed or
/// pasted into one editor and applied with the button or on leaving the editor, never on each key
/// press. Lines Tuff can't use are listed with their number and why.
struct MyFiltersGroup: View {
    @State private var draft = UserFilters.shared.text
    private var filters: UserFilters { UserFilters.shared }

    var body: some View {
        let changed = draft != filters.text
        SettingsGroup(
            title: "My filter rules",
            footer: "One rule per line, as in uBlock Origin or Adblock Plus: ||ads.example^ blocks a site, example.com##.banner hides something on a page, and @@ or #@# make an exception. Exceptions also undo the built-in lists’ rules, so those lists are built again when you change one, which takes a minute or so. Lines starting with ! are comments."
        ) {
            VStack(alignment: .leading, spacing: 10) {
                PlainTextEditor(text: $draft, placeholder: "||ads.example.com^\nexample.com##.sponsored\n@@||cdn.example.net^") {
                    // Leaving the editor applies what was typed.
                    if draft != filters.text { apply() }
                }
                .frame(height: 150)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.primary.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.primary.opacity(0.1), lineWidth: 0.5))
                HStack(spacing: 8) {
                    status
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary.opacity(0.55))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    if changed {
                        Button("Revert") { draft = filters.text }
                            .buttonStyle(TuffButtonStyle(kind: .plain))
                    }
                    Button("Apply") { apply() }
                        .buttonStyle(TuffButtonStyle(kind: .prominent))
                        .disabled(!changed || filters.state == .applying)
                }
                if !filters.problems.isEmpty {
                    problemList
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .settingsAnchor("My filter rules")
        }
        .onDisappear {
            if draft != filters.text { apply() }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch filters.state {
        case .applying:
            Text("Applying…")
        case .failed(let message):
            Text(message).foregroundStyle(.red)
        case .idle, .applied:
            if filters.rebuildingForExceptions {
                Text("Applied. Building the filter lists again with your exceptions…")
            } else if filters.state == .applied {
                Text(filters.problems.isEmpty ? "Applied." : "Applied, without the lines below.")
            } else {
                let count = ruleCount(filters.text)
                Text(count == 0 ? "No rules yet." : count == 1 ? "1 rule." : "\(count) rules.")
            }
        }
    }

    private var problemList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(filters.problems.count == 1 ? "1 line wasn’t understood" : "\(filters.problems.count) lines weren’t understood")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.orange)
            ForEach(filters.problems.prefix(50), id: \.self) { problem in
                VStack(alignment: .leading, spacing: 1) {
                    Text("Line \(problem.line): \(problem.text)")
                        .font(.system(size: 11.5, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Text(problem.reason)
                        .font(.system(size: 11))
                        .foregroundStyle(.primary.opacity(0.5))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if filters.problems.count > 50 {
                Text("and \(filters.problems.count - 50) more")
                    .font(.system(size: 11))
                    .foregroundStyle(.primary.opacity(0.5))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func ruleCount(_ text: String) -> Int {
        text.split(whereSeparator: \.isNewline).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return !trimmed.isEmpty && !trimmed.hasPrefix("!") && !trimmed.hasPrefix("[")
        }.count
    }

    private func apply() {
        ContentBlocker.shared.applyUserFilters(draft)
    }
}

/// A plain-text editor for code-like text: monospaced, with smart quotes, dashes, text
/// replacement and spelling checks off (they would change `"` in a selector into `“`).
struct PlainTextEditor: NSViewRepresentable {
    @Binding var text: String
    var placeholder = ""
    /// The editor lost the keyboard.
    var onEndEditing: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.delegate = context.coordinator
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.textColor = .labelColor
        view.textContainerInset = NSSize(width: 6, height: 7)
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.smartInsertDeleteEnabled = false
        view.string = text
        context.coordinator.placeholder(in: view, show: text.isEmpty)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        view.string = text
        context.coordinator.placeholder(in: view, show: text.isEmpty)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PlainTextEditor
        private var hint: NSTextField?

        init(_ parent: PlainTextEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.text = view.string
            placeholder(in: view, show: view.string.isEmpty)
        }

        func textDidEndEditing(_ notification: Notification) {
            parent.onEndEditing()
        }

        /// Grey example text while the editor is empty.
        func placeholder(in view: NSTextView, show: Bool) {
            if hint == nil, !parent.placeholder.isEmpty {
                let label = NSTextField(wrappingLabelWithString: parent.placeholder)
                label.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
                label.textColor = .placeholderTextColor
                label.isSelectable = false
                label.frame.origin = NSPoint(x: 11, y: 7)
                label.sizeToFit()
                view.addSubview(label)
                hint = label
            }
            hint?.isHidden = !show
        }
    }
}
