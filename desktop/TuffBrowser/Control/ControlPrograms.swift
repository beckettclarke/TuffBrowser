import AppKit
import Security

/// Which Tuff other programs may control with the `tuff` command.
enum ControlMode: String, Codable, CaseIterable {
    case off, test, all
    var title: String {
        switch self {
        case .off: "Off"
        case .test: "Test copy only"
        case .all: "This Tuff too"
        }
    }
}

/// What one of them may do.
enum ControlAccess: String, Codable, CaseIterable {
    case look, ask, full
    var title: String {
        switch self {
        case .look: "Look only"
        case .ask: "Ask first"
        case .full: "Full access"
        }
    }
    var detail: String {
        switch self {
        case .look: "It sees your tabs and takes pictures of them, but changes nothing."
        case .ask: "It sees your tabs. You’re asked before it changes anything."
        case .full: "It does whatever it wants in Tuff, without asking. That includes Incognito windows, sites you’re signed in to and files on your Mac."
        }
    }
}

/// A program the user let in.
struct ControlProgram: Codable, Identifiable, Equatable {
    /// Who signed it and as what, so another program can't pass for it by its name.
    var id: String
    var name: String
    var path: String
    /// Nil: let in for the test copy only.
    var access: ControlAccess?
}

/// The setting and the programs let in, in `control.json`. They aren't in backups or exported settings: a file from elsewhere mustn't
/// let a program in.
@Observable
final class ControlPrograms {
    static let shared = ControlPrograms()

    private struct Stored: Codable {
        var mode: ControlMode?
        var programs: [ControlProgram]?
        var asks: Bool?
    }

    private static func file(in folder: URL) -> URL { folder.appendingPathComponent("control.json") }
    private let folder: URL

    private(set) var mode: ControlMode
    private(set) var programs: [ControlProgram]
    /// A program that isn't let in may have a card ask the user, whatever the mode. Else it's turned away.
    private(set) var asks: Bool

    init(folder: URL = TestCopy.current.map { URL(fileURLWithPath: $0.hostDataDir, isDirectory: true) } ?? Paths.appSupport) {
        self.folder = folder
        let stored = DataFile.load(Stored.self, from: Self.file(in: folder)).value ?? Stored()
        mode = stored.mode ?? .off
        programs = stored.programs ?? []
        asks = stored.asks ?? true
    }

    /// The test copy goes by its Tuff's list, which may have changed since.
    func reload() {
        guard TestCopy.isActive, let data = try? Data(contentsOf: Self.file(in: folder)), let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return }
        mode = stored.mode ?? .off
        programs = stored.programs ?? []
    }

    private func save() {
        guard !TestCopy.isActive, let data = try? JSONEncoder().encode(Stored(mode: mode, programs: programs, asks: asks)) else { return }
        try? data.write(to: Self.file(in: folder), options: .atomic)
    }

    func setMode(_ mode: ControlMode) {
        self.mode = mode
        save()
        if self === Self.shared { ControlServer.shared.modeChanged() }
    }

    func setAsks(_ asks: Bool) {
        self.asks = asks
        save()
        if self === Self.shared { ControlServer.shared.modeChanged() }
    }

    /// Whether the user has yet to let a program in for this.
    func needsAsking(_ id: String, forTestCopy: Bool) -> Bool {
        guard let known = program(id) else { return true }
        return switch mode {
        case .off: true
        case .test: !forTestCopy
        case .all: !forTestCopy && known.access == nil
        }
    }

    /// The user said yes on a card, which turns on as much of the setting as that takes. It speaks for this program alone: what others were
    /// let do before the setting was turned down doesn't come back with it.
    func letIn(_ program: ControlProgram) {
        let wanted: ControlMode = program.access == nil ? .test : .all
        if mode == .off { programs = [] }
        if mode == .test, wanted == .all { for index in programs.indices { programs[index].access = nil } }
        allow(program)
        if mode == .off || wanted == .all, mode != wanted { setMode(wanted) }
    }

    func program(_ id: String) -> ControlProgram? { programs.first { $0.id == id } }

    func allow(_ program: ControlProgram) {
        if let index = programs.firstIndex(where: { $0.id == program.id }) { programs[index] = program } else { programs.append(program) }
        save()
    }

    func remove(_ id: String) {
        programs.removeAll { $0.id == id }
        save()
        ExtensionDebugger.shared.endProgramSessions(of: id)
    }
}

/// Finds out who is asking: the app whose terminal (or whatever it runs commands in) `tuff` was started from.
enum ControlCaller {
    static func program(on descriptor: Int32) -> ControlProgram? {
        var user = uid_t(), group = gid_t()
        guard getpeereid(descriptor, &user, &group) == 0, user == getuid() else { return nil }
        var pid = pid_t()
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return nil }
        return describe(responsible(for: pid))
    }

    /// The process macOS itself holds responsible for another (whose name it uses when that one asks for the camera, say).
    private static func responsible(for pid: pid_t) -> pid_t {
        typealias Responsible = @convention(c) (pid_t) -> pid_t
        if let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") {
            let owner = unsafeBitCast(symbol, to: Responsible.self)(pid)
            if owner > 0, owner != pid { return owner }
        }
        // Started with no app about (over ssh, by launchd): the first program of the chain.
        var current = pid
        for _ in 0..<32 {
            guard let parent = parent(of: current), parent > 1 else { break }
            current = parent
        }
        return current
    }

    private static func parent(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { return nil }
        return pid_t(info.pbi_ppid)
    }

    static func describe(_ pid: pid_t) -> ControlProgram? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let executable = String(cString: buffer)
        let app = NSRunningApplication(processIdentifier: pid)
        let path = app?.bundleURL?.path ?? executable
        let name = app?.localizedName ?? (executable as NSString).lastPathComponent
        guard let signature = signature(of: pid) else { return nil }
        // Signed by nobody: only this very file.
        let id = signature.team.map { "\($0)/\(signature.identifier)" } ?? "\(path)#\(signature.hash)"
        return ControlProgram(id: id, name: name, path: path)
    }

    private static func signature(of pid: pid_t) -> (team: String?, identifier: String, hash: String)? {
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess, let code else { return nil }
        var fixed: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &fixed) == errSecSuccess, let fixed else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(fixed, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess, let info = info as? [String: Any] else { return nil }
        let valid = SecCodeCheckValidity(code, [], nil) == errSecSuccess
        let hash = (info[kSecCodeInfoUnique as String] as? Data)?.map { String(format: "%02x", $0) }.joined() ?? ""
        let identifier = info[kSecCodeInfoIdentifier as String] as? String ?? ""
        var apple: SecRequirement?
        SecRequirementCreateWithString("anchor apple" as CFString, [], &apple)
        if valid, let apple, SecCodeCheckValidity(code, [], apple) == errSecSuccess { return ("Apple", identifier, hash) }
        guard valid || !hash.isEmpty else { return nil }
        return (valid ? info[kSecCodeInfoTeamIdentifier as String] as? String : nil, identifier, hash)
    }
}
