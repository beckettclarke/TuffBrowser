// Winsock, as Apple's Network framework stand-in (Network.swift) and the torrent engine's own UDP socket need it.
#if os(Windows)
import Dispatch
import Foundation
import WinSDK

public enum Winsock {
    /// Winsock has to be started once in a process.
    public static let isStarted: Bool = {
        var data = WSADATA()
        return WSAStartup(0x0202, &data) == 0
    }()

    /// For trying torrents without Windows Firewall asking about them: only this PC can reach what listens.
    public static let isLocalOnly = ProcessInfo.processInfo.environment["TUFF_TORRENTS_LOCAL"] != nil

    static let noSocket = SOCKET(bitPattern: -1)

    /// A socket that never makes anyone wait.
    static func make(_ family: Int32, _ kind: Int32) -> SOCKET? {
        guard isStarted else { return nil }
        let s = WinSDK.socket(family, kind, 0)
        guard s != noSocket else { return nil }
        var on: UInt32 = 1
        _ = ioctlsocket(s, ioctl(0x8004667E), &on)  // FIONBIO
        // Programs Tuff starts don't get it.
        _ = SetHandleInformation(HANDLE(bitPattern: UInt(s)), DWORD(HANDLE_FLAG_INHERIT), 0)
        if kind == SOCK_DGRAM { ignoreUnreachable(s) }
        return s
    }

    static func ioctl(_ code: UInt32) -> Int32 { Int32(bitPattern: code) }

    /// Otherwise one peer that has gone makes the next read of a UDP socket fail (SIO_UDP_CONNRESET).
    public static func ignoreUnreachable(_ s: SOCKET) {
        var off: Int32 = 0
        var got: DWORD = 0
        _ = WSAIoctl(s, 0x9800000C, &off, 4, nil, 0, &got, nil, nil)
    }

    static func set(_ s: SOCKET, _ level: Int32, _ option: Int32, _ value: Int32) {
        var value = value
        _ = withUnsafeBytes(of: &value) { setsockopt(s, level, option, $0.baseAddress!.assumingMemoryBound(to: CChar.self), 4) }
    }

    /// Only through one network interface (IP_UNICAST_IF, whose IPv4 kind wants the number's bytes the other way round).
    public static func use(interface index: UInt32, _ s: SOCKET, v6: Bool) {
        if v6 { set(s, 41, 31, Int32(bitPattern: index)) } else { set(s, 0, 31, Int32(bitPattern: index.bigEndian)) }
    }

    static func message(_ code: Int32) -> String {
        switch code {
        case 10060: "timed out"
        case 10061: "connection refused"
        case 10054: "connection reset"
        case 10048: "the port is in use"
        case 10051, 10065: "can’t be reached"
        case 11001...11004: "the address wasn’t found"
        default: "Windows socket error \(code)"
        }
    }

    // MARK: Interfaces

    public struct Interface { public let name: String, index: UInt32, addresses: [sockaddr_storage], gateways: [sockaddr_storage] }

    /// The network interfaces that are up, by the names Windows shows.
    public static func interfaces() -> [Interface] {
        guard isStarted else { return [] }
        var size: ULONG = 32 << 10
        var buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { buffer.deallocate() }
        // Without anycast, multicast and DNS servers; with gateways.
        let flags: ULONG = 0x2 | 0x4 | 0x8 | 0x80
        var result = GetAdaptersAddresses(0, flags, nil, buffer.assumingMemoryBound(to: IP_ADAPTER_ADDRESSES_LH.self), &size)
        if result == 111 {  // The buffer is too small.
            buffer.deallocate()
            buffer = .allocate(byteCount: Int(size), alignment: 16)
            result = GetAdaptersAddresses(0, flags, nil, buffer.assumingMemoryBound(to: IP_ADAPTER_ADDRESSES_LH.self), &size)
        }
        guard result == 0 else { return [] }
        func copy(_ address: SOCKET_ADDRESS) -> sockaddr_storage? {
            guard let from = address.lpSockaddr else { return nil }
            var out = sockaddr_storage()
            memcpy(&out, from, min(Int(address.iSockaddrLength), MemoryLayout<sockaddr_storage>.size))
            return out
        }
        var all: [Interface] = []
        var next: UnsafeMutablePointer<IP_ADAPTER_ADDRESSES_LH>? = buffer.assumingMemoryBound(to: IP_ADAPTER_ADDRESSES_LH.self)
        while let adapter = next {
            next = adapter.pointee.Next
            guard adapter.pointee.OperStatus.rawValue == 1, let name = adapter.pointee.FriendlyName else { continue }
            var (addresses, gateways): ([sockaddr_storage], [sockaddr_storage]) = ([], [])
            var address = adapter.pointee.FirstUnicastAddress
            while let a = address { if let s = copy(a.pointee.Address) { addresses.append(s) }; address = a.pointee.Next }
            var gateway = adapter.pointee.FirstGatewayAddress
            while let g = gateway { if let s = copy(g.pointee.Address) { gateways.append(s) }; gateway = g.pointee.Next }
            let index = adapter.pointee.IfIndex != 0 ? adapter.pointee.IfIndex : adapter.pointee.Ipv6IfIndex
            all.append(Interface(name: String(decodingCString: name, as: UTF16.self), index: index, addresses: addresses, gateways: gateways))
        }
        return all
    }
}

/// Says when sockets have something to read, or room to write: one thread that waits for all of them (`WSAPoll`). Each wait is for one
/// time, and may end early for nothing, so whoever waits tries, and waits again.
public final class SocketPoller: @unchecked Sendable {
    public static let shared = SocketPoller()

    private struct Wait { let queue: DispatchQueue, then: () -> Void }
    private struct Key: Hashable { let socket: SOCKET, writes: Bool }
    private let lock = NSLock()
    private var waits: [Key: Wait] = [:]
    private var bell = Winsock.noSocket, isRinging = false

    private init() {
        guard let bell = Winsock.make(AF_INET, SOCK_DGRAM) else { return }
        // Talks to itself: a packet on it ends a wait, so that the next has the sockets added since.
        var me = sockaddr_in()
        me.sin_family = ADDRESS_FAMILY(AF_INET)
        me.sin_addr.S_un.S_addr = UInt32(0x7F00_0001).bigEndian
        var length = Int32(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &me) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = WinSDK.bind(bell, $0, length)
                _ = WinSDK.getsockname(bell, $0, &length)
                _ = WinSDK.connect(bell, $0, length)
            }
        }
        self.bell = bell
        let thread = Thread { [unowned self] in run() }
        thread.name = "Sockets"
        thread.start()
    }

    public func wait(_ socket: SOCKET, writes: Bool, on queue: DispatchQueue, then: @escaping () -> Void) {
        lock.lock()
        waits[Key(socket: socket, writes: writes)] = Wait(queue: queue, then: then)
        ring()
        lock.unlock()
    }

    /// Always before the socket is closed: its number may be given to another.
    public func forget(_ socket: SOCKET) {
        lock.lock()
        waits[Key(socket: socket, writes: false)] = nil
        waits[Key(socket: socket, writes: true)] = nil
        ring()
        lock.unlock()
    }

    private func ring() {
        guard !isRinging else { return }
        isRinging = true
        var one: CChar = 1
        _ = WinSDK.send(bell, &one, 1, 0)
    }

    private func run() {
        var fds: [WSAPOLLFD] = []
        var keys: [Key] = []
        while true {
            lock.lock()
            fds.removeAll(keepingCapacity: true)
            keys.removeAll(keepingCapacity: true)
            fds.append(WSAPOLLFD(fd: bell, events: 0x100, revents: 0))
            for key in waits.keys {
                keys.append(key)
                fds.append(WSAPOLLFD(fd: key.socket, events: key.writes ? 0x10 : 0x100, revents: 0))  // POLLWRNORM, POLLRDNORM
            }
            lock.unlock()
            let count = WSAPoll(&fds, ULONG(fds.count), -1)
            if count < 0 { Sleep(20); continue }
            lock.lock()
            if fds[0].revents != 0 {
                var bin = [CChar](repeating: 0, count: 16)
                while recv(bell, &bin, 16, 0) > 0 {}
                isRinging = false
            }
            for (i, key) in keys.enumerated() where fds[i + 1].revents != 0 {
                if let wait = waits.removeValue(forKey: key) { wait.queue.async(execute: wait.then) }
            }
            lock.unlock()
        }
    }
}
#endif
