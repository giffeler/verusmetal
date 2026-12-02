import Testing
import Foundation
import VerusMetalCore

@Test func miningCoordinatorFinalizationIsIdempotent() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let logURL = directory.appendingPathComponent("events.jsonl")
    let statistics = StatisticsStore()
    let writer = JSONLEventWriter(path: logURL.path)
    let coordinator = MiningCoordinator(stats: statistics, writer: writer)

    coordinator.finish()
    coordinator.finish(failed: true)

    #expect(statistics.snapshot().state == .stopped)
    let raw = try String(contentsOf: logURL, encoding: .utf8)
    let finalEvents = raw.split(separator: "\n").filter {
        $0.contains("\"type\":\"session_ended\"")
    }
    #expect(finalEvents.count == 1)
}
