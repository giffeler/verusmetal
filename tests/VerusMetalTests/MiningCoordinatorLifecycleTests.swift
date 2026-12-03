import Testing
import Foundation
import Synchronization
import VerusMetalCore

@Test func miningCoordinatorFinalizationIsIdempotent() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let logURL = directory.appendingPathComponent("events.jsonl")
    let statistics = StatisticsStore()
    statistics.update {
        $0.hashrate = 123
        $0.cpuHashrate = 45
    }
    let writer = JSONLEventWriter(path: logURL.path)
    let coordinator = MiningCoordinator(stats: statistics, writer: writer)

    coordinator.finish()
    coordinator.finish(failed: true)

    #expect(statistics.snapshot().state == .stopped)
    #expect(statistics.snapshot().hashrate == 0)
    #expect(statistics.snapshot().cpuHashrate == 0)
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

    let firstGenerations = Mutex<[UInt64]>([])
    let firstGroup = DispatchGroup()
    for workerID in 0..<2 {
        firstGroup.enter()
        DispatchQueue.global().async {
            let generation = coordinator.nextWork(workerID: workerID, participantCount: 2)?.generation
            firstGenerations.withLock { if let generation { $0.append(generation) } }
            firstGroup.leave()
        }
    }
    #expect(firstGroup.wait(timeout: .now() + 2) == .success)
    let firstResult = firstGenerations.withLock { $0 }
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
        result.withLock { $0 = (work.map { _ in false } ?? true) }
        group.leave()
    }
    Thread.sleep(forTimeInterval: 0.05)
    coordinator.finish()
    #expect(group.wait(timeout: .now() + 2) == .success)
    #expect(result.withLock { $0 })
}

@Test func failedWorkerStopsSessionAndFinalizesAfterEveryWorkerExits() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let logURL = directory.appendingPathComponent("events.jsonl")
    let statistics = StatisticsStore()
    let coordinator = MiningCoordinator(
        stats: statistics, writer: JSONLEventWriter(path: logURL.path)
    )
    coordinator.registerWorkers(2)
    coordinator.registerWorkers(2) // duplicate registration must not inflate the exit count
    coordinator.start()
    coordinator.handle(.authorized)
    coordinator.handle(.job(try makeJob(generation: 7)))

    let group = DispatchGroup()
    let result = Mutex<Bool>(false)
    group.enter()
    DispatchQueue.global().async {
        let work = coordinator.nextWork(workerID: 1, participantCount: 2)
        result.withLock { $0 = (work.map { _ in false } ?? true) }
        group.leave()
    }

    Thread.sleep(forTimeInterval: 0.05)
    coordinator.workerDidExit(
        workerID: 0, participantCount: 2, error: "simulated CPU worker failure"
    )
    coordinator.workerDidExit(
        workerID: 0, participantCount: 2, error: "duplicate exit callback"
    )
    #expect(coordinator.isStopped)
    #expect(statistics.snapshot().state != .failed)

    #expect(group.wait(timeout: .now() + 2) == .success)
    #expect(result.withLock { $0 })
    coordinator.workerDidExit(workerID: 1, participantCount: 2)

    #expect(statistics.snapshot().state == .failed)
    #expect(statistics.snapshot().lastError == "simulated CPU worker failure")
    let raw = try String(contentsOf: logURL, encoding: .utf8)
    let finalEvents = raw.split(separator: "\n").filter {
        $0.contains("\"type\":\"session_ended\"")
    }
    #expect(finalEvents.count == 1)
}
