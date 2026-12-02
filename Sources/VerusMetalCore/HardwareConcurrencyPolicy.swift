import Foundation

/// Converts iOS processor availability into a conservative worker-thread budget.
/// iOS schedules threads across cores; this does not claim to identify physical cores.
public enum HardwareConcurrencyPolicy {
    public static func maximumCPUWorkerThreads(
        logicalProcessorCount: Int,
        activeProcessorCount: Int,
        reservedProcessorCount: Int = 1
    ) -> Int {
        let logical = max(1, logicalProcessorCount)
        let active = min(logical, max(1, activeProcessorCount))
        let reserved = max(0, reservedProcessorCount)
        return max(0, active - reserved)
    }
}
