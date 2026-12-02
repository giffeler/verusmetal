import SwiftUI
import UIKit
import VerusMetalCoreIOS

@main
struct VerusMetalIOSApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var miner = IOSMinerController()

    var body: some Scene {
        WindowGroup {
            ContentView(miner: miner)
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background {
                        miner.stopForBackground()
                    }
                }
        }
    }
}

@MainActor
final class IOSMinerController: ObservableObject {
    @Published private(set) var snapshot = MinerSnapshot()
    @Published private(set) var status = "Ready"
    @Published private(set) var isRunning = false
    @Published private(set) var isTesting = false

    private var statistics: StatisticsStore?
    private var coordinator: MiningCoordinator?
    private var refreshTimer: Timer?

    func start(pool: String, wallet: String, password: String) {
        guard !isRunning, !isTesting else { return }
        let endpoint = pool.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = wallet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard VerusAddress.isValid(address) else {
            status = "Wallet address is not a valid Verus transparent address."
            return
        }

        do {
            let stats = StatisticsStore()
            let writer = JSONLEventWriter(path: nil)
            let coordinator = MiningCoordinator(
                stats: stats,
                writer: writer,
                batchSize: 512,
                telemetryInterval: 30,
                onMessage: { _ in },
                onStartupStatus: { _ in }
            )
            let client = try VerusStratumClient(
                url: endpoint,
                user: address,
                password: password.isEmpty ? "x" : password
            ) { [weak coordinator] event in
                coordinator?.handle(event)
            }
            coordinator.configure(client: client)
            self.statistics = stats
            self.coordinator = coordinator
            isRunning = true
            status = "Connecting to pool…"
            UIApplication.shared.isIdleTimerDisabled = true
            coordinator.start()
            startRefreshing()

            // 512 nonces reserve about 4 MiB for the cached per-nonce GPU workspace.
            // This conservative starting point avoids the original 256 MiB allocation.
            DispatchQueue.global(qos: .userInitiated).async {
                Self.runMiner(stats: stats, coordinator: coordinator, batchSize: 512)
            }
            DispatchQueue.global(qos: .userInitiated).async {
                Self.runCPUMiner(stats: stats, coordinator: coordinator)
            }
        } catch {
            status = error.localizedDescription
            snapshot.state = .failed
        }
    }

    func runSelfTest() {
        guard !isRunning, !isTesting else { return }
        isTesting = true
        status = "Running CPU/Metal known-answer test…"
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let solver = try MetalVerusSolver(batchSize: 1, validation: true)
                let input = (0..<64).map { UInt8(truncatingIfNeeded: $0) }
                let expected = VerusHash.digest(input)
                let cachedBatch = try solver.search(
                    input: input,
                    nonceOffset: 0,
                    nonceBytes: 0,
                    target: .max,
                    count: 1
                )
                guard cachedBatch.candidates.count == 1,
                      cachedBatch.candidates[0].digest == expected else {
                    throw VerusError.invalid("CPU and cached Metal digests differ")
                }

                var stridedInput = (0..<65).map { UInt8(truncatingIfNeeded: $0) }
                stridedInput[64] = 2
                let stridedExpected = VerusHash.digest(stridedInput)
                let stridedBatch = try solver.search(
                    input: (0..<65).map { UInt8(truncatingIfNeeded: $0) },
                    nonceOffset: 64,
                    nonceBytes: 1,
                    target: .max,
                    firstNonce: 2,
                    count: 1,
                    nonceStep: 2
                )
                guard stridedBatch.candidates.count == 1,
                      stridedBatch.candidates[0].nonce == 2,
                      stridedBatch.candidates[0].digest == stridedExpected else {
                    throw VerusError.invalid("CPU and strided Metal digests differ")
                }

                var fullInput = input
                fullInput[0] = 2
                let fullExpected = VerusHash.digest(fullInput)
                let fullBatch = try solver.search(
                    input: input,
                    nonceOffset: 0,
                    nonceBytes: 1,
                    target: .max,
                    firstNonce: 2,
                    count: 1,
                    nonceStep: 2
                )
                guard fullBatch.candidates.count == 1,
                      fullBatch.candidates[0].nonce == 2,
                      fullBatch.candidates[0].digest == fullExpected else {
                    throw VerusError.invalid("CPU and full-path Metal digests differ")
                }
                Task { @MainActor [weak self] in
                    self?.isTesting = false
                    self?.status = "CPU/Metal self-test passed on this device."
                }
            } catch {
                Task { @MainActor [weak self] in
                    self?.isTesting = false
                    self?.status = "Self-test failed: \(error.localizedDescription)"
                }
            }
        }
    }

    func stop() {
        coordinator?.stop()
        isRunning = false
        UIApplication.shared.isIdleTimerDisabled = false
        status = "Stopping mining…"
        refreshTimer?.invalidate()
        refreshTimer = nil
        if let statistics { snapshot = statistics.snapshot() }
    }

    func stopForBackground() {
        guard isRunning else { return }
        coordinator?.stop()
        isRunning = false
        UIApplication.shared.isIdleTimerDisabled = false
        status = "Mining stopped because iOS moved the app to the background. Keep the app open to mine."
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    private func startRefreshing() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
    }

    private func refresh() {
        guard let statistics else { return }
        snapshot = statistics.snapshot()
        if isRunning && snapshot.thermalState >= ProcessInfo.ThermalState.serious.rawValue {
            coordinator?.stop()
            isRunning = false
            UIApplication.shared.isIdleTimerDisabled = false
            status = "Mining stopped to protect the iPhone from overheating."
            refreshTimer?.invalidate()
            refreshTimer = nil
            return
        }
        switch snapshot.state {
        case .connecting: status = "Connecting to pool…"
        case .authorized: status = "Authorized; waiting for a mining job…"
        case .mining: status = "Mining on \(snapshot.device)…"
        case .disconnected: status = "Disconnected: \(snapshot.lastError ?? "reconnecting")"
        case .stopped:
            status = "Mining stopped."
            finishUI()
        case .failed:
            status = "Mining failed: \(snapshot.lastError ?? "unknown error")"
            finishUI()
        }
    }

    private func finishUI() {
        isRunning = false
        UIApplication.shared.isIdleTimerDisabled = false
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    nonisolated private static func runMiner(
        stats: StatisticsStore,
        coordinator: MiningCoordinator,
        batchSize: Int
    ) {
        do {
            let solver = try MetalVerusSolver(batchSize: batchSize)
            stats.update { $0.device = solver.device.name }
            var accumulator = SearchStatisticsAccumulator()
            var nonceSequence = NonceSequence(start: 1, maximum: .max, stride: 2)
            var nonceGeneration: UInt64?

            while !coordinator.isStopped {
                guard let job = coordinator.nextWork() else { continue }
                if nonceGeneration != job.generation {
                    nonceSequence = NonceSequence(start: 1, maximum: job.maximumNonce, stride: 2)
                    nonceGeneration = job.generation
                }

                var count = batchSize
                let firstNonce: UInt64
                do {
                    firstNonce = try nonceSequence.take(count)
                } catch {
                    count = 1
                    do {
                        firstNonce = try nonceSequence.take(count)
                    } catch {
                        while coordinator.isCurrent(job) && !coordinator.isStopped {
                            Thread.sleep(forTimeInterval: 0.2)
                        }
                        continue
                    }
                }
                let batch = try solver.search(job: job, firstNonce: firstNonce,
                                              count: count, nonceStep: 2)
                accumulator.append(batch)?.record(in: stats)
                for candidate in batch.candidates {
                    try coordinator.submit(candidate, for: job)
                }
            }
            accumulator.flush()?.record(in: stats)
            coordinator.finish()
        } catch {
            stats.update {
                $0.lastError = error.localizedDescription
                $0.state = .failed
            }
            coordinator.finish(failed: true)
        }
    }

    /// One conservative CPU worker searches even nonces while Metal searches odd nonces.
    /// The two sequences are disjoint for every job generation.
    nonisolated private static func runCPUMiner(
        stats: StatisticsStore,
        coordinator: MiningCoordinator
    ) {
        do {
            var nonceSequence = NonceSequence(start: 0, maximum: .max, stride: 2)
            var nonceGeneration: UInt64?

            while !coordinator.isStopped {
                guard let job = coordinator.nextWork() else { continue }
                if nonceGeneration != job.generation {
                    nonceSequence = NonceSequence(start: 0, maximum: job.maximumNonce, stride: 2)
                    nonceGeneration = job.generation
                }

                let nonce: UInt64
                do {
                    nonce = try nonceSequence.take(1)
                } catch {
                    while coordinator.isCurrent(job) && !coordinator.isStopped {
                        Thread.sleep(forTimeInterval: 0.2)
                    }
                    continue
                }

                let started = ProcessInfo.processInfo.systemUptime
                let digest = VerusHash.digest(try job.input(nonce: nonce))
                let elapsed = max(0.000001, ProcessInfo.processInfo.systemUptime - started)
                stats.update {
                    $0.cpuNonces += 1
                    let sampleRate = 1.0 / elapsed
                    $0.cpuHashrate = $0.cpuHashrate == 0
                        ? sampleRate
                        : ($0.cpuHashrate * 0.8 + sampleRate * 0.2)
                }

                if VerusHash.meetsTarget(digest, job.target) {
                    try coordinator.submit(
                        Candidate(nonce: nonce, digest: digest),
                        for: job,
                        alreadyVerifiedByCPU: true
                    )
                }
            }
        } catch {
            stats.update {
                $0.lastError = error.localizedDescription
                $0.state = .failed
            }
            coordinator.finish(failed: true)
        }
    }
}

struct ContentView: View {
    @ObservedObject var miner: IOSMinerController
    @State private var pool = "stratum+tcp://eu.luckpool.net:3956"
    @State private var wallet = ""
    @State private var password = "x"

    private var thermalDescription: String {
        switch miner.snapshot.thermalState {
        case ProcessInfo.ThermalState.nominal.rawValue: return "Nominal"
        case ProcessInfo.ThermalState.fair.rawValue: return "Fair"
        case ProcessInfo.ThermalState.serious.rawValue: return "Serious"
        case ProcessInfo.ThermalState.critical.rawValue: return "Critical"
        default: return "Unknown"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Mining pool") {
                    TextField("stratum+tcp://host:port", text: $pool)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Verus transparent wallet address", text: $wallet)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Pool password", text: $password)
                }

                Section("Miner status") {
                    Text(miner.status)
                    LabeledContent("GPU", value: miner.snapshot.device.isEmpty ? "Not initialized" : miner.snapshot.device)
                    LabeledContent("GPU hash rate", value: String(format: "%.3f MH/s", miner.snapshot.hashrate / 1_000_000))
                    LabeledContent("CPU hash rate", value: String(format: "%.1f H/s", miner.snapshot.cpuHashrate))
                    LabeledContent("CPU hashes", value: String(miner.snapshot.cpuNonces))
                    LabeledContent("Accepted shares", value: String(miner.snapshot.accepted))
                    LabeledContent("Rejected shares", value: String(miner.snapshot.rejected))
                    LabeledContent("Submitted shares", value: String(miner.snapshot.submitted))
                    LabeledContent("Thermal state", value: thermalDescription)
                }

                Section {
                    Button("Run GPU self-test") { miner.runSelfTest() }
                        .disabled(miner.isRunning || miner.isTesting)
                    if miner.isRunning {
                        Button("Stop mining", role: .destructive) { miner.stop() }
                    } else {
                        Button("Start mining") {
                            miner.start(pool: pool, wallet: wallet, password: password)
                        }
                        .disabled(miner.isTesting)
                    }
                }

                Section {
                    Text("GPU searches odd nonces while one CPU worker searches even nonces. CPU verifies GPU-found candidates; CPU-found candidates are checked against the share target before submission.")
                    Text("Mining runs only while this app stays in the foreground. iOS may suspend GPU work after the app is backgrounded.")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            .navigationTitle("VerusMetal")
        }
    }
}
