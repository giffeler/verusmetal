import Testing
import VerusMetalCore

@Test func hardwareConcurrencyPolicyReservesSystemCapacity() {
    #expect(HardwareConcurrencyPolicy.maximumCPUWorkerThreads(
        logicalProcessorCount: 6, activeProcessorCount: 6
    ) == 5)
    #expect(HardwareConcurrencyPolicy.maximumCPUWorkerThreads(
        logicalProcessorCount: 6, activeProcessorCount: 3
    ) == 2)
    #expect(HardwareConcurrencyPolicy.maximumCPUWorkerThreads(
        logicalProcessorCount: 4, activeProcessorCount: 8
    ) == 3)
    #expect(HardwareConcurrencyPolicy.maximumCPUWorkerThreads(
        logicalProcessorCount: 1, activeProcessorCount: 1
    ) == 0)
    #expect(HardwareConcurrencyPolicy.maximumCPUWorkerThreads(
        logicalProcessorCount: 0, activeProcessorCount: 0
    ) == 0)
    #expect(HardwareConcurrencyPolicy.maximumCPUWorkerThreads(
        logicalProcessorCount: 4, activeProcessorCount: 4,
        reservedProcessorCount: 8
    ) == 0)
}
