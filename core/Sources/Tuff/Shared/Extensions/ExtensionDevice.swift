import Darwin
import Foundation

/// `chrome.system.cpu`, `chrome.system.memory` and Firefox's `dns` for extensions.
enum ExtensionDevice {
    static func cpuInfo() -> [String: Any] {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        return [
            "numOfProcessors": ProcessInfo.processInfo.processorCount,
            "archName": arch,
            "modelName": cpuModel(),
            "features": [String](),
            "processors": [[String: Any]](),
        ]
    }

    private static func cpuModel() -> String {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0)
        return String(cString: buffer)
    }

    static func memoryInfo() -> [String: Any] {
        let capacity = ProcessInfo.processInfo.physicalMemory
        var available: UInt64 = 0
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, rebound, &count)
            }
        }
        if result == KERN_SUCCESS {
            var pageSize: vm_size_t = 0
            host_page_size(mach_host_self(), &pageSize)
            available = UInt64(stats.free_count) * UInt64(pageSize)
        }
        return ["capacity": capacity, "availableCapacity": available]
    }

    /// Firefox's `dns.resolve(hostname, flags)`: the host's addresses, and its canonical name when
    /// asked for with "canonical_name". Fails as Firefox does for a name that doesn't resolve.
    static func resolve(_ hostname: String, flags: [String], finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            hints.ai_family = flags.contains("disable_ipv4") ? AF_INET6 : flags.contains("disable_ipv6") ? AF_INET : AF_UNSPEC
            if flags.contains("canonical_name") { hints.ai_flags |= AI_CANONNAME }
            var list: UnsafeMutablePointer<addrinfo>?
            let status = getaddrinfo(hostname, nil, &hints, &list)
            var addresses: [String] = []
            var canonical: String?
            var entry = list
            while let info = entry?.pointee {
                if canonical == nil, let name = info.ai_canonname { canonical = String(cString: name) }
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if let address = info.ai_addr,
                   getnameinfo(address, info.ai_addrlen, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let text = String(cString: host)
                    if !addresses.contains(text) { addresses.append(text) }
                }
                entry = info.ai_next
            }
            if let list { freeaddrinfo(list) }
            DispatchQueue.main.async {
                guard status == 0, !addresses.isEmpty else { return fail(ExtensionAPISupport.APIError("NS_ERROR_UNKNOWN_HOST")) }
                var record: [String: Any] = ["addresses": addresses, "isTRR": false]
                if flags.contains("canonical_name") { record["canonicalName"] = canonical ?? hostname }
                finish(record)
            }
        }
    }
}
