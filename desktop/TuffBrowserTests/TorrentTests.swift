import XCTest
@testable import Tuff

/// The torrent engine's building blocks: encoding, metadata, hashing, filters and crypto.
final class TorrentTests: XCTestCase {
    func testBencodeRoundTripAndStrictness() throws {
        let value = BValue.d(["a": .int(-42), "list": .list([.s("x"), .int(0)]), "z": .bytes(Data([0, 255]))])
        let encoded = value.encoded
        XCTAssertEqual(String(decoding: encoded.prefix(8), as: UTF8.self), "d1:ai-42")
        let (decoded, _, _) = try BDecoder.decode(encoded)
        XCTAssertEqual(decoded.encoded, encoded)
        // Malformed or hostile input fails instead of crashing.
        for bad in ["i12", "5:abc", "l", "d1:ai1e", "i1x2e", String(repeating: "l", count: 500) + String(repeating: "e", count: 500), "10000000000:x"] {
            XCTAssertThrowsError(try BDecoder.decode(Data(bad.utf8)), bad)
        }
    }

    func testMagnetParsing() throws {
        let hex = try TorrentSource.load(magnet: "magnet:?xt=urn:btih:7acf8fb590b2060dd9c3146ef770169d593433b0&dn=Debian&tr=udp%3A%2F%2Ft.example%3A80&tr=http%3A%2F%2Fa.example%2Fannounce&x.pe=1.2.3.4:5&so=0,2-4&ws=https%3A%2F%2Fmirror.example%2F")
        XCTAssertEqual(hex.infoHash.tHex, "7acf8fb590b2060dd9c3146ef770169d593433b0")
        XCTAssertEqual(hex.name, "Debian")
        XCTAssertEqual(hex.trackers.flatMap { $0 }.count, 2)
        XCTAssertEqual(hex.peers, ["1.2.3.4:5"])
        XCTAssertEqual(hex.selectOnly, [0, 2, 3, 4])
        XCTAssertEqual(hex.webSeeds, ["https://mirror.example/"])
        let b32 = try TorrentSource.load(magnet: "magnet:?xt=urn:btih:PLHY7NMQWIDA3WODCRXPO4AWTVMTIM5Q")
        XCTAssertEqual(b32.infoHash, hex.infoHash)
        let v2 = try TorrentSource.load(magnet: "magnet:?xt=urn:btmh:1220caf1e1c30e81cb361b9ee167c4aa64228a7fa4fa9f6105232b28ad099f3a302e")
        XCTAssertEqual(v2.infoHash.count, 20)
        XCTAssertEqual(v2.infoHashV2?.count, 32)
        XCTAssertThrowsError(try TorrentSource.load(magnet: "magnet:?dn=nothing"))
    }

    func testFileNamesCantEscape() {
        XCTAssertEqual(TorrentInfo.clean(".."), "")
        XCTAssertEqual(TorrentInfo.clean("a/../b"), "a..b")
        XCTAssertEqual(TorrentInfo.clean("..."), "")
        XCTAssertEqual(TorrentInfo.clean("ok.txt"), "ok.txt")
    }

    private func makeContent() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-torrent-\(UUID().uuidString)/share", isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data.random(70_000).write(to: dir.appendingPathComponent("a.bin"))
        try Data.random(300_123).write(to: dir.appendingPathComponent("sub/b.bin"))
        try Data.random(5).write(to: dir.appendingPathComponent("sub/c.txt"))
        return dir
    }

    /// Torrents made here read back, and every piece checks out against the files by SHA-1
    /// and by merkle tree.
    func testCreateAndVerifyEveryFormat() throws {
        let dir = try makeContent()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        for format in [TorrentCreator.Format.v1, .v2, .hybrid] {
            var creator = TorrentCreator(path: dir)
            creator.format = format
            creator.pieceLength = 32 * 1024
            creator.trackers = [["udp://t.example:80"], ["https://b.example/announce"]]
            let data = try creator.create(progress: { _ in }, cancelled: { false })
            let source = try TorrentSource.load(torrent: data)
            let info = try XCTUnwrap(source.info)
            XCTAssertEqual(info.hasV1, format != .v2)
            XCTAssertEqual(info.hasV2, format != .v1)
            XCTAssertEqual(source.trackers.count, 2)
            XCTAssertEqual(info.files.filter { !$0.isPad }.count, 3)
            if info.hasV2 { XCTAssertTrue(info.missingLayers.isEmpty, "piece layers came with the file") }
            let storage = TorrentStorage(info: info, base: dir.deletingLastPathComponent())
            for piece in 0..<info.pieceCount { XCTAssertTrue(storage.verify(piece), "\(format) piece \(piece)") }
            // A changed byte fails its piece.
            var broken = try storage.read(at: 0, length: info.pieceSize(0))
            broken[0] ^= 0xff
            XCTAssertFalse(info.verify(0, broken))
        }
    }

    /// Files that arrive from a torrent carry Gatekeeper's quarantine flag from their first byte
    /// (through the ".part" rename); the user's own files it seeds, and files already whole, don't.
    func testDownloadedFilesAreQuarantinedButOwnFilesAreNot() throws {
        let dir = try makeContent()
        let root = dir.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        var creator = TorrentCreator(path: dir)
        creator.format = .v1
        creator.pieceLength = 16 * 1024
        let info = try XCTUnwrap(try TorrentSource.load(torrent: try creator.create(progress: { _ in }, cancelled: { false })).info)
        func quarantined(_ url: URL) -> Bool {
            #if os(Windows)
            (try? String(contentsOf: URL(fileURLWithPath: url.path + ":Zone.Identifier"), encoding: .utf8))?.contains("ZoneId=3") == true
            #else
            !(((try? url.resourceValues(forKeys: [.quarantinePropertiesKey]))?.quarantineProperties ?? [:]).isEmpty)
            #endif
        }
        // Seeding what the user made: every piece is read, nothing is written or flagged.
        let own = TorrentStorage(info: info, base: root)
        for piece in 0..<info.pieceCount { XCTAssertTrue(own.verify(piece)) }
        own.closeAll()
        for i in info.files.indices where !info.files[i].isPad { XCTAssertFalse(quarantined(own.url(ofFile: i))) }

        // Downloading the same torrent elsewhere, with the ".part" suffix.
        let other = root.appendingPathComponent("download")
        let storage = TorrentStorage(info: info, base: other)
        let files = info.files.indices.filter { !info.files[$0].isPad }
        storage.locked { $0.suffix = ".part"; $0.incomplete = Set(files) }
        let wholeFile = try XCTUnwrap(files.first { info.files[$0].path.last == "c.txt" })
        let c = info.files[wholeFile]
        // c.txt is already there in full: rewriting the piece it shares mustn't flag it.
        try FileManager.default.createDirectory(at: storage.url(ofFile: wholeFile, final: true).deletingLastPathComponent(), withIntermediateDirectories: true)
        try own.read(at: c.offset, length: Int(c.length)).write(to: storage.url(ofFile: wholeFile, final: true))
        storage.locked { $0.incomplete.remove(wholeFile); $0.whole = [wholeFile] }
        for piece in 0..<info.pieceCount {
            try storage.write(own.readPiece(piece)!, at: Int64(piece) * Int64(info.pieceLength))
        }
        for i in files where i != wholeFile {
            XCTAssertTrue(quarantined(storage.url(ofFile: i)), "\(info.files[i].path) while downloading")
            storage.finish(file: i)
            XCTAssertTrue(quarantined(storage.url(ofFile: i)), "\(info.files[i].path) when done")
        }
        storage.closeAll()
        XCTAssertFalse(quarantined(storage.url(ofFile: wholeFile)))
        XCTAssertFalse(quarantined(own.url(ofFile: wholeFile)))
    }

    func testPieceLayersAreCheckedAgainstTheRoot() throws {
        let dir = try makeContent()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        var creator = TorrentCreator(path: dir)
        creator.format = .v2
        creator.pieceLength = 16 * 1024
        let info = try XCTUnwrap(try TorrentSource.load(torrent: try creator.create(progress: { _ in }, cancelled: { false })).info)
        let big = try XCTUnwrap(info.files.firstIndex { $0.length > 100_000 })
        let layer = try XCTUnwrap(info.pieceLayers[info.files[big].root!])
        var bad = layer
        bad[5] ^= 1
        XCTAssertFalse(info.accept(layer: bad, forFile: big))
        XCTAssertTrue(info.accept(layer: layer, forFile: big))
    }

    func testMetadataRejectsOverflowAndExcessiveSizes() {
        let files = (0..<10).map { i in
            BValue.d(["length": .int(1_000_000_000_000_000_000), "path": .list([.s("file-\(i)")])])
        }
        let overflowing = BValue.d([
            "name": .s("overflow"), "piece length": .int(16_384), "pieces": .bytes(Data()), "files": .list(files),
        ])
        XCTAssertThrowsError(try TorrentInfo(raw: overflowing.encoded))

        func v2(length: Int64, pieceLength: Int64 = 16_384) -> BValue {
            .d([
                "name": .s("v2"), "piece length": .int(pieceLength), "meta version": .int(2),
                "file tree": .d(["": .d(["length": .int(length), "pieces root": .bytes(Data(count: 32))])]),
            ])
        }
        XCTAssertThrowsError(try TorrentInfo(raw: v2(length: TorrentInfo.maximumTotalLength + 1).encoded))
        XCTAssertThrowsError(try TorrentInfo(raw: v2(length: Int64(TorrentInfo.maximumPieceCount + 1) * 16_384).encoded))
        XCTAssertThrowsError(try TorrentInfo(raw: v2(length: 1024, pieceLength: 1024).encoded))
    }

    func testTruncatedAndMutatedMetadataNeverTraps() {
        let hash = sha1(Data(count: 1024))
        let v1 = BValue.d(["name": .s("one"), "piece length": .int(1024), "length": .int(1024), "pieces": .bytes(hash)])
        let tree = BValue.d(["": .d(["length": .int(1024), "pieces root": .bytes(Data(count: 32))])])
        let v2 = BValue.d(["name": .s("two"), "piece length": .int(16_384), "meta version": .int(2), "file tree": tree])
        let hybrid = BValue.d([
            "name": .s("both"), "piece length": .int(16_384), "length": .int(1024), "pieces": .bytes(hash),
            "meta version": .int(2), "file tree": tree,
        ])
        for info in [v1, v2, hybrid] {
            let data = BValue.d(["info": info]).encoded
            XCTAssertNoThrow(try TorrentSource.load(torrent: data))
            for end in 0..<data.count {
                XCTAssertThrowsError(try TorrentSource.load(torrent: data.prefix(end)))
            }
            for iteration in 0..<50 {
                var changed = data
                changed[(iteration * 37 + 11) % changed.count] ^= UInt8(iteration + 1)
                _ = try? TorrentSource.load(torrent: changed)
            }
        }
        for count in 0..<256 {
            let fuzz = Data((0..<count).map { UInt8(($0 * 109 + count * 17) & 0xff) })
            _ = try? TorrentSource.load(torrent: fuzz)
        }
    }

    func testIPFilterFormats() {
        let filter = IPFilter(text: """
        # comment
        Some bad range:1.2.3.0-1.2.3.255
        010.000.000.000 - 010.000.000.255 , 000 , eMule entry
        020.000.000.000 - 020.000.000.255 , 200 , allowed level
        192.168.50.0/24
        2001:db8::/32
        """)
        XCTAssertTrue(filter.blocks(PeerAddr(ip: "1.2.3.77", port: 1)))
        XCTAssertTrue(filter.blocks(PeerAddr(ip: "10.0.0.9", port: 1)))
        XCTAssertFalse(filter.blocks(PeerAddr(ip: "20.0.0.9", port: 1)))
        XCTAssertTrue(filter.blocks(PeerAddr(ip: "192.168.50.200", port: 1)))
        XCTAssertFalse(filter.blocks(PeerAddr(ip: "192.168.51.1", port: 1)))
        XCTAssertTrue(filter.blocks(PeerAddr(ip: "2001:db8::1", port: 1)))
        XCTAssertFalse(filter.blocks(PeerAddr(ip: "2001:db9::1", port: 1)))
    }

    func testCompactPeersAndAddresses() {
        let a = PeerAddr(ip: "::ffff:1.2.3.4", port: 6881)
        XCTAssertEqual(a.ip, "1.2.3.4")
        XCTAssertEqual(PeerAddr.parseCompact(a.compact!), [a])
        let six = PeerAddr("[2001:db8::5]:51413")!
        XCTAssertEqual(PeerAddr.parseCompact(six.compact!, v6: true), [six])
        XCTAssertTrue(PeerAddr(ip: "192.168.1.2", port: 1).isLocal)
        XCTAssertFalse(PeerAddr(ip: "8.8.8.8", port: 1).isLocal)
    }

    func testBEP42NodeIDs() {
        // The worked example from BEP 42.
        let id = Data(tHex: "5fbfbff10c5d6a4ec8a88e4c6ab4c28b95eee401")!
        XCTAssertTrue(DHT.isSecure(id, PeerAddr(ip: "124.31.75.21", port: 1)))
        XCTAssertFalse(DHT.isSecure(id, PeerAddr(ip: "124.31.75.22", port: 1)))
        let mine = DHT.secureID(for: PeerAddr(ip: "21.75.31.124", port: 1))!
        XCTAssertTrue(DHT.isSecure(mine, PeerAddr(ip: "21.75.31.124", port: 1)))
    }

    func testModularExponentiation() {
        // Against plain arithmetic, for a small odd modulus.
        let m: UInt64 = 1_000_003
        var expected: UInt64 = 1
        for _ in 0..<12345 { expected = expected * 7 % m }
        let got = BigNum.modExp(base: [7], exp: [12345], mod: [UInt32(m)])
        XCTAssertEqual(UInt64(got[0]), expected)
        // Diffie-Hellman over MSE's prime: both sides reach the same secret.
        let p = MSETransport.prime
        let a = BigNum.random(bits: 160), b = BigNum.random(bits: 160)
        let ya = BigNum.modExp(base: [2], exp: a, mod: p), yb = BigNum.modExp(base: [2], exp: b, mod: p)
        XCTAssertEqual(BigNum.modExp(base: yb, exp: a, mod: p), BigNum.modExp(base: ya, exp: b, mod: p))
    }

    private final class HeldURLProtocol: URLProtocol {
        static var onStart: (() -> Void)?
        static var onStop: (() -> Void)?
        private let lock = NSLock()
        private var stopped = false

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.onStart?()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                self.lock.lock()
                let stopped = self.stopped
                self.lock.unlock()
                guard !stopped, let url = self.request.url else { return }
                let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: [:])!
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: Data(count: 8192))
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }
        override func stopLoading() {
            lock.lock()
            stopped = true
            lock.unlock()
            Self.onStop?()
        }
    }

    /// Two ends of an in-memory connection.
    private final class Pipe: PeerTransport {
        var onConnect: (() -> Void)?
        var onData: ((Data) -> Void)?
        var onClose: ((String) -> Void)?
        let remote = PeerAddr(ip: "127.0.0.1", port: 1)
        let isUTP = false
        let backlog = 0
        weak var other: Pipe?
        let connectsOnStart: Bool
        let coalesced: Bool
        private var held = Data()
        init(connects: Bool, coalesced: Bool = false) { connectsOnStart = connects; self.coalesced = coalesced }
        func start() { if connectsOnStart { engineQueue.async { self.onConnect?() } } }
        func send(_ data: Data) {
            if coalesced { held.append(data); return }
            engineQueue.async { self.other?.onData?(data) }
        }
        func flush() {
            let data = held
            held = Data()
            if !data.isEmpty { other?.onData?(data) }
        }
        func close() {}
    }

    func testEncryptedHandshakeBothWays() {
        let hash = Data.random(20)
        let left = Pipe(connects: true), right = Pipe(connects: false)
        left.other = right
        right.other = left
        let outgoing = MSETransport(left, infoHash: hash, lookup: nil, allowPlain: true)
        let incoming = MSETransport(right, infoHash: nil, lookup: { req2 in req2 == sha1(Data("req2".utf8) + hash) ? hash : nil }, allowPlain: true)
        let done = expectation(description: "messages cross")
        done.expectedFulfillmentCount = 2
        engineQueue.async {
            incoming.onData = { data in XCTAssertEqual(data, Data("hello from A".utf8)); incoming.send(Data("hello from B".utf8)); done.fulfill() }
            outgoing.onData = { data in XCTAssertEqual(data, Data("hello from B".utf8)); done.fulfill() }
            outgoing.onConnect = { outgoing.send(Data("hello from A".utf8)) }
            incoming.start()
            outgoing.start()
        }
        wait(for: [done], timeout: 5)
        XCTAssertTrue(outgoing.encrypted)
        XCTAssertTrue(incoming.encrypted)
    }

    private func runMSE(initialPayload: Bool, coalesced: Bool, preferPlain: Bool = false, requireEncryption: Bool = false) {
        let hash = Data.random(20)
        let left = Pipe(connects: true, coalesced: coalesced), right = Pipe(connects: false, coalesced: coalesced)
        left.other = right
        right.other = left
        let allowPlain = !requireEncryption
        let outgoing = MSETransport(left, infoHash: hash, lookup: nil, allowPlain: allowPlain, preferPlain: preferPlain)
        let incoming = MSETransport(right, infoHash: nil, lookup: { req2 in req2 == sha1(Data("req2".utf8) + hash) ? hash : nil }, allowPlain: allowPlain)
        let done = expectation(description: "initial=\(initialPayload) coalesced=\(coalesced) plain=\(preferPlain)")
        done.expectedFulfillmentCount = 2
        engineQueue.async {
            incoming.onData = { data in
                XCTAssertEqual(data, Data("hello from A".utf8))
                incoming.send(Data("hello from B".utf8))
                done.fulfill()
            }
            outgoing.onData = { data in XCTAssertEqual(data, Data("hello from B".utf8)); done.fulfill() }
            if !initialPayload { outgoing.onConnect = { outgoing.send(Data("hello from A".utf8)) } }
            incoming.start()
            outgoing.start()
            if initialPayload { outgoing.send(Data("hello from A".utf8)) }
            if coalesced {
                for step in 1...12 {
                    engineQueue.asyncAfter(deadline: .now() + Double(step) * 0.02) { left.flush(); right.flush() }
                }
            }
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(outgoing.encrypted, !preferPlain)
        XCTAssertEqual(incoming.encrypted, !preferPlain)
    }

    func testMSEInitialPayloadWithCoalescedHandshake() {
        runMSE(initialPayload: true, coalesced: true)
        runMSE(initialPayload: false, coalesced: true)
    }

    func testMSEPlaintextFallbackAndEncryptionRequired() {
        runMSE(initialPayload: true, coalesced: true, preferPlain: true)
        runMSE(initialPayload: true, coalesced: true, requireEncryption: true)
    }

    func testWebSeedCancelStopsEveryFileRequestAndIgnoresCallbacks() throws {
        let raw = BValue.d([
            "name": .s("folder"), "piece length": .int(16_384), "pieces": .bytes(Data(count: 20)),
            "files": .list([
                .d(["length": .int(8192), "path": .list([.s("a")])]),
                .d(["length": .int(8192), "path": .list([.s("b")])]),
            ]),
        ]).encoded
        let info = try TorrentInfo(raw: raw)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HeldURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel(); HeldURLProtocol.onStart = nil; HeldURLProtocol.onStop = nil }
        let started = expectation(description: "both file requests started")
        started.expectedFulfillmentCount = 2
        let stopped = expectation(description: "both file requests cancelled")
        stopped.expectedFulfillmentCount = 2
        let delivered = expectation(description: "stale piece callback")
        delivered.isInverted = true
        HeldURLProtocol.onStart = { started.fulfill() }
        HeldURLProtocol.onStop = { stopped.fulfill() }
        let seed = WebSeed(url: "https://seed.example/root/", hoffman: false)
        engineQueue.async {
            seed.fetch(0, info: info, session: session) { _ in delivered.fulfill() }
            engineQueue.asyncAfter(deadline: .now() + 0.1) { seed.cancel() }
        }
        wait(for: [started, stopped], timeout: 2)
        wait(for: [delivered], timeout: 0.4)
        let state = engineQueue.sync { (seed.busy, seed.activeTaskCount, seed.failures) }
        XCTAssertFalse(state.0)
        XCTAssertEqual(state.1, 0)
        XCTAssertEqual(state.2, 0)
    }

    #if !os(Windows)  // Its app has its own engine for these.
    func testContentRangeAndFilenames() {
        XCTAssertEqual(HTTPTransfer.contentRange("bytes 100-199/1000")?.total, 1000)
        XCTAssertEqual(HTTPTransfer.contentRange("bytes 0-0/*")?.total, -1)
        XCTAssertNil(HTTPTransfer.contentRange("nonsense"))
        let url = URL(string: "https://example.com/files/thing.zip?x=1")!
        let plain = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [:])!
        XCTAssertEqual(HTTPTransfer.filename(from: plain, url: url), "thing.zip")
        let named = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Disposition": "attachment; filename*=UTF-8''r%C3%A9sum%C3%A9.pdf"])!
        XCTAssertEqual(HTTPTransfer.filename(from: named, url: url), "résumé.pdf")
    }
    #endif

    func testMetadataCompletesMagnetWithSavedResumeState() throws {
        let pieceLength = 32_768
        let raw = BValue.d([
            "name": .s("metadata"), "piece length": .int(Int64(pieceLength)),
            "pieces": .bytes(sha1(Data(repeating: 1, count: pieceLength)) + sha1(Data(repeating: 2, count: pieceLength))),
            "files": .list([
                .d(["length": .int(Int64(pieceLength)), "path": .list([.s("a")])]),
                .d(["length": .int(Int64(pieceLength)), "path": .list([.s("b")])]),
            ]),
        ]).encoded
        let info = try TorrentInfo(raw: raw)
        let magnet = TorrentSource(infoHash: info.infoHash, infoHashV2: nil, info: nil, name: info.infoHash.tHex)
        let complete = TorrentSource(infoHash: info.infoHash, infoHashV2: nil, info: info, name: info.name)
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-resume-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let checked = expectation(description: "metadata resume checked")
        engineQueue.async {
            let torrent = Torrent(session: .shared, source: magnet, savePath: base, paused: true)
            _ = torrent.restore(
                info: nil, have: Data([0x80]), priorities: [3, 0], partials: ["1": [0]], stamps: [],
                renamed: ["0": ["renamed"]], rootName: "Custom"
            )
            XCTAssertFalse(torrent.isComplete)
            XCTAssertEqual(torrent.wantedBytes, 0)
            XCTAssertTrue(torrent.adoptMetadata(complete))
            XCTAssertTrue(torrent.have[0])
            XCTAssertTrue(torrent.isComplete)
            XCTAssertEqual(torrent.wantedBytes, Int64(pieceLength))
            XCTAssertEqual(torrent.leftBytes, 0)
            XCTAssertEqual(torrent.filePriority, [3, 0])
            XCTAssertEqual(torrent.name, "Custom")
            XCTAssertEqual(torrent.storage?.rootName, "Custom")
            XCTAssertEqual(torrent.storage?.renamed[0], ["renamed"])
            engineQueue.asyncAfter(deadline: .now() + 0.2) {
                let partials = torrent.resumeData()["partials"] as? [String: [Int]]
                XCTAssertEqual(partials?["1"], [0])
                XCTAssertFalse(torrent.have[0], "recheck removes a saved have whose file is absent")
                XCTAssertFalse(torrent.isComplete)
                XCTAssertEqual(torrent.leftBytes, Int64(pieceLength))
                checked.fulfill()
            }
        }
        wait(for: [checked], timeout: 3)

        let wrongRaw = BValue.d([
            "name": .s("wrong"), "piece length": .int(Int64(pieceLength)), "length": .int(Int64(pieceLength)),
            "pieces": .bytes(Data(count: 20)),
        ]).encoded
        let wrong = try TorrentInfo(raw: wrongRaw)
        engineQueue.sync {
            let torrent = Torrent(session: .shared, source: magnet, savePath: base, paused: true)
            XCTAssertFalse(torrent.adoptMetadata(TorrentSource(infoHash: magnet.infoHash, infoHashV2: nil, info: wrong, name: wrong.name)))
        }
    }

    func testFilesTouchingPieceBoundaries() throws {
        // Empty entries can share the start of a piece or fall inside it.
        let lengths: [Int64] = [0, 1024, 0, 0, 256, 0, 128, 1664, 5, 0]
        let files = lengths.enumerated().map { i, length in
            BValue.d(["length": .int(length), "path": .list([.s("f\(i)")]), "attr": .s(i == 4 ? "p" : "")])
        }
        let info = try TorrentInfo(raw: BValue.d([
            "name": .s("boundaries"), "piece length": .int(1024),
            "pieces": .bytes(Data(count: 4 * 20)), "files": .list(files),
        ]).encoded)
        let starts: [Int?] = [1, nil, 7, 8]
        for (piece, expected) in [[1], [4, 6, 7], [7], [8]].enumerated() {
            var touched = [Int]()
            info.forEachFile(touching: piece) { touched.append($0) }
            XCTAssertEqual(touched, expected)
            XCTAssertEqual(info.file(atPiece: piece), starts[piece])
        }
    }

    func testProgressWhenSkippingAnInFlightPiece() throws {
        let pieces = [Data(count: 16_384), Data(count: 16_384), Data(count: 4_096)]
        let info = try TorrentInfo(raw: BValue.d([
            "name": .s("progress"), "piece length": .int(16_384),
            "pieces": .bytes(pieces.map(sha1).reduce(Data(), +)),
            "files": .list([
                .d(["length": .int(16_384), "path": .list([.s("a")])]),
                .d(["length": .int(8_192), "path": .list([.s("pad")]), "attr": .s("p")]),
                .d(["length": .int(12_288), "path": .list([.s("b")])]),
            ]),
        ]).encoded)
        let source = TorrentSource(infoHash: info.infoHash, infoHashV2: nil, info: info, name: info.name)
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-progress-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let session = TorrentSession()
        let peer = Peer(transport: Pipe(connects: false), incoming: false)
        let torrent = engineQueue.sync {
            let t = Torrent(session: session, source: source, savePath: base, paused: true)
            peer.phase = .active
            peer.suggested = [0, 1, 2]
            t.handle(peer, 14, Data()) // Have all
            t.handle(peer, 1, Data()) // Unchoke
            XCTAssertEqual(peer.requests.count, 3)
            XCTAssertEqual(t.wantedBytes, 28_672)
            t.filePriority = [0, 1, 3]
            t.updatePriorities()
            XCTAssertEqual(t.wantedBytes, 12_288)
            XCTAssertEqual(t.leftBytes, 12_288)
            return t
        }
        let storage = try XCTUnwrap(engineQueue.sync { torrent.storage })
        for (i, left) in [Int64(12_288), 4_096, 0].enumerated() {
            var block = Data()
            block.put32(UInt32(i))
            block.put32(0)
            block.append(pieces[i])
            engineQueue.sync { torrent.handle(peer, 7, block) }
            // Wait for the block to pass through buffering, hashing and writing before its callback.
            session.disk.queue.sync {}
            session.disk.hashQueue.sync(flags: .barrier) {}
            session.disk.queue.sync {}
            engineQueue.sync {
                XCTAssertTrue(torrent.have[i])
                XCTAssertEqual(torrent.leftBytes, left)
                XCTAssertEqual(torrent.isComplete, left == 0)
                XCTAssertEqual(torrent.summary()["done"] as? Int64, 12_288 - left)
            }
            session.disk.queue.sync {
                // The next missing piece only matters if it belongs to the same file.
                XCTAssertTrue(storage.whole.contains(0))
                XCTAssertEqual(storage.whole.contains(2), i == 2)
            }
        }
    }

    func testDownloadsPageGetsOnlyTheFilesThatChanged() throws {
        let pieceLength = 16_384
        let raw = BValue.d([
            "name": .s("list"), "piece length": .int(Int64(pieceLength)),
            "pieces": .bytes(Data(repeating: 0, count: 60)),
            "files": .list(["a", "b", "c"].map { .d(["length": .int(Int64(pieceLength)), "path": .list([.s($0)])]) }),
        ]).encoded
        let info = try TorrentInfo(raw: raw)
        let source = TorrentSource(infoHash: info.infoHash, infoHashV2: nil, info: info, name: info.name)
        let magnet = TorrentSource(infoHash: info.infoHash, infoHashV2: nil, info: nil, name: info.infoHash.tHex)
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-files-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        engineQueue.sync {
            let torrent = Torrent(session: .shared, source: source, savePath: base, paused: true)
            _ = torrent.restore(info: info, have: Data([0x80]), priorities: [], partials: [:], stamps: [], renamed: [:], rootName: nil)
            // Other tabs get no file list at all.
            XCTAssertNil(torrent.detail()["filesSig"])
            XCTAssertNil(torrent.detail()["files"])

            // First look: the whole list and its state.
            let first = torrent.detail(files: "")
            XCTAssertEqual((first["files"] as? [[String: Any]])?.compactMap { $0["path"] as? String }, ["a", "b", "c"])
            XCTAssertEqual(first["fileDone"] as? [Int64], [Int64(pieceLength), 0, 0])
            XCTAssertEqual(first["filePriority"] as? [Int], [1, 1, 1])
            let sig = try! XCTUnwrap(first["filesSig"] as? String)

            // At rest: only the signature.
            let rest = torrent.detail(files: sig)
            XCTAssertEqual(rest["filesSig"] as? String, sig)
            XCTAssertNil(rest["files"]); XCTAssertNil(rest["fileDone"]); XCTAssertNil(rest["fileChanges"])

            // One file skipped: just that row.
            torrent.filePriority[1] = 0
            torrent.updatePriorities()
            let changed = torrent.detail(files: sig)
            XCTAssertNil(changed["files"]); XCTAssertNil(changed["fileDone"])
            let rows = try! XCTUnwrap(changed["fileChanges"] as? [[Any]])
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(rows.first?.first as? Int, 1)
            XCTAssertEqual(rows.first?.last as? Int, 0)
            let sig2 = try! XCTUnwrap(changed["filesSig"] as? String)
            XCTAssertNotEqual(sig2, sig)

            // A page still on the old state (another downloads tab) gets the whole state again.
            let stale = torrent.detail(files: sig)
            XCTAssertNil(stale["files"]); XCTAssertNil(stale["fileChanges"])
            XCTAssertEqual(stale["filePriority"] as? [Int], [1, 0, 1])

            // A rename changes the list itself.
            torrent.storage?.locked { $0.renamed[2] = ["renamed"] }
            let renamed = torrent.detail(files: sig2)
            XCTAssertEqual((renamed["files"] as? [[String: Any]])?.last?["path"] as? String, "renamed")
            XCTAssertEqual(renamed["filePriority"] as? [Int], [1, 0, 1])

            // Before the metadata arrives there is no list yet.
            let waiting = Torrent(session: .shared, source: magnet, savePath: base, paused: true)
            XCTAssertEqual(waiting.detail(files: "")["filesSig"] as? String, "")
        }
    }

    func testResumeTracksOnlyBlocksWrittenToDisk() throws {
        let raw = BValue.d([
            "name": .s("disk"), "piece length": .int(16_384), "length": .int(16_384), "pieces": .bytes(Data(count: 20)),
        ]).encoded
        let info = try TorrentInfo(raw: raw)
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-disk-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let storage = TorrentStorage(info: info, base: base)
        defer { storage.closeAll() }
        let disk = DiskIO()
        let done = expectation(description: "buffered then flushed")
        let bytes = Data(repeating: 7, count: 100)
        engineQueue.async {
            disk.write(storage, piece: 0, offset: 0, data: bytes, complete: false) { _ in }
            XCTAssertEqual(disk.durableBlocks(storage, candidates: [0: [0]]), [:])
            disk.drop(storage)
            XCTAssertEqual(disk.durableBlocks(storage, candidates: [0: [0]]), [0: [0]])
            XCTAssertEqual(try? storage.read(at: 0, length: bytes.count), bytes)
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
    }

    func testSettingsTableRoundTrip() {
        var s = TorrentSettings()
        XCTAssertFalse(s.seedAfterDownload, "no seeding unless asked")
        s.apply(["maxPeers": 77, "utp": false, "ratioLimit": 1.5, "proxyHost": "p.example", "unknown": 1])
        XCTAssertEqual(s.maxPeers, 77)
        XCTAssertFalse(s.utp)
        XCTAssertEqual(s.ratioLimit, 1.5)
        var t = TorrentSettings()
        t.apply(s.dict)
        XCTAssertEqual(t.dict as NSDictionary, s.dict as NSDictionary)
    }

    func testUTPRequiresHandshakeAndCapsReorderBuffer() throws {
        func makePacket(type: UInt8, connID: UInt16, seq: UInt16, ack: UInt16, payload: Data = Data()) -> Data {
            var p = Data(capacity: 20 + payload.count)
            p.append(type << 4 | 1)
            p.append(0)
            p.put16(connID)
            p.put32(1000)
            p.put32(0)
            p.put32(1 << 20)
            p.put16(seq)
            p.put16(ack)
            p.append(payload)
            return p
        }

        guard let serverUDP = UDPSocket(port: 0, v6: false),
              let peerUDP = UDPSocket(port: 0, v6: false) else {
            throw XCTSkip("UDP socket unavailable")
        }
        defer { serverUDP.close(); peerUDP.close() }

        let peerAddr = PeerAddr(ip: "127.0.0.1", port: peerUDP.port)
        let manager = UTPManager(socket: serverUDP)
        var accepted: UTPSocket?
        manager.onAccept = { accepted = $0 }

        let stateReceived = expectation(description: "server sent STATE reply")
        var serverSeq: UInt16 = 0
        peerUDP.onPacket = { data, _ in
            guard data.count >= 20, data[data.startIndex] >> 4 == UTPSocket.STATE else { return }
            serverSeq = UInt16(data[data.startIndex + 16]) << 8 | UInt16(data[data.startIndex + 17])
            stateReceived.fulfill()
        }

        let synConnID: UInt16 = 4200
        let synSeq: UInt16 = 100
        engineQueue.sync {
            // 1. Spoofed SYN creates a half-open socket without firing onAccept.
            manager.handle(makePacket(type: UTPSocket.SYN, connID: synConnID, seq: synSeq, ack: 0), from: peerAddr)
            XCTAssertNil(accepted)
            // 2. Out-of-order DATA with unverified ack is ignored while half-open.
            manager.handle(
                makePacket(type: UTPSocket.DATA, connID: synConnID &+ 1, seq: synSeq &+ 2, ack: 0, payload: Data(repeating: 0xAA, count: 1200)),
                from: peerAddr
            )
            XCTAssertNil(accepted)
        }
        wait(for: [stateReceived], timeout: 2)

        // 3. Acknowledging our STATE's sequence number completes the handshake and fires onAccept.
        engineQueue.sync {
            let validAck = serverSeq &- 1
            manager.handle(
                makePacket(type: UTPSocket.STATE, connID: synConnID &+ 1, seq: synSeq, ack: validAck),
                from: peerAddr
            )
            XCTAssertNotNil(accepted)
            XCTAssertEqual(accepted?.isConnected, true)
            XCTAssertEqual(accepted?.bufferedReorderBytes, 0)

            // 4. Oversized packet (> maxPacketPayload) is rejected.
            manager.handle(
                makePacket(type: UTPSocket.DATA, connID: synConnID &+ 1, seq: synSeq &+ 5, ack: validAck, payload: Data(repeating: 1, count: UTPSocket.maxPacketPayload + 1)),
                from: peerAddr
            )
            XCTAssertEqual(accepted?.bufferedReorderBytes, 0)

            // 5. Flooding out-of-order packets never exceeds receiveWindow (1 MiB).
            let chunk = Data(repeating: 0x42, count: 12_000)
            for offset in UInt16(2)..<UInt16(200) {
                manager.handle(
                    makePacket(type: UTPSocket.DATA, connID: synConnID &+ 1, seq: synSeq &+ offset, ack: validAck, payload: chunk),
                    from: peerAddr
                )
            }
            let buffered = accepted?.bufferedReorderBytes ?? 0
            XCTAssertGreaterThan(buffered, 0)
            XCTAssertLessThanOrEqual(buffered, UTPSocket.receiveWindow)
        }
    }

    #if !os(Windows)  // Its app has its own engine for these.
    func testHTTPTransferReconcileSegmentsAndValidatorCheck() {
        var missing = HTTPTransfer.State(url: URL(string: "https://example.com/file.bin")!)
        missing.total = 10_000
        missing.etag = "\"v1\""
        missing.segments = [HTTPTransfer.Segment(start: 0, pos: 5_000, end: 10_000)]
        HTTPTransfer.reconcileSegments(&missing, fileSize: 0)
        XCTAssertEqual(missing.segments, [HTTPTransfer.Segment(start: 0, pos: 0, end: .max)])
        XCTAssertEqual(missing.total, -1)
        XCTAssertNil(missing.etag)

        var truncated = HTTPTransfer.State(url: URL(string: "https://example.com/file.bin")!)
        truncated.total = 10_000
        truncated.segments = [
            HTTPTransfer.Segment(start: 0, pos: 4_000, end: 5_000),
            HTTPTransfer.Segment(start: 5_000, pos: 7_500, end: 10_000),
        ]
        HTTPTransfer.reconcileSegments(&truncated, fileSize: 3_000)
        XCTAssertEqual(truncated.segments[0].pos, 3_000)
        XCTAssertEqual(truncated.segments[1].pos, 5_000)

        XCTAssertTrue(HTTPTransfer.validatorsMatch(savedETag: "\"v1\"", savedLastModified: nil, responseETag: "\"v1\"", responseLastModified: nil))
        XCTAssertFalse(HTTPTransfer.validatorsMatch(savedETag: "\"v1\"", savedLastModified: nil, responseETag: "\"v2\"", responseLastModified: nil))
        XCTAssertFalse(HTTPTransfer.validatorsMatch(savedETag: nil, savedLastModified: "Mon, 01 Jan 2026 00:00:00 GMT", responseETag: nil, responseLastModified: "Tue, 02 Jan 2026 00:00:00 GMT"))
    }
    #endif

    func testDiskIOOverwriteReplacesBufferedBlockForWebSeed() throws {
        let pieceLength = 16_384
        let good = Data(repeating: 0x5A, count: pieceLength)
        let bad = Data(repeating: 0x11, count: pieceLength)
        let raw = BValue.d([
            "name": .s("seed.bin"), "piece length": .int(Int64(pieceLength)),
            "length": .int(Int64(pieceLength)), "pieces": .bytes(sha1(good)),
        ]).encoded
        let info = try TorrentInfo(raw: raw)
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-overwrite-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let storage = TorrentStorage(info: info, base: base)
        defer { storage.closeAll() }
        let disk = DiskIO()

        let done = expectation(description: "web seed overwrite verifies")
        engineQueue.async {
            // A stale/bad block is already buffered at offset 0.
            disk.write(storage, piece: 0, offset: 0, data: bad, complete: false) { _ in }
            // Web seed finishes the piece with overwrite: true -> replaces bad block and verifies.
            disk.write(storage, piece: 0, offset: 0, data: good, complete: true, overwrite: true) { result in
                if case .success(let check) = result {
                    XCTAssertTrue(check.ok)
                } else {
                    XCTFail("Expected successful verification after overwrite")
                }
                done.fulfill()
            }
        }
        wait(for: [done], timeout: 3)
    }

    func testTorrentSessionStaysOfflineWhileAllTorrentsPaused() throws {
        let raw = BValue.d([
            "name": .s("idle.bin"), "piece length": .int(16_384),
            "length": .int(16_384), "pieces": .bytes(Data(count: 20)),
        ]).encoded
        let info = try TorrentInfo(raw: raw)
        let source = TorrentSource(infoHash: info.infoHash, infoHashV2: nil, info: info, name: info.name)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-idle-session-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let session = TorrentSession()
        session.configure(directory: dir, savePath: dir, settings: ["dht": false, "lsd": false, "portMapping": false, "utp": false, "tcp": false], enabled: true)
        let added = expectation(description: "paused torrent added")
        var addedID = ""
        session.add(source, savePath: dir, paused: true) { result in
            if case .success(let id) = result { addedID = id }
            added.fulfill()
        }
        wait(for: [added], timeout: 2)
        XCTAssertFalse(session.isNetworkActive, "Paused torrent must not start network timers/sockets")

        session.perform(.resume, on: [addedID])
        XCTAssertTrue(session.isNetworkActive, "Resuming a torrent starts the network stack")

        session.perform(.pause, on: [addedID])
        XCTAssertFalse(session.isNetworkActive, "Pausing the last active torrent stops the network stack")
    }
}
