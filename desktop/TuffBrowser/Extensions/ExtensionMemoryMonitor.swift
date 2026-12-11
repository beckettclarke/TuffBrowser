import AppKit
import Darwin
import WebKit

/// Reads per-process physical memory footprints (`ri_phys_footprint`, matching Activity Monitor)
/// and CPU times, and resolves `WKWebView` / `WKWebExtensionContext` WebKit helper process IDs
/// without spawning external tools.
enum ProcessMemory {
    struct Sample: Equatable, Sendable {
        let footprintBytes: UInt64
        /// Cumulative user + system CPU time in nanoseconds.
        let cpuTimeNs: UInt64
    }

    private static let webProcessSelector = NSSelectorFromString("_webProcessIdentifier")
    private static let networkProcessSelector = NSSelectorFromString("_networkProcessIdentifier")
    private static let gpuProcessSelector = NSSelectorFromString("_gpuProcessIdentifier")
    private static let backgroundWebViewSelector = NSSelectorFromString("_backgroundWebView")

    private static let timebase: (numer: UInt64, denom: UInt64) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (UInt64(max(info.numer, 1)), UInt64(max(info.denom, 1)))
    }()

    /// Reads physical memory footprint and cumulative CPU time for `pid`.
    static func sample(pid: pid_t) -> Sample? {
        guard pid > 0 else { return nil }
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rptr in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rptr)
            }
        }
        guard result == 0 else { return nil }
        let machTicks = info.ri_user_time &+ info.ri_system_time
        let ns: UInt64
        if timebase.numer == timebase.denom {
            ns = machTicks
        } else {
            // Avoid overflow on long-running processes by dividing first when possible.
            ns = (machTicks / timebase.denom) &* timebase.numer
                &+ ((machTicks % timebase.denom) &* timebase.numer) / timebase.denom
        }
        return Sample(footprintBytes: info.ri_phys_footprint, cpuTimeNs: ns)
    }

    /// Physical memory footprint in bytes for `pid`, or `nil` if the process is gone / unreadable.
    static func physicalFootprint(pid: pid_t) -> UInt64? {
        sample(pid: pid)?.footprintBytes
    }

    private static func callPIDSelector(_ selector: Selector, on object: AnyObject) -> pid_t? {
        guard object.responds(to: selector),
              let imp = object.method(for: selector) else { return nil }
        typealias Fn = @convention(c) (AnyObject, Selector) -> pid_t
        let pid = unsafeBitCast(imp, to: Fn.self)(object, selector)
        return pid > 0 ? pid : nil
    }

    /// The WebContent process ID currently hosting `webView`, if alive.
    static func webContentPID(of webView: WKWebView) -> pid_t? {
        callPIDSelector(webProcessSelector, on: webView)
    }

    /// The WebKit Networking process ID for `webView`, if alive.
    static func networkProcessPID(of webView: WKWebView) -> pid_t? {
        callPIDSelector(networkProcessSelector, on: webView)
    }

    /// The WebKit GPU / Graphics and Media process ID for `webView`, if alive.
    static func gpuProcessPID(of webView: WKWebView) -> pid_t? {
        callPIDSelector(gpuProcessSelector, on: webView)
    }

    /// The WebContent process ID of `context`'s background web view, if one exists (MV2 / event pages).
    static func backgroundWebProcessPID(of context: WKWebExtensionContext) -> pid_t? {
        guard context.responds(to: backgroundWebViewSelector),
              let view = context.perform(backgroundWebViewSelector)?.takeUnretainedValue() as? WKWebView else {
            return nil
        }
        return webContentPID(of: view)
    }

    /// Path markers uniquely identifying WebKit helper processes belonging to this Tuff build/profile.
    static func ownershipMarkers() -> [String] {
        var markers: [String] = []
        if let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty {
            markers.append("/WebKit/\(bundleID)/")
        }
        markers.append(Paths.appSupport.path)
        return markers
    }

    /// Whether `pid` maps a file containing any of `markers`, ensuring we only inspect WebKit helper
    /// processes belonging to this Tuff instance and never Safari or another app.
    static func processMapsPath(pid: pid_t, containing markers: [String]) -> Bool {
        guard pid > 0, !markers.isEmpty else { return false }
        var addr: UInt64 = 0
        var info = proc_regionwithpathinfo()
        let infoSize = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
        var iterations = 0
        // Cap iterations so a process with huge virtual address space can never stall the scan.
        while iterations < 4096,
              proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, addr, &info, infoSize) == infoSize {
            iterations += 1
            let path = withUnsafePointer(to: info.prp_vip.vip_path) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            if !path.isEmpty, markers.contains(where: { path.contains($0) }) {
                return true
            }
            let next = info.prp_prinfo.pri_address &+ info.prp_prinfo.pri_size
            if next <= addr { break }
            addr = next
        }
        return false
    }

    /// Lists running processes for the current user whose executable path ends with `suffix`.
    static func runningProcessPIDs(pathSuffix suffix: String) -> [pid_t] {
        var bytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard bytes > 0 else { return [] }
        let capacity = Int(bytes) / MemoryLayout<pid_t>.size + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        bytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(capacity * MemoryLayout<pid_t>.size))
        guard bytes > 0 else { return [] }
        let count = Int(bytes) / MemoryLayout<pid_t>.size
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        var result: [pid_t] = []
        result.reserveCapacity(16)
        for i in 0..<count {
            let pid = pids[i]
            guard pid > 0 else { continue }
            let len = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
            guard len > 0 else { continue }
            let path = String(cString: pathBuf)
            if path.hasSuffix(suffix) {
                result.append(pid)
            }
        }
        return result
    }

    /// Lists every `com.apple.WebKit.WebContent` process currently running for the current user.
    static func runningWebContentPIDs() -> [pid_t] {
        runningProcessPIDs(pathSuffix: "/com.apple.WebKit.WebContent")
    }

    /// Candidate LaunchServices display names WebKit assigns to an extension's WebContent process.
    static func displayNames(for context: WKWebExtensionContext, fallbackName: String?) -> Set<String> {
        var names = Set<String>()
        if let short = context.webExtension.displayShortName, !short.isEmpty {
            names.insert("\(short) Web Extension")
        }
        if let full = context.webExtension.displayName, !full.isEmpty {
            names.insert("\(full) Web Extension")
        }
        if let fallbackName, !fallbackName.isEmpty {
            names.insert("\(fallbackName) Web Extension")
        }
        return names
    }
}

/// Watches WebKit extension WebContent processes for runaway memory growth (for example, WebKit's
/// MV3 service worker + WebAssembly leak in 1Password) and cleanly recycles idle bloated extensions
/// before they exhaust RAM.
final class ExtensionMemoryMonitor: @unchecked Sendable {
    static let shared = ExtensionMemoryMonitor()

    private let queue = DispatchQueue(label: "tuff.extension-memory-monitor", qos: .utility)
    private var timer: Timer?
    private var scanning = false
    /// Last recycle time per extension ID, preventing rapid restart loops.
    private var lastRecycled: [String: Date] = [:]
    static let recycleCooldown: TimeInterval = 5 * 60

    private init() {}

    /// Footprint ceiling above which an idle extension process is recycled. Scaled to physical RAM
    /// so 8 GB Macs keep tighter headroom without churning larger machines unnecessarily.
    static func limitBytes(physicalMemory: UInt64, underPressure: Bool) -> UInt64 {
        let gib: UInt64 = 1024 * 1024 * 1024
        let mib: UInt64 = 1024 * 1024
        if physicalMemory <= 8 * gib {
            return (underPressure ? 256 : 384) * mib
        }
        if physicalMemory <= 16 * gib {
            return (underPressure ? 384 : 512) * mib
        }
        return (underPressure ? 512 : 768) * mib
    }

    func start() {
        guard timer == nil else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.checkNow(underPressure: false)
        }
        t.tolerance = 10
        timer = t
    }

    struct Target: Sendable {
        let id: String
        let displayNames: Set<String>
        let knownPID: pid_t?
    }

    func checkNow(underPressure: Bool) {
        guard !scanning else { return }
        let manager = ExtensionManager.shared
        let loaded = manager.contexts
        guard !loaded.isEmpty else { return }

        var targets: [Target] = []
        targets.reserveCapacity(loaded.count)
        for (id, context) in loaded {
            let fallback = manager.records.first(where: { $0.id == id })?.name
            let names = ProcessMemory.displayNames(for: context, fallbackName: fallback)
            let pid = ProcessMemory.backgroundWebProcessPID(of: context)
            targets.append(Target(id: id, displayNames: names, knownPID: pid))
        }

        let ownershipMarkers = ProcessMemory.ownershipMarkers()
        let limit = Self.limitBytes(
            physicalMemory: ProcessInfo.processInfo.physicalMemory,
            underPressure: underPressure
        )

        scanning = true
        queue.async { [weak self] in
            let offenders = Self.findOverLimitExtensions(
                targets: targets,
                ownershipMarkers: ownershipMarkers,
                limitBytes: limit
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.scanning = false
                self.handleOffenders(offenders)
            }
        }
    }

    private static func findOverLimitExtensions(
        targets: [Target],
        ownershipMarkers: [String],
        limitBytes: UInt64
    ) -> [(id: String, bytes: UInt64)] {
        var maxBytesByID: [String: UInt64] = [:]
        var checkedPIDs = Set<pid_t>()

        // Fast path: extensions with a directly known background WebView PID.
        for target in targets {
            if let pid = target.knownPID {
                checkedPIDs.insert(pid)
                if let bytes = ProcessMemory.physicalFootprint(pid: pid), bytes >= limitBytes {
                    maxBytesByID[target.id] = max(maxBytesByID[target.id] ?? 0, bytes)
                }
            }
        }

        // MV3 service workers don't expose a background WKWebView, so scan WebContent processes
        // whose physical footprint already exceeds `limitBytes` before checking ownership/name.
        var nameToIDs: [String: [String]] = [:]
        for target in targets {
            for name in target.displayNames {
                nameToIDs[name, default: []].append(target.id)
            }
        }
        guard !nameToIDs.isEmpty else {
            return maxBytesByID.map { ($0.key, $0.value) }.sorted { $0.bytes > $1.bytes }
        }

        for pid in ProcessMemory.runningWebContentPIDs() where !checkedPIDs.contains(pid) {
            // Check footprint first (a few microseconds) so normal-sized processes are skipped immediately.
            guard let bytes = ProcessMemory.physicalFootprint(pid: pid), bytes >= limitBytes else { continue }
            guard let app = NSRunningApplication(processIdentifier: pid),
                  let localizedName = app.localizedName,
                  let matchingIDs = nameToIDs[localizedName], matchingIDs.count == 1,
                  let extensionID = matchingIDs.first else { continue }
            // Verify this WebContent process belongs to this Tuff instance (never Safari / another browser).
            guard ProcessMemory.processMapsPath(pid: pid, containing: ownershipMarkers) else { continue }
            maxBytesByID[extensionID] = max(maxBytesByID[extensionID] ?? 0, bytes)
        }

        return maxBytesByID.map { ($0.key, $0.value) }.sorted { $0.bytes > $1.bytes }
    }

    private func handleOffenders(_ offenders: [(id: String, bytes: UInt64)]) {
        let now = Date()
        let manager = ExtensionManager.shared
        for offender in offenders {
            if let last = lastRecycled[offender.id], now.timeIntervalSince(last) < Self.recycleCooldown {
                continue
            }
            guard manager.canSafelyRecycle(id: offender.id) else { continue }
            lastRecycled[offender.id] = now
            let mb = Int(offender.bytes / (1024 * 1024))
            manager.recycleForMemory(id: offender.id, footprintMB: mb)
        }
    }
}
