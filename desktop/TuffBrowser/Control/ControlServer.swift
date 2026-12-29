import AppKit
import SwiftUI

/// Answers the `tuff` command over a socket only this user can open: one line of JSON in, one out. The user lets in each
/// program that asks, on a card, and chooses what it may do (`ControlAccess`). That turns the setting on if it was off. There is no socket while
/// it's off and programs may not ask.
final class ControlServer {
    static let shared = ControlServer()

    private var listener: DispatchSourceRead?
    private var path: String?
    /// Programs just turned away, so that one can't fill the screen with cards.
    private var refused: [String: Date] = [:]
    /// Programs the user said not to ask about for a while.
    private var trusted: [String: Date] = [:]
    private var asking: Set<String> = []

    func start() {
        guard !WebAppMode.isActive else { return }
        modeChanged()
    }

    func modeChanged() {
        if TestCopy.isActive || ControlPrograms.shared.mode != .off || ControlPrograms.shared.asks { listen() } else { stop() }
        if ControlPrograms.shared.mode != .all { ExtensionDebugger.shared.endProgramSessions() }
    }

    private func listen() {
        guard listener == nil else { return }
        let path = ControlAddress.socket(in: Paths.appSupport)
        unlink(path)
        // Made for this user alone from the start.
        let mask = umask(0o177)
        defer { umask(mask) }
        guard let descriptor = ControlAddress.open(path, { bind($0, $1, $2) }), Darwin.listen(descriptor, 16) == 0 else {
            NSLog("Tuff: couldn't listen for the tuff command at \(path)")
            return
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .global(qos: .userInitiated))
        source.setEventHandler {
            let connection = accept(descriptor, nil, nil)
            guard connection >= 0 else { return }
            DispatchQueue.global(qos: .userInitiated).async { Self.serve(connection) }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        listener = source
        self.path = path
    }

    func stop() {
        listener?.cancel()
        listener = nil
        if let path { unlink(path) }
        path = nil
    }

    private static func serve(_ connection: Int32) {
        var on: Int32 = 1
        setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var patience = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
        guard let data = ControlAddress.receive(from: connection, limit: 32 << 20),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let words = object["words"] as? [String] else {
            close(connection)
            return
        }
        let caller = ControlCaller.program(on: connection)
        Task { @MainActor in
            var reply: [String: Any]
            do {
                guard let caller else { throw ControlError("Tuff can’t tell which program is asking.") }
                let request = ControlRequest(words: words, folder: object["folder"] as? String ?? "/", input: object["input"] as? String)
                reply = try await shared.answer(request, from: caller).object
            } catch {
                reply = ["error": error.localizedDescription]
            }
            let data = ((try? JSONSerialization.data(withJSONObject: reply)) ?? Data(#"{"error":"Tuff couldn’t put the answer into words."}"#.utf8)) + Data([0x0A])
            DispatchQueue.global(qos: .userInitiated).async {
                ControlAddress.send(data, to: connection)
                close(connection)
            }
        }
    }

    // MARK: Who may do what

    @MainActor
    private func answer(_ request: ControlRequest, from caller: ControlProgram) async throws -> ControlReply {
        let command = try ControlCommands.command(for: request)
        if command.need == .nothing { return try await command.run(ControlContext(program: caller, access: .look)) }
        let programs = ControlPrograms.shared
        programs.reload()
        if TestCopy.isActive {
            // Its window is out of sight, so it can't ask; nothing in it is the user's own.
            guard programs.mode != .off, programs.program(caller.id) != nil else {
                throw ControlError("Tuff hasn’t let \(caller.name) in. Run “tuff test start” first.")
            }
            return try await command.run(ControlContext(program: caller, access: .full))
        }
        let forTestCopy = command.need == .testCopy
        let program = try await letIn(caller, forTestCopy: forTestCopy)
        if forTestCopy { return try await command.run(ControlContext(program: program, access: .full)) }
        let access = program.access ?? .look
        switch Self.verdict(on: command.need, access: access) {
        case .allowed: break
        case .ask: try await askToChange(program, command.summary)
        case .refused: throw ControlError("\(program.name) may only look. You can change that in Settings → Advanced.")
        }
        return try await command.run(ControlContext(program: program, access: access))
    }

    enum Verdict { case allowed, ask, refused }

    static func verdict(on need: ControlCommand.Need, access: ControlAccess) -> Verdict {
        guard need == .change else { return .allowed }
        return switch access {
        case .look: .refused
        case .ask: .ask
        case .full: .allowed
        }
    }

    /// The program as the user let it in, asking them the first time.
    @MainActor
    private func letIn(_ caller: ControlProgram, forTestCopy: Bool) async throws -> ControlProgram {
        let programs = ControlPrograms.shared
        if let known = programs.program(caller.id), !programs.needsAsking(caller.id, forTestCopy: forTestCopy) { return known }
        guard programs.asks else {
            throw ControlError(programs.mode == .test && !forTestCopy
                ? "Tuff only lets programs control its test copy. Put -t before the command (tuff -t tabs), or choose “This Tuff too” in Settings → Advanced."
                : "Tuff doesn’t let \(caller.name) in, and programs may not ask. You can change that in Settings → Advanced.")
        }
        try checkRefused(caller)
        guard asking.insert(caller.id).inserted else { throw ControlError("Tuff is already asking about \(caller.name).") }
        defer { asking.remove(caller.id) }
        let choice = ControlChoice()
        NSApp.requestUserAttention(.informationalRequest)
        // ⌘↩, not ↩: any program can bring this card up while the user is typing.
        let answer = await PromptPresenter.ask(Prompt(
            icon: NSWorkspace.shared.icon(forFile: caller.path),
            title: "Let \(caller.name) control \(forTestCopy ? "a test copy of Tuff" : "Tuff")?",
            subtitle: (caller.path as NSString).abbreviatingWithTildeInPath,
            message: forTestCopy
                ? "It runs beside this Tuff, with tabs, sign-ins and extensions of its own. Yours stay out of its reach."
                : "Anything you run in \(caller.name) can then use the tuff command. You can change this in Settings → Advanced.",
            confirmTitle: "Allow", cancelTitle: "Don’t Allow",
            accessory: forTestCopy ? nil : AnyView(ControlAccessPicker(choice: choice)),
            checkbox: "Never ask again",
            confirmKey: (KeyboardShortcut(.return, modifiers: .command), "⌘↩")
        ))
        guard answer.confirmed else {
            if answer.checked { programs.setAsks(false) }
            refused[caller.id] = Date()
            throw ControlError("You didn’t let \(caller.name) in.")
        }
        var program = caller
        program.access = forTestCopy ? nil : choice.access
        programs.letIn(program)
        forget(program.id)
        return program
    }

    @MainActor
    private func askToChange(_ program: ControlProgram, _ summary: String) async throws {
        if let until = trusted[program.id], until > Date() { return }
        try checkRefused(program)
        NSApp.requestUserAttention(.informationalRequest)
        let answer = await PromptPresenter.ask(Prompt(
            icon: NSWorkspace.shared.icon(forFile: program.path), title: "\(program.name) wants to control Tuff",
            message: summary, confirmTitle: "Allow", cancelTitle: "Don’t Allow", checkbox: "Don’t ask again for 10 minutes"
        ))
        guard answer.confirmed else {
            refused[program.id] = Date()
            throw ControlError("You didn’t allow that.")
        }
        if answer.checked { trusted[program.id] = Date().addingTimeInterval(600) }
    }

    @MainActor
    private func checkRefused(_ program: ControlProgram) throws {
        if let date = refused[program.id], Date().timeIntervalSince(date) < 30 {
            throw ControlError("You just said no to \(program.name). Tuff asks again in \(Int(30 - Date().timeIntervalSince(date)) + 1) seconds.")
        }
    }

    /// The program's access changed: what was said for a while no longer holds.
    func forget(_ id: String) {
        trusted[id] = nil
        refused[id] = nil
    }
}

struct ControlError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct ControlRequest {
    var words: [String]
    /// Where the command was run, for paths.
    var folder: String
    var input: String?

    func path(_ text: String) -> String {
        let text = (text as NSString).expandingTildeInPath
        return URL(fileURLWithPath: text, relativeTo: URL(fileURLWithPath: folder, isDirectory: true)).standardizedFileURL.path
    }
}

struct ControlContext {
    let program: ControlProgram
    let access: ControlAccess
}

struct ControlReply {
    var text = ""
    /// Written by the command itself, with its own rights and not Tuff's.
    var file: (path: String, data: Data)?

    var object: [String: Any] {
        var object: [String: Any] = ["text": text]
        if let file {
            object["file"] = file.path
            object["data"] = file.data.base64EncodedString()
        }
        return object
    }
}

@Observable
final class ControlChoice {
    var access = ControlAccess.ask
}

struct ControlAccessPicker: View {
    @Bindable var choice: ControlChoice

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Access").font(.system(size: 13, weight: .medium))
                Text(choice.access.detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            TuffMenu(selection: $choice.access, options: ControlAccess.allCases) { $0.title }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(.primary.opacity(0.06)))
    }
}
