import Testing
import VerusMetalCore

@Test func miningCoordinatorFinalizationIsIdempotent() {
    let statistics = StatisticsStore()
    let writer = JSONLEventWriter(path: nil)
    let coordinator = MiningCoordinator(stats: statistics, writer: writer)

    coordinator.finish()
    coordinator.finish(failed: true)

    #expect(statistics.snapshot().state == .stopped)
}
