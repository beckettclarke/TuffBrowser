import Network
import WebKit
import XCTest
@testable import Tuff

/// Web Serial, WebHID and WebUSB (`Web/Devices`).
final class PageDevicesTests: XCTestCase {
    // MARK: HID descriptors

    /// QMK's raw HID interface, as VIA and NuPhyIO talk to: 32 bytes each way, no report IDs.
    private let rawHID = Data([
        0x06, 0x60, 0xFF, 0x09, 0x61, 0xA1, 0x01, 0x09, 0x62, 0x15, 0x00, 0x26, 0xFF, 0x00, 0x95, 0x20, 0x75, 0x08, 0x81, 0x02,
        0x09, 0x63, 0x15, 0x00, 0x26, 0xFF, 0x00, 0x95, 0x20, 0x75, 0x08, 0x91, 0x02, 0xC0,
    ])
    /// A keyboard (report 1) and a vendor channel (report 5: in, out, feature) on one interface.
    private let mixed = Data([
        0x05, 0x01, 0x09, 0x06, 0xA1, 0x01, 0x85, 0x01, 0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01,
        0x95, 0x08, 0x81, 0x02, 0xC0,
        0x06, 0x00, 0xFF, 0x09, 0x01, 0xA1, 0x01, 0x85, 0x05, 0x09, 0x02, 0x75, 0x08, 0x95, 0x3F, 0x81, 0x02, 0x09, 0x03, 0x91,
        0x02, 0x09, 0x04, 0xB1, 0x02, 0xC0,
    ])

    func testReadsAVendorDescriptor() throws {
        let collection = try XCTUnwrap(HIDReportDescriptor.parse(rawHID).first)
        XCTAssertEqual([collection.usagePage, collection.usage, collection.type], [0xFF60, 0x61, 1])
        XCTAssertEqual(collection.inputReports.map(\.id), [0])
        let item = try XCTUnwrap(collection.outputReports.first?.items.first)
        XCTAssertEqual(item.usages, [0xFF60_0063])
        XCTAssertEqual([item.reportSize, item.reportCount, item.logicalMinimum, item.logicalMaximum], [8, 32, 0, 255])
        XCTAssertEqual(item.forPage["isArray"] as? Bool, false)
        XCTAssertEqual(item.forPage["isAbsolute"] as? Bool, true)
        XCTAssertEqual(item.forPage["unitSystem"] as? String, "none")
    }

    func testKeystrokesStayOutOfReach() {
        let access = HIDAccess(vendorID: 0x19F5, productID: 1, collections: HIDReportDescriptor.parse(mixed))
        XCTAssertEqual(access.collections.map(\.usagePage), [0xFF00], "the page isn't told about the keyboard")
        XCTAssertTrue(access.numbered)
        XCTAssertFalse(access.allows(.input, id: 1), "keys")
        XCTAssertTrue(access.allows(.input, id: 5))
        XCTAssertTrue(access.allows(.output, id: 5))
        XCTAssertTrue(access.allows(.feature, id: 5))
        XCTAssertFalse(access.allows(.output, id: 9), "a report the device doesn't have")
    }

    func testSecurityKeysAndBlockedReports() {
        let fido = Data([0x06, 0xD0, 0xF1, 0x09, 0x01, 0xA1, 0x01, 0x09, 0x20, 0x75, 0x08, 0x95, 0x40, 0x81, 0x02, 0xC0])
        XCTAssertEqual(HIDAccess(vendorID: 1, productID: 1, collections: HIDReportDescriptor.parse(fido)).collections.isEmpty, true)
        // A keyboard collection nested inside a vendor top-level collection must still be blocked.
        let nestedKeyboard = Data([
            0x06, 0x00, 0xFF, 0x09, 0x01, 0xA1, 0x01, // Vendor top-level collection
            0x05, 0x01, 0x09, 0x06, 0xA1, 0x02,       // Nested Keyboard collection
            0x85, 0x01, 0x75, 0x08, 0x95, 0x08, 0x81, 0x02,
            0xC0,
            0x06, 0x00, 0xFF, 0x85, 0x05, 0x09, 0x02, 0x75, 0x08, 0x95, 0x10, 0x81, 0x02,
            0xC0,
        ])
        let nestedAccess = HIDAccess(vendorID: 1, productID: 1, collections: HIDReportDescriptor.parse(nestedKeyboard))
        XCTAssertFalse(nestedAccess.allows(.input, id: 1), "nested keyboard report stays blocked")
        XCTAssertTrue(nestedAccess.allows(.input, id: 5), "open vendor report stays allowed")
        XCTAssertEqual(nestedAccess.reportLength(.input, id: 5), 16)
        XCTAssertTrue(nestedAccess.collections.first?.children.isEmpty == true, "nested keyboard child is pruned")

        // Local usages bind to the Usage Page active when the local item is parsed (HID 1.11 §6.2.2.8).
        let switchedPage = Data([
            0x05, 0x01, 0x09, 0x06,       // Usage Page (Generic Desktop), Usage (Keyboard)
            0x06, 0x00, 0xFF, 0xA1, 0x01, // Switch Usage Page to Vendor before Collection
            0x85, 0x02, 0x75, 0x08, 0x95, 0x08, 0x81, 0x02,
            0xC0,
        ])
        let switchedAccess = HIDAccess(vendorID: 1, productID: 1, collections: HIDReportDescriptor.parse(switchedPage))
        XCTAssertTrue(switchedAccess.collections.isEmpty, "switching Usage Page before Collection cannot bypass keyboard block")
        XCTAssertFalse(switchedAccess.allows(.input, id: 2))
        let channel = HIDReportDescriptor.parse(mixed)
        let jabra = HIDAccess(vendorID: 0x0B0E, productID: 1, collections: channel)
        XCTAssertEqual(jabra.collections.count, 1)
        XCTAssertFalse(jabra.allows(.output, id: 5))
        XCTAssertTrue(jabra.allows(.input, id: 5))
        XCTAssertTrue(HIDAccess(vendorID: 0x1D50, productID: 0x60FC, collections: channel).collections.isEmpty)
    }

    func testDamagedDescriptorsAreSurvived() {
        for length in 0...mixed.count { _ = HIDReportDescriptor.parse(mixed.prefix(length)) }
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<2000 {
            let bytes = (0..<Int.random(in: 0..<80)).map { _ in UInt8.random(in: 0...255, using: &generator) }
            let collections = HIDReportDescriptor.parse(Data(bytes))
            _ = HIDAccess(vendorID: 1, productID: 1, collections: collections).collections.map(\.forPage)
        }
        XCTAssertTrue(HIDReportDescriptor.parse(Data(repeating: 0xA1, count: 5000)).count <= 1, "endless nesting")
    }

    // MARK: Choosing and remembering

    private func device(
        _ id: UInt64, _ kind: DeviceKind = .serial, physical: UInt64? = nil, vendor: Int? = 0x0483, product: Int? = 0x5740,
        serial: String? = "flip", path: String = "/dev/cu.test", descriptor: Data? = nil
    ) -> AttachedDevice {
        AttachedDevice(
            id: id, kind: kind, physicalID: physical ?? id, vendorID: vendor, productID: product, serialNumber: serial,
            name: "Device \(id)", path: path,
            access: descriptor.map { HIDAccess(vendorID: vendor ?? 0, productID: product ?? 0, collections: HIDReportDescriptor.parse($0)) }
        )
    }

    @MainActor
    func testFiltersAndGrouping() {
        let site = DevicePermissions.Site(origin: "https://a.example", profileID: nil, incognito: false)
        let raw = device(1, .hid, physical: 9, descriptor: rawHID), extra = device(2, .hid, physical: 9, descriptor: mixed)
        let other = device(3, .hid, vendor: 7, descriptor: rawHID)
        func ids(_ filters: [DeviceFilter], without: [DeviceFilter] = []) -> [[UInt64]] {
            DeviceChooser.Request(kind: .hid, site: site, filters: filters, exclusions: without)
                .options(from: [raw, extra, other]).map { $0.map(\.id) }
        }
        XCTAssertEqual(ids([]), [[1, 2], [3]], "a keyboard's interfaces are one choice")
        XCTAssertEqual(ids([DeviceFilter(usagePage: 0xFF60, usage: 0x61)]), [[1], [3]])
        XCTAssertEqual(ids([DeviceFilter(vendorID: 0x0483, productID: 0x5740)]), [[1, 2]])
        XCTAssertEqual(ids([], without: [DeviceFilter(vendorID: 7)]), [[1, 2]])
        XCTAssertEqual(ids([], without: [DeviceFilter(usagePage: 0xFF00)]), [[3]], "excluding one interface excludes the whole physical HID device")
        XCTAssertEqual(ids([DeviceFilter(usagePage: 1, usage: 6)]), [], "a keyboard can't be asked for")
        XCTAssertFalse(DeviceFilter(["service": "x"]).matches(device(4)))
    }

    func testAnswersAreKeptPerSiteProfileAndDevice() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("devices-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let home = UUID(), work = UUID()
        func site(_ origin: String, _ profile: UUID?, incognito: Bool = false) -> DevicePermissions.Site {
            DevicePermissions.Site(origin: origin, profileID: profile, incognito: incognito)
        }
        let mine = site("https://a.example", home), flipper = device(1), nameless = device(2, serial: nil)
        let permissions = DevicePermissions(file: file)
        permissions.grant(mine, flipper)
        permissions.grant(mine, nameless)
        XCTAssertTrue(permissions.allows(mine, device(50)), "the same device plugged in again")
        XCTAssertFalse(permissions.allows(mine, device(51, serial: "another")))
        XCTAssertFalse(permissions.allows(site("https://b.example", home), flipper))
        XCTAssertFalse(permissions.allows(site("https://a.example", work), flipper))
        XCTAssertFalse(permissions.allows(site("https://a.example", nil, incognito: true), flipper))
        XCTAssertEqual(permissions.list(origin: "https://a.example", profileID: home).map(\.remembered), [true, false])

        // Without a serial number, only until it's unplugged.
        XCTAssertTrue(permissions.allows(mine, nameless))
        permissions.deviceGone(nameless)
        XCTAssertFalse(permissions.allows(mine, nameless))

        let incognito = site("https://a.example", nil, incognito: true)
        permissions.grant(incognito, flipper)
        XCTAssertTrue(permissions.allows(incognito, flipper))
        let reread = DevicePermissions(file: file)
        XCTAssertEqual(reread.saved, permissions.saved)
        XCTAssertEqual(reread.saved.count, 1, "nothing of Incognito's on disk")
        XCTAssertFalse(reread.allows(incognito, flipper))

        permissions.forgetIncognito()
        XCTAssertFalse(permissions.allows(incognito, flipper))
        permissions.removeAll(for: home)
        XCTAssertFalse(permissions.allows(mine, flipper))
        XCTAssertEqual(DevicePermissions(file: file).saved, [])
    }

    // MARK: In a page, with a terminal in place of the hardware

    /// The device's end of a pseudo-terminal: answers each line with `re:<line>`.
    private final class Hardware {
        let end: Int32
        let path: String
        private(set) var heard = Data()
        private var source: DispatchSourceRead?
        var answers = true

        init() throws {
            var device: Int32 = 0, page: Int32 = 0
            var name = [CChar](repeating: 0, count: 128)
            guard openpty(&device, &page, &name, nil, nil) == 0 else { throw POSIXError(.ENXIO) }
            end = device
            path = String(cString: name)
            var raw = termios()
            tcgetattr(page, &raw)
            cfmakeraw(&raw)
            tcsetattr(page, TCSANOW, &raw)
            spare = page
            let source = DispatchSource.makeReadSource(fileDescriptor: device, queue: .main)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                var buffer = [UInt8](repeating: 0, count: 4096)
                let count = read(device, &buffer, buffer.count)
                guard count > 0 else { return }
                heard.append(contentsOf: buffer[0..<count])
                if answers { say(Data("re:".utf8) + buffer[0..<count]) }
            }
            source.resume()
            self.source = source
        }
        /// Keeps the terminal alive between openings.
        private let spare: Int32

        func say(_ data: Data) { _ = data.withUnsafeBytes { Darwin.write(end, $0.baseAddress, data.count) } }
        /// Stops listening, as a crashed device does.
        func pause() {
            source?.cancel()
            source = nil
        }
        func stop() {
            source?.cancel()
            close(spare)
            close(end)
        }
    }

    private final class Loader: NSObject, WKNavigationDelegate {
        var done: (() -> Void)?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?() }
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { PageDevices.pageGone(webView) }
        func webView(
            _ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
        ) {
            FramePolicy.note(response.response, in: webView)
            decisionHandler(.allow)
        }
    }

    private let loader = Loader()

    @MainActor
    private func page(_ url: String = "https://devices.example/tool/", policy: String? = nil, loading: Bool = false) async -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        PageDevices.install(into: configuration.userContentController)
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 200), configuration: configuration)
        view.navigationDelegate = loader
        await withCheckedContinuation { continuation in
            loader.done = { [loader] in loader.done = nil; continuation.resume() }
            if loading, let url = URL(string: url) {
                view.load(URLRequest(url: url))
                return
            }
            let head = policy.map { "<meta http-equiv='Content-Security-Policy' content=\"\($0)\">" } ?? ""
            view.loadHTMLString(head + "<p>x", baseURL: URL(string: url))
        }
        return view
    }

    @MainActor
    private func run(_ view: WKWebView, _ script: String) async throws -> String {
        let result = try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
        return result as? String ?? "\(String(describing: result))"
    }

    /// Adds the terminal as a port already allowed for the page's (Incognito-like) site.
    @MainActor
    private func attach(_ hardware: Hardware, id: UInt64) -> AttachedDevice {
        let port = device(id, path: hardware.path)
        _ = DeviceRegistry.shared.attached(.serial)
        DeviceRegistry.shared.addStandIn(port)
        DevicePermissions.shared.grant(.init(origin: "https://devices.example", profileID: nil, incognito: true), port)
        return port
    }

    @MainActor
    func testAPageTalksToASerialPort() async throws {
        let hardware = try Hardware()
        let port = attach(hardware, id: 9001)
        defer { DeviceRegistry.shared.removeStandIn(port.id); hardware.stop() }
        let view = await page()
        let talked = try await run(view, """
        const out = [], text = new TextDecoder(), say = async (p, s) => { const w = p.writable.getWriter(); await w.write(new TextEncoder().encode(s).buffer); await w.close(); };
        const port = (await navigator.serial.getPorts())[0];
        out.push((await navigator.serial.getPorts())[0] === port, JSON.stringify(port.getInfo()), port instanceof SerialPort, port.readable === null);
        await port.open({ baudRate: 1 });
        try { await port.open({ baudRate: 9600 }); } catch (e) { out.push(e.name + ':' + e.message); }
        const hear = async reader => { let s = ''; while (!s.endsWith('\\n')) s += text.decode((await reader.read()).value); return s.trim(); };
        await say(port, 'one\\n');
        let reader = port.readable.getReader();
        out.push(await hear(reader));
        await reader.cancel(); reader.releaseLock();
        await say(port, 'two\\n');
        reader = port.readable.getReader();
        out.push(await hear(reader));
        try { await port.close(); } catch (e) { out.push(e.name); }
        await reader.cancel(); reader.releaseLock();
        await port.close();
        out.push(port.readable === null, port.writable === null);
        try { await port.close(); } catch (e) { out.push(e.message); }
        await port.open({ baudRate: 115200 });
        await port.close();
        return out.join('|');
        """)
        XCTAssertEqual(talked, "true|{\"usbVendorId\":1155,\"usbProductId\":22336}|true|true|InvalidStateError:The port is already open.|re:one|re:two|TypeError|true|true|The port is already closed.")
        XCTAssertFalse(PageDevices.isConnected(view))
    }

    @MainActor
    func testAWorkerTalksToASerialPort() async throws {
        let hardware = try Hardware()
        let port = attach(hardware, id: 9002)
        defer { DeviceRegistry.shared.removeStandIn(port.id); hardware.stop() }
        // A worker needs a script on the page's own site, so this one is served.
        let server = try WorkerSite(script: """
        const home = self.location.pathname;
        self.onmessage = async e => {
          if (e.data !== 'go') { self.postMessage('stray ' + JSON.stringify(e.data)); return; }
          const port = (await navigator.serial.getPorts())[0];
          await port.open({ baudRate: 230400 });
          const w = port.writable.getWriter(); await w.write(new Uint8Array([104, 105, 10])); await w.close();
          const r = port.readable.getReader(); let s = '';
          while (!s.endsWith('\\n')) s += new TextDecoder().decode((await r.read()).value);
          await r.cancel(); r.releaseLock(); await port.close();
          const near = await (await fetch('near.txt')).text();
          self.postMessage([home, typeof navigator.serial.requestPort, s.trim(), near].join('|'));
        };
        """)
        defer { server.stop() }
        DevicePermissions.shared.grant(.init(origin: server.origin, profileID: nil, incognito: true), port)
        let view = await page(server.origin + "/tool/")
        for options in ["undefined", "{ type: 'module' }"] {
            let said = try await run(view, """
            const native = Worker;
            await navigator.serial.getPorts();
            const worker = new Worker('work.js', \(options));
            const said = new Promise((resolve, reject) => { worker.onmessage = e => resolve(e.data); worker.onerror = e => reject(new Error(e.message)); });
            worker.postMessage('go');
            const s = await said; worker.terminate();
            return s;
            """)
            XCTAssertEqual(said, "/tool/work.js|undefined|re:hi|near", options)
        }
        XCTAssertFalse(PageDevices.isConnected(view))
    }

    /// A policy that refuses blob: workers leaves the page's own worker as it was.
    @MainActor
    func testAStrictPolicyKeepsItsWorkers() async throws {
        let server = try WorkerSite(script: "/* navigator.serial */ self.onmessage = () => self.postMessage('serial' in navigator);")
        defer { server.stop() }
        let view = await page(server.origin + "/tool/", policy: "worker-src 'self'")
        let said = try await run(view, """
        await navigator.serial.getPorts();
        await new Promise(r => setTimeout(r, 300));
        const worker = new Worker('work.js');
        const said = new Promise((resolve, reject) => { worker.onmessage = e => resolve(String(e.data)); worker.onerror = e => reject(new Error('no worker')); });
        worker.postMessage('go');
        return await said;
        """)
        XCTAssertEqual(said, "false")
    }

    @MainActor
    func testUnpluggingLeavingAndTakingBack() async throws {
        let hardware = try Hardware()
        var port = attach(hardware, id: 9003)
        defer { DeviceRegistry.shared.removeStandIn(port.id); hardware.stop() }
        let view = await page()
        let open = """
        window.heard = [];
        navigator.serial.addEventListener('disconnect', e => heard.push('gone ' + (e.target === window.port)));
        window.port = (await navigator.serial.getPorts())[0];
        await port.open({ baudRate: 9600 });
        window.reading = port.readable.getReader().read().catch(e => e.name + ':' + e.message);
        return 'open';
        """
        _ = try await run(view, open)
        XCTAssertTrue(PageDevices.isConnected(view))
        DeviceRegistry.shared.removeStandIn(port.id)
        let lost = try await run(view, """
        const error = await reading; await new Promise(r => setTimeout(r, 100));
        const readable = port.readable; await port.close();
        return [error, readable, heard.join(), (await navigator.serial.getPorts()).length].join('|');
        """)
        XCTAssertEqual(lost, "NetworkError:The device has been lost.||gone true|0")

        // Taken back in Settings: ends as if unplugged.
        port = attach(hardware, id: 9004)
        _ = try await run(view, open)
        DevicePermissions.shared.revoke(.init(origin: "https://devices.example", profileID: nil, incognito: true), port)
        let revoked = try await run(view, "return await reading")
        XCTAssertEqual(revoked, "NetworkError:The device has been lost.")

        // Leaving the page closes the port, so the next page can open it.
        _ = try await run(view, "await port.close(); return ''")
        DevicePermissions.shared.grant(.init(origin: "https://devices.example", profileID: nil, incognito: true), port)
        _ = try await run(view, open)
        PageDevices.pageGone(view)
        XCTAssertFalse(PageDevices.isConnected(view))
    }

    /// 1 MB each way arrives whole and in order, and a device that stops listening can be let go.
    @MainActor
    func testBulkAndStuckWrites() async throws {
        let hardware = try Hardware()
        hardware.answers = false
        let port = attach(hardware, id: 9005)
        defer { DeviceRegistry.shared.removeStandIn(port.id); hardware.stop() }
        let view = await page()
        let sent = try await run(view, """
        window.port = (await navigator.serial.getPorts())[0];
        await port.open({ baudRate: 9600 });
        const data = new Uint8Array(1 << 20).map((_, i) => (i * 7 + (i >> 8)) & 255);
        const w = port.writable.getWriter();
        for (let i = 0; i < data.length; i += 65536) await w.write(data.subarray(i, i + 65536));
        await w.close();
        return 'sent';
        """)
        XCTAssertEqual(sent, "sent")
        for _ in 0..<100 where hardware.heard.count < 1 << 20 { try await Task.sleep(for: .milliseconds(20)) }
        let expected = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 * 7 + ($0 >> 8)) })
        XCTAssertEqual(hardware.heard, expected)

        async let received = run(view, """
        const r = port.readable.getReader(); let n = 0, sum = 0;
        while (n < 1 << 20) { const { value } = await r.read(); for (const b of value) sum = (sum * 31 + b) >>> 0; n += value.length; }
        await r.cancel(); r.releaseLock(); return n + ' ' + sum;
        """)
        let end = hardware.end
        DispatchQueue.global().async {
            expected.withUnsafeBytes { raw in
                var at = 0
                while at < raw.count { let n = Darwin.write(end, raw.baseAddress! + at, min(raw.count - at, 1024)); if n <= 0 { break }; at += n }
            }
        }
        let sum = expected.reduce(UInt32(0)) { $0 &* 31 &+ UInt32($1) }
        let got = try await received
        XCTAssertEqual(got, "\(1 << 20) \(sum)")

        hardware.pause()
        let stuck = try await run(view, """
        const w = port.writable.getWriter();
        const writing = w.write(new Uint8Array(1 << 20)).then(() => 'wrote', e => e.name);
        await new Promise(r => setTimeout(r, 200));
        await w.abort(); w.releaseLock();
        const outcome = await writing; await port.close();
        return outcome + ' ' + (port.writable === null);
        """)
        XCTAssertEqual(stuck, "AbortError true")
    }

    @MainActor
    func testAskingForAPort() async throws {
        let hardware = try Hardware()
        let port = device(9006, path: hardware.path)
        _ = DeviceRegistry.shared.attached(.serial)
        DeviceRegistry.shared.addStandIn(port)
        let choose = PageDevices.shared.choose
        defer { DeviceRegistry.shared.removeStandIn(port.id); PageDevices.shared.choose = choose; hardware.stop() }
        let view = await page()
        defer { PageDevices.shared.isUserAskingOverride = nil }
        let badFilters = try await run(view, """
        const out = [];
        for (const f of [() => navigator.serial.requestPort({ filters: [{ usbProductId: 1 }] }), () => navigator.serial.requestPort({ filters: [{}] }), () => navigator.hid.requestDevice(), () => new SerialPort()])
          try { await f(); out.push('fine'); } catch (e) { out.push(e.name); }
        return out.join();
        """)
        PageDevices.shared.isUserAskingOverride = { _ in false }
        // Spoofing `navigator.userActivation` or sending `active: true` directly must still be refused.
        let noGesture = try await run(view, """
        const out = [];
        Object.defineProperty(navigator, 'userActivation', { value: { isActive: true }, configurable: true });
        for (const f of [() => navigator.serial.requestPort(), () => navigator.hid.requestDevice({ filters: [] })])
          try { await f(); out.push('fine'); } catch (e) { out.push(e.name); }
        const raw = await webkit.messageHandlers.tuffDevices.postMessage({ op: 'serial.request', ctx: 'spoof', active: true, filters: [] });
        out.push(raw.error ? raw.error[0] : 'fine');
        return out.join();
        """)
        XCTAssertEqual(badFilters + "," + noGesture, "TypeError,TypeError,TypeError,TypeError,SecurityError,SecurityError,SecurityError")
        PageDevices.shared.isUserAskingOverride = { _ in true }

        PageDevices.shared.choose = { _, _ in [] }
        let none = try await run(view, "const d = await navigator.hid.requestDevice({ filters: [] }); return d.length + await navigator.serial.requestPort().catch(e => e.name + ':' + e.message)")
        XCTAssertEqual(none, "0NotFoundError:No port selected by the user.")

        PageDevices.shared.choose = { request, _ in request.options(from: DeviceRegistry.shared.attached(request.kind)).first { $0[0].id == 9006 } ?? [] }
        let picked = try await run(view, """
        const before = (await navigator.serial.getPorts()).length;
        const port = await navigator.serial.requestPort({ filters: [{ usbVendorId: 0x483, usbProductId: 0x5740 }] });
        return [before, (await navigator.serial.getPorts())[0] === port].join();
        """)
        XCTAssertEqual(picked, "0,true")
    }

    @MainActor
    func testSerialEdgeCasesAndDualPortIsolation() async throws {
        // Dual-port USB serial chip: granting port A must not grant or revoke port B.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dual-port-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let perms = DevicePermissions(file: file)
        let site = DevicePermissions.Site(origin: "https://a.example", profileID: nil, incognito: false)
        var portA = device(10, .serial, physical: 99, serial: "DUAL1", path: "/dev/cu.usbmodem101")
        portA.portID = "if0"
        var portB = device(11, .serial, physical: 99, serial: "DUAL1", path: "/dev/cu.usbmodem103")
        portB.portID = "if2"
        perms.grant(site, portA)
        XCTAssertTrue(perms.allows(site, portA))
        XCTAssertFalse(perms.allows(site, portB), "granting one port of a dual-UART chip must not grant the other")

        // Same for a serial-number-less dual-port adapter (passing grant).
        let namelessA = device(12, .serial, physical: 100, serial: nil, path: "/dev/cu.a")
        let namelessB = device(13, .serial, physical: 100, serial: nil, path: "/dev/cu.b")
        perms.grant(site, namelessA)
        XCTAssertTrue(perms.allows(site, namelessA))
        XCTAssertFalse(perms.allows(site, namelessB))

        // BYOB reader, locked-stream close preservation, immediate close->reopen, and forget->reopen.
        let hardware = try Hardware()
        let port = attach(hardware, id: 9012)
        defer { DeviceRegistry.shared.removeStandIn(port.id); hardware.stop() }
        let view = await page()
        let choose = PageDevices.shared.choose
        PageDevices.shared.isUserAskingOverride = { _ in true }
        PageDevices.shared.choose = { request, _ in request.options(from: DeviceRegistry.shared.attached(request.kind)).first { $0[0].id == 9012 } ?? [] }
        defer { PageDevices.shared.choose = choose; PageDevices.shared.isUserAskingOverride = nil }

        let result = try await run(view, """
        const out = [], dec = new TextDecoder();
        let port = (await navigator.serial.getPorts())[0];
        await port.open({ baudRate: 115200 });
        // Immediate close -> reopen must not race with TIOCEXCL.
        await port.close();
        await port.open({ baudRate: 9600 });
        // Locking writable and calling close() must not discard readable's buffered data.
        const w = port.writable.getWriter();
        await w.write(new TextEncoder().encode('keep\\n'));
        const r = port.readable;
        try { await port.close(); out.push('closed'); } catch (e) { out.push(e.name); }
        w.releaseLock();
        // BYOB reader receives the still-intact data.
        const byob = r.getReader({ mode: 'byob' });
        let text = '';
        while (!text.endsWith('\\n')) {
          const { value } = await byob.read(new Uint8Array(8));
          text += dec.decode(value);
        }
        out.push(text.trim());
        await byob.cancel(); byob.releaseLock();
        // Forget while open, then re-request and re-open without reloading the page.
        await port.forget();
        port = await navigator.serial.requestPort();
        await port.open({ baudRate: 115200 });
        await port.close();
        out.push('reopened');
        return out.join('|');
        """)
        XCTAssertEqual(result, "TypeError|re:keep|reopened")
        XCTAssertFalse(PageDevices.isConnected(view))
    }

    @MainActor
    func testOnlySecurePagesHaveIt() async throws {
        let secure = await page(), plain = await page("http://devices.example/")
        let look = "return ['serial' in navigator, 'hid' in navigator, 'usb' in navigator, typeof HIDDevice, String(Worker).includes('[native code]')].join()"
        let first = try await run(secure, look), second = try await run(plain, look)
        XCTAssertEqual(first, "true,true,true,function,true", "a page that doesn't use them keeps WebKit's Worker")
        XCTAssertEqual(second, "false,false,false,undefined,true")
    }

    // MARK: USB

    func testReadsAUSBDescriptor() throws {
        let configuration = try XCTUnwrap(USBConfiguration.parse(PretendPhone.descriptor, names: [0: "fastboot"]))
        XCTAssertEqual(configuration.value, 1)
        XCTAssertEqual(configuration.interfaces.map(\.number), [0, 1, 2])
        XCTAssertEqual(configuration.interfaces.map(\.isProtected), [false, true, false], "storage isn't a page's business")
        XCTAssertEqual(configuration.interfaces[2].alternates.map(\.setting), [0, 1])
        let fastboot = configuration.interfaces[0].alternates[0]
        XCTAssertEqual([fastboot.classCode, fastboot.subclassCode, fastboot.protocolCode], [0xFF, 0x42, 3])
        XCTAssertEqual(fastboot.endpoints.map(\.address), [0x81, 0x02])
        XCTAssertEqual(fastboot.endpoints.map(\.packetSize), [512, 512])
        XCTAssertEqual(fastboot.name, "fastboot")

        for length in 0...PretendPhone.descriptor.count { _ = USBConfiguration.parse(PretendPhone.descriptor.prefix(length)) }
        for _ in 0..<2000 {
            let bytes = [9, 2, 0, 0, 1, 1, 0, 0, 0] + (0..<Int.random(in: 0..<60)).map { _ in UInt8.random(in: 0...12) }
            _ = USBConfiguration.parse(Data(bytes))?.forPage
        }
        XCTAssertTrue(USBDescription.isBlocked(vendorID: 0x1050, productID: 0x0407), "a YubiKey")
        XCTAssertFalse(USBDescription.isBlocked(vendorID: 0x18D1, productID: 0x4EE0))
    }

    func testUSBFilters() {
        let phone = PretendPhone().device(id: 1)
        func fits(_ filter: [String: Any]) -> Bool { DeviceFilter(filter).matches(phone) }
        XCTAssertTrue(fits([:]))
        XCTAssertTrue(fits(["classCode": 0xFF, "subclassCode": 0x42, "protocolCode": 3]))
        XCTAssertFalse(fits(["classCode": 0xFF, "subclassCode": 0x42, "protocolCode": 1]), "ADB")
        XCTAssertTrue(fits(["vendorId": 0x18D1, "serialNumber": "PRETEND1"]))
        XCTAssertFalse(fits(["serialNumber": "other"]))
        XCTAssertFalse(DeviceFilter(["classCode": 0xFF]).matches(device(2)), "a serial port has no class")
    }

    @MainActor
    private func plugIn(_ phone: PretendPhone, id: UInt64, origin: String = "https://devices.example") -> AttachedDevice {
        let device = phone.device(id: id)
        _ = DeviceRegistry.shared.attached(.usb)
        DeviceRegistry.shared.addStandIn(device)
        DevicePermissions.shared.grant(.init(origin: origin, profileID: nil, incognito: true), device)
        return device
    }

    /// Opens the phone and talks fastboot, as the web flashers do.
    private let fastboot = """
    const text = new TextDecoder(), wait = ms => new Promise(r => setTimeout(r, ms));
    const fail = e => e.name + ':' + e.message;
    const open = async () => {
      window.phone = (await navigator.usb.getDevices())[0];
      await phone.open(); await phone.selectConfiguration(1); await phone.claimInterface(0);
    };
    const hear = async () => text.decode((await phone.transferIn(1, 64)).data);
    const ask = async command => { await phone.transferOut(2, new TextEncoder().encode(command)); return hear(); };

    """

    @MainActor
    func testAPageFlashesAPhone() async throws {
        let phone = PretendPhone(configured: nil)
        phone.refusesReset = true
        _ = plugIn(phone, id: 9101)
        defer { DeviceRegistry.shared.removeStandIn(9101); DeviceRegistry.shared.removeStandIn(10101) }
        let view = await page()
        let described = try await run(view, """
        const phone = (await navigator.usb.getDevices())[0], c = phone.configurations[0], i = c.interfaces[0], e = i.alternate.endpoints[0];
        return JSON.stringify([phone === (await navigator.usb.getDevices())[0], phone instanceof USBDevice, phone.opened, phone.configuration,
          phone.vendorId, phone.productName, phone.manufacturerName, phone.serialNumber, phone.usbVersionMajor, phone.usbVersionMinor, phone.deviceVersionSubminor,
          c.configurationValue, c.configurationName, c.interfaces.length, i.claimed, i.alternate === i.alternates[0], i.alternate.interfaceName,
          e.endpointNumber, e.direction, e.type, e.packetSize]);
        """)
        XCTAssertEqual(described, #"[true,true,false,null,6353,"Pretend Phone","Google","PRETEND1",2,1,4,1,null,3,false,true,"fastboot",1,"in","bulk",512]"#)

        let flashed = try await run(view, fastboot + """
        const out = [];
        await open();
        out.push(phone.opened, phone.configuration.interfaces[0].claimed, await phone.reset().catch(fail), await ask('getvar:product'));
        const image = new Uint8Array(3 << 20).map((_, i) => (i * 13 + (i >> 9)) & 255);
        out.push(await ask('download:' + image.length.toString(16).padStart(8, '0')));
        for (let i = 0; i < image.length; i += 16384) {
          const sent = await phone.transferOut(2, image.subarray(i, i + 16384));
          if (sent.status !== 'ok' || sent.bytesWritten !== 16384) throw new Error('short ' + sent.bytesWritten);
        }
        out.push(await hear(), await ask('flash:boot_a'), await hear());
        return out.join('|');
        """)
        XCTAssertEqual(flashed, "true|true|NetworkError:Unable to reset the device.|OKAYpretend|DATA00300000|OKAY|INFOwriting|OKAY")
        XCTAssertEqual(phone.flashed["boot_a"], Data((0..<(3 << 20)).map { UInt8(truncatingIfNeeded: $0 * 13 + ($0 >> 9)) }))
        XCTAssertTrue(PageDevices.isConnected(view))

        // It restarts: gone, then back as another device, which the page may use at once.
        DevicePermissions.shared.grant(.init(origin: "https://devices.example", profileID: nil, incognito: true), phone.device(id: 10101))
        _ = phone.device(id: 9101)
        let back = try await run(view, fastboot + """
        const old = phone, seen = [];
        navigator.usb.addEventListener('disconnect', e => seen.push('gone ' + (e.device === old)));
        const again = new Promise(r => navigator.usb.onconnect = e => r(e.device));
        seen.push(await ask('reboot-bootloader'));
        const waiting = old.transferIn(1, 64).catch(fail);
        const device = await again;
        seen.push(await waiting, old.opened, await old.open().catch(fail), device === old);
        await open();
        seen.push(phone === device, await ask('getvar:unlocked'));
        await phone.close();
        return seen.join('|');
        """)
        XCTAssertEqual(back, "OKAY|gone true|NotFoundError:The device was disconnected.|false|NotFoundError:The device was disconnected.|false|true|OKAYno")
        XCTAssertFalse(PageDevices.isConnected(view))
        XCTAssertFalse(phone.isInUse)
    }

    @MainActor
    func testUSBTransfersAndTheirEndings() async throws {
        let phone = PretendPhone()
        let device = plugIn(phone, id: 9102)
        defer { DeviceRegistry.shared.removeStandIn(9102) }
        let view = await page()
        let went = try await run(view, fastboot + """
        const out = [], vendor = { requestType: 'vendor', recipient: 'device', request: 0x51, value: 0x1234, index: 5 };
        out.push(await (window.phone = (await navigator.usb.getDevices())[0]).claimInterface(0).catch(fail));
        await open();
        out.push(new Uint8Array((await phone.controlTransferIn(vendor, 5)).data.buffer).join(' '));
        out.push((await phone.controlTransferOut(vendor, new Uint8Array(9))).bytesWritten, (await phone.controlTransferIn({ ...vendor, request: 1 }, 5)).status);
        out.push(await phone.controlTransferIn({ ...vendor, recipient: 'interface', index: 2 }, 5).catch(fail));
        out.push(await phone.transferIn(4, 8).catch(fail), await phone.transferIn(16, 8).catch(fail), await phone.claimInterface(9).catch(fail));
        // Another setting brings another endpoint.
        await phone.claimInterface(2); await phone.selectAlternateInterface(2, 1);
        out.push((await phone.transferIn(4, 8)).data.getUint8(0), phone.configuration.interfaces[2].alternate.alternateSetting);
        await phone.releaseInterface(2);
        out.push(await phone.transferIn(4, 8).catch(e => e.name));
        // Refused until the page clears it.
        const pending = phone.transferIn(1, 64);
        await phone.transferOut(2, new TextEncoder().encode('halt'));
        out.push((await pending).status, (await phone.transferIn(1, 64)).status);
        await phone.clearHalt('in', 1);
        out.push(await ask('getvar:product'));
        await phone.transferOut(2, new TextEncoder().encode('getvar:product'));
        out.push((await phone.transferIn(1, 4)).status);
        // Two at once are answered in order; letting go ends the one still waiting.
        const both = [hear(), hear()];
        await phone.transferOut(2, new TextEncoder().encode('getvar:slot-count')); await phone.transferOut(2, new TextEncoder().encode('getvar:secure'));
        out.push((await Promise.all(both)).join('+'));
        const last = phone.transferIn(1, 64).catch(fail);
        await phone.close();
        out.push(await last, phone.opened, phone.configuration.interfaces[0].claimed);
        return out.join('|');
        """)
        XCTAssertEqual(went, [
            "InvalidStateError:The device must be opened first.", "192 81 52 18 5", "9", "stall",
            "InvalidStateError:The specified interface has not been claimed.",
            "NotFoundError:The specified endpoint is not part of a claimed and selected alternate interface.",
            "IndexSizeError:The specified endpoint number is out of range.",
            "NotFoundError:The interface number provided is not supported by the device in its current configuration.",
            "7", "1", "NotFoundError", "stall", "stall", "OKAYpretend", "babble", "OKAY2+OKAYyes",
            "AbortError:The transfer was cancelled.", "false", "false",
        ].joined(separator: "|"))

        // Taken back in Settings: ends as if unplugged; re-granting in the same page opens cleanly.
        _ = try await run(view, fastboot + "await open(); window.reading = phone.transferIn(1, 64).catch(fail); return ''")
        let mine = DevicePermissions.Site(origin: "https://devices.example", profileID: nil, incognito: true)
        DevicePermissions.shared.revoke(mine, device)
        let revoked = try await run(view, "return await reading")
        XCTAssertEqual(revoked, "NotFoundError:The device was disconnected.")
        DevicePermissions.shared.grant(mine, device)
        let reopened = try await run(view, fastboot + "const prev = phone; await open(); const ok = (phone !== prev) + ':' + await ask('getvar:product'); await phone.close(); return ok;")
        XCTAssertEqual(reopened, "true:OKAYpretend")
        let next = await page()
        _ = try await run(next, fastboot + "await open(); return ''")
        XCTAssertTrue(phone.isInUse)
        PageDevices.pageGone(next)
        for _ in 0..<50 where phone.isInUse { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(phone.isInUse)
    }

    /// A reset sends the phone away and back under another ID; the page goes on as if it hadn't.
    @MainActor
    func testResettingAUSBDevice() async throws {
        let phone = PretendPhone()
        _ = plugIn(phone, id: 9107)
        defer { [9107, 10107, 11107].forEach { DeviceRegistry.shared.removeStandIn($0) } }
        let view = await page()
        let reset = try await run(view, fastboot + """
        const out = [], seen = [];
        navigator.usb.addEventListener('connect', () => seen.push('connect')); navigator.usb.addEventListener('disconnect', () => seen.push('disconnect'));
        await open(); await phone.claimInterface(2); await phone.selectAlternateInterface(2, 1);
        const resetting = phone.reset();
        out.push(await phone.transferIn(1, 8).catch(fail));
        await resetting;
        out.push(phone.opened, await ask('getvar:product'), (await phone.transferIn(4, 8)).data.getUint8(0));
        out.push((await navigator.usb.getDevices())[0] === phone, seen.length);
        await phone.reset(); out.push(await ask('getvar:product'));
        await phone.close(); await phone.open(); await phone.claimInterface(0); out.push(await ask('getvar:product'));
        await phone.close();
        return out.join('|');
        """)
        XCTAssertEqual(reset, "InvalidStateError:An operation that changes the device state is in progress.|true|OKAYpretend|7|true|0|OKAYpretend|OKAYpretend")
        XCTAssertFalse(phone.isInUse)
    }

    @MainActor
    func testIsochronousTransfersAndNames() async throws {
        _ = plugIn(PretendPhone(), id: 9108)
        defer { DeviceRegistry.shared.removeStandIn(9108) }
        let view = await page()
        let went = try await run(view, fastboot + """
        await open(); await phone.claimInterface(2); await phone.selectAlternateInterface(2, 1);
        const came = await phone.isochronousTransferIn(5, [4, 3]), out = [phone.configuration.configurationName, came.data.byteLength];
        out.push(came.packets.map(p => p.status + [...new Uint8Array(p.data.buffer, p.data.byteOffset, p.data.byteLength)]).join(' '), came instanceof USBIsochronousInTransferResult);
        out.push((await phone.isochronousTransferOut(6, new Uint8Array(6), [2, 4])).packets.map(p => p.status + p.bytesWritten).join(' '));
        out.push(await phone.isochronousTransferOut(6, new Uint8Array(6), [2]).catch(fail), await phone.transferIn(5, 8).catch(fail), await phone.isochronousTransferIn(1, [8]).catch(fail));
        out.push(await phone.isochronousTransferIn(1, []).catch(fail));
        out.push(await phone.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x51, value: 0, index: 0 }, new Uint8Array(65536)).catch(fail));
        await phone.close();
        return out.join('|');
        """)
        XCTAssertEqual(went, [
            "Everything", "7", "ok1,1,1 ok2,2", "true", "ok2 stall0", "DataError:The data buffer size must match the total packet length.",
            "SecurityError:The transfer was not allowed.", "SecurityError:The transfer was not allowed.",
            "SecurityError:The transfer was not allowed.", "DataError:The data buffer exceeded supported maximum size of 65535 bytes.",
        ].joined(separator: "|"))
    }

    // MARK: Frames

    /// Pages by path, at two addresses that are different sites and both count as secure.
    private final class Pages {
        private let listener: NWListener
        let port: UInt16

        init(_ pages: [String: (headers: String, body: String)]) throws {
            listener = try NWListener(using: .tcp, on: .any)
            let ready = DispatchSemaphore(value: 0)
            listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
            listener.newConnectionHandler = { connection in
                connection.start(queue: .global())
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, _, _ in
                    let path = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                    let page = pages[path] ?? ("", ""), length = page.body.utf8.count
                    let answer = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(length)\r\n\(page.headers)Connection: close\r\n\r\n\(page.body)"
                    connection.send(content: Data(answer.utf8), completion: .contentProcessed { _ in connection.cancel() })
                }
            }
            listener.start(queue: .global())
            guard ready.wait(timeout: .now() + 3) == .success, let port = listener.port?.rawValue else { throw URLError(.cannotConnectToHost) }
            self.port = port
        }

        func stop() { listener.cancel() }
    }

    @MainActor
    func testReadingFramePolicies() {
        let header = FramePolicy.header(#"camera=(), usb=(), serial=(self "https://a.example" "https://*.b.example"), hid=*;report-to=x, midi=self"#)
        XCTAssertEqual(header, [
            "usb": [], "serial": [.own, .origin("https://a.example"), .origin("https://*.b.example")], "hid": [.any], "midi": [.own],
        ])
        let allow = FramePolicy.attribute("camera; usb; serial 'self' https://a.example/x; hid *; midi 'none'")
        XCTAssertEqual(allow, ["usb": [.source], "serial": [.own, .origin("https://a.example")], "hid": [.any], "midi": []])
        func matches(_ origin: String) -> Bool { FramePolicy.matches(header["serial"] ?? [], origin, own: "https://me.example") }
        XCTAssertEqual(
            ["https://me.example", "https://x.b.example", "https://b.example", "https://xb.example", "http://x.b.example", "https://c.example"].map(matches),
            [true, true, false, false, false, false]
        )
    }

    /// Frames of the page's own site have the APIs, others only if the page says so, and what they get is the page's.
    @MainActor
    func testFrames() async throws {
        let look = "<script>navigator.usb.getDevices().then(d => d.length, e => e.name + ':' + e.message).then(r => top.postMessage([location.hash.slice(1), r], '*'))</script>"
        func frame(_ name: String, _ host: String = "", path: String = "/look", _ allow: String? = nil) -> String {
            "<iframe id=\(name) src='\(host)\(path)#\(name)' \(allow.map { "allow=\"\($0)\"" } ?? "")></iframe>"
        }
        let start = "<script>seen = {}; onmessage = e => { if (Array.isArray(e.data)) seen[e.data[0]] = e.data[1]; }</script>"
        // The other site's address needs the port, which is only known once the server is up.
        let other = "<script>document.querySelectorAll('template').forEach(t => t.outerHTML = t.innerHTML.replaceAll('OTHER', 'http://127.0.0.1:' + location.port))</script>"
        let pages = try Pages([
            "/look": ("", look),
            "/off": ("Permissions-Policy: usb=()\r\n", look),
            "/outer": ("", "<template>" + frame("nested", "OTHER", "usb") + "</template>" + other),
            "/": ("", start + "<template>" + [
                frame("same"), frame("other", "OTHER"), frame("allowed", "OTHER", "serial; usb"), frame("wrong", "OTHER", "usb https://x.example"),
                frame("own", "", "usb 'none'"), frame("off", path: "/off"), frame("outer", path: "/outer"),
            ].joined() + "</template>" + other),
            "/strict": ("Permissions-Policy: usb=(self)\r\n", start + "<template>" + frame("same") + frame("allowed", "OTHER", "usb") + "</template>" + other),
        ])
        defer { pages.stop() }
        let phone = PretendPhone(), site = "http://localhost:\(pages.port)"
        _ = plugIn(phone, id: 9109, origin: site)
        defer { DeviceRegistry.shared.removeStandIn(9109) }
        let no = "SecurityError:Access to the feature \"usb\" is disallowed by permissions policy."
        let report = """
        for (let i = 0; i < 100 && Object.keys(seen).length < count; i++) await new Promise(r => setTimeout(r, 50));
        return Object.keys(seen).sort().map(k => k + '=' + seen[k]).join('|');
        """
        let view = await page(site + "/", loading: true)
        let seen = try await run(view, "const count = 7;" + report)
        XCTAssertEqual(seen, "allowed=1|nested=1|off=\(no)|other=\(no)|own=\(no)|same=1|wrong=\(no)")

        // What a frame has open ends with it.
        _ = try await run(view, """
        const usb = document.getElementById('same').contentWindow.navigator.usb, phone = (await usb.getDevices())[0];
        await phone.open(); return '';
        """)
        XCTAssertTrue(phone.isInUse)
        _ = try await run(view, "document.getElementById('same').remove(); return ''")
        for _ in 0..<40 where phone.isInUse { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertFalse(phone.isInUse)

        let strict = await page(site + "/strict", loading: true)
        let few = try await run(strict, "const count = 2;" + report)
        XCTAssertEqual(few, "allowed=\(no)|same=1")
    }

    // MARK: Extensions

    /// An extension of these files, running, and a way to open its pages.
    @MainActor
    private func load(_ files: [String: String]) async throws -> (controller: WKWebExtensionController, context: WKWebExtensionContext, end: () -> Void) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("device-extension-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, text) in files { try text.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        let store = WKWebsiteDataStore.nonPersistent()
        let configuration = WKWebExtensionController.Configuration.nonPersistent()
        configuration.defaultWebsiteDataStore = store
        configuration.webViewConfiguration.websiteDataStore = store
        let controller = WKWebExtensionController(configuration: configuration)
        let context = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: folder))
        context.uniqueIdentifier = "devices"
        context.baseURL = try XCTUnwrap(URL(string: "webkit-extension://devices/"))
        try controller.load(context)
        return (controller, context, { try? controller.unload(context); try? FileManager.default.removeItem(at: folder) })
    }

    /// An extension's own pages have the APIs, and what a popup has open closes with it.
    @MainActor
    func testExtensionPages() async throws {
        let phone = PretendPhone()
        _ = plugIn(phone, id: 9110, origin: "webkit-extension://devices")
        defer { DeviceRegistry.shared.removeStandIn(9110) }
        let (_, context, end) = try await load([
            "manifest.json": #"{"manifest_version":3,"name":"Devices","version":"1.0"}"#, "page.html": "<!doctype html><title>x</title>",
        ])
        defer { end() }
        try await autoreleasepool { () -> Task<Void, Error> in
            Task { @MainActor in
                let configuration = ExtensionManager.extensionPageConfiguration(try XCTUnwrap(context.webViewConfiguration))
                let view = WKWebView(frame: .zero, configuration: configuration)
                view.navigationDelegate = loader
                await withCheckedContinuation { continuation in
                    loader.done = { [loader] in loader.done = nil; continuation.resume() }
                    view.load(URLRequest(url: context.baseURL.appendingPathComponent("page.html")))
                }
                let product = try await run(view, fastboot + "await open(); return [typeof navigator.serial, typeof navigator.hid, await ask('getvar:product')].join()")
                XCTAssertEqual(product, "object,object,OKAYpretend")
                XCTAssertTrue(phone.isInUse)
            }
        }.value
        for _ in 0..<100 where phone.isInUse { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(phone.isInUse)
    }

    /// An extension's service worker has HID and USB, by way of its relay page, and what it has open ends with it.
    @MainActor
    func testExtensionWorkers() async throws {
        let phone = PretendPhone()
        _ = plugIn(phone, id: 9111, origin: "webkit-extension://devices")
        defer { DeviceRegistry.shared.removeStandIn(9111) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("device-worker-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try #"{"manifest_version":3,"name":"Devices","version":"1.0","background":{"service_worker":"worker.js"}}"#
            .write(to: folder.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try (fastboot + """
        const results = new BroadcastChannel('results');
        const kinds = [typeof navigator.serial, typeof SerialPort, typeof navigator.usb.requestDevice, typeof navigator.hid.getDevices].join();
        open().then(() => ask('getvar:product')).catch(fail).then(answer => {
          results.onmessage = () => results.postMessage(kinds + '|' + answer);
          results.postMessage(kinds + '|' + answer);
        });
        """).replacingOccurrences(of: "window.phone", with: "self.phone")
            .write(to: folder.appendingPathComponent("worker.js"), atomically: true, encoding: .utf8)
        ExtensionCompat.patch(extensionAt: folder)
        ExtensionCompat.refresh(extensionAt: folder)
        let store = WKWebsiteDataStore.nonPersistent()
        let configuration = WKWebExtensionController.Configuration.nonPersistent()
        configuration.defaultWebsiteDataStore = store
        configuration.webViewConfiguration.websiteDataStore = store
        let controller = WKWebExtensionController(configuration: configuration)
        let context = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: folder))
        context.baseURL = try XCTUnwrap(URL(string: "webkit-extension://devices/"))
        try controller.load(context)
        var loaded = true
        defer { if loaded { try? controller.unload(context) } }

        // In Tuff the worker's own call starts it (`devices/start`).
        let relay = SocketRelay(configuration: context.webViewConfiguration, url: context.baseURL.appendingPathComponent(ExtensionCompat.socketRelayPage))
        let view = WKWebView(frame: .zero, configuration: ExtensionManager.extensionPageConfiguration(try XCTUnwrap(context.webViewConfiguration)))
        view.navigationDelegate = loader
        defer { relay.stop() }
        await withCheckedContinuation { continuation in
            loader.done = { [loader] in loader.done = nil; continuation.resume() }
            view.load(URLRequest(url: context.baseURL.appendingPathComponent("manifest.json")))
        }
        try await context.loadBackgroundContent()
        let answer = try await run(view, """
        const results = new BroadcastChannel('results');
        const answer = new Promise(done => { results.onmessage = e => done(e.data); });
        results.postMessage('?');
        return await Promise.race([answer, new Promise(r => setTimeout(() => r('nothing'), 8000))]);
        """)
        XCTAssertEqual(answer, "undefined,undefined,undefined,function|OKAYpretend")
        XCTAssertTrue(phone.isInUse)
        if ProcessInfo.processInfo.environment["TUFF_SLOW_TESTS"] == "1" {
            // WebKit stops an idle worker after half a minute, but not one using a device.
            try await Task.sleep(for: .seconds(42))
            XCTAssertTrue(phone.isInUse)
        }
        try controller.unload(context)
        loaded = false
        for _ in 0..<100 where phone.isInUse { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(phone.isInUse)
    }

    /// The script's checks are in the page's reach: past them, Tuff still says no.
    @MainActor
    func testWhatAUSBPageMayNotDo() async throws {
        _ = plugIn(PretendPhone(), id: 9103)
        defer { DeviceRegistry.shared.removeStandIn(9103) }
        let view = await page()
        let refused = try await run(view, """
        const say = async (op, more) => { const r = await webkit.messageHandlers.tuffDevices.postMessage({ op: 'usb.' + op, ctx: 'mine', ...more }); return r.error ? r.error[0] : 'fine'; };
        const id = (await webkit.messageHandlers.tuffDevices.postMessage({ op: 'usb.list', ctx: 'mine' })).value[0].id, out = [];
        const control = { id, type: 'standard', recipient: 'device', request: 9, value: 1, index: 0 };
        out.push(await say('claim', { id, interface: 0 }), await say('open', { id }), await say('open', { id }));
        out.push(await say('claim', { id, interface: 1 }), await say('transfer', { id, endpoint: 0x83, length: 8 }), await say('transfer', { id, endpoint: 0x81, length: 8 }));
        out.push(await say('control', control), await say('control', { ...control, request: 0x51 }));
        out.push(await say('control', { ...control, request: 0x51, recipient: 'interface', index: 1 }), await say('control', { ...control, request: 0x51, recipient: 'endpoint', index: 0x83 }));
        out.push(await say('claim', { id, interface: 0 }), await say('transfer', { id, endpoint: 0x81, length: 1 << 26 }), await say('configure', { id, value: 7 }));
        // Negative control length must not trap; standard SET_INTERFACE and ENDPOINT_HALT must be refused.
        out.push(await say('control', { ...control, request: 0x51, length: -1 }));
        out.push(await say('control', { ...control, recipient: 'interface', request: 11, value: 0, index: 0 }));
        out.push(await say('control', { ...control, recipient: 'endpoint', request: 1, value: 0, index: 0x81 }));
        out.push(await say('open', { id: id + 1 }));
        return out.join();
        """)
        XCTAssertEqual(refused, "InvalidStateError,fine,SecurityError,SecurityError,SecurityError,SecurityError,SecurityError,fine,SecurityError,SecurityError,fine,SecurityError,NetworkError,SecurityError,SecurityError,SecurityError,TypeError")
        PageDevices.pageGone(view)
    }

    @MainActor
    func testAskingForAUSBDevice() async throws {
        let phone = PretendPhone().device(id: 9104)
        _ = DeviceRegistry.shared.attached(.usb)
        DeviceRegistry.shared.addStandIn(phone)
        let choose = PageDevices.shared.choose
        defer { DeviceRegistry.shared.removeStandIn(9104); PageDevices.shared.choose = choose }
        PageDevices.shared.choose = { request, _ in request.options(from: DeviceRegistry.shared.attached(request.kind)).first { $0[0].id == 9104 } ?? [] }
        let view = await page()
        let asked = try await run(view, """
        const out = [(await navigator.usb.getDevices()).length];
        for (const o of [undefined, { filters: [{ productId: 1 }] }, { filters: [{ classCode: 300 }] }, { filters: [{ classCode: 8, subclassCode: 9 }] }])
          await navigator.usb.requestDevice(o).then(() => out.push('fine'), e => out.push(e.name));
        const phone = await navigator.usb.requestDevice({ filters: [{ classCode: 255, subclassCode: 0x42, protocolCode: 3 }] });
        out.push(phone.productName, (await navigator.usb.getDevices())[0] === phone);
        await phone.forget();
        out.push((await navigator.usb.getDevices()).length);
        return out.join('|');
        """)
        XCTAssertEqual(asked, "0|TypeError|TypeError|TypeError|NotFoundError|Pretend Phone|true|0")
    }

    @MainActor
    func testAWorkerTalksToAUSBDevice() async throws {
        let server = try WorkerSite(script: """
        self.onmessage = async () => {
          const phone = (await navigator.usb.getDevices())[0];
          await phone.open(); await phone.claimInterface(0);
          await phone.transferOut(2, new TextEncoder().encode('getvar:product'));
          const said = new TextDecoder().decode((await phone.transferIn(1, 64)).data);
          await phone.close();
          self.postMessage(said + typeof navigator.usb.requestDevice);
        };
        """)
        _ = plugIn(PretendPhone(), id: 9105, origin: server.origin)
        defer { DeviceRegistry.shared.removeStandIn(9105); server.stop() }
        let view = await page(server.origin + "/tool/")
        let said = try await run(view, """
        await navigator.usb.getDevices();
        const worker = new Worker('work.js');
        const said = new Promise((resolve, reject) => { worker.onmessage = e => resolve(e.data); worker.onerror = e => reject(new Error(e.message)); });
        worker.postMessage('go');
        const s = await said; worker.terminate();
        return s;
        """)
        XCTAssertEqual(said, "OKAYpretendundefined")
    }

    /// Back to a page the back button kept: what it had is over, and it can start again.
    @MainActor
    func testComingBackToAPage() async throws {
        let server = try WorkerSite(script: "")
        _ = plugIn(PretendPhone(), id: 9106, origin: server.origin)
        defer { DeviceRegistry.shared.removeStandIn(9106); server.stop() }
        let view = await page(server.origin + "/tool/")
        func go(_ start: () -> Void) async {
            await withCheckedContinuation { continuation in
                loader.done = { [loader] in loader.done = nil; continuation.resume() }
                start()
            }
        }
        await go { view.load(URLRequest(url: URL(string: server.origin + "/one")!)) }
        _ = try await run(view, fastboot + "addEventListener('pageshow', e => window.kept = e.persisted); await open(); window.old = phone; return ''")
        await go { view.load(URLRequest(url: URL(string: server.origin + "/two")!)) }
        await go { view.goBack() }
        let state = try await run(view, "return String(window.kept)")
        try XCTSkipUnless(state == "true", "WebKit loaded the page again")
        let again = try await run(view, fastboot + """
        const out = [await old.transferIn(1, 8).catch(e => e.name)];
        await open();
        out.push(old === phone, await ask('getvar:product'));
        await phone.close();
        return out.join('|');
        """)
        XCTAssertEqual(again, "NotFoundError|false|OKAYpretend")
    }
}

/// A site on this Mac serving one worker script and a file beside it.
private final class WorkerSite {
    let origin: String
    private let listener: Int32
    private let source: DispatchSourceRead

    init(script: String) throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, length) == 0 && listen(listener, 8) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        guard bound else { throw POSIXError(.EADDRNOTAVAIL) }
        self.listener = listener
        origin = "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))"
        source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: DispatchQueue(label: "WorkerSite"))
        source.setEventHandler {
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return }
            // Each on its own: WebKit opens connections it may say nothing on for half a minute.
            DispatchQueue.global().async {
                var buffer = [UInt8](repeating: 0, count: 8192)
                let count = read(client, &buffer, buffer.count)
                let request = String(decoding: buffer[0..<max(0, count)], as: UTF8.self)
                let isScript = request.contains("work.js"), body = isScript ? script : "near"
                let type = isScript ? "text/javascript" : "text/plain"
                let reply = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                _ = Array(reply.utf8).withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
                close(client)
            }
        }
        source.resume()
    }

    func stop() {
        source.cancel()
        close(listener)
    }
}
