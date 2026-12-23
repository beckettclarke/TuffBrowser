#if !canImport(Darwin)
/// Objective-C's memory pools, which nothing off Apple's platforms needs.
func autoreleasepool<Result>(invoking body: () throws -> Result) rethrows -> Result { try body() }
#endif
