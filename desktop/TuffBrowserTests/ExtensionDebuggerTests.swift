import JavaScriptCore
import WebKit
import XCTest
@testable import Tuff

/// What the user picks on the card as an extension is added.
final class ExtensionInstallChoicesTests: XCTestCase {
    private func record() -> ExtensionRecord {
        ExtensionRecord(id: "a", source: .unpacked, storeID: nil, name: "A", version: "1", enabled: true, path: nil, grantedPermissions: [], grantedHosts: [])
    }

    func testOnlyRelevantExtensionsAreAsked() {
        XCTAssertNil(ExtensionInstallChoices(manifest: ["permissions": ["tabs"]], existing: nil).card)
        let agent = ExtensionInstallChoices(manifest: ["permissions": ["debugger"], "side_panel": ["default_path": "p.html"]], existing: nil)
        XCTAssertEqual(agent.trust, .ask)
        XCTAssertEqual(agent.keepsWorking, true)
        let panel = ExtensionInstallChoices(manifest: ["side_panel": ["default_path": "p.html"]], existing: nil)
        XCTAssertNil(panel.trust)
        XCTAssertEqual(panel.keepsWorking, true)
    }

    func testChoicesSurviveAnUpdate() {
        var old = record()
        old.trust = .full
        old.panelKeepsWorking = false
        let updated = ExtensionManager.preservingState(of: old, into: record())
        XCTAssertEqual(updated.trust, .full)
        XCTAssertEqual(updated.panelKeepsWorking, false)
        // Added again by hand, with the card answered differently.
        let choices = ExtensionInstallChoices(manifest: ["permissions": ["debugger"], "side_panel": ["default_path": "p.html"]], existing: old)
        XCTAssertEqual(choices.trust, .full)
        choices.trust = .limited
        choices.keepsWorking = true
        var new = record()
        choices.apply(to: &new)
        let again = ExtensionManager.preservingState(of: old, into: new)
        XCTAssertEqual(again.trust, .limited)
        XCTAssertEqual(again.panelKeepsWorking, true)
    }
}

/// What extensions that drive the browser (`chrome.debugger`) are told, and which tabs they reach.
final class ExtensionDebuggerTests: XCTestCase {
    /// Two windows and an Incognito one, each with a tab at the same place in its window.
    private func makeShim() throws -> JSContext {
        let js = try XCTUnwrap(JSContext())
        js.evaluateScript("""
        var globalThis = this, location = { protocol:'webkit-extension:', href:'webkit-extension://ext/bg.html' };
        var calls = [], result, failure;
        var tabs = [{ id:10, windowId:5, index:0 }, { id:20, windowId:7, index:0 }, { id:30, windowId:6, index:0, incognito:true }];
        var chrome = {
          runtime: { id:'ext', getManifest:()=>({permissions:['debugger','tabs']}), getURL:p=>'webkit-extension://ext/'+p },
          windows: { getAll:async()=>[{id:5},{id:6,incognito:true},{id:7}] },
          tabs: {
            get:async id=>tabs.find(t=>t.id===id), query:async q=>tabs.filter(t=>!q.windowId || t.windowId===q.windowId),
            create:async opts=>{
              calls.push(opts);
              const value = opts.url.includes('getTargets') ? [{ id:'target-'+opts.windowId, tabIndex:0, attached:false }] : null;
              throw Error('__tuff_api__:'+JSON.stringify({value}));
            }
          }
        };
        var browser = chrome;
        """)
        js.evaluateScript(ExtensionCompat.shim)
        return js
    }

    private func run(_ call: String, in js: JSContext) {
        js.evaluateScript("result = failure = undefined; calls = []; \(call).then(r=>{result=r;}).catch(e=>{failure=String(e);});")
    }

    func testAttachHandsOverTheTabInAnyWindow() throws {
        let js = try makeShim()
        for (tab, window) in [(10, 5), (20, 7)] {
            run("chrome.debugger.attach({tabId:\(tab)}, '1.3')", in: js)
            XCTAssertTrue(js.evaluateScript("!failure && calls.length===1")!.toBool(), "\(js.evaluateScript("failure")!)")
            XCTAssertTrue(js.evaluateScript("calls[0].openerTabId===\(tab) && calls[0].windowId===\(window)")!.toBool())
        }
        run("chrome.debugger.attach({tabId:30}, '1.3')", in: js)
        XCTAssertEqual(js.evaluateScript("failure")?.toString(), "Error: No tab with given id 30.")
        XCTAssertEqual(js.evaluateScript("calls.length")?.toInt32(), 0)
    }

    func testTargetsAreOfEveryWindowButIncognito() throws {
        let js = try makeShim()
        run("chrome.debugger.getTargets()", in: js)
        XCTAssertEqual(js.evaluateScript("JSON.stringify(result.map(t=>[t.id,t.tabId]))")?.toString(), #"[["target-5",10],["target-7",20]]"#)
        run("chrome.debugger.sendCommand({targetId:'target-7'}, 'Page.enable')", in: js)
        XCTAssertTrue(js.evaluateScript("!failure && decodeURIComponent(calls.at(-1).url).includes('\"tabId\":20')")!.toBool())
    }

    /// WebKit fails when the window in front is of another type; Chrome gives the last one that fits.
    func testLastFocusedNormalWindowBehindAPopup() throws {
        let js = try XCTUnwrap(JSContext())
        js.evaluateScript("""
        var globalThis = this, location = { protocol:'webkit-extension:', href:'webkit-extension://ext/bg.html' };
        var result, failure;
        var chrome = {
          runtime: { id:'ext', getManifest:()=>({permissions:[]}), getURL:p=>'webkit-extension://ext/'+p },
          windows: {
            getAll:async o=>[{id:5,type:'normal'},{id:9,type:'popup'},{id:7,type:'normal'}].filter(w=>!o||!o.windowTypes||o.windowTypes.includes(w.type)),
            getLastFocused:async o=>{ if (o && o.windowTypes && !o.windowTypes.includes('popup')) throw Error('Window does not match'); return {id:9,type:'popup'}; }
          },
          tabs: { create:async o=>{ throw Error('__tuff_api__:'+JSON.stringify({value:{5:3,7:1}[o.windowId]})); } }
        };
        var browser = chrome;
        """)
        js.evaluateScript(ExtensionCompat.shim)
        run("chrome.windows.getLastFocused({windowTypes:['normal']})", in: js)
        XCTAssertTrue(js.evaluateScript("!failure && result.id===7")!.toBool(), "\(js.evaluateScript("failure")!)")
        run("chrome.windows.getLastFocused()", in: js)
        XCTAssertTrue(js.evaluateScript("!failure && result.id===9")!.toBool())
        run("chrome.windows.getLastFocused({windowTypes:['panel']})", in: js)
        XCTAssertEqual(js.evaluateScript("failure")?.toString(), "Error: Window does not match")
    }

    @MainActor
    func testTargetInfosHaveOtherWindowsTabs() {
        let other = BrowserState.makeWindow(from: .shared), hidden = BrowserState.makeIncognito()
        let tab = other.newTab(url: nil, select: true), secret = hidden.newTab(url: nil, select: true)
        defer { tab.tearDown(); secret.tearDown() }
        let ids = ExtensionDebugger.shared.targetInfos().compactMap { $0["targetId"] as? String }
        XCTAssertTrue(ids.contains(tab.id.uuidString))
        XCTAssertFalse(ids.contains(secret.id.uuidString))
    }
}
