import AppKit
import WebKit

/// A key with its modifiers, held the way a menu item holds it: `key` is the key equivalent
/// (lowercase for letters, the function-key character for arrows and F-keys) and `modifiers`
/// only ⌘ ⌥ ⌃ ⇧. An empty key is "no shortcut".
struct KeyCombo: Codable, Hashable {
    var key: String
    var modifiers: UInt

    static let mask: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
    static let none = KeyCombo(key: "", flags: [])

    init(key: String, flags: NSEvent.ModifierFlags) {
        var flags = flags.intersection(Self.mask)
        var key = key
        // A capital letter in a menu item means ⇧.
        if key.count == 1, key != key.lowercased() {
            key = key.lowercased()
            flags.insert(.shift)
        }
        self.key = key
        modifiers = key.isEmpty ? 0 : flags.rawValue
    }

    init(_ item: NSMenuItem) {
        self.init(key: item.keyEquivalent, flags: item.keyEquivalentModifierMask)
    }

    /// The key the user pressed, read as it is on their keyboard layout: the character the key
    /// makes with ⌘ alone (so ⇧⌘2 is "2" with ⇧ rather than "@", ⌥⌘R is "r" rather than "®",
    /// and "Dvorak – QWERTY ⌘" gets the QWERTY letter it switches to under ⌘). Nil for a key
    /// that makes no character (a dead key, a modifier on its own).
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(Self.mask)
        let key: String
        switch event.keyCode {
        case 48: key = "\t"
        case 36, 76: key = "\r"
        case 53: key = "\u{1B}"
        case 49: key = " "
        case 51: key = "\u{7F}"
        default:
            if let plain = event.charactersIgnoringModifiers, let scalar = plain.unicodeScalars.first,
               (0xF700...0xF8FF).contains(scalar.value) {
                key = plain // arrows, F-keys, Home / End…
            } else if let typed = event.characters(byApplyingModifiers: flags.intersection(.command)),
                      let first = typed.first, !first.isWhitespace, first.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) {
                key = String(first).lowercased()
            } else {
                return nil
            }
        }
        self.init(key: key, flags: flags)
    }

    var isNone: Bool { key.isEmpty }
    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers).intersection(Self.mask) }

    /// As key caps: ["⌥", "⌘", "R"].
    var caps: [String] {
        guard !isNone else { return [] }
        var caps: [String] = []
        let m = flags
        if m.contains(.control) { caps.append("⌃") }
        if m.contains(.option) { caps.append("⌥") }
        if m.contains(.shift) { caps.append("⇧") }
        if m.contains(.command) { caps.append("⌘") }
        caps.append(keyName)
        return caps
    }

    /// As one string: "⌥⌘R". Empty for no shortcut.
    var text: String { caps.joined() }

    var keyName: String {
        guard let scalar = key.unicodeScalars.first else { return key }
        let value = Int(scalar.value)
        switch value {
        case NSUpArrowFunctionKey: return "↑"
        case NSDownArrowFunctionKey: return "↓"
        case NSLeftArrowFunctionKey: return "←"
        case NSRightArrowFunctionKey: return "→"
        case NSHomeFunctionKey: return "↖"
        case NSEndFunctionKey: return "↘"
        case NSPageUpFunctionKey: return "⇞"
        case NSPageDownFunctionKey: return "⇟"
        case NSDeleteFunctionKey: return "⌦"
        case NSF1FunctionKey...NSF35FunctionKey: return "F\(value - NSF1FunctionKey + 1)"
        case 0x09: return "⇥"
        case 0x0D, 0x03: return "↩"
        case 0x1B: return "⎋"
        case 0x20: return "Space"
        case 0x7F, 0x08: return "⌫"
        default: return key.uppercased()
        }
    }

    var isFunctionKey: Bool {
        guard let value = key.unicodeScalars.first.map({ Int($0.value) }) else { return false }
        return (NSF1FunctionKey...NSF35FunctionKey).contains(value)
    }

    var isArrow: Bool {
        guard let value = key.unicodeScalars.first.map({ Int($0.value) }) else { return false }
        return [NSUpArrowFunctionKey, NSDownArrowFunctionKey, NSLeftArrowFunctionKey, NSRightArrowFunctionKey].contains(value)
    }

    /// Why macOS or text editing needs this combination, or nil when Tuff may use it.
    var systemUse: String? {
        let m = flags
        let commandOrControl = !m.intersection([.command, .control]).isEmpty
        if isFunctionKey {
            return nil
        }
        if !commandOrControl {
            if m.contains(.option) { return "⌥ with a key types a special character or moves through text. Add ⌘ or ⌃." }
            return "A shortcut needs ⌘, ⌃ or ⌥ (or an F-key), or it would get in the way of typing."
        }
        if isArrow {
            if m == [.command] || m == [.command, .shift] { return "\(text) moves through or selects text." }
            if m == [.control] || m == [.control, .shift] { return "\(text) is a Mission Control shortcut." }
            return nil
        }
        if let reason = Self.reserved[self] { return "\(text) is used by \(reason)." }
        // Text fields take Emacs-style keys: ⌃A start of line, ⌃K delete to end, and so on.
        if m == [.control], "abdefhklnoptvy".contains(key) { return "\(text) moves through or edits text." }
        return nil
    }

    private static func combo(_ key: String, _ flags: NSEvent.ModifierFlags) -> KeyCombo { KeyCombo(key: key, flags: flags) }

    private static let reserved: [KeyCombo: String] = {
        var table: [KeyCombo: String] = [:]
        let text = "text editing"
        for key in ["c", "v", "x", "a", "z"] { table[combo(key, .command)] = text }
        table[combo("z", [.command, .shift])] = text
        table[combo("v", [.command, .option, .shift])] = text
        table[combo("\u{7F}", .command)] = text
        table[combo("\u{7F}", .option)] = text
        table[combo("q", .command)] = "Quit"
        table[combo("h", .command)] = "Hide"
        table[combo("h", [.command, .option])] = "Hide Others"
        table[combo("m", .command)] = "Minimize"
        table[combo("\t", .command)] = "macOS to switch apps"
        table[combo("\t", [.command, .shift])] = "macOS to switch apps"
        table[combo("`", .command)] = "macOS to switch windows"
        table[combo("`", [.command, .shift])] = "macOS to switch windows"
        table[combo(" ", .command)] = "Spotlight"
        table[combo(" ", [.command, .option])] = "Spotlight"
        table[combo(" ", .control)] = "macOS to switch input sources"
        table[combo(" ", [.control, .option])] = "macOS to switch input sources"
        table[combo(" ", [.control, .command])] = "macOS for emoji and symbols"
        for key in ["3", "4", "5", "6"] { table[combo(key, [.command, .shift])] = "macOS for screenshots" }
        table[combo("\u{1B}", [.command, .option])] = "macOS for Force Quit"
        table[combo("q", [.command, .control])] = "macOS to lock the screen"
        table[combo("d", [.command, .option])] = "macOS to show or hide the Dock"
        table[combo("f", [.command, .control])] = "Enter Full Screen"
        return table
    }()
}

/// The shortcuts the user changed, by command (`MenuShortcuts.id`). `KeyCombo.none` takes a
/// command's shortcut away.
struct ShortcutSettings: Codable, Equatable {
    var overrides: [String: KeyCombo] = [:]

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        overrides = (try? c.decodeIfPresent([String: KeyCombo].self, forKey: .overrides)) ?? [:]
    }
}

/// The menu commands and their shortcuts, defaults and the user's changes, without the menus
/// themselves (so it can be tested).
struct ShortcutTable {
    /// Each command's shortcuts as the menu was built (some have two: ⌘T and ⌘N for New Tab).
    var defaults: [String: [KeyCombo]] = [:]
    var overrides: [String: KeyCombo] = [:]

    /// What a command answers to now. A default another command was given is left out, so a
    /// combination never belongs to two commands (an imported or older settings file).
    func effective(_ id: String) -> [KeyCombo] {
        if let override = overrides[id] { return override.isNone ? [] : [override] }
        let taken = Set(overrides.filter { $0.key != id && !$0.value.isNone }.values)
        return (defaults[id] ?? []).filter { !taken.contains($0) }
    }

    /// The command that answers to a combination now.
    func owner(of combo: KeyCombo, except id: String? = nil) -> String? {
        for key in Set(defaults.keys).union(overrides.keys).sorted() where key != id {
            if effective(key).contains(combo) { return key }
        }
        return nil
    }

    func isChanged(_ id: String) -> Bool { overrides[id] != nil }

    /// Gives `combo` to `id`, taking it from the command that has it (which keeps its other
    /// shortcut if it had two). Giving a command its own default puts it back.
    mutating func assign(_ combo: KeyCombo, to id: String) {
        if !combo.isNone, let other = owner(of: combo, except: id) {
            let rest = effective(other).filter { $0 != combo }
            overrides[other] = rest.first ?? KeyCombo.none
        }
        if (defaults[id] ?? []) == [combo] || (combo.isNone && (defaults[id] ?? []).isEmpty) {
            overrides[id] = nil
        } else {
            overrides[id] = combo
        }
    }

    mutating func reset(_ id: String) { overrides[id] = nil }
}

/// The menu bar is where Tuff's shortcuts live. This keeps a note of every command's own
/// shortcuts as `MainMenu` built them, puts the user's changes (Settings → Shortcuts) on the
/// items, and answers "what is the shortcut for this command" for the tooltips, hints and
/// command bar rows that spell one out.
enum MenuShortcuts {
    struct Command: Identifiable {
        let id: String
        let title: String
        /// The top-level menu it is in ("File").
        let menu: String
        /// Tuff's own command; the others (Copy, Hide, Minimize…) belong to macOS.
        let customizable: Bool
    }

    private struct Original {
        let key: String
        let modifiers: NSEvent.ModifierFlags
        let hidden: Bool
    }

    /// In menu order.
    private(set) static var commands: [Command] = []
    private(set) static var table = ShortcutTable()
    private static var items: [String: [NSMenuItem]] = [:]
    private static var originals: [ObjectIdentifier: Original] = [:]
    /// The combinations of the commands a focused page may not take (`reservedIDs`).
    private(set) static var reserved: Set<KeyCombo> = []
    /// Whether one of them has ⇧, so a shifted key needs a second look.
    private static var reservedHasShift = false

    /// Browser commands a page must not take (Chrome reserves the same): new tab, address,
    /// close, reopen, new window / space / folder, next / previous tab, quit. Whatever
    /// combination the user gives them.
    static let reservedIDs: Set<String> = [
        "newTab:", "openLocation:", "closeTab:", "reopenClosedTab:", "newIncognitoWindow:",
        "newSpace:", "newFolder:", "nextTab:", "previousTab:", "terminate:",
    ]

    static func id(_ action: Selector, tag: Int = 0) -> String {
        NSStringFromSelector(action) + (tag == 0 ? "" : "#\(tag)")
    }

    /// Notes the menu's commands and their own shortcuts, then puts the user's on.
    static func adopt(_ menu: NSMenu, owner: AnyObject) {
        commands = []
        items = [:]
        originals = [:]
        var defaults: [String: [KeyCombo]] = [:]
        func walk(_ menu: NSMenu, top: String) {
            for item in menu.items where !item.isSeparatorItem {
                if let submenu = item.submenu {
                    if submenu !== NSApp?.servicesMenu { walk(submenu, top: top) }
                    continue
                }
                guard let action = item.action, item.representedObject == nil else { continue }
                let id = id(action, tag: item.tag)
                let combo = KeyCombo(item)
                let own = item.target === owner
                if items[id] == nil {
                    // Commands without a shortcut are listed only when they're Tuff's.
                    guard own || !combo.isNone else { continue }
                    commands.append(Command(id: id, title: item.title, menu: top, customizable: own))
                }
                items[id, default: []].append(item)
                originals[ObjectIdentifier(item)] = Original(key: item.keyEquivalent, modifiers: item.keyEquivalentModifierMask, hidden: item.isHidden)
                if !combo.isNone, !(defaults[id] ?? []).contains(combo) { defaults[id, default: []].append(combo) }
            }
        }
        for top in menu.items {
            if let submenu = top.submenu { walk(submenu, top: top.title) }
        }
        table.defaults = defaults
        apply(AppSettings.shared.shortcuts.overrides)
    }

    /// Puts the shortcuts on the menu items. Changed commands lose their other shortcut and the
    /// extra items that carried it (the second "Next Tab", the hidden ⌘N).
    static func apply(_ overrides: [String: KeyCombo]) {
        // Only Tuff's own commands, and never a combination macOS, typing or a fixed command
        // needs (Settings refuses those; an imported settings file might not).
        let fixed = Set(commands.filter { !$0.customizable }.flatMap { table.defaults[$0.id] ?? [] })
        table.overrides = overrides.filter { id, combo in
            commands.contains { $0.id == id && $0.customizable }
                && (combo.isNone || (combo.systemUse == nil && !fixed.contains(combo)))
        }
        for (id, list) in items {
            let changed = table.isChanged(id)
            let combos = table.effective(id)
            let primary = list.firstIndex { originals[ObjectIdentifier($0)]?.hidden == false } ?? 0
            for (index, item) in list.enumerated() {
                guard let original = originals[ObjectIdentifier(item)] else { continue }
                let combo: KeyCombo?
                if changed {
                    combo = index == primary ? combos.first : nil
                    item.isHidden = index == primary ? original.hidden : true
                } else {
                    let own = KeyCombo(key: original.key, flags: original.modifiers)
                    combo = combos.contains(own) ? own : nil
                    item.isHidden = original.hidden
                }
                item.keyEquivalent = combo?.key ?? ""
                item.keyEquivalentModifierMask = combo?.flags ?? []
                // A recorded key is already the one on the user's keyboard; AppKit mustn't
                // move it again as it does for the US-layout defaults.
                item.allowsAutomaticKeyEquivalentLocalization = !changed
            }
        }
        reserved = Set(reservedIDs.flatMap { table.effective($0) })
        reservedHasShift = reserved.contains { $0.flags.contains(.shift) }
    }

    /// Whether a key press is one of the reserved commands' shortcuts (see `reservedIDs`).
    /// On the key-press path while a page has focus: two set lookups at most.
    static func isReserved(_ event: NSEvent, modifiers: NSEvent.ModifierFlags) -> Bool {
        let key = event.keyCode == 48 ? "\t" : (event.charactersIgnoringModifiers?.lowercased() ?? "")
        if reserved.contains(KeyCombo(key: key, flags: modifiers)) { return true }
        // ⇧ changes the character of most keys (⇧⌘2 gives "@"): look at the key without it.
        guard reservedHasShift, modifiers.contains(.shift), event.keyCode != 48,
              let base = event.characters(byApplyingModifiers: modifiers.intersection(.command))?.lowercased(),
              base != key else { return false }
        return reserved.contains(KeyCombo(key: base, flags: modifiers))
    }

    // MARK: Reading

    /// The command's shortcut now, as "⌥⌘R", or "" when it has none. Reads the settings, so a
    /// SwiftUI view showing it is redrawn when the user changes it.
    static func text(_ action: Selector, tag: Int = 0) -> String {
        _ = AppSettings.shared.shortcuts
        let combos = table.effective(id(action, tag: tag))
        // Zoom In answers to ⌘= and ⌘+; people call it ⌘+.
        return (combos.first { $0.key == "+" } ?? combos.first)?.text ?? ""
    }

    /// The same, or nil when it has none.
    static func keys(_ action: Selector, tag: Int = 0) -> String? {
        let keys = text(action, tag: tag)
        return keys.isEmpty ? nil : keys
    }

    /// "Title  ⌘T", or just the title when the command has no shortcut: for tooltips.
    static func help(_ title: String, _ action: Selector, tag: Int = 0) -> String {
        let keys = text(action, tag: tag)
        return keys.isEmpty ? title : "\(title)  \(keys)"
    }

    /// A numbered command's nine shortcuts as one, "⌃1–9", when they still follow on from
    /// each other; "" when the user has changed them apart.
    static func numberedText(_ action: Selector) -> String {
        let combos = (1...9).map { table.effective(id(action, tag: $0)).first }
        _ = AppSettings.shared.shortcuts
        guard let first = combos[0], first.key == "1" else { return "" }
        for (index, combo) in combos.enumerated() where combo != KeyCombo(key: "\(index + 1)", flags: first.flags) { return "" }
        return KeyCombo(key: "1", flags: first.flags).text + "–9"
    }

    static func help(_ title: String, numbered action: Selector) -> String {
        let keys = numberedText(action)
        return keys.isEmpty ? title : "\(title)  \(keys)"
    }

    /// The command that answers to a combination, if any.
    static func command(using combo: KeyCombo, except id: String? = nil) -> Command? {
        guard let owner = table.owner(of: combo, except: id) else { return nil }
        return commands.first { $0.id == owner }
    }

    /// An extension command (`commands` API) that answers to the combination: "Name: Title".
    static func extensionCommand(using combo: KeyCombo) -> String? {
        for (_, context) in ExtensionManager.shared.contexts {
            for command in context.commands {
                guard let key = command.activationKey, !key.isEmpty,
                      KeyCombo(key: key, flags: command.modifierFlags) == combo else { continue }
                let name = context.webExtension.displayName ?? "An extension"
                return command.title.isEmpty ? name : "\(name) (\(command.title))"
            }
        }
        return nil
    }
}

extension NSMenuItem {
    /// The item's shortcut as key caps: ["⌥", "⌘", "R"].
    var shortcutCaps: [String] { KeyCombo(self).caps }
}
