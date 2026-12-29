import SwiftUI

/// Settings → Advanced → Other programs: which Tuff the `tuff` command reaches, and what each program let in may do.
struct ControlSettings: View {
    private let programs = ControlPrograms.shared
    @State private var installed = ControlTool.link
    @State private var problem: String?

    var body: some View {
        SettingsGroup(
            title: "Other programs",
            footer: "Only programs on this Mac, and only those you let in. A program you let in counts with everything you run in it: for Terminal, that’s any script."
        ) {
            SettingsRow(title: "Let programs control Tuff", detail: detail) {
                TuffMenu(selection: Binding(get: { programs.mode }, set: { mode in withAnimation(Motion.smooth) { programs.setMode(mode) } }), options: ControlMode.allCases) { $0.title }
            }
            SwitchRow(title: "Let new programs ask", detail: "A card comes up when one that isn’t let in uses the tuff command. When this is off, it’s turned away.",
                      isOn: Binding(get: { programs.asks }, set: { programs.setAsks($0) }))
            if programs.mode != .off {
                SettingsRow(title: "The tuff command", detail: problem ?? installed.map { "Installed in \(($0 as NSString).deletingLastPathComponent)." } ?? "Lets you type tuff in a terminal. Type tuff help for what it does.") {
                    if installed == nil { Button("Install") { install() }.buttonStyle(TuffButtonStyle()) }
                }
                ForEach(programs.programs) { program in
                    SettingsRow(title: program.name, detail: detail(program)) {
                        if programs.mode == .all, program.access != nil {
                            TuffMenu(selection: Binding(get: { program.access ?? .ask }, set: { access in
                                var changed = program
                                changed.access = access
                                programs.allow(changed)
                                ControlServer.shared.forget(program.id)
                            }), options: ControlAccess.allCases) { $0.title }
                        }
                        Button("Remove") { withAnimation(Motion.smooth) { programs.remove(program.id) } }.buttonStyle(TuffButtonStyle())
                    }
                }
            }
        }
    }

    private var detail: String {
        switch programs.mode {
        case .off: programs.asks ? "None are let in. The first one you allow turns this on." : "For testing extensions and websites, from a terminal or an AI agent."
        case .test: "They get a second Tuff with sign-ins of its own, out of sight. This one stays out of their reach."
        case .all: "They can also use this Tuff, with your tabs and sign-ins, as far as you let each one."
        }
    }

    private func detail(_ program: ControlProgram) -> String {
        guard programs.mode == .all, let access = program.access else { return "Controls the test copy." }
        return access.detail
    }

    private func install() {
        problem = ControlTool.install()
        installed = ControlTool.link
    }
}

/// The command in the app, and a link to it where terminals look.
enum ControlTool {
    private static var tool: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/tuff") }
    private static var folders: [String] { ["/opt/homebrew/bin", "/usr/local/bin", (("~/.local/bin") as NSString).expandingTildeInPath] }

    static var link: String? {
        folders.map { $0 + "/tuff" }.first { (try? FileManager.default.destinationOfSymbolicLink(atPath: $0)) == tool.path }
    }

    /// What went wrong, or nil.
    static func install() -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: tool.path) else { return "This copy of Tuff came without the command." }
        guard let folder = folders.first(where: { fm.isWritableFile(atPath: $0) }) else {
            return "There’s no folder to put it in. It’s at \(tool.path)."
        }
        let link = folder + "/tuff"
        // Only a link to some Tuff's command is replaced, never another program of that name.
        if let old = try? fm.destinationOfSymbolicLink(atPath: link) {
            guard old.hasSuffix(".app/Contents/Helpers/tuff") else { return "\(link) is something else’s." }
            try? fm.removeItem(atPath: link)
        } else if fm.fileExists(atPath: link) {
            return "\(link) is something else’s."
        }
        do {
            try fm.createSymbolicLink(atPath: link, withDestinationPath: tool.path)
            return nil
        } catch { return error.localizedDescription }
    }
}
