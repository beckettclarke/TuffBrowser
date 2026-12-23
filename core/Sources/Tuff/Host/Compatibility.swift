import Foundation

#if !canImport(Darwin)
/// Objective-C's memory pools, which nothing off Apple's platforms needs.
func autoreleasepool<Result>(invoking body: () throws -> Result) rethrows -> Result { try body() }
#endif

#if os(Windows)

/// Windows' headers have a UUID of their own, and files that use both would have to say which they mean.
typealias UUID = Foundation.UUID

/// Finds bytes in bytes, as macOS's and Linux's C libraries do. Windows' has only `memchr`.
func memmem(_ hay: UnsafeRawPointer, _ hayCount: Int, _ needle: UnsafeRawPointer?, _ needleCount: Int) -> UnsafeRawPointer? {
    guard let needle, needleCount > 0 else { return hay }
    let first = Int32(needle.load(as: UInt8.self))
    var at = hay
    let end = hay + hayCount - needleCount
    while at <= end, let found = memchr(at, first, end - at + 1) {
        if memcmp(found, needle, needleCount) == 0 { return UnsafeRawPointer(found) }
        at = UnsafeRawPointer(found) + 1
    }
    return nil
}
#endif
