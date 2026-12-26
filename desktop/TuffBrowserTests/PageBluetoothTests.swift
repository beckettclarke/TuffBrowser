import WebKit
import XCTest
@testable import Tuff

/// Web Bluetooth (`Web/Devices`), with a `PretendRadio` in place of the Mac's.
@MainActor
final class PageBluetoothTests: XCTestCase {
    private var radio = PretendRadio()
    private let choose = PageBluetooth.choose
    private let loader = Loader()

    private final class Loader: NSObject, WKNavigationDelegate {
        var done: (() -> Void)?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?() }
    }

    override func setUp() async throws {
        radio = PretendRadio()
        PageBluetooth.radio = radio
        // Picks the first thing with a name that fits, as heard.
        PageBluetooth.choose = { [radio] search, _, _ in
            radio.scan(for: search.servicesToFind) { _ = search.add($0) }
            return search.found.first { !$0.names.isEmpty }
        }
        PageDevices.shared.isUserAskingOverride = { _ in true }
    }

    override func tearDown() async throws {
        PageBluetooth.choose = choose
        PageDevices.shared.isUserAskingOverride = nil
        BluetoothGrants.shared.remove { _ in true }
    }

    private func page(_ url: String = "https://devices.example/tool/") async -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        PageDevices.install(into: configuration.userContentController)
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 200), configuration: configuration)
        view.navigationDelegate = loader
        await withCheckedContinuation { continuation in
            loader.done = { [loader] in loader.done = nil; continuation.resume() }
            view.loadHTMLString("<p>x", baseURL: URL(string: url))
        }
        return view
    }

    private func run(_ view: WKWebView, _ script: String) async throws -> String {
        let result = try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
        return result as? String ?? "\(String(describing: result))"
    }

    private let start = """
    const out = [], tried = async f => { try { return await f(); } catch (e) { return e.name + ':' + e.message; } };
    const hex = v => Array.from(new Uint8Array(v.buffer, v.byteOffset, v.byteLength)).join('.');
    const echo = '6e400001-b5a3-f393-e0a9-e50e24dcca9e', echoIn = '6e400002-b5a3-f393-e0a9-e50e24dcca9e', echoOut = '6e400003-b5a3-f393-e0a9-e50e24dcca9e';
    const pick = more => navigator.bluetooth.requestDevice({ filters: [{ services: ['heart_rate'] }], ...more });

    """

    // MARK: Looking

    func testFilters() throws {
        let strap = BluetoothSighting(id: UUID(), names: ["Strap 7"], services: [BluetoothID.full("180d")], manufacturerData: [15: Data([1, 0xAB, 3])])
        func fits(_ message: [String: Any]) throws -> Bool { try XCTUnwrap(BluetoothFilter(message)).matches(strap) }
        func made(_ company: Int, _ prefix: [Int], _ mask: [Int]) -> [String: Any] { ["manufacturerData": [["company": company, "prefix": prefix, "mask": mask]]] }
        XCTAssertTrue(try fits(["name": "Strap 7"]))
        XCTAssertFalse(try fits(["name": "Strap"]))
        XCTAssertTrue(try fits(["namePrefix": "Str"]))
        XCTAssertFalse(try fits(["namePrefix": "str"]))
        XCTAssertTrue(try fits(["services": [BluetoothID.full("180d")]]))
        XCTAssertFalse(try fits(["services": [BluetoothID.full("180d"), BluetoothID.full("180f")]]), "all of them")
        XCTAssertTrue(try fits(made(15, [], [])))
        XCTAssertTrue(try fits(made(15, [1, 0xA0], [255, 0xF0])))
        XCTAssertFalse(try fits(made(15, [1, 0xA0], [255, 255])))
        XCTAssertFalse(try fits(made(15, [1, 0xAB, 3, 4], [255, 255, 255, 255])), "longer than what was sent")
        XCTAssertFalse(try fits(made(16, [], [])))
        XCTAssertNil(BluetoothFilter([:]), "one that says nothing would fit everything")
    }

    func testSearching() throws {
        let search = try XCTUnwrap(BluetoothSearch(["filters": [["services": [BluetoothID.full("180d")]]], "optional": [BluetoothID.full("180a"), BluetoothID.full("1812")]]))
        XCTAssertEqual(search.services, [BluetoothID.full("180d"), BluetoothID.full("180a")], "a keyboard's keys can't be asked for")
        let one = UUID(), two = UUID()
        XCTAssertFalse(search.add(BluetoothSighting(id: one, names: ["A"])))
        XCTAssertTrue(search.add(BluetoothSighting(id: two, services: [BluetoothID.full("180d")])))
        XCTAssertTrue(search.add(BluetoothSighting(id: one, services: [BluetoothID.full("180d")])), "the rest of its advertisement")
        XCTAssertFalse(search.add(BluetoothSighting(id: one, services: [BluetoothID.full("180d")])), "nothing new")
        XCTAssertEqual(search.found.map(\.id), [one, two])
        XCTAssertNil(BluetoothSearch(["all": false]))
        XCTAssertNil(BluetoothSearch(["all": true, "filters": [["name": "x"]]]))
        XCTAssertEqual(BluetoothSearch(["filters": [["services": [BluetoothID.full("1812")]]]])?.isBlocked, true)
    }

    func testAskingForADevice() async throws {
        let view = await page()
        let checked = try await run(view, start + """
        const ask = o => tried(() => navigator.bluetooth.requestDevice(o));
        for (const o of [{}, { filters: [], acceptAllDevices: true }, { filters: [] }, { filters: [{}] }, { filters: [{ services: [] }] }, { filters: [{ namePrefix: '' }] },
          { filters: [{ name: 'x'.repeat(249) }] }, { filters: [{ services: ['nope'] }] }, { acceptAllDevices: true, exclusionFilters: [{ name: 'x' }] },
          { filters: [{ manufacturerData: [{ companyIdentifier: 1, mask: new Uint8Array(1) }] }] }, { filters: [{ services: [0x1812] }] },
          { filters: [{ manufacturerData: [{ companyIdentifier: 0x4c, dataPrefix: new Uint8Array([2, 21]) }] }] }])
          out.push((await ask(o)).split(' It must')[0]);
        return out.join('\\n');
        """)
        PageDevices.shared.isUserAskingOverride = { _ in false }
        let noGesture = try await run(view, start + """
        Object.defineProperty(navigator, 'userActivation', { value: { isActive: true }, configurable: true });
        return await tried(() => navigator.bluetooth.requestDevice({}));
        """)
        PageDevices.shared.isUserAskingOverride = { _ in true }
        XCTAssertEqual(checked + "\n" + noGesture, """
        TypeError:Either 'filters' should be present or 'acceptAllDevices' should be true, but not both.
        TypeError:Either 'filters' should be present or 'acceptAllDevices' should be true, but not both.
        TypeError:'filters' member must be non-empty to find any devices.
        TypeError:A filter must restrict the devices in some way.
        TypeError:'services', if present, must contain at least one service.
        TypeError:'namePrefix', if present, must be non-empty.
        TypeError:A device name can't be longer than 248 bytes.
        TypeError:Invalid Service name: 'nope'.
        TypeError:'filters' member must be present if 'exclusionFilters' is present.
        TypeError:'dataPrefix' must be non-empty when 'mask' is present.
        SecurityError:requestDevice() called with a filter containing a blocklisted UUID or manufacturer data. https://goo.gl/4NeimX
        SecurityError:requestDevice() called with a filter containing a blocklisted UUID or manufacturer data. https://goo.gl/4NeimX
        SecurityError:Must be handling a user gesture to show a permission request.
        """)

        let picked = try await run(await page(), start + """
        out.push(await navigator.bluetooth.getAvailability());
        const a = await pick(), b = await navigator.bluetooth.requestDevice({ filters: [{ manufacturerData: [{ companyIdentifier: 0x0f0f, dataPrefix: new Uint8Array([1]) }] }] });
        out.push(a === b, a.name, atob(a.id).length, a instanceof BluetoothDevice, a.gatt.device === a, a.gatt.connected);
        out.push(await tried(() => navigator.bluetooth.requestDevice({ filters: [{ name: 'Other' }] })));
        out.push(BluetoothUUID.getCharacteristic('battery_level'), BluetoothUUID.canonicalUUID(0x2901), await tried(async () => new Bluetooth()));
        return out.join('|');
        """)
        XCTAssertEqual(picked, "true|true|Pretend Strap|16|true|true|false|NotFoundError:User cancelled the requestDevice() chooser."
            + "|00002a19-0000-1000-8000-00805f9b34fb|00002901-0000-1000-8000-00805f9b34fb|TypeError:Illegal constructor")
    }

    func testOnlySecureWindowsHaveIt() async throws {
        let look = "return ['bluetooth' in navigator, typeof BluetoothUUID].join()"
        let secure = try await run(await page(), look), plain = try await run(await page("http://devices.example/"), look)
        XCTAssertEqual([secure, plain], ["true,function", "false,undefined"])
    }

    // MARK: Talking

    func testAPageReadsAHeartRate() async throws {
        let view = await page()
        let heard = try await run(view, start + """
        const device = await pick({ optionalServices: ['device_information', echo] }), gatt = await device.gatt.connect();
        out.push(gatt === device.gatt, gatt.connected, (await gatt.connect()) === gatt, (await gatt.getPrimaryServices()).length);
        const service = await gatt.getPrimaryService('heart_rate');
        out.push(service === (await gatt.getPrimaryServices(0x180d))[0], service.device === device, service.isPrimary);
        const rate = await service.getCharacteristic('heart_rate_measurement');
        out.push(rate.properties.notify, rate.properties.read, rate.value, rate.service === service);
        // Listening only after the answer, as pages do, misses nothing.
        await rate.startNotifications();
        out.push(await new Promise(r => rate.oncharacteristicvaluechanged = e => r(e.target === rate && hex(rate.value))));
        const place = await service.getCharacteristic(0x2a38);
        let events = 0;
        place.addEventListener('characteristicvaluechanged', () => events++);
        out.push(hex(await place.readValue()), hex(place.value), events);
        const about = await rate.getDescriptor('gatt.characteristic_user_description');
        out.push(new TextDecoder().decode(await about.readValue()), about.characteristic === rate, (await rate.getDescriptors()).length);

        const uart = await gatt.getPrimaryService(echo), to = await uart.getCharacteristic(echoIn), from = await uart.getCharacteristic(echoOut), came = [];
        from.addEventListener('characteristicvaluechanged', e => came.push(hex(e.target.value)));
        await from.startNotifications();
        for (let i = 1; i < 4; i++) await to.writeValueWithoutResponse(new Uint8Array([9, i, 9]).subarray(1, 2));
        await to.writeValueWithResponse(new Uint8Array([4]).buffer);
        await to.writeValue(new DataView(new Uint8Array([5]).buffer));
        while (came.length < 5) await new Promise(r => setTimeout(r, 10));
        out.push(came.join(), hex(to.value));
        await from.stopNotifications();
        return out.join('|');
        """)
        XCTAssertEqual(heard, "true|true|true|3|true|true|true|true|false||true|0.60|1|1|1|Heart rate|true|2|1,2,3,4,5|5")
        XCTAssertEqual(radio.strap.written.map(\.answered), [false, false, false, true, true])
        XCTAssertEqual(radio.strap.notifying, [BluetoothID.full("2a37")])
        XCTAssertTrue(PageDevices.isConnected(view))
        PageDevices.pageGone(view)
        XCTAssertFalse(radio.strap.isConnected, "nothing stays connected for a page that was left")
    }

    func testWhatAPageMayNotDo() async throws {
        let view = await page()
        let refused = try await run(view, start + """
        const only = await navigator.bluetooth.requestDevice({ acceptAllDevices: true });
        await only.gatt.connect();
        out.push(await tried(() => only.gatt.getPrimaryServices()));
        const device = await pick({ optionalServices: ['device_information', 'human_interface_device'] }), gatt = await device.gatt.connect();
        out.push(await tried(() => gatt.getPrimaryService('human_interface_device')), await tried(() => gatt.getPrimaryService(echo)));
        const info = await gatt.getPrimaryService('device_information'), service = await gatt.getPrimaryService('heart_rate');
        out.push(await tried(() => info.getCharacteristic('serial_number_string')), (await info.getCharacteristics()).length);
        out.push(await tried(() => service.getCharacteristic('battery_level')));
        const rate = await service.getCharacteristic('heart_rate_measurement'), config = await rate.getDescriptor('gatt.client_characteristic_configuration');
        const point = await service.getCharacteristic('heart_rate_control_point');
        out.push(await tried(() => rate.readValue()), await tried(() => config.writeValue(new Uint8Array(2))), await tried(() => point.startNotifications()));
        out.push(await tried(() => point.writeValue(new Uint8Array(513))), await tried(() => point.writeValue('x')));
        const two = await Promise.all([1, 2].map(i => tried(() => point.writeValue(new Uint8Array([i])))));
        out.push(two[1]);
        return out.join('\\n');
        """)
        XCTAssertEqual(refused, """
        SecurityError:Origin is not allowed to access any service. Tip: Add the service UUID to 'optionalServices' in requestDevice() options. https://goo.gl/HxfxSQ
        SecurityError:Origin is not allowed to access the service. Tip: Add the service UUID to 'optionalServices' in requestDevice() options. https://goo.gl/HxfxSQ
        SecurityError:Origin is not allowed to access the service. Tip: Add the service UUID to 'optionalServices' in requestDevice() options. https://goo.gl/HxfxSQ
        SecurityError:getCharacteristic(s) called with blocklisted UUID. https://goo.gl/4NeimX
        1
        NotFoundError:No Characteristics matching UUID 00002a19-0000-1000-8000-00805f9b34fb found in Service with UUID 0000180d-0000-1000-8000-00805f9b34fb.
        NotSupportedError:GATT Error: Not supported.
        SecurityError:writeValue() called on blocklisted object marked exclude-writes. https://goo.gl/4NeimX
        NotSupportedError:GATT Error: Not supported.
        InvalidModificationError:Value can't exceed 512 bytes.
        TypeError:The provided value is not of type '(ArrayBuffer or ArrayBufferView)'.
        NetworkError:GATT operation already in progress.
        """)
        PageDevices.pageGone(view)
    }

    func testLosingTheConnection() async throws {
        let view = await page(), strap = radio.strap
        let before = try await run(view, start + """
        window.device = await pick();
        window.ends = [];
        device.addEventListener('gattserverdisconnected', e => ends.push(e.target === device && e.bubbles && !device.gatt.connected));
        const gatt = await device.gatt.connect();
        window.service = await gatt.getPrimaryService('heart_rate');
        window.rate = await service.getCharacteristic('heart_rate_measurement');
        await rate.startNotifications();
        return String(gatt.connected);
        """)
        XCTAssertEqual(before, "true")
        strap.vanish()
        let after = try await run(view, start + """
        while (!ends.length) await new Promise(r => setTimeout(r, 10));
        out.push(ends.join(), await tried(() => device.gatt.getPrimaryServices()), await tried(() => rate.readValue()));
        await device.gatt.connect();
        out.push(await tried(() => rate.startNotifications()), await tried(() => service.getCharacteristics()));
        out.push((await device.gatt.getPrimaryService('heart_rate')) !== service);
        // Leaving by itself, with something still going on.
        const going = tried(() => device.gatt.getPrimaryServices());
        device.gatt.disconnect();
        device.gatt.disconnect();
        out.push(await going, ends.length);
        return out.join('\\n');
        """)
        XCTAssertEqual(after, """
        true
        NetworkError:GATT Server is disconnected. Cannot retrieve services. (Re)connect first with `device.gatt.connect`.
        NetworkError:GATT Server is disconnected. Cannot perform GATT operations. (Re)connect first with `device.gatt.connect`.
        InvalidStateError:Characteristic with UUID 00002a37-0000-1000-8000-00805f9b34fb is no longer valid. Remember to retrieve the characteristic again after reconnecting.
        InvalidStateError:Service with UUID 0000180d-0000-1000-8000-00805f9b34fb is no longer valid. Remember to retrieve the service again after reconnecting.
        true
        NetworkError:GATT Server is disconnected. Cannot retrieve services. (Re)connect first with `device.gatt.connect`.
        2
        """)
        XCTAssertFalse(strap.isConnected)

        // Out of range: macOS keeps trying until the page gives up.
        strap.isAway = true
        let away = try await run(view, start + """
        const going = tried(() => device.gatt.connect());
        await new Promise(r => setTimeout(r, 50));
        device.gatt.disconnect();
        return await going;
        """)
        XCTAssertEqual(away, "AbortError:The GATT connect attempt was cancelled.")
    }

    /// Two pages on one device: each hears it, and it stays connected until both are done.
    func testTwoPagesShareADevice() async throws {
        let one = await page(), two = await page()
        let listen = start + """
        window.device = await pick();
        const rate = await (await (await device.gatt.connect()).getPrimaryService('heart_rate')).getCharacteristic('heart_rate_measurement');
        window.heard = [];
        rate.oncharacteristicvaluechanged = () => heard.push(hex(rate.value));
        await rate.startNotifications();
        return device.id;
        """
        let first = try await run(one, listen), second = try await run(two, listen)
        XCTAssertEqual(first, second, "one site, one ID")
        radio.strap.beat(70)
        let wait = "while (!heard.includes('0.70')) await new Promise(r => setTimeout(r, 10)); return 'heard'"
        let results = [try await run(one, wait), try await run(two, wait)]
        XCTAssertEqual(results, ["heard", "heard"])
        _ = try await run(one, "device.gatt.disconnect(); return ''")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(radio.strap.isConnected)
        XCTAssertEqual(radio.strap.notifying.count, 1)
        PageDevices.pageGone(two)
        XCTAssertFalse(radio.strap.isConnected)

        let other = try await run(await page("https://other.example/"), "return (await navigator.bluetooth.requestDevice({ filters: [{ services: ['heart_rate'] }] })).id")
        XCTAssertNotEqual(other, first)
    }
}
