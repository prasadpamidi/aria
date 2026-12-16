import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

// MARK: - ProcessFootprint

/// The test process's own memory high-water mark.
///
/// `getrusage` rather than Mach task info: it is one call on both
/// Darwin and Linux, and the stress tier wants the peak, not a sample.
/// It is process-wide and only ever rises, so read it around a run
/// done in isolation (the heavy lane), not per script inside a suite.
/// An on-device model that runs out of process (FoundationModels does)
/// is not counted; what this measures is the harness around it.
public enum ProcessFootprint {
    /// Peak resident memory in bytes, or `nil` where unavailable.
    public static var peakResidentBytes: Int? {
        #if canImport(Darwin) || canImport(Glibc)
            var usage = rusage()
            #if canImport(Darwin)
                let who = RUSAGE_SELF
            #else
                let who = RUSAGE_SELF.rawValue
            #endif
            guard getrusage(who, &usage) == 0 else {
                return nil
            }
            #if canImport(Darwin)
                // Bytes on Darwin.
                return Int(usage.ru_maxrss)
            #else
                // Kilobytes on Linux.
                return Int(usage.ru_maxrss) * 1024
            #endif
        #else
            return nil
        #endif
    }
}
