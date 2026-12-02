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

@Test func workerGenerationBarrierReleasesOnlyAfterAllWorkersArrive() throws {
    let coordinator = MiningCoordinator(
        stats: StatisticsStore(), writer: JSONLEventWriter(path: nil)
    )
    coordinator.start()
    coordinator.handle(.authorized)
    let firstJob = try makeJob(generation: 1)
    coordinator.handle(.job(firstJob))

    let lock = NSLock()
    var firstGenerations: [UInt64] = []
    let firstGroup = DispatchGroup()
    for workerID in 0..<2 {
        firstGroup.enter()
        DispatchQueue.global().async {
            let generation = coordinator.nextWork(workerID: workerID, participantCount: 2)?.generation
            lock.lock()
            if let generation { firstGenerations.append(generation) }
            lock.unlock()
            firstGroup.leave()
        }
    }
    #expect(firstGroup.wait(timeout: .now() + 2) == .success)
    lock.lock()
    let firstResult = firstGenerations
    lock.unlock()
    #expect(firstResult.count == 2)
    #expect(firstResult.allSatisfy { $0 == 1 })

    let secondJob = try makeJob(generation: 2)
    coordinator.handle(.job(secondJob))
    let secondGenerations = Mutex<[UInt64]>([])
    let secondGroup = DispatchGroup()
    for workerID in 0..<2 {
        secondGroup.enter()
        DispatchQueue.global().async {
            let generation = coordinator.nextWork(workerID: workerID, participantCount: 2)?.generation
            secondGenerations.withLock { if let generation { $0.append(generation) } }
            secondGroup.leave()
        }
    }
    #expect(secondGroup.wait(timeout: .now() + 2) == .success)
    #expect(secondGenerations.withLock { $0.count == 2 && $0.allSatisfy { $0 == 2 } })
    coordinator.finish()
}

@Test func stoppingCoordinatorReleasesWorkersWaitingAtGenerationBarrier() throws {
    let coordinator = MiningCoordinator(
        stats: StatisticsStore(), writer: JSONLEventWriter(path: nil)
    )
    coordinator.start()
    coordinator.handle(.authorized)
    coordinator.handle(.job(try makeJob(generation: 1)))

    let group = DispatchGroup()
    let result = Mutex<Bool>(false)
    group.enter()
    DispatchQueue.global().async {
        let work = coordinator.nextWork(workerID: 0, participantCount: 2)
        result.withLock { $0 = (work == nil) }
        group.leave()
    }
    Thread.sleep(forTimeInterval: 0.05)
    coordinator.finish()
    #expect(group.wait(timeout: .now() + 2) == .success)
    #expect(result.withLock { $0 })
}
