// What the torrent engine uses of Apple's Network framework, over Winsock: TCP and UDP connections, a TCP listener, proxies, and the list of
// network interfaces. The names and behaviour are Apple's, so the engine is the same on both (desktop/TuffBrowser/Downloads/Engine).
#if os(Windows)
import Dispatch
import Foundation
import FoundationNetworking
@_exported import WinSDK

// MARK: Addresses

public struct IPv4Address: Hashable, CustomStringConvertible {
    public let description: String
    public init?(_ text: String) {
        var out = in_addr()
        guard text.split(separator: ".", omittingEmptySubsequences: false).count == 4, inet_pton(AF_INET, text, &out) == 1 else { return nil }
        description = text
    }
}

public struct IPv6Address: Hashable, CustomStringConvertible {
    public let description: String
    public init?(_ text: String) {
        var out = in6_addr()
        guard inet_pton(AF_INET6, String(text.prefix { $0 != "%" }), &out) == 1 else { return nil }
        description = text
    }
}

public struct NWInterface: Hashable {
    public let name: String
    public let index: Int
}

public enum NWEndpoint {
    public enum Host: Hashable, CustomStringConvertible {
        case name(String, NWInterface?)
        case ipv4(IPv4Address)
        case ipv6(IPv6Address)

        public init(_ text: String) {
            if let v4 = IPv4Address(text) { self = .ipv4(v4) } else if let v6 = IPv6Address(text) { self = .ipv6(v6) } else { self = .name(text, nil) }
        }

        public var description: String {
            switch self {
            case .name(let name, _): name
            case .ipv4(let address): address.description
            case .ipv6(let address): address.description
            }
        }
    }

    public struct Port: Hashable, CustomStringConvertible {
        public let rawValue: UInt16
        public init?(rawValue: UInt16) { self.rawValue = rawValue }
        public var description: String { "\(rawValue)" }
    }

    case hostPort(host: Host, port: Port)

    init?(_ address: sockaddr_storage) {
        var (address, host, port) = (address, [CChar](repeating: 0, count: 64), UInt16(0))
        let isV6 = Int32(address.ss_family) == AF_INET6
        let ok = withUnsafePointer(to: &address) { p in
            if isV6 {
                p.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { port = UInt16(bigEndian: $0.pointee.sin6_port); var a = $0.pointee.sin6_addr; return inet_ntop(AF_INET6, &a, &host, 64) != nil }
            } else {
                p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { port = UInt16(bigEndian: $0.pointee.sin_port); var a = $0.pointee.sin_addr; return inet_ntop(AF_INET, &a, &host, 64) != nil }
            }
        }
        guard ok, let port = Port(rawValue: port) else { return nil }
        self = .hostPort(host: Host(String(cString: host)), port: port)
    }
}

public enum NWError: Error, CustomStringConvertible, LocalizedError {
    case posix(Int32)
    case refused(String)
    public var description: String {
        switch self {
        case .posix(let code): Winsock.message(code)
        case .refused(let why): why
        }
    }
    public var errorDescription: String? { description }
}

// MARK: Choices

public enum NWProtocolTCP {
    public final class Options {
        public var connectionTimeout = 60, noDelay = false
        public init() {}
    }
}

public final class ProxyConfiguration {
    enum Kind { case socks, http }
    let kind: Kind, endpoint: NWEndpoint
    private(set) var user = "", password = ""

    public init(socksv5Proxy: NWEndpoint) { (kind, endpoint) = (.socks, socksv5Proxy) }
    public init(httpCONNECTProxy: NWEndpoint, tlsOptions: Never?) { (kind, endpoint) = (.http, httpCONNECTProxy) }
    public func applyCredential(username: String, password: String) { (user, self.password) = (username, password) }

    /// As curl, which web requests go through, takes it. Names are looked up by the proxy.
    var address: String {
        guard case .hostPort(let host, let port) = endpoint else { return "" }
        func escape(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }
        let at = if case .ipv6(let v6) = host { "[\(v6)]:\(port)" } else { "\(host):\(port)" }
        return (kind == .socks ? "socks5h://" : "http://") + (user.isEmpty ? "" : "\(escape(user)):\(escape(password))@") + at
    }
}

public final class NWParameters {
    public final class PrivacyContext {
        public var proxyConfigurations: [ProxyConfiguration] = []
        public init(description: String) {}
    }

    let isUDP: Bool
    let options: NWProtocolTCP.Options
    /// Left alone: on Windows it would let two programs share the port, which only one of them would hear from.
    public var allowLocalEndpointReuse = false
    public var requiredInterface: NWInterface?
    private(set) var proxy: ProxyConfiguration?

    public init(tls: Never?, tcp: NWProtocolTCP.Options) { (isUDP, options) = (false, tcp) }
    private init(isUDP: Bool) { (self.isUDP, options) = (isUDP, .init()) }
    public static var tcp: NWParameters { .init(isUDP: false) }
    public static var udp: NWParameters { .init(isUDP: true) }
    public func setPrivacyContext(_ context: PrivacyContext) { proxy = context.proxyConfigurations.first }
}

extension URLSessionConfiguration {
    /// Web requests go through curl, which has one proxy for the whole process: the torrent engine has a process of its own.
    public var proxyConfigurations: [ProxyConfiguration] {
        get { [] }
        set { WebProxy.use(newValue.first) }
    }
}

public enum WebProxy {
    public static func use(_ proxy: ProxyConfiguration?) {
        for name in ["ALL_PROXY", "HTTPS_PROXY", "http_proxy"] { _ = SetEnvironmentVariableA(name, proxy?.address) }
        _ = SetEnvironmentVariableA("NO_PROXY", proxy == nil ? nil : "localhost,127.0.0.0/8,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16")
    }
}

// MARK: Connections

/// Everything happens on the queue it's started with.
public final class NWConnection: @unchecked Sendable {
    public enum State { case setup, waiting(NWError), preparing, ready, failed(NWError), cancelled }
    public enum SendCompletion { case contentProcessed((NWError?) -> Void), idempotent }
    public struct NWPath { public let remoteEndpoint: NWEndpoint? }
    public final class ContentContext {}

    public private(set) var endpoint: NWEndpoint
    public private(set) var currentPath: NWPath?
    public var stateUpdateHandler: ((State) -> Void)?

    private typealias Receive = (least: Int, most: Int, done: (Data?, Bool, NWError?) -> Void)
    private let parameters: NWParameters
    private var socket = Winsock.noSocket
    private var queue = DispatchQueue.main
    private var isReady = false, isOver = false, waitsToRead = false, waitsToWrite = false
    private var outgoing: [(data: Data, sent: Int, done: SendCompletion)] = []
    private var receives: [Receive] = []
    private var early = Data()
    private var buffer: [UInt8] = []

    public init(host: NWEndpoint.Host, port: NWEndpoint.Port, using parameters: NWParameters) {
        (endpoint, self.parameters) = (.hostPort(host: host, port: port), parameters)
    }

    init(accepted socket: SOCKET, from endpoint: NWEndpoint) {
        (self.socket, self.endpoint, parameters) = (socket, endpoint, .tcp)
        currentPath = NWPath(remoteEndpoint: endpoint)
    }

    deinit { close() }

    public func start(queue: DispatchQueue) {
        self.queue = queue
        queue.async { [self] in
            if socket != Winsock.noSocket { ready() } else { connect(to: parameters.proxy?.endpoint ?? endpoint) }
        }
    }

    public func cancel() {
        queue.async { [self] in
            guard !isOver else { return }
            finish()
            stateUpdateHandler?(.cancelled)
            stateUpdateHandler = nil
        }
    }

    private func fail(_ error: NWError) {
        guard !isOver else { return }
        finish()
        stateUpdateHandler?(.failed(error))
    }

    private func finish() {
        isOver = true
        close()
        let (sends, waiting) = (outgoing, receives)
        (outgoing, receives) = ([], [])
        for send in sends { if case .contentProcessed(let done) = send.done { done(.posix(10053)) } }
        for receive in waiting { receive.done(nil, true, .posix(10053)) }
    }

    private func close() {
        guard socket != Winsock.noSocket else { return }
        SocketPoller.shared.forget(socket)
        closesocket(socket)
        socket = Winsock.noSocket
    }

    // MARK: Connecting

    private func connect(to endpoint: NWEndpoint) {
        guard case .hostPort(let host, let port) = endpoint else { return }
        if !parameters.isUDP {
            queue.asyncAfter(deadline: .now() + .seconds(parameters.options.connectionTimeout)) { [weak self] in
                if let self, !self.isReady { self.fail(.posix(10060)) }
            }
        }
        let isUDP = parameters.isUDP
        func look() -> ([sockaddr_storage], Int32) {
            guard Winsock.isStarted else { return ([], 10093) }
            var hints = addrinfo()
            hints.ai_socktype = isUDP ? SOCK_DGRAM : SOCK_STREAM
            if case .name = host {} else { hints.ai_flags = 4 }  // AI_NUMERICHOST
            var result: UnsafeMutablePointer<addrinfo>?
            let code = getaddrinfo(host.description, port.description, &hints, &result)
            defer { freeaddrinfo(result) }
            var (found, next): ([sockaddr_storage], UnsafeMutablePointer<addrinfo>?) = ([], result)
            while let info = next {
                if let address = info.pointee.ai_addr, info.pointee.ai_addrlen <= MemoryLayout<sockaddr_storage>.size {
                    var out = sockaddr_storage()
                    memcpy(&out, address, Int(info.pointee.ai_addrlen))
                    found.append(out)
                }
                next = info.pointee.ai_next
            }
            // IPv4 first: a PC without IPv6 may still have names answered with it.
            return (found.filter { Int32($0.ss_family) == AF_INET } + found.filter { Int32($0.ss_family) != AF_INET }, code)
        }
        guard case .name = host else {
            let (found, code) = look()
            open(found, otherwise: .posix(code))
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let (found, code) = look()
            self?.queue.async { self?.open(found, otherwise: .posix(code)) }
        }
    }

    private func open(_ addresses: [sockaddr_storage], otherwise error: NWError) {
        guard !isOver else { return }
        guard var address = addresses.first else { fail(error); return }
        let rest = Array(addresses.dropFirst())
        let family = Int32(address.ss_family)
        guard let s = Winsock.make(family, parameters.isUDP ? SOCK_DGRAM : SOCK_STREAM) else { fail(.posix(WSAGetLastError())); return }
        socket = s
        if !parameters.isUDP, parameters.options.noDelay { Winsock.set(s, 6, 1, 1) }
        if let interface = parameters.requiredInterface { Winsock.use(interface: UInt32(interface.index), s, v6: family == AF_INET6) }
        let length = Int32(family == AF_INET6 ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { WinSDK.connect(s, $0, length) } }
        currentPath = NWPath(remoteEndpoint: NWEndpoint(address))
        if result == 0 { opened(); return }
        let code = WSAGetLastError()
        guard code == WSAEWOULDBLOCK else { close(); open(rest, otherwise: .posix(code)); return }
        SocketPoller.shared.wait(s, writes: true, on: queue) { [weak self] in
            guard let self, !self.isOver, self.socket == s else { return }
            var (code, size) = (Int32(0), Int32(4))
            _ = withUnsafeMutableBytes(of: &code) { getsockopt(s, SOL_SOCKET, SO_ERROR, $0.baseAddress!.assumingMemoryBound(to: CChar.self), &size) }
            if code == 0 { self.opened() } else { self.close(); self.open(rest, otherwise: .posix(code)) }
        }
    }

    private func opened() {
        guard let proxy = parameters.proxy, !parameters.isUDP else { ready(); return }
        if proxy.kind == .socks { throughSocks(proxy) } else { throughHTTP(proxy) }
    }

    private func ready() {
        guard !isOver, !isReady else { return }
        isReady = true
        stateUpdateHandler?(.ready)
        write()
        read()
    }

    // MARK: Proxies

    private func say(_ bytes: [UInt8]) { outgoing.append((Data(bytes), 0, .idempotent)); write() }

    /// Reads until `enough` says how many bytes are the answer, and keeps what came after them.
    private func hear(_ enough: @escaping (Data) -> Int?, then: @escaping (Data) -> Void) {
        if let count = enough(early) {
            let answer = Data(early.prefix(count))
            early = Data(early.dropFirst(count))
            then(answer)
            return
        }
        guard early.count < 16 << 10 else { fail(.refused("the proxy’s answer couldn’t be read")); return }
        receives.append((1, 4096, { [weak self] data, isOver, error in
            guard let self, !self.isOver else { return }
            if let data { self.early.append(data) }
            if isOver || error != nil { self.fail(error ?? .refused("the proxy closed the connection")) } else { self.hear(enough, then: then) }
        }))
        read()
    }

    private func throughSocks(_ proxy: ProxyConfiguration) {
        guard case .hostPort(let host, let port) = endpoint else { return }
        let named = !proxy.user.isEmpty
        say(named ? [5, 2, 0, 2] : [5, 1, 0])
        func ask() {
            var request: [UInt8] = [5, 1, 0]
            switch host {
            case .ipv4(let v4): request += [1] + v4.description.split(separator: ".").compactMap { UInt8($0) }
            case .ipv6(let v6):
                var a = in6_addr()
                _ = inet_pton(AF_INET6, v6.description, &a)
                request += [4] + withUnsafeBytes(of: &a) { Array($0) }
            case .name(let name, _): request += [3, UInt8(clamping: name.utf8.count)] + Array(name.utf8.prefix(255))
            }
            say(request + [UInt8(port.rawValue >> 8), UInt8(port.rawValue & 0xFF)])
            hear({ d in
                guard d.count >= 5 else { return nil }
                let count = switch d[3] { case 1: 10; case 4: 22; default: 7 + Int(d[4]) }
                return d.count >= count ? count : nil
            }) { [weak self] answer in
                if answer[1] == 0 { self?.ready() } else { self?.fail(.refused("the proxy couldn’t connect (\(answer[1]))")) }
            }
        }
        hear({ $0.count >= 2 ? 2 : nil }) { [weak self] answer in
            guard let self else { return }
            switch answer[1] {
            case 0: ask()
            case 2 where named:
                let (user, password) = (Array(proxy.user.utf8.prefix(255)), Array(proxy.password.utf8.prefix(255)))
                self.say([1, UInt8(user.count)] + user + [UInt8(password.count)] + password)
                self.hear({ $0.count >= 2 ? 2 : nil }) { [weak self] in if $0[1] == 0 { ask() } else { self?.fail(.refused("the proxy refused the password")) } }
            default: self.fail(.refused("the proxy wants a password"))
            }
        }
    }

    private func throughHTTP(_ proxy: ProxyConfiguration) {
        guard case .hostPort(let host, let port) = endpoint else { return }
        let to = if case .ipv6(let v6) = host { "[\(v6)]:\(port)" } else { "\(host):\(port)" }
        let sign = proxy.user.isEmpty ? "" : "Proxy-Authorization: Basic \(Data("\(proxy.user):\(proxy.password)".utf8).base64EncodedString())\r\n"
        say(Array("CONNECT \(to) HTTP/1.1\r\nHost: \(to)\r\n\(sign)\r\n".utf8))
        hear({ $0.range(of: Data("\r\n\r\n".utf8)).map { $0.upperBound } }) { [weak self] answer in
            let status = String(decoding: answer.prefix(32), as: UTF8.self).split(separator: " ").dropFirst().first.map(String.init) ?? "?"
            if status.hasPrefix("2") { self?.ready() } else { self?.fail(.refused("the proxy couldn’t connect (\(status))")) }
        }
    }

    // MARK: Sending and receiving

    public func send(content: Data?, completion: SendCompletion) {
        queue.async { [self] in
            guard !isOver else { if case .contentProcessed(let done) = completion { done(.posix(10053)) }; return }
            outgoing.append((content ?? Data(), 0, completion))
            if isReady { write() }
        }
    }

    private func write() {
        guard !waitsToWrite else { return }
        while !isOver, let (data, sent, done) = outgoing.first {
            let count = data.withUnsafeBytes { buf in
                buf.count == sent ? 0 : WinSDK.send(socket, buf.baseAddress! + sent, Int32(min(buf.count - sent, 1 << 20)), 0)
            }
            if count < 0 {
                let code = WSAGetLastError()
                guard code == WSAEWOULDBLOCK else { fail(.posix(code)); return }
                waitsToWrite = true
                SocketPoller.shared.wait(socket, writes: true, on: queue) { [weak self] in self?.waitsToWrite = false; self?.write() }
                return
            }
            if sent + Int(count) < data.count { outgoing[0].sent += Int(count); continue }
            outgoing.removeFirst()
            if case .contentProcessed(let done) = done { done(nil) }
        }
    }

    public func receive(minimumIncompleteLength: Int, maximumLength: Int, completion: @escaping (Data?, ContentContext?, Bool, NWError?) -> Void) {
        queue.async { [self] in ask((minimumIncompleteLength, maximumLength, { completion($0, nil, $1, $2) })) }
    }

    public func receiveMessage(completion: @escaping (Data?, ContentContext?, Bool, NWError?) -> Void) {
        queue.async { [self] in ask((1, 65536, { completion($0, nil, $2 == nil, $2) })) }
    }

    private func ask(_ receive: Receive) {
        guard !isOver else { receive.done(nil, true, .posix(10053)); return }
        receives.append(receive)
        if isReady { read() }
    }

    private func read() {
        guard !waitsToRead else { return }
        while !isOver, socket != Winsock.noSocket, let receive = receives.first {
            if isReady, !early.isEmpty {
                let data = Data(early.prefix(receive.most))
                early = Data(early.dropFirst(data.count))
                receives.removeFirst()
                receive.done(data, false, nil)
                continue
            }
            if buffer.count < receive.most { buffer = [UInt8](repeating: 0, count: receive.most) }
            let s = socket
            let count = buffer.withUnsafeMutableBytes { recv(s, $0.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(receive.most), 0) }
            if count > 0 || count == 0 && parameters.isUDP {
                receives.removeFirst()
                receive.done(Data(buffer[0..<Int(count)]), false, nil)
            } else if count == 0 {
                receives.removeFirst()
                receive.done(nil, true, nil)
                return
            } else {
                let code = WSAGetLastError()
                guard code == WSAEWOULDBLOCK else { fail(.posix(code)); return }
                waitsToRead = true
                SocketPoller.shared.wait(s, writes: false, on: queue) { [weak self] in self?.waitsToRead = false; self?.read() }
                return
            }
        }
    }
}

// MARK: Listening

public final class NWListener: @unchecked Sendable {
    public enum State { case setup, waiting(NWError), ready, failed(NWError), cancelled }
    public var newConnectionHandler: ((NWConnection) -> Void)?
    public var stateUpdateHandler: ((State) -> Void)?

    private let parameters: NWParameters, port: NWEndpoint.Port
    private var sockets: [SOCKET] = []
    private var queue = DispatchQueue.main

    public init(using parameters: NWParameters, on port: NWEndpoint.Port) throws { (self.parameters, self.port) = (parameters, port) }
    deinit { close() }

    public func start(queue: DispatchQueue) {
        self.queue = queue
        queue.async { [self] in
            var error = NWError.posix(10048)
            for v6 in [false, true] {
                guard let s = Winsock.make(v6 ? AF_INET6 : AF_INET, SOCK_STREAM) else { continue }
                Winsock.set(s, SOL_SOCKET, ~4, 1)  // SO_EXCLUSIVEADDRUSE
                if v6 { Winsock.set(s, 41, 27, 1) }  // IPV6_V6ONLY
                var address = sockaddr_storage()
                address.ss_family = ADDRESS_FAMILY(v6 ? AF_INET6 : AF_INET)
                // Through one interface: only its own address is listened on.
                if let interface = parameters.requiredInterface {
                    guard let its = Winsock.interfaces().first(where: { $0.name == interface.name })?.addresses.first(where: { $0.ss_family == address.ss_family }) else { closesocket(s); continue }
                    address = its
                }
                if Winsock.isLocalOnly, case .hostPort(let local, _)? = NWEndpoint(address), local != .ipv4(IPv4Address("127.0.0.1")!) {
                    withUnsafeMutablePointer(to: &address) { p in
                        if v6 { p.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { _ = inet_pton(AF_INET6, "::1", &$0.pointee.sin6_addr) } }
                        else { p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { _ = inet_pton(AF_INET, "127.0.0.1", &$0.pointee.sin_addr) } }
                    }
                }
                let number = port.rawValue.bigEndian
                let length = Int32(v6 ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
                let bound = withUnsafeMutablePointer(to: &address) { p in
                    p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_port = number }  // In the same place in both kinds.
                    return p.withMemoryRebound(to: sockaddr.self, capacity: 1) { WinSDK.bind(s, $0, length) }
                }
                guard bound == 0, WinSDK.listen(s, 128) == 0 else { error = .posix(WSAGetLastError()); closesocket(s); continue }
                sockets.append(s)
                accept(s)
            }
            stateUpdateHandler?(sockets.isEmpty ? .failed(error) : .ready)
        }
    }

    private func accept(_ s: SOCKET) {
        while sockets.contains(s) {
            var (from, length) = (sockaddr_storage(), Int32(MemoryLayout<sockaddr_storage>.size))
            let new = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { WinSDK.accept(s, $0, &length) } }
            guard new != Winsock.noSocket else { break }
            var on: UInt32 = 1
            _ = ioctlsocket(new, Winsock.ioctl(0x8004667E), &on)
            _ = SetHandleInformation(HANDLE(bitPattern: UInt(new)), DWORD(HANDLE_FLAG_INHERIT), 0)
            Winsock.set(new, 6, 1, 1)
            guard let endpoint = NWEndpoint(from), let newConnectionHandler else { closesocket(new); continue }
            newConnectionHandler(NWConnection(accepted: new, from: endpoint))
        }
        guard sockets.contains(s) else { return }
        SocketPoller.shared.wait(s, writes: false, on: queue) { [weak self] in self?.accept(s) }
    }

    /// At once, so another can listen on the same port. On the queue it was started with.
    public func cancel() { close() }

    private func close() {
        for s in sockets { SocketPoller.shared.forget(s); closesocket(s) }
        sockets = []
    }
}

// MARK: Networks

public final class NWPathMonitor: @unchecked Sendable {
    public struct NWPath {
        public enum Status { case satisfied, unsatisfied }
        public let status: Status
        public let availableInterfaces: [NWInterface]
    }

    public var pathUpdateHandler: ((NWPath) -> Void)?
    private var timer: DispatchSourceTimer?
    private var last: [String]?

    public init() {}
    deinit { timer?.cancel() }

    /// Looks every few seconds, while torrents run: Windows' own notices need a thread and tell less.
    public func start(queue: DispatchQueue) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 10, leeway: .seconds(2))
        timer.setEventHandler { [weak self] in self?.look() }
        timer.resume()
        self.timer = timer
    }

    private func look() {
        let all = Winsock.interfaces().filter { !$0.addresses.isEmpty && $0.index != 1 }
        let now = all.map { "\($0.name) \($0.addresses.compactMap(NWEndpoint.init).filter { if case .hostPort(.ipv4, _) = $0 { true } else { false } })" }.sorted()
        guard now != last else { return }
        last = now
        pathUpdateHandler?(NWPath(status: all.contains { !$0.gateways.isEmpty } ? .satisfied : .unsatisfied, availableInterfaces: all.map { NWInterface(name: $0.name, index: Int($0.index)) }))
    }

    public func cancel() { timer?.cancel(); timer = nil }
}
#endif
