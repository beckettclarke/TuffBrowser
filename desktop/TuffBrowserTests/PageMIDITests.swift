import CoreMIDI
import WebKit
import XCTest
@testable import Tuff

/// Web MIDI (`Web/Devices`), with an instrument that isn't there: `PretendSynth` sends back what it is sent.
@MainActor
final class PageMIDITests: XCTestCase {
    private var synth = PretendSynth()
    private let endpoints = MIDIHub.shared.endpoints
    private let loader = Loader()

    private final class Loader: NSObject, WKNavigationDelegate {
        var done: (() -> Void)?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?() }
    }

    override func setUp() async throws {
        PageDevices.shared.allowMIDI = { _ in true }
        show([synth])
    }

    override func tearDown() async throws {
        show([])
        synth.remove()
        PageDevices.shared.allowMIDI = nil
    }

    private func show(_ synths: [PretendSynth]) {
        MIDIHub.shared.endpoints = { (synths.map(\.input), synths.map(\.output)) }
        MIDIHub.shared.refresh()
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
    const until = async f => { for (let i = 0; i < 200 && !f(); i++) await new Promise(r => setTimeout(r, 10)); return f(); };

    """

    func testCuttingUpAStream() {
        var stream = MIDIStream()
        func cut(_ bytes: [UInt8]) -> [[UInt8]] { bytes.compactMap { stream.add($0) } }
        XCTAssertEqual(cut([0x90, 60, 100, 62, 100, 0xC1, 5, 6]), [[0x90, 60, 100], [0x90, 62, 100], [0xC1, 5], [0xC1, 6]], "a status byte left out")
        XCTAssertEqual(cut([0x80, 0xF8, 60, 0xFE, 0]), [[0xF8], [0xFE], [0x80, 60, 0]], "the clock ticks in the middle")
        XCTAssertEqual(cut([0xF0, 1, 2]), [])
        XCTAssertEqual(cut([3, 0xF8, 0xF7, 7]), [[0xF8], [0xF0, 1, 2, 3, 0xF7]], "in two pieces")
        XCTAssertEqual(cut([0xF0, 1, 0x90, 60, 1]), [[0x90, 60, 1]], "one that broke off")
        XCTAssertEqual(cut([0xF6, 0xF2, 1, 2, 0xF7, 0xF4, 0xFD]), [[0xF6], [0xF2, 1, 2]])
        XCTAssertTrue(MIDIStream.isWhole(Data([0x90, 60, 0xF8, 100, 0xF0, 1, 0xF7])))
        for wrong: [UInt8] in [[0x90, 60], [60], [0x90, 60, 1, 60, 1], [0xF0, 1], [0xF7], [0xFD]] { XCTAssertFalse(MIDIStream.isWhole(Data(wrong)), "\(wrong)") }
    }

    func testAPagePlaysAnInstrument() async throws {
        let view = await page()
        let played = try await run(view, start + """
        const midi = await navigator.requestMIDIAccess(), input = [...midi.inputs.values()][0], output = [...midi.outputs][0][1];
        out.push(midi.inputs.size, midi.outputs.size, midi.sysexEnabled, input.name, input.manufacturer, input.type, output.type);
        out.push(input.id.length, midi.inputs.get(input.id) === input, input instanceof MIDIPort, input.state, input.connection);
        const changes = [];
        midi.onstatechange = e => changes.push(e.port.type + '-' + e.port.connection);
        const came = [], times = [];
        input.onmidimessage = e => { came.push([...e.data].join('.')); times.push(e.timeStamp); };
        await until(() => input.connection === 'open');
        const at = performance.now();
        output.send([0x90, 60, 100]);
        output.send(new Uint8Array([0xF8, 0xC0, 5]));
        output.send([0x80, 60, 0], performance.now() + 120);
        await until(() => came.length === 4);
        out.push(came.join(), changes.join(), Math.abs(times[0] - at) < 60, times[3] - times[0] > 100 && times[3] - times[0] < 200);
        await input.close();
        out.push(input.connection);
        output.send([0x90, 1, 1]);
        await new Promise(r => setTimeout(r, 50));
        out.push(came.length);
        return out.join('|');
        """)
        XCTAssertEqual(played, "1|1|false|Pretend Synth|Tuff|input|output|64|true|true|connected|closed"
            + "|144.60.100,248,192.5,128.60.0|input-open,output-open|true|true|closed|4")
    }

    func testSystemExclusive() async throws {
        let view = await page()
        let sent = try await run(view, start + """
        const plain = await navigator.requestMIDIAccess(), midi = await navigator.requestMIDIAccess({ sysex: true });
        const [a, b] = [plain, midi].map(m => [...m.inputs.values()][0]), output = [...midi.outputs.values()][0], heard = [[], []];
        out.push(midi.sysexEnabled);
        a.addEventListener('midimessage', e => heard[0].push(e.data.length));
        b.addEventListener('midimessage', e => heard[1].push(e.data.length));
        await Promise.all([a.open(), b.open()]);
        const long = new Uint8Array(100000).fill(1);
        long[0] = 0xF0; long[99999] = 0xF7;
        output.send(long);
        output.send([0x90, 1, 1]);
        await until(() => heard[1].length === 2 && heard[0].length);
        out.push(heard.map(h => h.join()).join(';'));
        out.push(await tried(() => [...plain.outputs.values()][0].send([0xF0, 1, 0xF7])));
        return out.join('|');
        """)
        XCTAssertEqual(sent, "true|3;100000,3|NotAllowedError:System exclusive message is not allowed at index 0 (240).")
    }

    func testWhatMayBeSent() async throws {
        let refused = try await run(await page(), start + """
        const output = [...(await navigator.requestMIDIAccess({ sysex: true })).outputs.values()][0];
        for (const data of [[1], [0xF7], [0xF4], [0xF0, 1], [0xF0, 0x90], [0x90, 1], [0x90, 0x90, 1], [256], 5, []]) out.push(String(await tried(() => output.send(data))));
        out.push(await tried(() => output.send([0x90, 1, 1], NaN)), await tried(() => new MIDIInput()));
        return out.join('\\n');
        """)
        XCTAssertEqual(refused, """
        TypeError:Running status is not allowed at index 0 (1).
        TypeError:Unexpected end of system exclusive message at index 0 (247).
        TypeError:Reserved status is not allowed at index 0 (244).
        TypeError:System exclusive message is not ended by end of system exclusive message.
        TypeError:System exclusive message contains a status byte at index 1 (144).
        TypeError:Message is incomplete.
        TypeError:Unexpected status byte at index 1 (144).
        TypeError:The value at index 0 (256) is greater than 0xFF.
        TypeError:Failed to execute 'send' on 'MIDIOutput': The object must have a callable @@iterator property.
        undefined
        TypeError:Failed to execute 'send' on 'MIDIOutput': The provided double value is non-finite.
        TypeError:Illegal constructor
        """)
    }

    /// Unplugged and back, with another beside it: an input the page had open opens again by itself.
    func testInstrumentsComingAndGoing() async throws {
        let view = await page()
        _ = try await run(view, """
        window.midi = await navigator.requestMIDIAccess();
        window.input = [...midi.inputs.values()][0];
        window.log = [];
        window.came = 0;
        input.onmidimessage = () => came++;
        await input.open();
        midi.onstatechange = e => log.push([e.port.name, e.port.type, e.port.state, e.port.connection].join(' '));
        return '';
        """)
        show([])
        let gone = try await run(view, start + "await until(() => log.length === 2); return log.splice(0).join('|') + '|' + midi.inputs.size")
        XCTAssertEqual(gone, "Pretend Synth input disconnected pending|Pretend Synth output disconnected closed|0")
        let other = PretendSynth(name: "Another")
        defer { other.remove() }
        show([synth, other])
        let back = try await run(view, start + "await until(() => log.length === 4); return log.splice(0).sort().join('|') + '|' + ([...midi.inputs.values()].includes(input))")
        XCTAssertEqual(back, "Another input connected closed|Another output connected closed|Pretend Synth input connected open|Pretend Synth output connected closed|true")
        synth.play([0x90, 1, 1])
        let heard = try await run(view, start + "return String(await until(() => came))")
        XCTAssertEqual(heard, "1")
    }

    func testAskingFirst() async throws {
        let look = "return ['requestMIDIAccess' in navigator, typeof MIDIAccess].join()"
        let secure = try await run(await page(), look), plain = try await run(await page("http://devices.example/"), look)
        XCTAssertEqual([secure, plain], ["true,function", "false,undefined"])

        PageDevices.shared.allowMIDI = { _ in false }
        let site = DevicePermissions.Site(origin: "https://devices.example", profileID: nil, incognito: true)
        defer { SitePermissions.shared.set(.ask, origin: site.origin, kind: .midi, incognito: true) }
        let view = await page()
        let refused = try await run(view, start + """
        out.push(await tried(() => navigator.requestMIDIAccess()));
        out.push((await navigator.permissions.query({ name: 'midi', sysex: true })).state);
        return out.join('|');
        """)
        XCTAssertEqual(refused, "NotAllowedError:Permission to use Web MIDI API was not granted.|prompt")

        SitePermissions.shared.set(.allow, origin: site.origin, kind: .midi, incognito: true)
        PageDevices.shared.allowMIDI = { _ in true }
        let allowed = try await run(view, """
        window.input = [...(await navigator.requestMIDIAccess()).inputs.values()][0];
        window.came = 0;
        input.onmidimessage = () => came++;
        await input.open();
        return (await navigator.permissions.query({ name: 'midi' })).state;
        """)
        XCTAssertEqual(allowed, "granted")
        synth.play([0x90, 1, 1])
        let heard = try await run(view, start + "return String(await until(() => came))")
        XCTAssertEqual(heard, "1")
        // Taken back in Settings: a page that is listening stops hearing.
        SitePermissions.shared.set(.deny, origin: site.origin, kind: .midi, incognito: true)
        synth.play([0x90, 1, 1])
        let after = try await run(view, "await new Promise(r => setTimeout(r, 80)); return String(came)")
        XCTAssertEqual(after, "1")
    }
}
