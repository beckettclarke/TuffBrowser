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
            SwitchRow(title: "The tuff command", detail: problem ?? installed.map(ControlTool.whereItIs) ?? "Lets you type tuff in a terminal. Type tuff help for what it does.",
                      isOn: Binding(get: { installed != nil }, set: setInstalled))
            if programs.mode != .off {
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

    private func setInstalled(_ on: Bool) {
        ControlTool.isWanted = on
        problem = on ? ControlTool.install() : ControlTool.remove()
        installed = ControlTool.link
    }
}

/// The command in the app, and a link to it where terminals look, there from the first launch unless the user turns it off.
enum ControlTool {
    private static let wantedKey = "controlToolInstalled"
    static var isWanted: Bool {
        get { UserDefaults.standard.object(forKey: wantedKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: wantedKey) }
    }

    static var tool = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/tuff")
    static var ownFolder = ("~/.local/bin" as NSString).expandingTildeInPath
    static var folders = ["/opt/homebrew/bin", "/usr/local/bin", ownFolder]

    static var link: String? {
        folders.map { $0 + "/tuff" }.first { (try? FileManager.default.destinationOfSymbolicLink(atPath: $0)) == tool.path }
    }

    static func whereItIs(_ link: String) -> String {
        let folder = (link as NSString).deletingLastPathComponent
        let place = "Installed in \((folder as NSString).abbreviatingWithTildeInPath)."
        return folder == ownFolder ? place + " If your terminal can’t find tuff, add that folder to its PATH." : place
    }

    /// At launch. Another Tuff's command that still works is left alone, and so is one that isn't Tuff's.
    static func installIfWanted() {
        let path = Bundle.main.bundlePath
        // Run from the disk image, or from the hidden place macOS runs a new download in, it won't be there for long.
        guard isWanted, link == nil, !path.hasPrefix("/Volumes/"), !path.contains("/AppTranslocation/"),
              !folders.contains(where: { FileManager.default.fileExists(atPath: $0 + "/tuff") }) else { return }
        if let problem = install() { NSLog("Tuff: the tuff command isn't installed: \(problem)") }
    }

    static func remove() -> String? {
        guard let link else { return nil }
        do {
            try FileManager.default.removeItem(atPath: link)
            return nil
        } catch { return error.localizedDescription }
    }

    /// What went wrong, or nil.
    static func install() -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: tool.path) else { return "This copy of Tuff came without the command." }
        var folder = folders.first { fm.isWritableFile(atPath: $0) }
        if folder == nil, (try? fm.createDirectory(atPath: ownFolder, withIntermediateDirectories: true)) != nil { folder = ownFolder }
        guard let folder else { return "There’s no folder to put it in. It’s at \(tool.path)." }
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
