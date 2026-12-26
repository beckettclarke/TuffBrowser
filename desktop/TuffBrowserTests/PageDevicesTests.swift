import WebKit
import XCTest
@testable import Tuff

/// Web Serial and WebHID (`Web/Devices`).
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
        XCTAssertTrue(HIDAccess(vendorID: 1, productID: 1, collections: HIDReportDescriptor.parse(fido)).collections.isEmpty)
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
        XCTAssertEqual(ids([DeviceFilter(usagePage: 1, usage: 6)]), [], "a keyboard can't be asked for")
        XCTAssertFalse(DeviceFilter(["bluetooth": "x"]).matches(device(4)))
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

        func say(_ data: Data) { _ = data.withUnsafeBytes { write(end, $0.baseAddress, data.count) } }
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
    }

    private let loader = Loader()

    @MainActor
    private func page(_ url: String = "https://devices.example/tool/", policy: String? = nil) async -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        PageDevices.install(into: configuration.userContentController)
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 200), configuration: configuration)
        view.navigationDelegate = loader
        await withCheckedContinuation { continuation in
            loader.done = { [loader] in loader.done = nil; continuation.resume() }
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
                while at < raw.count { let n = write(end, raw.baseAddress! + at, min(raw.count - at, 1024)); if n <= 0 { break }; at += n }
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
        // Tuff's own calls into the page count as a user's action, so what a page may do by
        // itself is checked by taking that away.
        let refused = try await run(view, """
        const out = [];
        for (const f of [() => navigator.serial.requestPort({ filters: [{ usbProductId: 1 }] }), () => navigator.serial.requestPort({ filters: [{}] }), () => navigator.hid.requestDevice(), () => new SerialPort()])
          try { await f(); out.push('fine'); } catch (e) { out.push(e.name); }
        Object.defineProperty(navigator, 'userActivation', { value: { isActive: false }, configurable: true });
        for (const f of [() => navigator.serial.requestPort(), () => navigator.hid.requestDevice({ filters: [] })])
          try { await f(); out.push('fine'); } catch (e) { out.push(e.name); }
        Object.defineProperty(navigator, 'userActivation', { value: { isActive: true }, configurable: true });
        return out.join();
        """)
        XCTAssertEqual(refused, "TypeError,TypeError,TypeError,TypeError,SecurityError,SecurityError")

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
    func testOnlySecurePagesHaveIt() async throws {
        let secure = await page(), plain = await page("http://devices.example/")
        let look = "return ['serial' in navigator, 'hid' in navigator, typeof HIDDevice, String(Worker).includes('[native code]')].join()"
        let first = try await run(secure, look), second = try await run(plain, look)
        XCTAssertEqual(first, "true,true,function,true", "a page that doesn't use them keeps WebKit's Worker")
        XCTAssertEqual(second, "false,false,undefined,true")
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
            var buffer = [UInt8](repeating: 0, count: 8192)
            let count = read(client, &buffer, buffer.count)
            let request = String(decoding: buffer[0..<max(0, count)], as: UTF8.self)
            let isScript = request.contains("work.js"), body = isScript ? script : "near"
            let type = isScript ? "text/javascript" : "text/plain"
            let reply = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            _ = Array(reply.utf8).withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
            close(client)
        }
        source.resume()
    }

    func stop() {
        source.cancel()
        close(listener)
    }
}
