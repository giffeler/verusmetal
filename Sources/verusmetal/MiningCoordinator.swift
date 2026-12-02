import Foundation
#if canImport(VerusMetalCoreIOS)
import VerusMetalCoreIOS
#else
import VerusMetalCore
#endif

protocol MiningStratumClient: AnyObject, Sendable {
    func connect()
    func disconnect()
    @discardableResult func submit(job: VerusStratumJob, nonce: UInt64) throws -> Int
}
extension VerusStratumClient: MiningStratumClient {}

struct NonceSequence {
    private var next: UInt64
    private let maximum: UInt64
    private let stride: UInt64
    private var exhausted = false

    init(start: UInt64, maximum: UInt64, stride: UInt64 = 1) {
        precondition(stride > 0)
        self.next = start
        self.maximum = maximum
        self.stride = stride
        self.exhausted = start > maximum
    }

    mutating func take(_ count: Int) throws -> UInt64 {
        guard count > 0, !exhausted, next <= maximum,
              UInt64(count-1) <= (maximum-next)/stride
        else { throw VerusError.invalid("Nonce range exhausted") }
        let first = next
        let last = next + UInt64(count-1)*stride
        if stride > maximum-last { exhausted = true }
        else { next = last+stride }
        return first
    }

    /// Allocates the largest available contiguous batch up to the requested
    /// size, preserving the worker's stride and inclusive maximum.
    mutating func takeUpTo(_ requestedCount: Int) throws -> (first: UInt64, count: Int) {
        guard requestedCount > 0, !exhausted, next <= maximum else {
            throw VerusError.invalid("Nonce range exhausted")
        }
        // Avoid adding one to UInt64.max for the inclusive 0...UInt64.max range.
        let steps = (maximum - next) / stride
        let requestedSteps = UInt64(requestedCount - 1)
        let amount = steps >= requestedSteps ? UInt64(requestedCount) : steps + 1
        let first = next
        let last = first + (amount-1)*stride
        if stride > maximum-last { exhausted = true }
        else { next = last+stride }
        return (first, Int(amount))
    }
}

/// Coordinates the condition-guarded job lifecycle and reconnect handling.
final class MiningCoordinator: @unchecked Sendable {
    let stats: StatisticsStore
    let writer: JSONLEventWriter
    private let condition = NSCondition()
    private let reconnectQueue = DispatchQueue(label: "dev.verusmetal.reconnect")
    private var client: (any MiningStratumClient)?
    private var job: VerusStratumJob?
    // Each worker must rendezvous on one job generation before any worker
    // starts hashing that generation. This keeps CPU and Metal on the same job.
    private var workerGenerations: [Int: UInt64] = [:]
    private var pendingShareIDs = Set<Int>()
    private var registeredWorkerCount: Int?
    private var exitedWorkerIDs = Set<Int>()
    private var authorized = false
    private var stopped = false
    private var finishRequested = false
    private var finishStopCompleted = false
    private var finalizationStarted = false
    private var finishFailed = false
    private var activeWorkers = 0
    private var workersRegistered = false
    private var reconnectAttempt = 0
    private var reconnectGeneration: UInt64 = 0
    private var reconnectWorkItem: DispatchWorkItem?
    private var telemetryWorkItem: DispatchWorkItem?
    private let onMessage: @Sendable (String) -> Void
    private let onStartupStatus: @Sendable (String?) -> Void
    private let batchSize: Int
    private let telemetryInterval: Int
    private var previousTelemetry: MinerSnapshot?
    private var latestTarget: UInt256?
    private let reconnectDelay: TimeInterval

    init(stats: StatisticsStore, writer: JSONLEventWriter, reconnectDelay: TimeInterval = 1,
         batchSize: Int = 4096, telemetryInterval: Int = 30,
         onMessage: @escaping @Sendable (String) -> Void = { print($0) },
         onStartupStatus: @escaping @Sendable (String?) -> Void = { _ in }) {
        self.stats = stats; self.writer = writer; self.reconnectDelay = reconnectDelay
        self.onMessage = onMessage
        self.onStartupStatus = onStartupStatus
        self.batchSize = batchSize; self.telemetryInterval = telemetryInterval
    }
    func configure(client: any MiningStratumClient) {
        condition.lock(); self.client = client; condition.unlock()
    }
    func start() {
        condition.lock(); defer { condition.unlock() }
        guard !stopped && !finishRequested else { return }
        emit("session_started", ["device": stats.snapshot().device, "batch_size": String(batchSize),
                                 "telemetry_interval_seconds": String(telemetryInterval)])
        recordTelemetryLocked(kind: "initial")
        scheduleTelemetryLocked()
        onStartupStatus("Connecting to pool...")
        client?.connect()
    }
    func handle(_ event: StratumEvent) {
        condition.lock(); defer { condition.unlock() }

        // Request IDs make share accounting idempotent. Replies received while
        // disconnecting still settle the original pending submission exactly once.
        switch event {
        case .shareSubmitted(let share):
            guard pendingShareIDs.insert(share.id).inserted else { return }
            stats.update { $0.submitted += 1; $0.pendingShares += 1 }
            emit("share_submitted", share.telemetryFields)
            condition.broadcast()
            return
        case .shareAbandoned(let share):
            guard pendingShareIDs.remove(share.id) != nil else { return }
            stats.update {
                $0.pendingShares = $0.pendingShares > 0 ? $0.pendingShares - 1 : 0
                $0.abandonedShares += 1
            }
            emit("share_abandoned", share.telemetryFields)
            condition.broadcast()
            return
        case .shareResult(let share, let accepted, let message, let responseMilliseconds):
            guard pendingShareIDs.remove(share.id) != nil else { return }
            stats.update {
                $0.pendingShares = $0.pendingShares > 0 ? $0.pendingShares - 1 : 0
                if accepted { $0.accepted += 1 } else { $0.rejected += 1; $0.lastError = message }
            }
            var fields = share.telemetryFields
            fields["response_ms"] = String(responseMilliseconds)
            if let message { fields["reason"] = message }
            emit(accepted ? "share_accepted" : "share_rejected", fields)
            if !accepted { onMessage("Share rejected (\(share.id))") }
            condition.broadcast()
            return
        default:
            break
        }

        guard !stopped && !finishRequested else { return }
        switch event {
        case .connected:
            stats.update { $0.state = .connecting; $0.lastError = nil }; emit("connected")
            onStartupStatus("Subscribing...")
        case .subscribed:
            onStartupStatus("Authorizing worker...")
        case .authorized:
            authorized = true; stats.update { $0.state = job == nil ? .authorized : .mining }
            onStartupStatus(job == nil ? "Waiting for first job..." : nil)
            emit("authorized"); condition.broadcast()
        case .target(let target):
            latestTarget = target
            emit("target_changed", ["target_hex": target.bigEndianBytes.hex])
        case .job(let incoming):
            let wasMining = authorized && job != nil
            job = incoming; reconnectAttempt = 0
            stats.update { $0.jobID = incoming.id; $0.jobGeneration = incoming.generation; $0.jobs += 1; if authorized { $0.state = .mining } }
            if authorized && !wasMining { onStartupStatus(nil) }
            emit("job_received", ["job":incoming.id, "generation":String(incoming.generation),
                                  "target_hex":incoming.target.bigEndianBytes.hex,
                                  "clean_jobs":String(incoming.cleanJobs)])
            condition.broadcast()
        case .protocolError(let reason):
            stats.update { $0.lastError = reason }; emit("protocol_error", ["reason":reason])
        case .disconnected(let reason):
            job = nil; latestTarget = nil; authorized = false; reconnectGeneration &+= 1
            stats.update { $0.state = .disconnected; $0.lastError = reason }
            onMessage("Disconnected: \(reason)")
            emit("disconnected", ["reason":reason]); condition.broadcast()
            let token = reconnectGeneration
            let delay = min(30, reconnectDelay*pow(2,Double(min(reconnectAttempt,5))))
            onStartupStatus("Reconnecting in \(Int(ceil(delay)))s...")
            reconnectAttempt += 1
            reconnectWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.condition.lock()
                defer { self.condition.unlock() }
                let client = !self.stopped && self.reconnectGeneration == token ? self.client : nil
                if let client {
                    self.stats.update { $0.reconnects += 1; $0.state = .connecting }
                    self.onStartupStatus("Connecting to pool...")
                    client.connect()
                }
            }
            reconnectWorkItem = item
            reconnectQueue.asyncAfter(deadline: .now()+delay, execute: item)
        case .shareSubmitted, .shareAbandoned, .shareResult:
            // Already reconciled above.
            break
        }
    }
    func nextWork() -> VerusStratumJob? {
        condition.lock(); defer { condition.unlock() }
        if !stopped && !finishRequested && (!authorized || job == nil) {
            _ = condition.wait(until: Date().addingTimeInterval(0.2))
        }
        return !stopped && !finishRequested && authorized ? job : nil
    }
    /// A generation barrier shared by every CPU worker and the Metal worker.
    /// A new job is not handed to any worker until every participant has
    /// reached the same generation boundary.
    func nextWork(workerID: Int, participantCount: Int) -> VerusStratumJob? {
        guard participantCount > 0, (0..<participantCount).contains(workerID) else { return nil }
        condition.lock()
        defer { condition.unlock() }
        if let registeredWorkerCount, registeredWorkerCount != participantCount { return nil }
        registeredWorkerCount = participantCount

        while !stopped && !finishRequested {
            guard authorized, let current = job else {
                _ = condition.wait(until: Date().addingTimeInterval(0.2))
                continue
            }

            let previousGeneration = workerGenerations[workerID]
            workerGenerations[workerID] = current.generation
            if previousGeneration != current.generation {
                condition.broadcast()
            }
            let allWorkersReady = (0..<participantCount).allSatisfy {
                workerGenerations[$0] == current.generation
            }
            if allWorkersReady, !finishRequested, job?.generation == current.generation {
                return current
            }
            _ = condition.wait(until: Date().addingTimeInterval(0.2))
        }
        return nil
    }

    /// A worker may exit only after the session stops. Any unexpected exit
    /// fails the session so the remaining nonce residue classes are never mined
    /// as if they covered the complete search space.
    func workerDidExit(workerID: Int, participantCount: Int, error: String? = nil) {
        guard participantCount > 0, (0..<participantCount).contains(workerID) else { return }
        condition.lock()
        if let registeredWorkerCount, registeredWorkerCount != participantCount {
            condition.unlock()
            return
        }
        registeredWorkerCount = participantCount

        let isNewExit = exitedWorkerIDs.insert(workerID).inserted
        if isNewExit && activeWorkers > 0 { activeWorkers -= 1 }
        let unexpectedExit = isNewExit && !finishRequested && !stopped
        if unexpectedExit {
            let reason = error ?? "Mining worker \(workerID) exited unexpectedly."
            stats.update { if $0.lastError == nil { $0.lastError = reason } }
            emit("worker_failed", ["worker_id": String(workerID), "reason": reason])
        } else if isNewExit {
            emit("worker_exited", ["worker_id": String(workerID)])
        }

        let shouldFinalize = finishStopCompleted && activeWorkers == 0 && !finalizationStarted
        if shouldFinalize { finalizationStarted = true }
        let finalFailure = finishFailed || unexpectedExit
        condition.unlock()

        if unexpectedExit { finish(failed: true) }
        if shouldFinalize { finalizeSession(failed: finalFailure) }
    }

    var isStopped: Bool {
        condition.lock(); defer { condition.unlock() }
        return stopped || finishRequested
    }
    func isCurrent(_ work: VerusStratumJob) -> Bool {
        condition.lock(); defer { condition.unlock() }
        return !stopped && !finishRequested && authorized && job?.generation == work.generation
    }
    func submit(_ candidate: Candidate, for work: VerusStratumJob,
                alreadyVerifiedByCPU: Bool = false) throws {
        let valid = alreadyVerifiedByCPU
            ? VerusHash.meetsTarget(candidate.digest, work.target)
            : (VerusHash.digest(try work.input(nonce: candidate.nonce)) == candidate.digest
               && VerusHash.meetsTarget(candidate.digest, work.target))
        guard valid else { throw VerusError.invalid("CPU/GPU share verification failed") }
        stats.update { $0.verified += 1 }
        condition.lock()
        let client = !stopped && !finishRequested && authorized && job?.generation == work.generation ? self.client : nil
        condition.unlock()
        guard let client else { stats.update { $0.stale += 1 }; return }
        while isCurrent(work) {
            do {
                _ = try client.submit(job: work, nonce: candidate.nonce)
                return
            } catch StratumError.notReady { break }
            catch StratumError.tooManyPendingShares {
                condition.lock()
                if !stopped { _ = condition.wait(until: Date().addingTimeInterval(0.05)) }
                condition.unlock()
            }
        }
        stats.update { $0.stale += 1 }
    }
    func stop() {
        condition.lock()
        guard !stopped else { condition.unlock(); return }
        stopped = true; authorized = false; job = nil; reconnectGeneration &+= 1
        reconnectWorkItem?.cancel(); reconnectWorkItem = nil
        telemetryWorkItem?.cancel(); telemetryWorkItem = nil
        let client = client; condition.broadcast(); condition.unlock()
        client?.disconnect()
    }
    /// Register every worker before dispatching it. Final telemetry is delayed
    /// until all workers have exited and their local counters have been flushed.
    func registerWorkers(_ count: Int) {
        guard count > 0 else { return }
        condition.lock()
        if !stopped && !finishRequested && !workersRegistered {
            workersRegistered = true
            activeWorkers = count
            registeredWorkerCount = count
        }
        condition.unlock()
    }

    func finish(failed: Bool = false) {
        condition.lock()
        guard !finishRequested else { condition.unlock(); return }
        finishRequested = true
        finishFailed = failed
        condition.unlock()

        stop()

        condition.lock()
        finishStopCompleted = true
        let shouldFinalize = activeWorkers == 0 && !finalizationStarted
        if shouldFinalize { finalizationStarted = true }
        let finalFailure = finishFailed
        condition.unlock()
        if shouldFinalize { finalizeSession(failed: finalFailure) }
    }

    private func finalizeSession(failed: Bool) {
        stats.update {
            $0.state = failed ? .failed : .stopped
            $0.hashrate = 0
            $0.cpuHashrate = 0
        }
        recordTelemetry(kind: "final")
        emit("session_ended", stats.snapshot().telemetryFields(since: nil, batchSize: batchSize))
    }
    func recordTelemetry(kind: String = "periodic") {
        condition.lock(); defer { condition.unlock() }
        recordTelemetryLocked(kind: kind)
    }
    private func scheduleTelemetryLocked() {
        guard !stopped else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.condition.lock()
            defer { self.condition.unlock() }
            guard !self.stopped else { return }
            self.recordTelemetryLocked(kind: "periodic")
            self.scheduleTelemetryLocked()
        }
        telemetryWorkItem = item
        reconnectQueue.asyncAfter(
            deadline: .now() + .seconds(max(1, telemetryInterval)),
            execute: item
        )
    }
    private func recordTelemetryLocked(kind: String) {
        let snapshot = stats.snapshot()
        var fields = snapshot.telemetryFields(since: previousTelemetry, batchSize: batchSize)
        fields["kind"] = kind
        if let job { fields["job"] = job.id; fields["generation"] = String(job.generation) }
        if let latestTarget { fields["target_hex"] = latestTarget.bigEndianBytes.hex }
        writer.write(MinerEvent(sessionID: snapshot.sessionID, type: "performance_snapshot", fields: fields))
        previousTelemetry = snapshot
    }
    private func emit(_ type: String, _ fields: [String:String] = [:]) {
        writer.write(MinerEvent(sessionID: stats.snapshot().sessionID,type:type,fields:fields))
    }
}
