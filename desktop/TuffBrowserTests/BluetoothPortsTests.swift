import IOBluetooth
import WebKit
import XCTest
@testable import Tuff

/// Web Serial over Bluetooth (`Web/Devices/BluetoothPorts.swift`), with a `PretendPorts` in place of the Mac's paired devices.
@MainActor
final class BluetoothPortsTests: XCTestCase {
    private var printer = PretendPorts()
    private let choose = PageDevices.shared.choose
    private let loader = Loader()
    private var asked: [DeviceChooser.Request] = []
    private let site = DevicePermissions.Site(origin: "https://ports.example", profileID: nil, incognito: true)

    private final class Loader: NSObject, WKNavigationDelegate {
        var done: (() -> Void)?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?() }
    }

    override func setUp() async throws {
        printer = PretendPorts()
        BluetoothPorts.source = printer
        DeviceRegistry.shared.lookForBluetoothPorts()
        // Picks the first Bluetooth port the card would list.
        PageDevices.shared.choose = { [unowned self] request, _ in
            asked.append(request)
            return request.options(from: DeviceRegistry.shared.attached(.serial)).first { $0[0].bluetooth != nil } ?? []
        }
        PageDevices.shared.isUserAskingOverride = { _ in true }
    }

    override func tearDown() async throws {
        PageDevices.shared.choose = choose
        PageDevices.shared.isUserAskingOverride = nil
        DevicePermissions.shared.forgetIncognito()
        printer.isPaired = false
    }

    private func page() async -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        PageDevices.install(into: configuration.userContentController)
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 200), configuration: configuration)
        view.navigationDelegate = loader
        await withCheckedContinuation { continuation in
            loader.done = { [loader] in loader.done = nil; continuation.resume() }
            view.loadHTMLString("<p>x", baseURL: URL(string: "https://ports.example/"))
        }
        return view
    }

    private func run(_ view: WKWebView, _ script: String) async throws -> String {
        let start = """
        const tried = async f => { try { return await f(); } catch (e) { return e.name + ':' + e.message; } };
        const pick = () => navigator.serial.requestPort({ filters: [{ bluetoothServiceClassId: 0x1101 }] });
        const say = async (p, s) => { const w = p.writable.getWriter(); await w.write(new TextEncoder().encode(s)); await w.close(); };
        const hear = async (p, n) => { const r = p.readable.getReader(); let s = ''; while (s.length < n) { const { value, done } = await r.read(); if (done) break; s += new TextDecoder().decode(value); } r.releaseLock(); return s; };

        """
        let result = try await view.callAsyncJavaScript(start + script, arguments: [:], in: nil, contentWorld: .page)
        return result as? String ?? "\(String(describing: result))"
    }

    func testWhichPortsASiteIsShown() {
        let ports = BluetoothPorts.shared.attached()
        XCTAssertEqual(ports.count, 2)
        XCTAssertEqual(ports.map(\.id), BluetoothPorts.shared.attached().map(\.id), "a port keeps its ID")
        func shown(_ filters: [[String: Any]], _ services: Set<String> = []) -> [String?] {
            DeviceChooser.Request(kind: .serial, site: site, filters: filters.map(DeviceFilter.init), services: services)
                .options(from: ports).map { $0[0].bluetooth?.service }
        }
        let standard = BluetoothPort.standardService, own = PretendPorts.service
        XCTAssertEqual(shown([]), [], "macOS has a port of its own for it")
        XCTAssertEqual(shown([["vendorId": 1]]), [])
        XCTAssertEqual(shown([["service": standard]]), [standard])
        XCTAssertEqual(shown([["service": own]]), [], "only the standard one goes without saying")
        XCTAssertEqual(shown([["service": own]], [own]), [own])
        XCTAssertEqual(shown([], [own]), [standard, own])
        XCTAssertEqual(shown([["vendorId": 1]], [own]), [])
    }

    /// How a device describes itself, made up here: nothing turns to the Mac's Bluetooth.
    func testReadsAServiceRecord() throws {
        func record(_ kinds: NSObject, channel: Int?) throws -> IOBluetoothSDPServiceRecord {
            let l2cap = [Data([1, 0])] as NSArray, rfcomm = channel.map { [Data([0, 3]), NSNumber(value: $0)] as NSArray }
            let parts: [NSNumber: IOBluetoothSDPDataElement] = [
                1: IOBluetoothSDPDataElement(elementValue: kinds), 4: IOBluetoothSDPDataElement(elementValue: [l2cap, rfcomm].compactMap { $0 } as NSArray),
            ]
            return try XCTUnwrap(IOBluetoothSDPServiceRecord(serviceDictionary: parts, device: nil))
        }
        let own = Data([0x6E, 0x40, 0, 1, 0xB5, 0xA3, 0xF3, 0x93, 0xE0, 0xA9, 0xE5, 0x0E, 0x24, 0xDC, 0xCA, 0x9E]), standard = Data([0x11, 1])
        let both = try record([own, standard] as NSArray, channel: 7)
        XCTAssertEqual(PairedPorts.channel(of: both), 7)
        XCTAssertEqual(PairedPorts.kinds(of: both), ["6e400001-b5a3-f393-e0a9-e50e24dcca9e", BluetoothPort.standardService])
        let single = try record(standard as NSData, channel: nil)
        XCTAssertNil(PairedPorts.channel(of: single), "not a stream")
        XCTAssertEqual(PairedPorts.kinds(of: single), [BluetoothPort.standardService])
    }

    func testWhatAPageMayAskFor() async throws {
        let view = await page()
        let said = try await run(view, """
        const ask = o => tried(() => navigator.serial.requestPort(o));
        return [await ask({ filters: [{ bluetoothServiceClassId: 0x1101, usbVendorId: 1 }] }), await ask({ filters: [{ bluetoothServiceClassId: 'serial_port' }] }),
          await ask({ allowedBluetoothServiceClassIds: ['BEEF'] }), await ask({ filters: [{}] }),
          JSON.stringify((await navigator.serial.requestPort({ filters: [{ bluetoothServiceClassId: 0xbeef }], allowedBluetoothServiceClassIds: ['\(PretendPorts.service)'] })).getInfo())].join('\\n');
        """)
        XCTAssertEqual(said, """
        TypeError:A filter cannot specify both bluetoothServiceClassId and usbVendorId or usbProductId.
        TypeError:Invalid Bluetooth service class ID filter value.
        TypeError:Invalid Bluetooth service class ID value.
        TypeError:A filter must provide a property to filter by.
        {"bluetoothServiceClassId":"\(PretendPorts.service)"}
        """)
        XCTAssertEqual(asked.count, 1)
    }

    func testAPageTalksToAPort() async throws {
        let view = await page()
        let said = try await run(view, """
        const port = await pick(), out = [port.connected, (await navigator.serial.getPorts())[0] === port], heard = [];
        navigator.serial.onconnect = e => heard.push('on', e.port === port);
        navigator.serial.ondisconnect = () => heard.push('off');
        await port.open({ baudRate: 9600 });
        await say(port, 'one');
        out.push(await hear(port, 6), port.connected, Object.values(await port.getSignals()).join(), await port.setSignals({ dataTerminalReady: true }));
        await say(port, 'x'.repeat(250));
        out.push((await hear(port, 259)).replace(/x+/g, m => m.length));
        await port.close();
        await port.open({ baudRate: 9600 });
        await say(port, 'two');
        out.push(await hear(port, 6));
        await port.close();
        while (heard.filter(h => h === 'off').length < 2) await new Promise(r => setTimeout(r, 5));
        out.push(port.connected, (await navigator.serial.getPorts())[0] === port);
        return out.concat(heard).join('|');
        """)
        XCTAssertEqual(said, "false|true|re:one|true|false,false,false,false||re:100re:100re:50|re:two|false|true|on|true|off|on|true|off")
        XCTAssertEqual(printer.channel?.isClosed, true)
    }

    func testTheDeviceHangsUp() async throws {
        let view = await page()
        let opened = try await run(view, "window.port = await pick(); await port.open({ baudRate: 9600 }); return 'open'")
        XCTAssertEqual(opened, "open")
        XCTAssertTrue(PageDevices.isConnected(view))
        // What it said last still arrives.
        printer.channel?.onData?(Data("bye".utf8))
        printer.channel?.onClose?()
        let ended = try await run(view, "return await hear(port, 3) + await tried(() => hear(port, 1)) + (await tried(() => port.close())) + await tried(() => port.open({ baudRate: 1 }))")
        XCTAssertEqual(ended, "byeNetworkError:The device has been lost.undefinedundefined")
    }

    func testAStuckDeviceCanBeLeft() async throws {
        let view = await page()
        printer.isStuck = true
        let left = try await run(view, """
        const port = await pick(); await port.open({ baudRate: 9600 });
        const w = port.writable.getWriter(); w.write(new Uint8Array(100000)).catch(() => {});
        await new Promise(r => setTimeout(r, 30));
        const ended = tried(() => w.abort()); w.releaseLock(); await ended;
        await port.close();
        return String(await tried(() => port.open({ baudRate: 9600 })));
        """)
        XCTAssertEqual(left, "undefined", "hung up, so it can be opened again")
        let other = await page()
        let taken = try await run(other, "return await tried(async () => (await pick()).open({ baudRate: 9600 }))")
        XCTAssertEqual(taken, "NetworkError:Failed to open serial port.")
        PageDevices.pageGone(view)
        try await Task.sleep(for: .milliseconds(50))
        let free = try await run(other, "return String(await tried(async () => (await pick()).open({ baudRate: 9600 })))")
        XCTAssertEqual(free, "undefined")
    }

    /// Nothing is lost or mixed up when much more is said than the page has read.
    func testAPageSlowToRead() async throws {
        let view = await page()
        _ = try await run(view, "window.port = await pick(); await port.open({ baudRate: 9600 }); return ''")
        for start in 0..<200 { printer.channel?.onData?(Data((0..<16384).map { UInt8(truncatingIfNeeded: $0 / 7 + start) })) }
        let read = try await run(view, """
        const r = port.readable.getReader(); let at = 0, wrong = 0;
        while (at < 200 * 16384) for (const b of (await r.read()).value) { if (b !== ((((at % 16384) / 7 | 0) + (at / 16384 | 0)) & 255)) wrong++; at++; }
        r.releaseLock(); await port.close(); return at + ',' + wrong;
        """)
        XCTAssertEqual(read, "3276800,0")
    }

    func testAnswersAreKeptByAddressAndService() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ports-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let permissions = DevicePermissions(file: file), home = DevicePermissions.Site(origin: "https://ports.example", profileID: nil, incognito: false)
        let ports = BluetoothPorts.shared.attached()
        XCTAssertFalse(permissions.hasBluetoothPort(home))
        permissions.grant(home, ports[0])
        let reread = DevicePermissions(file: file)
        XCTAssertTrue(reread.allows(home, ports[0]))
        XCTAssertFalse(reread.allows(home, ports[1]), "another service of the same device")
        XCTAssertTrue(reread.hasBluetoothPort(home))
        permissions.deviceGone(ports[0])
        XCTAssertTrue(permissions.allows(home, ports[0]))
        permissions.revoke(home, ports[0])
        XCTAssertFalse(permissions.hasBluetoothPort(home))
    }
}
