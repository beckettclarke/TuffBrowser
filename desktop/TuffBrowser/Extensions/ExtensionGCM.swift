import CryptoKit
import Foundation
import Network

// MARK: - Minimal Protobuf Wire Codec

/// Self-contained protobuf encoder/decoder for Chromium's GCM checkin & MCS wire protocols.
enum GCMProto {
    struct Writer {
        private(set) var data = Data()

        mutating func writeVarint(_ value: UInt64) {
            var v = value
            while v >= 0x80 {
                data.append(UInt8((v & 0x7F) | 0x80))
                v >>= 7
            }
            data.append(UInt8(v))
        }

        mutating func writeTag(_ field: Int, wireType: Int) {
            writeVarint(UInt64((field << 3) | (wireType & 7)))
        }

        mutating func writeInt64(_ field: Int, _ value: Int64) {
            writeTag(field, wireType: 0)
            writeVarint(UInt64(bitPattern: value))
        }

        mutating func writeUInt64(_ field: Int, _ value: UInt64) {
            writeTag(field, wireType: 0)
            writeVarint(value)
        }

        mutating func writeInt32(_ field: Int, _ value: Int32) {
            writeTag(field, wireType: 0)
            writeVarint(UInt64(bitPattern: Int64(value)))
        }

        mutating func writeBool(_ field: Int, _ value: Bool) {
            writeTag(field, wireType: 0)
            writeVarint(value ? 1 : 0)
        }

        mutating func writeFixed64(_ field: Int, _ value: UInt64) {
            writeTag(field, wireType: 1)
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        mutating func writeBytes(_ field: Int, _ bytes: Data) {
            writeTag(field, wireType: 2)
            writeVarint(UInt64(bytes.count))
            data.append(bytes)
        }

        mutating func writeString(_ field: Int, _ string: String) {
            writeBytes(field, Data(string.utf8))
        }

        mutating func writeMessage(_ field: Int, _ build: (inout Writer) -> Void) {
            var sub = Writer()
            build(&sub)
            writeBytes(field, sub.data)
        }
    }

    struct Reader {
        let bytes: [UInt8]
        var offset: Int = 0

        init(_ data: Data) {
            self.bytes = [UInt8](data)
        }

        var isAtEnd: Bool { offset >= bytes.count }

        mutating func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while offset < bytes.count, shift < 64 {
                let b = bytes[offset]
                offset += 1
                result |= UInt64(b & 0x7F) << shift
                if (b & 0x80) == 0 { return result }
                shift += 7
            }
            return nil
        }

        mutating func readFixed64() -> UInt64? {
            guard offset + 8 <= bytes.count else { return nil }
            var v: UInt64 = 0
            for i in 0..<8 {
                v |= UInt64(bytes[offset + i]) << UInt64(i * 8)
            }
            offset += 8
            return v
        }

        mutating func readFixed32() -> UInt32? {
            guard offset + 4 <= bytes.count else { return nil }
            var v: UInt32 = 0
            for i in 0..<4 {
                v |= UInt32(bytes[offset + i]) << UInt32(i * 8)
            }
            offset += 4
            return v
        }

        mutating func readLengthDelimited() -> Data? {
            guard let length = readVarint(), length <= UInt64(bytes.count - offset) else { return nil }
            let end = offset + Int(length)
            let slice = Data(bytes[offset..<end])
            offset = end
            return slice
        }

        mutating func readField() -> (field: Int, wireType: Int)? {
            guard !isAtEnd, let tag = readVarint() else { return nil }
            return (Int(tag >> 3), Int(tag & 7))
        }

        mutating func skip(wireType: Int) -> Bool {
            switch wireType {
            case 0: return readVarint() != nil
            case 1: return readFixed64() != nil
            case 2: return readLengthDelimited() != nil
            case 5: return readFixed32() != nil
            default: return false
            }
        }
    }

    static func encodeVarint(_ value: UInt64) -> Data {
        var w = Writer()
        w.writeVarint(value)
        return w.data
    }

    /// Reads a varint from the front of `data`, returning `(value, bytesConsumed)` or nil if incomplete.
    static func decodeVarintPrefix(_ data: Data) -> (value: UInt64, length: Int)? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        for (i, b) in data.enumerated() {
            if shift >= 64 { return nil }
            result |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 { return (result, i + 1) }
            shift += 7
        }
        return nil
    }
}

// MARK: - GCM & InstanceID Protocol Types

enum GCMWire {
    static let mcsVersion: UInt8 = 41
    static let heartbeatPingTag: UInt8 = 0
    static let heartbeatAckTag: UInt8 = 1
    static let loginRequestTag: UInt8 = 2
    static let loginResponseTag: UInt8 = 3
    static let closeTag: UInt8 = 4
    static let iqStanzaTag: UInt8 = 7
    static let dataMessageStanzaTag: UInt8 = 8

    static let checkinURL = URL(string: "https://android.clients.google.com/checkin")!
    static let registerURL = URL(string: "https://android.clients.google.com/c2dm/register3")!
    static let mcsHost = "mtalk.google.com"
    static let mcsPort: UInt16 = 5228
    static let appPackage = "org.chromium.mac"
    static let chromeVersion = "131.0.0.0"

    struct CheckinCredentials: Codable, Equatable {
        var androidID: UInt64
        var securityToken: UInt64
    }

    struct DataMessage: Equatable {
        var id: String = ""
        var from: String = ""
        var to: String = ""
        var category: String = ""
        var collapseKey: String?
        var appData: [String: String] = [:]
        var persistentID: String?
        var ttl: Int32?
        var sent: Int64?
        var regID: String?
        var rawData: Data?
    }

    /// Builds `checkin_proto.AndroidCheckinRequest` matching Chromium's desktop macOS check-in.
    static func encodeCheckinRequest(existing: CheckinCredentials? = nil) -> Data {
        var w = GCMProto.Writer()
        w.writeInt64(2, Int64(bitPattern: existing?.androidID ?? 0))
        w.writeMessage(4) { checkin in
            checkin.writeInt32(12, 3) // DEVICE_CHROME_BROWSER
            checkin.writeMessage(13) { chrome in
                chrome.writeInt32(1, 2) // PLATFORM_MAC
                chrome.writeString(2, chromeVersion)
                chrome.writeInt32(3, 1) // CHANNEL_STABLE
            }
        }
        if let token = existing?.securityToken, token != 0 {
            w.writeFixed64(13, token)
        }
        w.writeInt32(14, 3) // version = 3
        return w.data
    }

    /// Decodes `checkin_proto.AndroidCheckinResponse`.
    static func decodeCheckinResponse(_ data: Data) -> CheckinCredentials? {
        var r = GCMProto.Reader(data)
        var androidID: UInt64 = 0
        var securityToken: UInt64 = 0
        while let (field, wire) = r.readField() {
            switch (field, wire) {
            case (7, 1): androidID = r.readFixed64() ?? androidID
            case (8, 1): securityToken = r.readFixed64() ?? securityToken
            default:
                if !r.skip(wireType: wire) { return nil }
            }
        }
        guard androidID != 0, securityToken != 0 else { return nil }
        return CheckinCredentials(androidID: androidID, securityToken: securityToken)
    }

    /// Builds `mcs_proto.LoginRequest`.
    static func encodeLoginRequest(
        credentials: CheckinCredentials,
        receivedPersistentIDs: [String]
    ) -> Data {
        let aid = String(credentials.androidID)
        let sec = String(credentials.securityToken)
        let hexID = "android-" + String(credentials.androidID, radix: 16)
        var w = GCMProto.Writer()
        w.writeString(1, "chrome-\(chromeVersion)")
        w.writeString(2, "mcs.android.com")
        w.writeString(3, aid)
        w.writeString(4, aid)
        w.writeString(5, sec)
        w.writeMessage(6) { setting in
            setting.writeString(1, "new_vc")
            setting.writeString(2, "1")
        }
        for pid in receivedPersistentIDs {
            w.writeString(7, pid)
        }
        w.writeInt32(8, 2) // ANDROID_ID
        w.writeInt32(9, 1) // network_type = WIFI
        w.writeString(10, hexID)
        w.writeBool(11, true) // use_rmq2
        w.writeBool(12, false) // adaptive_heartbeat
        return w.data
    }

    /// Builds `mcs_proto.DataMessageStanza`.
    static func encodeDataMessage(_ msg: DataMessage) -> Data {
        var w = GCMProto.Writer()
        if !msg.id.isEmpty { w.writeString(2, msg.id) }
        w.writeString(3, msg.from)
        if !msg.to.isEmpty { w.writeString(4, msg.to) }
        w.writeString(5, msg.category)
        if let key = msg.collapseKey, !key.isEmpty { w.writeString(6, key) }
        for (k, v) in msg.appData.sorted(by: { $0.key < $1.key }) {
            w.writeMessage(7) { kv in
                kv.writeString(1, k)
                kv.writeString(2, v)
            }
        }
        if let pid = msg.persistentID, !pid.isEmpty { w.writeString(9, pid) }
        if let regID = msg.regID, !regID.isEmpty { w.writeString(13, regID) }
        if let ttl = msg.ttl { w.writeInt32(17, ttl) }
        if let sent = msg.sent { w.writeInt64(18, sent) }
        if let raw = msg.rawData { w.writeBytes(21, raw) }
        return w.data
    }

    /// Decodes `mcs_proto.DataMessageStanza`.
    static func decodeDataMessage(_ data: Data) -> DataMessage {
        var r = GCMProto.Reader(data)
        var msg = DataMessage()
        while let (field, wire) = r.readField() {
            switch (field, wire) {
            case (2, 2): if let d = r.readLengthDelimited() { msg.id = String(decoding: d, as: UTF8.self) }
            case (3, 2): if let d = r.readLengthDelimited() { msg.from = String(decoding: d, as: UTF8.self) }
            case (4, 2): if let d = r.readLengthDelimited() { msg.to = String(decoding: d, as: UTF8.self) }
            case (5, 2): if let d = r.readLengthDelimited() { msg.category = String(decoding: d, as: UTF8.self) }
            case (6, 2): if let d = r.readLengthDelimited() { msg.collapseKey = String(decoding: d, as: UTF8.self) }
            case (7, 2):
                if let pairData = r.readLengthDelimited() {
                    var pr = GCMProto.Reader(pairData)
                    var k = ""
                    var v = ""
                    while let (pf, pw) = pr.readField() {
                        if pf == 1, pw == 2, let kd = pr.readLengthDelimited() { k = String(decoding: kd, as: UTF8.self) }
                        else if pf == 2, pw == 2, let vd = pr.readLengthDelimited() { v = String(decoding: vd, as: UTF8.self) }
                        else if !pr.skip(wireType: pw) { break }
                    }
                    if !k.isEmpty { msg.appData[k] = v }
                }
            case (9, 2): if let d = r.readLengthDelimited() { msg.persistentID = String(decoding: d, as: UTF8.self) }
            case (13, 2): if let d = r.readLengthDelimited() { msg.regID = String(decoding: d, as: UTF8.self) }
            case (17, 0): if let v = r.readVarint() { msg.ttl = Int32(truncatingIfNeeded: v) }
            case (18, 0): if let v = r.readVarint() { msg.sent = Int64(bitPattern: v) }
            case (21, 2): msg.rawData = r.readLengthDelimited()
            default:
                if !r.skip(wireType: wire) { return msg }
            }
        }
        return msg
    }

    /// Frames a message for MCS (`[version?] + [tag] + varint(len) + payload`).
    static func frame(tag: UInt8, payload: Data, includeVersion: Bool = false) -> Data {
        var out = Data()
        if includeVersion { out.append(mcsVersion) }
        out.append(tag)
        out.append(GCMProto.encodeVarint(UInt64(payload.count)))
        out.append(payload)
        return out
    }

    /// Parses one complete MCS frame from the start of `buffer`, advancing `buffer` on success.
    static func consumeFrame(from buffer: inout Data, expectVersionByte: inout Bool) -> (tag: UInt8, payload: Data)? {
        var idx = 0
        if expectVersionByte {
            guard buffer.count >= 1 else { return nil }
            idx = 1
        }
        guard buffer.count > idx else { return nil }
        let tag = buffer[buffer.startIndex + idx]
        let lengthSlice = buffer.suffix(from: buffer.startIndex + idx + 1)
        guard let (payloadLen, varintBytes) = GCMProto.decodeVarintPrefix(lengthSlice) else { return nil }
        let total = idx + 1 + varintBytes + Int(payloadLen)
        guard buffer.count >= total else { return nil }
        let payloadStart = buffer.startIndex + idx + 1 + varintBytes
        let payload = Data(buffer[payloadStart..<(payloadStart + Int(payloadLen))])
        buffer.removeFirst(total)
        if expectVersionByte { expectVersionByte = false }
        return (tag, payload)
    }

    /// Encodes form-urlencoded parameters for `c2dm/register3`.
    static func formEncode(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = pairs.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
            let ev = v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }

    /// Parses a `c2dm/register3` reply (`token=...`, `deleted=...`, or `Error=...`).
    static func parseRegisterResponse(_ text: String) -> Result<String, ExtensionGCM.Failure> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for line in trimmed.split(whereSeparator: \.isNewline) {
            if let eq = line.firstIndex(of: "=") {
                let key = String(line[..<eq])
                let val = String(line[line.index(after: eq)...])
                if key == "token" { return .success(val) }
                if key == "deleted" { return .success(val) }
                if key == "Error" { return .failure(ExtensionGCM.Failure("GCM server error: \(val)")) }
            }
        }
        return .failure(ExtensionGCM.Failure("Unexpected GCM registration response."))
    }
}

// MARK: - ExtensionGCM (chrome.gcm + chrome.instanceID)

/// Native implementation of `chrome.gcm` and `chrome.instanceID`, speaking Chromium's open
/// GCM check-in (`android.clients.google.com/checkin`), token registration (`c2dm/register3`),
/// and persistent MCS TLS push channel (`mtalk.google.com:5228`).
///
/// The MCS connection only starts when an extension actually registers or listens for push
/// messages — zero background network activity otherwise.
final class ExtensionGCM: @unchecked Sendable {
    static let shared = ExtensionGCM()

    static let maxMessageSize = 4096
    static let maxTTL = 86_400
    static let maxSenderIDs = 100

    struct Failure: LocalizedError, Equatable {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    struct TokenKey: Codable, Hashable {
        var authorizedEntity: String
        var scope: String
    }

    struct ExtensionState: Codable {
        var instanceID: String?
        var creationTime: Double?
        var tokens: [String: String] = [:] // "\(authorizedEntity)\0\(scope)" -> token
        var gcmSenderIDs: [String]?
        var gcmRegistrationID: String?
    }

    struct PersistedState: Codable {
        var credentials: GCMWire.CheckinCredentials?
        var extensions: [String: ExtensionState] = [:]
        var receivedPersistentIDs: [String] = []
    }

    /// Injectable HTTP transport so unit tests never hit Google servers.
    typealias HTTPTransport = (URLRequest) async throws -> (Data, Int)
    /// Injectable MCS frame sender for tests.
    typealias MCSOutbound = (Data) -> Bool
    /// Injectable event emitter for tests.
    typealias EventSink = (String, [Any], String) -> Void

    private var state = PersistedState()
    private let file: URL
    private let http: HTTPTransport
    private let eventSink: EventSink
    private var outboundOverride: MCSOutbound?

    private let mcsQueue = DispatchQueue(label: "ca.beckettclarke.tuff.gcm.mcs")
    private var connection: NWConnection?
    private var mcsLoggedIn = false
    private var mcsBuffer = Data()
    private var expectVersionByte = true
    private var pendingOutbound: [(extensionID: String, messageID: String, frame: Data)] = []
    private var heartbeatTimer: DispatchSourceTimer?
    private var reconnectDelay: TimeInterval = 5
    private var allowLiveMCS: Bool

    init(
        file: URL = Paths.appSupport.appendingPathComponent("extension-gcm.json"),
        http: HTTPTransport? = nil,
        outboundOverride: MCSOutbound? = nil,
        eventSink: EventSink? = nil,
        allowLiveMCS: Bool = true
    ) {
        self.file = file
        self.allowLiveMCS = allowLiveMCS
        self.outboundOverride = outboundOverride
        self.http = http ?? { request in
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return (data, status)
        }
        self.eventSink = eventSink ?? { event, args, extensionID in
            DispatchQueue.main.async {
                ExtensionEventPush.shared.emit(event, args: args, to: extensionID)
            }
        }
        if let data = try? Data(contentsOf: file),
           let decoded = try? JSONDecoder().decode(PersistedState.self, from: data) {
            state = decoded
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: file, options: .atomic)
    }

    private static func tokenMapKey(authorizedEntity: String, scope: String) -> String {
        "\(authorizedEntity)\u{0}\(scope)"
    }

    /// Generates an 11-character base64url Firebase/Chromium Instance ID (8 random bytes,
    /// top nibble fixed to `0x7` per InstanceID spec).
    static func generateInstanceID() -> String {
        var bytes = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        bytes[0] = (bytes[0] & 0x0F) | 0x70
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: - chrome.instanceID

    func getID(extensionID: String) -> String {
        var ext = state.extensions[extensionID] ?? ExtensionState()
        if let existing = ext.instanceID, !existing.isEmpty { return existing }
        let id = Self.generateInstanceID()
        ext.instanceID = id
        ext.creationTime = Date().timeIntervalSince1970 * 1000
        state.extensions[extensionID] = ext
        save()
        return id
    }

    func getCreationTime(extensionID: String) -> Double {
        state.extensions[extensionID]?.creationTime ?? 0
    }

    func getToken(
        extensionID: String,
        authorizedEntity: String,
        scope: String,
        options: [String: String] = [:]
    ) async throws -> String {
        let entity = authorizedEntity.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanScope = scope.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !entity.isEmpty else { throw Failure("Invalid authorizedEntity parameter.") }
        guard !cleanScope.isEmpty else { throw Failure("Invalid scope parameter.") }

        let key = Self.tokenMapKey(authorizedEntity: entity, scope: cleanScope)
        if let cached = state.extensions[extensionID]?.tokens[key], !cached.isEmpty {
            ensureMCSIfNeeded()
            return cached
        }

        let instanceID = getID(extensionID: extensionID)
        let creds = try await ensureCheckin()
        var pairs: [(String, String)] = [
            ("app", GCMWire.appPackage),
            ("device", String(creds.androidID)),
            ("sender", entity),
            ("appid", instanceID),
            ("X-subtype", extensionID),
            ("X-scope", cleanScope),
            ("gmsv", "221514000"),
        ]
        for (k, v) in options.sorted(by: { $0.key < $1.key }) {
            let paramKey = k.hasPrefix("X-") ? k : "X-\(k)"
            pairs.append((paramKey, v))
        }
        let token = try await registerRequest(credentials: creds, pairs: pairs)
        var ext = state.extensions[extensionID] ?? ExtensionState()
        ext.tokens[key] = token
        state.extensions[extensionID] = ext
        save()
        ensureMCSIfNeeded()
        return token
    }

    func deleteToken(
        extensionID: String,
        authorizedEntity: String,
        scope: String
    ) async throws {
        let entity = authorizedEntity.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanScope = scope.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !entity.isEmpty else { throw Failure("Invalid authorizedEntity parameter.") }
        guard !cleanScope.isEmpty else { throw Failure("Invalid scope parameter.") }

        let key = Self.tokenMapKey(authorizedEntity: entity, scope: cleanScope)
        if let creds = state.credentials, let instanceID = state.extensions[extensionID]?.instanceID {
            let pairs: [(String, String)] = [
                ("app", GCMWire.appPackage),
                ("device", String(creds.androidID)),
                ("sender", entity),
                ("appid", instanceID),
                ("X-subtype", extensionID),
                ("X-scope", cleanScope),
                ("delete", "true"),
            ]
            _ = try? await registerRequest(credentials: creds, pairs: pairs)
        }
        state.extensions[extensionID]?.tokens.removeValue(forKey: key)
        save()
        stopMCSIfUnused()
    }

    func deleteID(extensionID: String) async throws {
        if let creds = state.credentials, let instanceID = state.extensions[extensionID]?.instanceID {
            let pairs: [(String, String)] = [
                ("app", GCMWire.appPackage),
                ("device", String(creds.androidID)),
                ("sender", "*"),
                ("appid", instanceID),
                ("X-subtype", extensionID),
                ("X-scope", "*"),
                ("delete", "true"),
            ]
            _ = try? await registerRequest(credentials: creds, pairs: pairs)
        }
        state.extensions[extensionID]?.instanceID = nil
        state.extensions[extensionID]?.creationTime = nil
        state.extensions[extensionID]?.tokens = [:]
        save()
        stopMCSIfUnused()
    }

    // MARK: - chrome.gcm

    func register(extensionID: String, senderIDs: [String]) async throws -> String {
        let cleaned = senderIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !cleaned.isEmpty, cleaned.count <= Self.maxSenderIDs,
              cleaned.allSatisfy({ !$0.isEmpty }) else {
            throw Failure("Invalid senderIds parameter.")
        }
        let sorted = cleaned.sorted()
        if let ext = state.extensions[extensionID],
           ext.gcmSenderIDs == sorted,
           let regID = ext.gcmRegistrationID, !regID.isEmpty {
            ensureMCSIfNeeded()
            return regID
        }
        let creds = try await ensureCheckin()
        let pairs: [(String, String)] = [
            ("app", GCMWire.appPackage),
            ("device", String(creds.androidID)),
            ("sender", sorted.joined(separator: ",")),
            ("X-subtype", extensionID),
        ]
        let regID = try await registerRequest(credentials: creds, pairs: pairs)
        var ext = state.extensions[extensionID] ?? ExtensionState()
        ext.gcmSenderIDs = sorted
        ext.gcmRegistrationID = regID
        state.extensions[extensionID] = ext
        save()
        ensureMCSIfNeeded()
        return regID
    }

    func unregister(extensionID: String) async throws {
        if let creds = state.credentials, let senders = state.extensions[extensionID]?.gcmSenderIDs {
            let pairs: [(String, String)] = [
                ("app", GCMWire.appPackage),
                ("device", String(creds.androidID)),
                ("sender", senders.joined(separator: ",")),
                ("X-subtype", extensionID),
                ("delete", "true"),
            ]
            _ = try? await registerRequest(credentials: creds, pairs: pairs)
        }
        state.extensions[extensionID]?.gcmSenderIDs = nil
        state.extensions[extensionID]?.gcmRegistrationID = nil
        save()
        stopMCSIfUnused()
    }

    /// Validates a `chrome.gcm.send(message)` payload per Chrome's specification.
    static func validateSendMessage(_ message: [String: Any]) throws -> (destinationID: String, messageID: String, ttl: Int32, data: [String: String]) {
        guard let dest = message["destinationId"] as? String, !dest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure("Invalid destinationId parameter.")
        }
        guard let msgID = message["messageId"] as? String, !msgID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure("Invalid messageId parameter.")
        }
        let ttl: Int
        if let rawTTL = message["timeToLive"] as? Int {
            ttl = rawTTL
        } else if let rawTTL = message["timeToLive"] as? Double {
            ttl = Int(rawTTL)
        } else {
            ttl = maxTTL
        }
        guard ttl >= 0 && ttl <= maxTTL else {
            throw Failure("timeToLive must be between 0 and \(maxTTL) seconds.")
        }
        guard let rawData = message["data"] as? [String: Any] else {
            throw Failure("Invalid data parameter.")
        }
        var data: [String: String] = [:]
        var totalBytes = 0
        for (key, value) in rawData {
            guard let strVal = value as? String else {
                throw Failure("Message data values must be strings.")
            }
            let lower = key.lowercased()
            if key.isEmpty || lower == "from" || lower == "collapse_key" || lower == "message_type"
                || lower.hasPrefix("google.") || lower.hasPrefix("goog.") {
                throw Failure("Reserved key in message data: \(key)")
            }
            totalBytes += key.utf8.count + strVal.utf8.count
            data[key] = strVal
        }
        guard totalBytes <= maxMessageSize else {
            throw Failure("Message size exceeds the \(maxMessageSize)-byte limit.")
        }
        return (dest, msgID, Int32(ttl), data)
    }

    func send(extensionID: String, message: [String: Any]) async throws -> String {
        let validated = try Self.validateSendMessage(message)
        let regID = state.extensions[extensionID]?.gcmRegistrationID
        let stanza = GCMWire.DataMessage(
            id: validated.messageID,
            from: "",
            to: validated.destinationID,
            category: extensionID,
            collapseKey: nil,
            appData: validated.data,
            persistentID: nil,
            ttl: validated.ttl,
            sent: Int64(Date().timeIntervalSince1970),
            regID: regID,
            rawData: nil
        )
        let frame = GCMWire.frame(tag: GCMWire.dataMessageStanzaTag, payload: GCMWire.encodeDataMessage(stanza))
        if let override = outboundOverride {
            if !override(frame) {
                emitSendError(extensionID: extensionID, messageID: validated.messageID, errorMessage: "Network error sending message.")
            }
            return validated.messageID
        }
        _ = try await ensureCheckin()
        ensureMCSIfNeeded(force: true)
        mcsQueue.async { [weak self] in
            guard let self else { return }
            if self.mcsLoggedIn, let conn = self.connection {
                self.sendRawFrame(frame, on: conn, extensionID: extensionID, messageID: validated.messageID)
            } else {
                self.pendingOutbound.append((extensionID, validated.messageID, frame))
            }
        }
        return validated.messageID
    }

    // MARK: - Check-in & Registration HTTP

    private func ensureCheckin() async throws -> GCMWire.CheckinCredentials {
        if let existing = state.credentials { return existing }
        var req = URLRequest(url: GCMWire.checkinURL)
        req.httpMethod = "POST"
        req.setValue("application/x-protobuf", forHTTPHeaderField: "Content-Type")
        req.httpBody = GCMWire.encodeCheckinRequest(existing: nil)
        req.timeoutInterval = 20
        let (data, status) = try await http(req)
        guard (200..<300).contains(status),
              let creds = GCMWire.decodeCheckinResponse(data) else {
            throw Failure("GCM check-in failed (HTTP \(status)).")
        }
        state.credentials = creds
        save()
        return creds
    }

    private func registerRequest(credentials: GCMWire.CheckinCredentials, pairs: [(String, String)]) async throws -> String {
        var req = URLRequest(url: GCMWire.registerURL)
        req.httpMethod = "POST"
        req.setValue("AidLogin \(credentials.androidID):\(credentials.securityToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = GCMWire.formEncode(pairs)
        req.timeoutInterval = 20
        let (data, status) = try await http(req)
        guard (200..<300).contains(status) else {
            throw Failure("GCM registration failed (HTTP \(status)).")
        }
        let text = String(decoding: data, as: UTF8.self)
        switch GCMWire.parseRegisterResponse(text) {
        case .success(let value): return value
        case .failure(let err): throw err
        }
    }

    // MARK: - MCS Persistent Connection & Inbound Dispatch

    func startListeningIfNeeded() {
        ensureMCSIfNeeded()
    }

    func extensionUnloaded(_ extensionID: String) {
        stopMCSIfUnused()
    }

    func extensionUninstalled(_ extensionID: String) {
        state.extensions.removeValue(forKey: extensionID)
        save()
        stopMCSIfUnused()
    }

    private var hasActiveRegistrations: Bool {
        state.extensions.values.contains { $0.gcmRegistrationID != nil || !$0.tokens.isEmpty }
    }

    private func ensureMCSIfNeeded(force: Bool = false) {
        guard allowLiveMCS, let creds = state.credentials else { return }
        guard force || hasActiveRegistrations else { return }
        mcsQueue.async { [weak self] in
            guard let self, self.connection == nil else { return }
            self.connectMCS(credentials: creds)
        }
    }

    private func stopMCSIfUnused() {
        guard !hasActiveRegistrations else { return }
        mcsQueue.async { [weak self] in
            self?.disconnectMCS()
        }
    }

    private func connectMCS(credentials: GCMWire.CheckinCredentials) {
        let conn = NWConnection(
            host: NWEndpoint.Host(GCMWire.mcsHost),
            port: NWEndpoint.Port(rawValue: GCMWire.mcsPort)!,
            using: .tls
        )
        connection = conn
        mcsLoggedIn = false
        mcsBuffer.removeAll(keepingCapacity: true)
        expectVersionByte = true

        conn.stateUpdateHandler = { [weak self] newState in
            guard let self, self.connection === conn else { return }
            switch newState {
            case .ready:
                self.reconnectDelay = 5
                let login = GCMWire.encodeLoginRequest(
                    credentials: credentials,
                    receivedPersistentIDs: self.state.receivedPersistentIDs
                )
                let frame = GCMWire.frame(tag: GCMWire.loginRequestTag, payload: login, includeVersion: true)
                conn.send(content: frame, completion: .contentProcessed { _ in })
                self.receiveLoop(on: conn)
                self.startHeartbeat(on: conn)
            case .failed, .cancelled:
                self.handleDisconnect(conn)
            default:
                break
            }
        }
        conn.start(queue: mcsQueue)
    }

    private func disconnectMCS() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        connection?.cancel()
        connection = nil
        mcsLoggedIn = false
        mcsBuffer.removeAll()
    }

    private func handleDisconnect(_ conn: NWConnection) {
        guard connection === conn else { return }
        disconnectMCS()
        let pending = pendingOutbound
        pendingOutbound.removeAll()
        for item in pending {
            emitSendError(extensionID: item.extensionID, messageID: item.messageID, errorMessage: "Connection closed before delivery.")
        }
        guard allowLiveMCS, hasActiveRegistrations, let creds = state.credentials else { return }
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2, 300)
        mcsQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.connection == nil, self.hasActiveRegistrations else { return }
            self.connectMCS(credentials: creds)
        }
    }

    private func startHeartbeat(on conn: NWConnection) {
        heartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: mcsQueue)
        timer.schedule(deadline: .now() + 600, repeating: 600)
        timer.setEventHandler { [weak self, weak conn] in
            guard let self, let conn, self.connection === conn, self.mcsLoggedIn else { return }
            let ping = GCMWire.frame(tag: GCMWire.heartbeatPingTag, payload: Data())
            conn.send(content: ping, completion: .contentProcessed { _ in })
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func sendRawFrame(_ frame: Data, on conn: NWConnection, extensionID: String, messageID: String) {
        conn.send(content: frame, completion: .contentProcessed { [weak self] error in
            if let error {
                self?.emitSendError(extensionID: extensionID, messageID: messageID, errorMessage: error.localizedDescription)
            }
        })
    }

    private func receiveLoop(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, self.connection === conn else { return }
            if let data, !data.isEmpty {
                self.mcsBuffer.append(data)
                while let frame = GCMWire.consumeFrame(from: &self.mcsBuffer, expectVersionByte: &self.expectVersionByte) {
                    self.handleInboundFrame(tag: frame.tag, payload: frame.payload, on: conn)
                }
            }
            if isComplete || error != nil {
                self.handleDisconnect(conn)
            } else {
                self.receiveLoop(on: conn)
            }
        }
    }

    private func handleInboundFrame(tag: UInt8, payload: Data, on conn: NWConnection) {
        switch tag {
        case GCMWire.heartbeatPingTag:
            let ack = GCMWire.frame(tag: GCMWire.heartbeatAckTag, payload: Data())
            conn.send(content: ack, completion: .contentProcessed { _ in })
        case GCMWire.loginResponseTag:
            mcsLoggedIn = true
            let queued = pendingOutbound
            pendingOutbound.removeAll()
            for item in queued {
                sendRawFrame(item.frame, on: conn, extensionID: item.extensionID, messageID: item.messageID)
            }
        case GCMWire.closeTag:
            handleDisconnect(conn)
        case GCMWire.dataMessageStanzaTag:
            let msg = GCMWire.decodeDataMessage(payload)
            handleInboundDataMessage(msg)
        default:
            break
        }
    }

    /// Processes an inbound `DataMessageStanza` and dispatches the appropriate `gcm.*` / `instanceID.*` event.
    /// Internal (not private) so unit tests can verify routing directly.
    func handleInboundDataMessage(_ msg: GCMWire.DataMessage) {
        if let pid = msg.persistentID, !pid.isEmpty {
            if state.receivedPersistentIDs.contains(pid) { return }
            state.receivedPersistentIDs.append(pid)
            if state.receivedPersistentIDs.count > 500 {
                state.receivedPersistentIDs.removeFirst(state.receivedPersistentIDs.count - 500)
            }
            save()
        }

        let targetExtensionID = resolveTargetExtension(for: msg)
        guard let extID = targetExtensionID else { return }

        let messageType = msg.appData["message_type"] ?? ""
        switch messageType {
        case "deleted_messages":
            eventSink("gcm.onMessagesDeleted", [], extID)
        case "send_error":
            let messageID = msg.appData["google.message_id"] ?? msg.id
            let errorMessage = msg.appData["error"] ?? "Message delivery failed."
            var details: [String: String] = [:]
            for (k, v) in msg.appData where k != "message_type" && k != "error" && k != "google.message_id" && k != "subtype" {
                details[k] = v
            }
            emitSendError(extensionID: extID, messageID: messageID, errorMessage: errorMessage, details: details)
        case "send_event":
            break
        default:
            if msg.appData["CMD"] == "RST" || msg.appData["cmd"] == "RST" {
                state.extensions[extID]?.tokens = [:]
                save()
                eventSink("instanceID.onTokenRefresh", [], extID)
                return
            }
            var userData: [String: String] = [:]
            for (k, v) in msg.appData {
                let lower = k.lowercased()
                if lower == "subtype" || lower == "from" || lower == "collapse_key" || lower == "message_type"
                    || lower.hasPrefix("google.") || lower.hasPrefix("goog.") {
                    continue
                }
                userData[k] = v
            }
            var payload: [String: Any] = ["data": userData]
            if !msg.from.isEmpty { payload["from"] = msg.from }
            if let collapseKey = msg.collapseKey, !collapseKey.isEmpty { payload["collapseKey"] = collapseKey }
            eventSink("gcm.onMessage", [payload], extID)
        }
    }

    private func resolveTargetExtension(for msg: GCMWire.DataMessage) -> String? {
        if let subtype = msg.appData["subtype"], !subtype.isEmpty {
            return subtype
        }
        if !msg.category.isEmpty, msg.category != GCMWire.appPackage {
            return msg.category
        }
        if state.extensions.count == 1 {
            return state.extensions.keys.first
        }
        return nil
    }

    private func emitSendError(
        extensionID: String,
        messageID: String,
        errorMessage: String,
        details: [String: String] = [:]
    ) {
        eventSink("gcm.onSendError", [[
            "messageId": messageID,
            "errorMessage": errorMessage,
            "details": details,
        ]], extensionID)
    }
}
