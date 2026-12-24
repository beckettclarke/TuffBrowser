// The parts of macOS's C library the torrent engine uses, over Windows', so its files are the Mac's as they are.
#if os(Windows)
import Foundation
@_exported import Network
import WinSDK

typealias sa_family_t = ADDRESS_FAMILY

let INET6_ADDRSTRLEN: Int32 = 46
let INADDR_ANY: UInt32 = Winsock.isLocalOnly ? UInt32(0x7F00_0001).bigEndian : 0
let in6addr_any: in6_addr = {
    var address = in6_addr()
    if Winsock.isLocalOnly { _ = WinSDK.inet_pton(AF_INET6, "::1", &address) }
    return address
}()
let IPPROTO_IP: Int32 = 0, IPPROTO_UDP: Int32 = 17, IPPROTO_IPV6: Int32 = 41
let IPV6_V6ONLY: Int32 = 27, IPV6_JOIN_GROUP: Int32 = 12, IP_ADD_MEMBERSHIP: Int32 = 12
let IP_DONTFRAG: Int32 = 14
/// Names of its own, which `setsockopt` below knows.
let SO_REUSEPORT: Int32 = 0x10001, IP_BOUND_IF: Int32 = 0x10002, IPV6_BOUND_IF: Int32 = 0x10003

extension in_addr {
    init(s_addr: UInt32) { self.init(); self.s_addr = s_addr }
    var s_addr: UInt32 { get { S_un.S_addr } set { S_un.S_addr = newValue } }
}

func inet_pton(_ family: Int32, _ text: String, _ out: UnsafeMutableRawPointer) -> Int32 { WinSDK.inet_pton(family, text, out) }

@discardableResult
func inet_ntop(_ family: Int32, _ address: UnsafeRawPointer, _ out: UnsafeMutablePointer<CChar>, _ size: socklen_t) -> UnsafePointer<CChar>? {
    WinSDK.inet_ntop(family, address, out, Int(size)).map { UnsafePointer($0) }
}

// MARK: Sockets

/// Sockets and files have numbers of their own on Windows. A socket's gets a mark here, for `close`.
private let socketMark: Int32 = 1 << 30
private func its(_ fd: Int32) -> SOCKET { SOCKET(fd & ~socketMark) }

func socket(_ family: Int32, _ kind: Int32, _ proto: Int32) -> Int32 {
    guard Winsock.isStarted else { return -1 }
    let s = WinSDK.socket(family, kind, proto)
    guard s < SOCKET(socketMark) else { if s != SOCKET(bitPattern: -1) { closesocket(s) }; return -1 }
    _ = SetHandleInformation(HANDLE(bitPattern: UInt(s)), DWORD(HANDLE_FLAG_INHERIT), 0)
    if kind == SOCK_DGRAM { Winsock.ignoreUnreachable(s) }
    return Int32(s) | socketMark
}

@discardableResult
func setsockopt(_ fd: Int32, _ level: Int32, _ option: Int32, _ value: UnsafeRawPointer, _ size: socklen_t) -> Int32 {
    let number = size == 4 ? value.load(as: Int32.self) : 0
    func set(_ option: Int32, _ number: Int32) -> Int32 {
        var number = number
        return withUnsafeBytes(of: &number) { WinSDK.setsockopt(its(fd), level, option, $0.baseAddress!.assumingMemoryBound(to: CChar.self), 4) }
    }
    switch (level, option) {
    // It means another thing on Windows: two programs on one port, only one of which hears anything.
    case (SOL_SOCKET, SO_REUSEADDR): return 0
    case (SOL_SOCKET, SO_REUSEPORT): return set(SO_REUSEADDR, number)
    case (IPPROTO_IP, IP_BOUND_IF): Winsock.use(interface: UInt32(bitPattern: number), its(fd), v6: false); return 0
    case (IPPROTO_IPV6, IPV6_BOUND_IF): Winsock.use(interface: UInt32(bitPattern: number), its(fd), v6: true); return 0
    // macOS's number for “don't fragment”; Windows' is IPv4's.
    case (IPPROTO_IPV6, 62): return set(IP_DONTFRAG, number)
    default: return WinSDK.setsockopt(its(fd), level, option, value.assumingMemoryBound(to: CChar.self), size)
    }
}

func if_nametoindex(_ name: String) -> UInt32 { Winsock.interfaces().first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.index ?? 0 }

func bind(_ fd: Int32, _ address: UnsafePointer<sockaddr>, _ size: socklen_t) -> Int32 { WinSDK.bind(its(fd), address, size) }
func connect(_ fd: Int32, _ address: UnsafePointer<sockaddr>, _ size: socklen_t) -> Int32 { WinSDK.connect(its(fd), address, size) }
@discardableResult
func getsockname(_ fd: Int32, _ address: UnsafeMutablePointer<sockaddr>, _ size: UnsafeMutablePointer<socklen_t>) -> Int32 { WinSDK.getsockname(its(fd), address, size) }

func recvfrom(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int, _ flags: Int32, _ from: UnsafeMutablePointer<sockaddr>, _ size: UnsafeMutablePointer<socklen_t>) -> Int {
    Int(WinSDK.recvfrom(its(fd), buffer?.assumingMemoryBound(to: CChar.self), Int32(count), flags, from, size))
}

func sendto(_ fd: Int32, _ buffer: UnsafeRawPointer?, _ count: Int, _ flags: Int32, _ to: UnsafePointer<sockaddr>, _ size: socklen_t) -> Int {
    Int(WinSDK.sendto(its(fd), buffer?.assumingMemoryBound(to: CChar.self), Int32(count), flags, to, size))
}

let F_GETFL: Int32 = 3, F_SETFL: Int32 = 4, O_NONBLOCK: Int32 = 4
func fcntl(_ fd: Int32, _ command: Int32) -> Int32 { 0 }
func fcntl(_ fd: Int32, _ command: Int32, _ flags: Int32) -> Int32 {
    var on: UInt32 = flags & O_NONBLOCK != 0 ? 1 : 0
    return ioctlsocket(its(fd), Int32(bitPattern: 0x8004667E), &on)
}

/// `Darwin.close`, as the engine calls it.
enum Darwin { static func close(_ fd: Int32) { Tuff.close(fd) } }

@discardableResult
func close(_ fd: Int32) -> Int32 { fd & socketMark != 0 ? closesocket(its(fd)) : _close(fd) }

/// Runs a handler each time a socket has something to read, like the source macOS makes for one.
final class SocketSource: DispatchSourceRead {
    private let socket: SOCKET, queue: DispatchQueue
    private var event: (() -> Void)?, cancelled: (() -> Void)?
    private(set) var isCancelled = false
    fileprivate init(_ socket: SOCKET, _ queue: DispatchQueue) { (self.socket, self.queue) = (socket, queue) }

    func setEventHandler(handler: @escaping () -> Void) { event = handler }
    func setCancelHandler(handler: @escaping () -> Void) { cancelled = handler }
    func resume() { wait() }

    private func wait() {
        guard !isCancelled else { return }
        SocketPoller.shared.wait(socket, writes: false, on: queue) { [weak self] in
            guard let self, !self.isCancelled else { return }
            self.event?()
            self.wait()
        }
    }

    func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        SocketPoller.shared.forget(socket)
        cancelled?()
        (event, cancelled) = (nil, nil)
    }

    // What else the protocol asks for, and nobody here does.
    func setEventHandler(qos: DispatchQoS, flags: DispatchWorkItemFlags, handler: (() -> Void)?) { event = handler }
    func setEventHandler(handler: DispatchWorkItem) { event = { handler.perform() } }
    func setCancelHandler(qos: DispatchQoS, flags: DispatchWorkItemFlags, handler: (() -> Void)?) { cancelled = handler }
    func setCancelHandler(handler: DispatchWorkItem) { cancelled = { handler.perform() } }
    func setRegistrationHandler(qos: DispatchQoS, flags: DispatchWorkItemFlags, handler: (() -> Void)?) { handler?() }
    func setRegistrationHandler(handler: DispatchWorkItem) { handler.perform() }
    func suspend() {}
    var handle: UInt { UInt(socket) }
    var mask: UInt { 0 }
    var data: UInt { 1 }
}

extension DispatchSource {
    static func makeReadSource(fileDescriptor: Int32, queue: DispatchQueue) -> SocketSource { SocketSource(its(fileDescriptor), queue) }
}

// MARK: Interfaces

struct ifaddrs { var ifa_addr: UnsafeMutablePointer<sockaddr>?, ifa_next: UnsafeMutablePointer<ifaddrs>? }

func getifaddrs(_ list: inout UnsafeMutablePointer<ifaddrs>?) -> Int32 {
    for address in Winsock.interfaces().flatMap(\.addresses) {
        let storage = UnsafeMutablePointer<sockaddr_storage>.allocate(capacity: 1)
        storage.initialize(to: address)
        let entry = UnsafeMutablePointer<ifaddrs>.allocate(capacity: 1)
        entry.initialize(to: ifaddrs(ifa_addr: UnsafeMutableRawPointer(storage).assumingMemoryBound(to: sockaddr.self), ifa_next: list))
        list = entry
    }
    return 0
}

func freeifaddrs(_ list: UnsafeMutablePointer<ifaddrs>?) {
    var next = list
    while let entry = next {
        next = entry.pointee.ifa_next
        UnsafeMutableRawPointer(entry.pointee.ifa_addr)?.deallocate()
        entry.deallocate()
    }
}

enum WindowsNetwork {
    /// The router's IPv4 address, on the interface that has one.
    static func gateway() -> String? {
        if Winsock.isLocalOnly { return nil }
        return Winsock.interfaces().lazy.flatMap(\.gateways).compactMap(UDPSocket.address).first { !$0.isV6 && $0.ip != "0.0.0.0" }?.ip
    }
}

// MARK: Files

let O_RDONLY: Int32 = 0, O_RDWR: Int32 = 2, O_CREAT: Int32 = 0x100

/// Any length of path, for reading by others as well, and moved or deleted while it's open.
func open(_ path: String, _ flags: Int32, _ mode: Int32 = 0) -> Int32 {
    var name = path.replacingOccurrences(of: "/", with: "\\")
    if name.hasPrefix("\\"), name.dropFirst(2).first == ":" { name.removeFirst() }
    if name.utf16.count > 240, !name.hasPrefix("\\\\") { name = "\\\\?\\" + name }
    let writes = flags & O_RDWR != 0
    let file = name.withCString(encodedAs: UTF16.self) {
        CreateFileW($0, writes ? DWORD(GENERIC_READ) | DWORD(bitPattern: GENERIC_WRITE) : 0x8000_0000, 1 | 2 | 4, nil, DWORD(flags & O_CREAT != 0 ? OPEN_ALWAYS : OPEN_EXISTING), 0x80, nil)
    }
    let result = GetLastError()
    guard let file, file != INVALID_HANDLE_VALUE else { fail(result); return -1 }
    // Pieces arrive in any order. Without this, Windows writes zeros up to each one that's further on than the rest.
    if flags & O_CREAT != 0, result != 183 {  // It wasn't there before.
        var got: DWORD = 0
        _ = DeviceIoControl(file, 0x900C4, nil, 0, nil, 0, &got, nil)  // FSCTL_SET_SPARSE
    }
    return _open_osfhandle(Int(bitPattern: file), writes ? 0 : _O_RDONLY)
}

private func fail(_ code: DWORD) {
    let error = switch code {
    case 2, 3, 53, 67: ENOENT
    case 5, 19, 32, 33: EACCES
    case 112, 39, 1295: ENOSPC
    default: EIO
    }
    _ = _set_errno(error)
}

func pread(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int, _ offset: Int64) -> Int {
    var (at, got) = (overlapped(offset), DWORD(0))
    if ReadFile(HANDLE(bitPattern: _get_osfhandle(fd)), buffer, DWORD(clamping: count), &got, &at) { return Int(got) }
    if GetLastError() == 38 { return 0 }  // Past the end.
    fail(GetLastError())
    return -1
}

func pwrite(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int, _ offset: Int64) -> Int {
    var (at, got) = (overlapped(offset), DWORD(0))
    if WriteFile(HANDLE(bitPattern: _get_osfhandle(fd)), buffer, DWORD(clamping: count), &got, &at) { return Int(got) }
    fail(GetLastError())
    return -1
}

private func overlapped(_ offset: Int64) -> OVERLAPPED {
    var at = OVERLAPPED()
    at.Offset = DWORD(truncatingIfNeeded: offset)
    at.OffsetHigh = DWORD(truncatingIfNeeded: offset >> 32)
    return at
}

typealias off_t = Int64
let F_PREALLOCATE: Int32 = 42, F_ALLOCATEALL: Int32 = 4, F_PEOFPOSMODE: Int32 = 3
struct fstore_t { var fst_flags: UInt32, fst_posmode: Int32, fst_offset: off_t, fst_length: off_t, fst_bytesalloc: off_t }
/// `ftruncate`, which comes next, gives the file its size.
func fcntl(_ fd: Int32, _ command: Int32, _ store: inout fstore_t) -> Int32 { 0 }

@discardableResult
func ftruncate(_ fd: Int32, _ size: off_t) -> Int32 {
    var info = FILE_END_OF_FILE_INFO()
    info.EndOfFile.QuadPart = size
    return SetFileInformationByHandle(HANDLE(bitPattern: _get_osfhandle(fd)), FileEndOfFileInfo, &info, DWORD(MemoryLayout<FILE_END_OF_FILE_INFO>.size)) ? 0 : -1
}

@discardableResult
func fsync(_ fd: Int32) -> Int32 { _commit(fd) }

extension FileManager {
    /// To the Recycle Bin. The app does it: that takes the shell, which this program doesn't load.
    func trashItem(at url: URL, resultingItemURL: Never?) throws { CoreEvents.send("torrents.trash", ["path": url.path]) }
}

enum WindowsFiles {
    /// A name Windows takes: without the characters it doesn't allow and the dots and spaces it would drop from the end, and not a device's.
    static func name(_ text: String) -> String {
        var out = String(text.map { "<>\"|?*".contains($0) ? "_" : $0 })
        while let last = out.last, last == "." || last == " " { out.removeLast() }
        let stem = out.prefix { $0 != "." }.trimmingCharacters(in: .whitespaces).uppercased()
        let isDevice = ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"].contains(stem)
            || stem.count == 4 && (stem.hasPrefix("COM") || stem.hasPrefix("LPT")) && "0123456789¹²³".contains(stem.last!)
        return isDevice ? "_" + out : out
    }

    /// Marks a file as one from the internet, as web downloads are, so that Windows checks a program before it first runs.
    static func markDownloaded(_ file: URL) {
        let fd = open(file.path + ":Zone.Identifier", O_RDWR | O_CREAT)
        guard fd >= 0 else { return }
        let text = Array("[ZoneTransfer]\r\nZoneId=3\r\n".utf8)
        _ = pwrite(fd, text, text.count, 0)
        _ = ftruncate(fd, off_t(text.count))
        close(fd)
    }
}
#endif
