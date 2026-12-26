import Darwin
import Foundation

/// What a serial port that isn't a terminal of macOS's goes over: a socket, for one over Bluetooth. Any thread.
protocol SerialWire: AnyObject {
    var descriptor: Int32 { get }
    /// Bytes taken from the page that haven't left the Mac.
    var unsent: Int { get }
    func dropUnsent()
    /// Hangs up, whatever is still on its way. `done` comes once the port can be opened again.
    func close(done: @escaping () -> Void)
}

/// An open serial port.
///
/// Reading is by demand: bytes wait here (up to `mostWaiting`) until the page asks for them, and
/// past that Tuff stops reading, so the port's own flow control holds the device back instead of
/// anything being dropped. Writes run on a queue of their own, a blocked one (a device that has
/// stopped listening) ends when it is aborted or the port closes.
final class SerialConnection {
    struct Options {
        enum Parity: String { case none, even, odd }
        var baudRate: Int
        var dataBits = 8
        var stopBits = 1
        var parity = Parity.none
        var hardwareFlow = false
    }

    enum Failure: Error {
        case couldNotOpen
        /// Unplugged, or the port gave an error it can't recover from.
        case lost
        /// Ended by `abortWrites` or `close`.
        case aborted
    }

    struct Signals { var carrierDetect, clearToSend, ringIndicator, dataSetReady: Bool }

    private static let mostWaiting = 1 << 20

    private let descriptor: Int32
    /// Nil for a terminal.
    private let wire: SerialWire?
    private let queue = DispatchQueue(label: "Tuff.Serial", qos: .userInitiated)
    private let writeQueue = DispatchQueue(label: "Tuff.Serial.write", qos: .userInitiated)

    // On `queue`.
    private var source: DispatchSourceRead?
    private var paused = false
    private var waiting = Data()
    private var waitingOffset = 0
    private var reader: (most: Int, reply: (Result<Data?, Failure>) -> Void)?
    private var lost = false
    private var closed = false
    /// Shared with the read source's cancel handler so `close(done:)` waits until `Darwin.close` runs.
    private final class CloseLatch {
        var closed = false
        var waiters: [() -> Void] = []
    }
    private let closeLatch = CloseLatch()

    // Any thread, under the lock.
    private let lock = NSLock()
    /// Goes up when writes are aborted: ones started before give up.
    private var writeRun = 0
    private var finished = false

    // MARK: Opening

    /// Opens the port off the main thread; `done` is called on the main one.
    static func open(path: String, options: Options, done: @escaping (Result<SerialConnection, Failure>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result: Result<SerialConnection, Failure>
            if let descriptor = openDescriptor(path: path, options: options) {
                result = .success(SerialConnection(descriptor))
            } else {
                result = .failure(.couldNotOpen)
            }
            DispatchQueue.main.async { done(result) }
        }
    }

    private static func openDescriptor(path: String, options: Options) -> Int32? {
        // Non-blocking, or opening waits for a modem's carrier.
        let descriptor = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        // Nothing else may open the port meanwhile: two readers would each get half the bytes.
        guard ioctl(descriptor, TIOCEXCL) == 0, configure(descriptor, options) else {
            Darwin.close(descriptor)
            return nil
        }
        tcflush(descriptor, TCIOFLUSH)
        return descriptor
    }

    private static let standardRates: Set<Int> = [
        50, 75, 110, 134, 150, 200, 300, 600, 1200, 1800, 2400, 4800, 7200, 9600,
        14400, 19200, 28800, 38400, 57600, 76800, 115_200, 230_400,
    ]

    private static func configure(_ descriptor: Int32, _ options: Options) -> Bool {
        var settings = termios()
        guard tcgetattr(descriptor, &settings) == 0 else { return false }
        cfmakeraw(&settings)
        settings.c_cflag |= tcflag_t(CLOCAL | CREAD)
        settings.c_cflag &= ~tcflag_t(CSIZE | CSTOPB | PARENB | PARODD | CCTS_OFLOW | CRTS_IFLOW)
        settings.c_cflag |= tcflag_t(options.dataBits == 7 ? CS7 : CS8)
        if options.stopBits == 2 { settings.c_cflag |= tcflag_t(CSTOPB) }
        if options.parity != .none { settings.c_cflag |= tcflag_t(PARENB) }
        if options.parity == .odd { settings.c_cflag |= tcflag_t(PARODD) }
        if options.hardwareFlow { settings.c_cflag |= tcflag_t(CCTS_OFLOW | CRTS_IFLOW) }
        let standard = standardRates.contains(options.baudRate)
        cfsetspeed(&settings, speed_t(standard ? options.baudRate : 9600))
        guard tcsetattr(descriptor, TCSANOW, &settings) == 0 else { return false }
        guard !standard else { return true }
        // Any other rate goes through the driver: `IOSSIOSPEED`, a macro Swift can't import.
        var speed = speed_t(options.baudRate)
        if ioctl(descriptor, 0x8008_5402, &speed) == 0 { return true }
        // A terminal that isn't a serial port has no rate to set.
        return errno == ENOTTY
    }

    /// Over Bluetooth, which has no speed or signals to set.
    convenience init(over wire: SerialWire) { self.init(wire.descriptor, over: wire) }

    private init(_ descriptor: Int32, over wire: SerialWire? = nil) {
        self.descriptor = descriptor
        self.wire = wire
        let latch = closeLatch
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.receive() }
        source.setCancelHandler {
            Darwin.close(descriptor)
            latch.closed = true
            let waiters = latch.waiters
            latch.waiters = []
            waiters.forEach { $0() }
        }
        self.source = source
        source.resume()
    }

    deinit {
        if paused { source?.resume() }
        source?.cancel()
        wire?.close {}
    }

    // MARK: Reading

    /// The next bytes, once there are any; nil when `discardInput` or `close` came first. One
    /// read at a time.
    func read(most: Int, reply: @escaping (Result<Data?, Failure>) -> Void) {
        queue.async { [self] in
            reader?.reply(.success(nil))
            reader = (max(1, most), reply)
            deliver()
        }
    }

    private func receive() {
        guard !closed, !lost else { return }
        var buffer = [UInt8](repeating: 0, count: 65536)
        let count = Darwin.read(descriptor, &buffer, buffer.count)
        if count > 0 {
            waiting.append(contentsOf: buffer[0..<count])
            if waiting.count - waitingOffset >= Self.mostWaiting, !paused {
                paused = true
                source?.suspend()
            }
            deliver()
        } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
            lose()
        }
    }

    private func deliver() {
        guard let reader else { return }
        let available = waiting.count - waitingOffset
        if available > 0 {
            let take = min(reader.most, available)
            let chunk = Data(waiting[waitingOffset..<(waitingOffset + take)])
            waitingOffset += take
            if waitingOffset == waiting.count {
                waiting = Data()
                waitingOffset = 0
            } else if waitingOffset >= 65536, waitingOffset >= waiting.count / 2 {
                waiting = Data(waiting[waitingOffset...])
                waitingOffset = 0
            }
            self.reader = nil
            reader.reply(.success(chunk))
            if paused, waiting.count - waitingOffset < Self.mostWaiting / 2 {
                paused = false
                source?.resume()
            }
        } else if closed || lost {
            self.reader = nil
            reader.reply(closed ? .success(nil) : .failure(.lost))
        }
    }

    /// Drops what has arrived and hasn't been read.
    func discardInput(done: @escaping () -> Void) {
        queue.async { [self] in
            waiting = Data()
            waitingOffset = 0
            if !closed, !lost {
                if wire == nil {
                    tcflush(descriptor, TCIFLUSH)
                } else {
                    var buffer = [UInt8](repeating: 0, count: 65536)
                    while Darwin.read(descriptor, &buffer, buffer.count) > 0 {}
                }
                if paused {
                    paused = false
                    source?.resume()
                }
            }
            reader?.reply(.success(nil))
            reader = nil
            done()
        }
    }

    // MARK: Writing

    func write(_ data: Data, reply: @escaping (Failure?) -> Void) {
        let run = currentRun
        writeQueue.async { [self] in
            var sent = 0
            while sent < data.count {
                if let stop = stopped(run) { return reply(stop) }
                let (count, err): (Int, Int32) = data.withUnsafeBytes {
                    let n = Darwin.write(descriptor, $0.baseAddress! + sent, data.count - sent)
                    return (n, n < 0 ? errno : 0)
                }
                if count > 0 {
                    sent += count
                } else if count == 0 {
                    queue.async { self.lose() }
                    return reply(.lost)
                } else if err == EAGAIN {
                    // Full: wait for room, looking up now and then in case it's been aborted.
                    var wait = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                    let ready = poll(&wait, 1, 50)
                    if ready > 0, (wait.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                        queue.async { self.lose() }
                        return reply(.lost)
                    }
                } else if err != EINTR {
                    queue.async { self.lose() }
                    return reply(.lost)
                }
            }
            reply(nil)
        }
    }

    /// Waits until everything written has left the Mac.
    func drain(reply: @escaping (Failure?) -> Void) {
        let run = currentRun
        writeQueue.async { [self] in
            while true {
                if let stop = stopped(run) { return reply(stop) }
                if let wire {
                    guard wire.unsent > 0 else { return reply(nil) }
                    usleep(1000)
                    continue
                }
                var left: Int32 = 0
                guard ioctl(descriptor, TIOCOUTQ, &left) == 0, left > 0 else { return reply(nil) }
                usleep(1000)
            }
        }
    }

    /// Ends the writes under way, and drops what hasn't left the Mac.
    func abortWrites(done: @escaping () -> Void) {
        lock.withLock { writeRun += 1 }
        // Wait past any in-flight write on `writeQueue` so it can't push bytes after `TCOFLUSH`.
        writeQueue.async { [self] in
            queue.async { [self] in
                if !closed, !lost {
                    if let wire { wire.dropUnsent() } else { tcflush(descriptor, TCOFLUSH) }
                }
                done()
            }
        }
    }

    private var currentRun: Int { lock.withLock { writeRun } }

    private func stopped(_ run: Int) -> Failure? {
        lock.withLock { finished ? .lost : run != writeRun ? .aborted : nil }
    }

    // MARK: Signals

    func signals(reply: @escaping (Signals?) -> Void) {
        queue.async { [self] in
            // As in Chrome, which has none to give either.
            if wire != nil, !closed, !lost {
                return reply(Signals(carrierDetect: false, clearToSend: false, ringIndicator: false, dataSetReady: false))
            }
            var bits: Int32 = 0
            guard !closed, !lost, ioctl(descriptor, TIOCMGET, &bits) == 0 else { return reply(nil) }
            reply(Signals(
                carrierDetect: bits & TIOCM_CAR != 0, clearToSend: bits & TIOCM_CTS != 0,
                ringIndicator: bits & TIOCM_RNG != 0, dataSetReady: bits & TIOCM_DSR != 0
            ))
        }
    }

    func setSignals(terminalReady: Bool?, requestToSend: Bool?, breaking: Bool?, reply: @escaping (Bool) -> Void) {
        queue.async { [self] in
            guard !closed, !lost else { return reply(false) }
            guard wire == nil else { return reply(true) }
            // Set both lines in one `TIOCMSET` call even when they move in opposite directions
            // (ESP32 bootloader reset sets DTR=false, RTS=true together).
            var fine = true
            if terminalReady != nil || requestToSend != nil {
                var bits: Int32 = 0
                if ioctl(descriptor, TIOCMGET, &bits) == 0 {
                    if let terminalReady { if terminalReady { bits |= TIOCM_DTR } else { bits &= ~TIOCM_DTR } }
                    if let requestToSend { if requestToSend { bits |= TIOCM_RTS } else { bits &= ~TIOCM_RTS } }
                    fine = ioctl(descriptor, TIOCMSET, &bits) == 0 && fine
                } else {
                    fine = false
                }
            }
            if let breaking { fine = ioctl(descriptor, breaking ? TIOCSBRK : TIOCCBRK) == 0 && fine }
            reply(fine)
        }
    }

    // MARK: Ending

    /// Whether the connection is still live (not unplugged/lost/closed).
    var isAlive: Bool { lock.withLock { !finished } }

    /// The device was unplugged or its permission was revoked.
    func deviceGone(dropBuffered: Bool = false) { queue.async { self.lose(dropBuffered: dropBuffered) } }

    private func lose(dropBuffered: Bool = false) {
        if dropBuffered {
            waiting = Data()
            waitingOffset = 0
        }
        guard !lost, !closed else { return }
        lost = true
        lock.withLock { finished = true }
        endSource()
        deliver()
    }

    func close(done: @escaping () -> Void) {
        lock.withLock { finished = true }
        // Past any write still running, which uses the descriptor, and wait until `Darwin.close`
        // actually finishes so an immediate `open()` doesn't race with `TIOCEXCL`.
        writeQueue.async { [self] in
            queue.async { [self] in
                let finish = {
                    if let wire = self.wire { wire.close(done: done) } else { done() }
                }
                if !closed {
                    closed = true
                    waiting = Data()
                    waitingOffset = 0
                    if !lost, wire == nil {
                        // Closing waits for unsent bytes to go, forever if the device isn't listening.
                        tcflush(descriptor, TCIOFLUSH)
                    }
                    endSource()
                    deliver()
                }
                if closeLatch.closed {
                    finish()
                } else {
                    closeLatch.waiters.append(finish)
                }
            }
        }
    }

    /// The descriptor closes in the source's cancel handler, once nothing is reading it, and
    /// after any write under way: both run into `finished` first.
    private func endSource() {
        guard let source else { return }
        if paused {
            paused = false
            source.resume()
        }
        self.source = nil
        wire?.close {}
        writeQueue.async { source.cancel() }
    }
}
