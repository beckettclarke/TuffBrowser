import AppKit
import XCTest
@testable import Tuff

/// Customisable keyboard shortcuts (`App/MenuShortcuts.swift`).
final class MenuShortcutsTests: XCTestCase {
    private func combo(_ key: String, _ flags: NSEvent.ModifierFlags) -> KeyCombo { KeyCombo(key: key, flags: flags) }

    func testCapsAndCapitals() {
        XCTAssertEqual(combo("r", [.command, .option]).text, "⌥⌘R")
        XCTAssertEqual(combo("T", .command), combo("t", [.command, .shift]))
        XCTAssertEqual(combo("\t", .control).text, "⌃⇥")
        XCTAssertEqual(combo(String(UnicodeScalar(UInt16(NSLeftArrowFunctionKey))!), [.command, .option]).text, "⌥⌘←")
        XCTAssertEqual(combo(String(UnicodeScalar(UInt16(NSF5FunctionKey))!), []).text, "F5")
        XCTAssertTrue(KeyCombo.none.isNone)
        XCTAssertEqual(KeyCombo.none.text, "")
    }

    func testRefusesWhatMacOSAndTypingNeed() {
        for refused in [
            combo("c", .command), combo("v", .command), combo("x", .command), combo("a", .command), combo("z", .command),
            combo("q", .command), combo("h", .command), combo("\t", .command), combo(" ", .command),
            combo("k", []), combo("k", .shift), combo("k", .option), combo("k", [.option, .shift]),
            combo("a", .control), combo("e", .control),
            combo(String(UnicodeScalar(UInt16(NSLeftArrowFunctionKey))!), .command),
            combo(String(UnicodeScalar(UInt16(NSRightArrowFunctionKey))!), .control),
            combo("4", [.command, .shift]),
        ] {
            XCTAssertNotNil(refused.systemUse, refused.text)
        }
        for allowed in [
            combo("k", .command), combo("j", [.command, .shift]), combo("g", .control), combo("t", [.command, .option]),
            combo(String(UnicodeScalar(UInt16(NSLeftArrowFunctionKey))!), [.command, .option]),
            combo(String(UnicodeScalar(UInt16(NSF5FunctionKey))!), []),
            combo("2", [.command, .shift]),
        ] {
            XCTAssertNil(allowed.systemUse, allowed.text)
        }
    }

    func testRecordsTheKeyNotTheShiftedCharacter() throws {
        func event(_ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags) -> NSEvent? {
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code
            )
        }
        // On the US layout (the test Mac's): ⇧⌘2 is "2" with ⇧, ⌥⌘R is "r" (not "®").
        let shifted = try XCTUnwrap(event(19, "@", [.command, .shift]).flatMap(KeyCombo.init(event:)))
        XCTAssertEqual(shifted, combo("2", [.command, .shift]))
        let option = try XCTUnwrap(event(15, "®", [.command, .option]).flatMap(KeyCombo.init(event:)))
        XCTAssertEqual(option, combo("r", [.command, .option]))
        let tab = try XCTUnwrap(event(48, "\t", [.control, .shift]).flatMap(KeyCombo.init(event:)))
        XCTAssertEqual(tab, combo("\t", [.control, .shift]))
    }

    func testAssignMovesAndKeepsTheOtherShortcut() {
        var table = ShortcutTable()
        table.defaults = [
            "newTab:": [combo("t", .command), combo("n", .command)],
            "togglePin:": [combo("d", .command)],
            "bookmarkPage:": [combo("d", [.command, .shift])],
            "pasteAndGo:": [],
        ]
        // Taking New Tab's second key leaves it its first.
        table.assign(combo("n", .command), to: "pasteAndGo:")
        XCTAssertEqual(table.effective("pasteAndGo:"), [combo("n", .command)])
        XCTAssertEqual(table.effective("newTab:"), [combo("t", .command)])
        XCTAssertEqual(table.owner(of: combo("n", .command)), "pasteAndGo:")

        // Taking Pin Tab's only key leaves it none.
        table.assign(combo("d", .command), to: "bookmarkPage:")
        XCTAssertEqual(table.effective("bookmarkPage:"), [combo("d", .command)])
        XCTAssertEqual(table.effective("togglePin:"), [])
        XCTAssertTrue(table.isChanged("togglePin:"))

        // Putting one back.
        table.reset("bookmarkPage:")
        XCTAssertEqual(table.effective("bookmarkPage:"), [combo("d", [.command, .shift])])

        // Giving a command its own default is the same as putting it back.
        table.assign(combo("d", .command), to: "togglePin:")
        XCTAssertFalse(table.isChanged("togglePin:"))

        // Clearing.
        table.assign(.none, to: "newTab:")
        XCTAssertEqual(table.effective("newTab:"), [])
        XCTAssertNil(table.owner(of: combo("t", .command)))
    }

    /// A default another command was given (an imported settings file) isn't kept by both.
    func testDefaultTakenByAnotherOverrideIsDropped() {
        var table = ShortcutTable()
        table.defaults = ["a:": [combo("k", .command)], "b:": [combo("j", .command)]]
        table.overrides = ["b:": combo("k", .command)]
        XCTAssertEqual(table.effective("a:"), [])
        XCTAssertEqual(table.owner(of: combo("k", .command)), "b:")
    }

    func testApplyChangesTheMenuAndReservedKeys() {
        final class Target: NSObject {
            @objc func newTab(_ sender: Any?) {}
            @objc func nextTab(_ sender: Any?) {}
            @objc func togglePin(_ sender: Any?) {}
        }
        let target = Target()
        let menu = NSMenu()
        let file = NSMenu(title: "File")
        func item(_ title: String, _ action: Selector, _ key: String, _ flags: NSEvent.ModifierFlags, hidden: Bool = false) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = flags
            item.target = target
            item.isHidden = hidden
            file.addItem(item)
            return item
        }
        let newTab = item("New Tab", #selector(Target.newTab(_:)), "t", .command)
        let newTabN = item("New Tab", #selector(Target.newTab(_:)), "n", .command, hidden: true)
        let next = item("Next Tab", #selector(Target.nextTab(_:)), "\t", .control)
        let nextArrow = item("Next Tab", #selector(Target.nextTab(_:)), String(UnicodeScalar(UInt16(NSDownArrowFunctionKey))!), [.command, .option])
        let pin = item("Pin Tab", #selector(Target.togglePin(_:)), "d", .command)
        let holder = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        holder.submenu = file
        menu.addItem(holder)

        MenuShortcuts.adopt(menu, owner: target)
        defer {
            // Put the app's own menu back for the tests after this one.
            if let main = NSApp.mainMenu, let owner = NSApp.delegate { MenuShortcuts.adopt(main, owner: owner) }
        }
        MenuShortcuts.apply([:])
        XCTAssertEqual(MenuShortcuts.commands.map(\.id), ["newTab:", "nextTab:", "togglePin:"])
        XCTAssertTrue(MenuShortcuts.reserved.contains(combo("t", .command)))

        MenuShortcuts.apply(["newTab:": combo("k", [.command, .shift]), "nextTab:": combo("j", .control)])
        XCTAssertEqual(KeyCombo(newTab), combo("k", [.command, .shift]))
        XCTAssertEqual(newTabN.keyEquivalent, "")
        XCTAssertFalse(newTab.allowsAutomaticKeyEquivalentLocalization)
        XCTAssertEqual(KeyCombo(next), combo("j", .control))
        XCTAssertTrue(nextArrow.isHidden)
        XCTAssertEqual(nextArrow.keyEquivalent, "")
        XCTAssertEqual(KeyCombo(pin), combo("d", .command))
        // The reserving moved with the command: ⌘T is the page's now, ⇧⌘K isn't.
        XCTAssertFalse(MenuShortcuts.reserved.contains(combo("t", .command)))
        XCTAssertTrue(MenuShortcuts.reserved.contains(combo("k", [.command, .shift])))

        // A combination typing needs, from an imported settings file, is left out.
        MenuShortcuts.apply(["newTab:": combo("c", .command)])
        XCTAssertEqual(KeyCombo(newTab), combo("t", .command))

        MenuShortcuts.apply([:])
        XCTAssertEqual(KeyCombo(newTab), combo("t", .command))
        XCTAssertEqual(KeyCombo(newTabN), combo("n", .command))
        XCTAssertTrue(newTabN.isHidden)
        XCTAssertFalse(nextArrow.isHidden)
        XCTAssertTrue(newTab.allowsAutomaticKeyEquivalentLocalization)
    }

    func testSettingsDecodeWithoutTheGroup() throws {
        let decoded = try JSONDecoder().decode(ShortcutSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(decoded.overrides, [:])
        var settings = ShortcutSettings()
        settings.overrides["newTab:"] = combo("k", .command)
        settings.overrides["togglePin:"] = KeyCombo.none
        let again = try JSONDecoder().decode(ShortcutSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(again, settings)
    }
}
