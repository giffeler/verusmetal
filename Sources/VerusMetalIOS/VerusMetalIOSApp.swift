import SwiftUI
import UIKit
import Metal
import Darwin
import VerusMetalCoreIOS

@main
struct VerusMetalIOSApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var miner = IOSMinerController()

    var body: some Scene {
        WindowGroup {
            MinerRootView(miner: miner)
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background { miner.stopForBackground() }
                }
        }
    }
}

@MainActor
final class IOSMinerController: ObservableObject {
    @Published private(set) var snapshot = MinerSnapshot()
    @Published private(set) var status = "Ready"
    @Published private(set) var isRunning = false
    @Published private(set) var isStopping = false
    @Published private(set) var isTesting = false
    @Published private(set) var batteryLevel: Float = -1
    @Published private(set) var batteryState = "Unknown"
    @Published private(set) var walletBalance: VerusWalletBalance?
    @Published private(set) var walletBalanceStatus = "Not checked"
    @Published private(set) var isWalletBalanceRefreshing = false

    private var statistics: StatisticsStore?
    private var coordinator: MiningCoordinator?
    private var runtimePolicy: MiningRuntimePolicy?
    private var refreshTimer: Timer?
    private var walletBalanceTimer: Timer?
    private var walletBalanceTask: Task<Void, Never>?
    private var walletAddress: String?
    private var walletBalanceRequestID = UUID()
    private var configuredCPUWorkers = 0
    private var configuredGPUBatchSize = 256
    private var thermalCoolSince: TimeInterval?
    private var runtimeIsThrottled = false

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        refreshBattery()
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stopForMemoryPressure()
            }
        }
    }

    func start(pool: String, wallet: String, password: String,
               cpuWorkers requestedWorkers: Int, gpuBatchSize requestedBatch: Int) {
        guard !isRunning, !isStopping, !isTesting else { return }
        let endpoint = pool.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = wallet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !endpoint.isEmpty else { status = "Enter a pool address."; return }
        guard VerusAddress.isValid(address) else {
            status = "Wallet address is not a valid Verus transparent address."
            return
        }

        UIDevice.current.isBatteryMonitoringEnabled = true
        refreshBattery()
        let hardware = DeviceHardwareProfile.current
        let workerCount = min(max(0, requestedWorkers), hardware.maximumCPUWorkerThreads)
        let batchSize = [128, 256, 512, 1024].contains(requestedBatch) ? requestedBatch : 256
        let runtime = MiningRuntimePolicy(
            cpuWorkerLimit: workerCount, gpuBatchLimit: batchSize,
            gpuDelay: batchSize == 128 ? 0.02 : 0
        )
        configuredCPUWorkers = workerCount
        configuredGPUBatchSize = batchSize
        runtimePolicy = runtime
        thermalCoolSince = nil
        runtimeIsThrottled = false

        do {
            let stats = StatisticsStore()
            let writer = JSONLEventWriter(path: Self.makeEventLogPath())
            let coordinator = MiningCoordinator(
                stats: stats, writer: writer, batchSize: batchSize,
                telemetryInterval: 30, onMessage: { _ in },
                onStartupStatus: { _ in }
            )
            let client = try VerusStratumClient(
                url: endpoint, user: address,
                password: password.isEmpty ? "x" : password
            ) { [weak coordinator] event in
                coordinator?.handle(event)
            }
            coordinator.configure(client: client)
            coordinator.registerWorkers(workerCount + 1)
            self.statistics = stats
            self.coordinator = coordinator
            isRunning = true
            status = "Connecting to pool…"
            UIApplication.shared.isIdleTimerDisabled = true
            coordinator.start()
            startRefreshing()
            startWalletBalanceUpdates(address: address)

            // CPU workers own residue classes 0..<workerCount; Metal owns workerCount.
            // All workers use the same stride, so no nonce is searched twice.
            let stride = UInt64(workerCount + 1)
            DispatchQueue.global(qos: .userInitiated).async {
                Self.runMetalWorker(stats: stats, coordinator: coordinator,
                                    batchSize: batchSize, workerIndex: workerCount,
                                    stride: stride, runtime: runtime)
            }
            if workerCount > 0 {
                for index in 0..<workerCount {
                    DispatchQueue.global(qos: .utility).async {
                        Self.runCPUWorker(stats: stats, coordinator: coordinator,
                                          workerIndex: index, stride: stride, runtime: runtime)
                    }
                }
            }
        } catch {
            status = error.localizedDescription
            snapshot.state = .failed
        }
    }

    func stop() {
        guard isRunning else { return }
        coordinator?.finish()

        cancelWalletBalanceUpdates()
        isRunning = false
        isStopping = true
        UIApplication.shared.isIdleTimerDisabled = false
        status = "Mining stopped."
        if let statistics { snapshot = statistics.snapshot() }
    }

    func stopForBackground() {
        guard isRunning else { return }
        coordinator?.finish()

        cancelWalletBalanceUpdates()
        isRunning = false
        isStopping = true
        UIApplication.shared.isIdleTimerDisabled = false
        status = "Mining stopped because iOS moved the app to the background."
        if let statistics { snapshot = statistics.snapshot() }
    }

    private func stopForMemoryPressure() {
        guard isRunning else { return }
        coordinator?.finish()

        cancelWalletBalanceUpdates()
        isRunning = false
        isStopping = true
        UIApplication.shared.isIdleTimerDisabled = false
        status = "Mining stopped because iOS reported memory pressure."
        if let statistics { snapshot = statistics.snapshot() }
    }

    func runSelfTest() {
        guard !isRunning, !isStopping, !isTesting else { return }
        isTesting = true
        status = "Running CPU / Metal tests…"
        let updateUI: @MainActor @Sendable (String) -> Void = { [weak self] message in
            guard let self else { return }
            self.isTesting = false
            self.status = message
        }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let solver = try MetalVerusSolver(batchSize: 1, validation: true)
                let base = (0..<65).map { UInt8(truncatingIfNeeded: $0) }

                // Cached path: nonce space is empty, so input is hashed as-is.
                let cachedExpected = VerusHash.digest(Array(base.prefix(64)))
                let cached = try solver.search(
                    input: Array(base.prefix(64)), nonceOffset: 0,
                    nonceBytes: 0, target: .max, count: 1
                )
                guard cached.candidates.first?.digest == cachedExpected else {
                    throw VerusError.invalid("Cached Metal result differs from CPU reference.")
                }

                // Full path: nonce is inside the first 32-byte block.
                var fullInput = Array(base.prefix(64))
                fullInput[0] = 2
                let full = try solver.search(
                    input: Array(base.prefix(64)), nonceOffset: 0,
                    nonceBytes: 1, target: .max, firstNonce: 2,
                    count: 1, nonceStep: 2
                )
                guard full.candidates.first?.digest == VerusHash.digest(fullInput) else {
                    throw VerusError.invalid("Full-input Metal result differs from CPU reference.")
                }

                // Cached overlay path: nonce is in the final partial block.
                var overlayInput = base
                overlayInput[64] = 2
                let overlay = try solver.search(
                    input: base, nonceOffset: 64, nonceBytes: 1,
                    target: .max, firstNonce: 2, count: 1, nonceStep: 2
                )
                guard overlay.candidates.first?.digest == VerusHash.digest(overlayInput) else {
                    throw VerusError.invalid("Cached nonce-overlay result differs from CPU reference.")
                }

                Task { @MainActor in
                    updateUI("CPU and Metal self-tests passed.")
                }
            } catch {
                let message = error.localizedDescription
                Task { @MainActor in
                    updateUI("Self-test failed: \(message)")
                }
            }
        }
    }

    private static func makeEventLogPath() -> String? {
        let fileManager = FileManager.default
        do {
            let directory = try fileManager.url(
                for: .documentDirectory, in: .userDomainMask,
                appropriateFor: nil, create: true
            ).appendingPathComponent("MiningLogs", isDirectory: true)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

            let files = try fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.creationDateKey],
                options: [.skipsHiddenFiles]
            ).filter { $0.pathExtension == "jsonl" }
            let ordered = files.sorted {
                let left = (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                let right = (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                return left < right
            }
            for oldFile in ordered.prefix(max(0, ordered.count - 3)) {
                try? fileManager.removeItem(at: oldFile)
            }

            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let filename = "session-\(formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-"))-\(UUID().uuidString.prefix(8)).jsonl"
            return directory.appendingPathComponent(filename).path
        } catch {
            return nil
        }
    }

    private func startRefreshing() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
    }

    private func startWalletBalanceUpdates(address: String) {
        cancelWalletBalanceUpdates()
        walletAddress = address
        walletBalance = nil
        walletBalanceStatus = "Checking on-chain balance…"
        refreshWalletBalance()
        walletBalanceTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshWalletBalance() }
        }
    }

    private func cancelWalletBalanceUpdates() {
        walletBalanceRequestID = UUID()
        walletBalanceTask?.cancel()
        walletBalanceTask = nil
        walletBalanceTimer?.invalidate()
        walletBalanceTimer = nil
        walletAddress = nil
        isWalletBalanceRefreshing = false
    }

    private func refreshWalletBalance() {
        guard !isWalletBalanceRefreshing, let address = walletAddress else { return }
        let requestID = walletBalanceRequestID
        isWalletBalanceRefreshing = true
        walletBalanceTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.walletBalanceRequestID == requestID {
                    self.isWalletBalanceRefreshing = false
                    self.walletBalanceTask = nil
                }
            }
            do {
                let result = try await VerusWalletBalanceClient().fetch(address: address)
                guard !Task.isCancelled, self.walletBalanceRequestID == requestID else { return }
                self.walletBalance = result
                let time = DateFormatter.localizedString(
                    from: result.fetchedAt, dateStyle: .none, timeStyle: .medium
                )
                self.walletBalanceStatus = "Last updated at \(time)"
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.walletBalanceRequestID == requestID else { return }
                self.walletBalanceStatus = "Balance unavailable: \(error.localizedDescription)"
            }
        }
    }

    private func refresh() {
        refreshBattery()
        guard let statistics else { return }
        snapshot = statistics.snapshot()
        if !isRunning {
            if snapshot.state == .stopped || snapshot.state == .failed { finishUI() }
            return
        }
        if isRunning {
            let thermal = ProcessInfo.processInfo.thermalState
            if thermal == .serious || thermal == .critical {
                coordinator?.finish()

                cancelWalletBalanceUpdates()
                isRunning = false
                isStopping = true
                UIApplication.shared.isIdleTimerDisabled = false
                status = "Mining stopped to protect the iPhone from thermal pressure."
                snapshot = statistics.snapshot()
                return
            }

            let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            if thermal == .fair || lowPower {
                let reducedCPU = min(configuredCPUWorkers,
                                          max(0, configuredCPUWorkers / 2))
                runtimePolicy?.set(
                    cpuWorkerLimit: reducedCPU, gpuBatchLimit: 128,
                    gpuDelay: thermal == .fair ? 0.05 : 0.02
                )
                runtimeIsThrottled = true
                thermalCoolSince = nil
                status = thermal == .fair
                    ? "Device is warm — mining load reduced automatically."
                    : "Low Power Mode — mining load reduced automatically."
            } else if runtimeIsThrottled {
                let now = ProcessInfo.processInfo.systemUptime
                if thermalCoolSince == nil { thermalCoolSince = now }
                if let since = thermalCoolSince, now - since >= 20 {
                    runtimePolicy?.set(
                        cpuWorkerLimit: configuredCPUWorkers,
                        gpuBatchLimit: configuredGPUBatchSize,
                        gpuDelay: configuredGPUBatchSize == 128 ? 0.02 : 0
                    )
                    runtimeIsThrottled = false
                    thermalCoolSince = nil
                }
            }
        }
        switch snapshot.state {
        case .connecting: status = "Connecting to pool…"
        case .authorized: status = "Connected; waiting for a job…"
        case .mining: status = "Mining on \(snapshot.device)…"
        case .disconnected: status = "Disconnected: \(snapshot.lastError ?? "reconnecting")"
        case .stopped: status = "Mining stopped."; finishUI()
        case .failed: status = "Mining failed: \(snapshot.lastError ?? "unknown error")"; finishUI()
        }
        if isRunning && runtimeIsThrottled {
            status = "Mining on \(snapshot.device) — adaptive load reduction active."
        }
    }

    private func refreshBattery() {
        let device = UIDevice.current
        batteryLevel = device.batteryLevel
        switch device.batteryState {
        case .charging: batteryState = "Charging"
        case .full: batteryState = "Full"
        case .unplugged: batteryState = "On battery"
        case .unknown: batteryState = "Unknown"
        @unknown default: batteryState = "Unknown"
        }
    }

    private func finishUI() {
        isRunning = false
        isStopping = false
        UIApplication.shared.isIdleTimerDisabled = false
        refreshTimer?.invalidate()
        refreshTimer = nil
        cancelWalletBalanceUpdates()
    }

    nonisolated private static func runMetalWorker(
        stats: StatisticsStore, coordinator: MiningCoordinator,
        batchSize: Int, workerIndex: Int, stride: UInt64,
        runtime: MiningRuntimePolicy
    ) {
        var workerFailure: String?
        defer { coordinator.workerDidExit(workerID: workerIndex, participantCount: Int(stride), error: workerFailure) }
        do {
            guard !coordinator.isStopped else { return }
            let solver = try MetalVerusSolver(batchSize: batchSize)
            stats.update { $0.device = solver.device.name }
            var accumulator = SearchStatisticsAccumulator()
            defer { accumulator.flush()?.record(in: stats) }
            var sequence = NonceSequence(start: UInt64(workerIndex), maximum: .max, stride: stride)
            var generation: UInt64?

            while !coordinator.isStopped {
                guard let job = coordinator.nextWork(workerID: workerIndex, participantCount: Int(stride)) else {
                    accumulator.flush()?.record(in: stats)
                    stats.update { $0.hashrate = 0 }
                    Thread.sleep(forTimeInterval: 0.05)
                    continue
                }
                if generation != job.generation {
                    sequence = NonceSequence(start: UInt64(workerIndex),
                                              maximum: job.maximumNonce, stride: stride)
                    generation = job.generation
                    accumulator.flush()?.record(in: stats)
                }
                let allocation: (first: UInt64, count: Int)
                do {
                    allocation = try sequence.takeUpTo(min(batchSize, runtime.currentGPUBatchLimit))
                } catch {
                    while coordinator.isCurrent(job) && !coordinator.isStopped {
                        Thread.sleep(forTimeInterval: 0.1)
                    }
                    continue
                }
                let batch = try solver.search(job: job, firstNonce: allocation.first,
                                              count: allocation.count, nonceStep: stride)
                accumulator.append(batch)?.record(in: stats)
                let dispatchDelay = runtime.currentGPUDelay
                if dispatchDelay > 0 { Thread.sleep(forTimeInterval: dispatchDelay) }
                for candidate in batch.candidates {
                    try coordinator.submit(candidate, for: job)
                }
            }
        } catch {
            workerFailure = error.localizedDescription
            stats.update { $0.lastError = error.localizedDescription }
        }
    }

    nonisolated private static func runCPUWorker(
        stats: StatisticsStore, coordinator: MiningCoordinator,
        workerIndex: Int, stride: UInt64,
        runtime: MiningRuntimePolicy
    ) {
        var workerFailure: String?
        defer { coordinator.workerDidExit(workerID: workerIndex, participantCount: Int(stride), error: workerFailure) }
        do {
            let firstNonce = UInt64(workerIndex)
            var sequence = NonceSequence(start: firstNonce, maximum: .max, stride: stride)
            var generation: UInt64?
            var preparedHash: PreparedVerusHash?
            var targetBytes: [UInt8] = []
            var currentJob: VerusStratumJob?
            var boundaryCheckCount = 0
            var delayRefreshCount = 0
            var cachedWorkerDelay: TimeInterval = 0
            var unreportedHashes: UInt64 = 0
            var sampleStart = ProcessInfo.processInfo.systemUptime
            var publishedRate = 0.0

            defer {
                stats.update {
                    $0.cpuNonces += unreportedHashes
                    $0.cpuHashrate = max(0, $0.cpuHashrate - publishedRate)
                }
            }

            while true {
                if currentJob == nil {
                    if coordinator.isStopped { break }
                    guard let nextJob = coordinator.nextWork(
                        workerID: workerIndex, participantCount: Int(stride)
                    ) else {
                        if coordinator.isStopped { break }
                        Thread.sleep(forTimeInterval: 0.05)
                        continue
                    }
                    if generation != nextJob.generation {
                        sequence = NonceSequence(start: firstNonce, maximum: nextJob.maximumNonce,
                                                 stride: stride)
                        preparedHash = try PreparedVerusHash(
                            input: nextJob.hashInput, nonceOffset: nextJob.nonceOffset,
                            nonceBytes: nextJob.nonceBytes
                        )
                        targetBytes = nextJob.target.bigEndianBytes
                        generation = nextJob.generation
                    }
                    currentJob = nextJob
                    boundaryCheckCount = 0
                }

                guard let job = currentJob, let preparedHash else {
                    throw VerusError.invalid("CPU hash state was not prepared for the current job.")
                }

                // The runtime policy is stable between thermal/UI updates. Poll it
                // every 64 hashes while unrestricted, and every hash when throttled.
                if delayRefreshCount == 0 {
                    cachedWorkerDelay = runtime.cpuWorkerDelay(workerIndex)
                }
                if cachedWorkerDelay > 0 {
                    Thread.sleep(forTimeInterval: cachedWorkerDelay)
                    delayRefreshCount = 0
                    if coordinator.isStopped { break }
                } else {
                    delayRefreshCount = (delayRefreshCount + 1) % 64
                }

                let nonce: UInt64
                do {
                    nonce = try sequence.take(1)
                } catch {
                    while coordinator.isCurrent(job) && !coordinator.isStopped {
                        Thread.sleep(forTimeInterval: 0.1)
                    }
                    let pendingHashes = unreportedHashes
                    stats.update {
                        $0.cpuNonces += pendingHashes
                        $0.cpuHashrate = max(0, $0.cpuHashrate - publishedRate)
                    }
                    unreportedHashes = 0
                    publishedRate = 0
                    sampleStart = ProcessInfo.processInfo.systemUptime
                    currentJob = nil
                    continue
                }

                let matchingDigest = try preparedHash.digestIfMeetsTarget(
                    nonce: nonce, targetBigEndian: targetBytes
                )
                unreportedHashes += 1
                let now = ProcessInfo.processInfo.systemUptime
                let elapsed = now - sampleStart
                if elapsed >= 1 {
                    let intervalHashes = unreportedHashes
                    let newRate = Double(intervalHashes) / elapsed
                    stats.update {
                        $0.cpuNonces += intervalHashes
                        $0.cpuHashrate = max(0, $0.cpuHashrate + newRate - publishedRate)
                    }
                    publishedRate = newRate
                    unreportedHashes = 0
                    sampleStart = now
                }
                if let digest = matchingDigest {
                    try coordinator.submit(
                        Candidate(nonce: nonce, digest: digest),
                        for: job, alreadyVerifiedByCPU: true
                    )
                }

                boundaryCheckCount += 1
                if boundaryCheckCount >= 64 || cachedWorkerDelay > 0 {
                    boundaryCheckCount = 0
                    if coordinator.isStopped { break }
                    if !coordinator.isCurrent(job) {
                        let pendingHashes = unreportedHashes
                        stats.update {
                            $0.cpuNonces += pendingHashes
                            $0.cpuHashrate = max(0, $0.cpuHashrate - publishedRate)
                        }
                        unreportedHashes = 0
                        publishedRate = 0
                        sampleStart = ProcessInfo.processInfo.systemUptime
                        currentJob = nil
                    }
                }
            }
        } catch {
            workerFailure = error.localizedDescription
            stats.update { $0.lastError = error.localizedDescription }
        }
    }
}

private enum PerformanceProfile: String, CaseIterable, Identifiable {
    case eco
    case normal
    case balanced
    case high
    case custom

    var id: String { rawValue }
    var title: String {
        switch self {
        case .eco: "Eco"
        case .normal: "Normal"
        case .balanced: "Balanced"
        case .high: "Maximum Performance"
        case .custom: "Custom"
        }
    }
}

private struct DeviceHardwareProfile {
    let modelIdentifier: String
    let logicalCPUCount: Int
    let activeCPUCount: Int
    let maximumCPUWorkerThreads: Int
    let gpuName: String
    let gpuMaximumThreadsPerThreadgroup: Int
    let recommendedGPUWorkingSetBytes: UInt64

    static var current: DeviceHardwareProfile {
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        var machine = [CChar](repeating: 0, count: max(1, size))
        if size > 0 { sysctlbyname("hw.machine", &machine, &size, nil, 0) }
        let identifierBytes = machine.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let identifier = String(decoding: identifierBytes, as: UTF8.self)
        let gpu = MTLCreateSystemDefaultDevice()
        let processInfo = ProcessInfo.processInfo
        let logicalCPUCount = max(1, processInfo.processorCount)
        let activeCPUCount = min(logicalCPUCount, max(1, processInfo.activeProcessorCount))
        return DeviceHardwareProfile(
            modelIdentifier: identifier.isEmpty ? "Unknown" : identifier,
            logicalCPUCount: logicalCPUCount,
            activeCPUCount: activeCPUCount,
            // Leave one currently active processor available for iOS scheduling and UI work.
            maximumCPUWorkerThreads: HardwareConcurrencyPolicy.maximumCPUWorkerThreads(
                logicalProcessorCount: logicalCPUCount,
                activeProcessorCount: activeCPUCount
            ),
            gpuName: gpu?.name ?? "Metal unavailable",
            gpuMaximumThreadsPerThreadgroup: gpu.map { Int($0.maxThreadsPerThreadgroup.width) } ?? 0,
            recommendedGPUWorkingSetBytes: gpu?.recommendedMaxWorkingSetSize ?? 0
        )
    }
}

private final class MiningRuntimePolicy: @unchecked Sendable {
    private let lock = NSLock()
    private var cpuLimit: Int
    private var gpuBatchLimit: Int
    private var gpuDelay: TimeInterval

    init(cpuWorkerLimit: Int, gpuBatchLimit: Int, gpuDelay: TimeInterval) {
        cpuLimit = max(0, cpuWorkerLimit)
        self.gpuBatchLimit = max(128, gpuBatchLimit)
        self.gpuDelay = max(0, gpuDelay)
    }

    func set(cpuWorkerLimit: Int, gpuBatchLimit: Int, gpuDelay: TimeInterval) {
        lock.lock()
        cpuLimit = max(0, cpuWorkerLimit)
        self.gpuBatchLimit = max(128, gpuBatchLimit)
        self.gpuDelay = max(0, gpuDelay)
        lock.unlock()
    }

    /// Throttled workers still advance their nonce residue classes, so thermal
    /// policy never creates holes in the combined CPU/GPU nonce coverage.
    func cpuWorkerDelay(_ index: Int) -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return index < cpuLimit ? 0 : 0.05
    }

    var currentGPUBatchLimit: Int {
        lock.lock(); defer { lock.unlock() }
        return gpuBatchLimit
    }

    var currentGPUDelay: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return gpuDelay
    }
}

private enum MinerTab: Hashable { case overview, mining, settings }

private struct MinerRootView: View {
    @ObservedObject var miner: IOSMinerController
    @State private var selectedTab: MinerTab = .overview
    @AppStorage("verusmetal.cpuWorkers") private var cpuWorkers = 1
    @AppStorage("verusmetal.gpuBatchSize") private var gpuBatchSize = 256
    @AppStorage("verusmetal.performanceProfile") private var performanceProfileRaw = PerformanceProfile.balanced.rawValue
    @AppStorage("verusmetal.appearance") private var appearanceRaw = "system"
    private let hardware = DeviceHardwareProfile.current

    private var preferredColorScheme: ColorScheme? {
        switch appearanceRaw {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }

    private var maximumWorkers: Int { hardware.maximumCPUWorkerThreads }

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                OverviewScreen(miner: miner, cpuWorkers: cpuWorkers,
                               onSelfTest: miner.runSelfTest)
            }
            .tabItem { Label("Overview", systemImage: "chart.xyaxis.line") }
            .tag(MinerTab.overview)

            NavigationStack {
                MiningScreen(miner: miner, cpuWorkers: cpuWorkers,
                             gpuBatchSize: gpuBatchSize,
                             onStart: { pool, wallet, password in
                    miner.start(pool: pool, wallet: wallet, password: password,
                                cpuWorkers: cpuWorkers, gpuBatchSize: gpuBatchSize)
                }, onStop: miner.stop)
            }
            .tabItem { Label("Mining", systemImage: "cpu") }
            .tag(MinerTab.mining)

            NavigationStack {
                SettingsScreen(cpuWorkers: $cpuWorkers,
                               gpuBatchSize: $gpuBatchSize,
                               performanceProfileRaw: $performanceProfileRaw,
                               appearanceRaw: $appearanceRaw,
                               maximumWorkers: maximumWorkers,
                               hardware: hardware,
                               isMining: miner.isRunning || miner.isStopping,
                               batteryLevel: miner.batteryLevel,
                               batteryState: miner.batteryState)
            }
            .tabItem { Label("Settings", systemImage: "slider.horizontal.3") }
            .tag(MinerTab.settings)
        }
        .tint(.indigo)
        .preferredColorScheme(preferredColorScheme)
        .onAppear {
            let defaults = UserDefaults.standard
            let hasSavedProfile = defaults.object(forKey: "verusmetal.performanceProfile") != nil
            let hasSavedCPUWorkers = defaults.object(forKey: "verusmetal.cpuWorkers") != nil
            let hasSavedGPUBatch = defaults.object(forKey: "verusmetal.gpuBatchSize") != nil

            if !["system", "light", "dark"].contains(appearanceRaw) {
                appearanceRaw = "system"
            }
            if !hasSavedProfile {
                if hasSavedCPUWorkers || hasSavedGPUBatch {
                    // Preserve pre-profile user tuning instead of silently replacing it.
                    performanceProfileRaw = PerformanceProfile.custom.rawValue
                } else {
                    // Make the first-run values match the displayed Balanced profile.
                    performanceProfileRaw = PerformanceProfile.balanced.rawValue
                    cpuWorkers = maximumWorkers == 0 ? 0 : max(1, maximumWorkers / 2)
                    gpuBatchSize = 512
                }
            }
            cpuWorkers = min(max(0, cpuWorkers), maximumWorkers)
            if ![128, 256, 512, 1024].contains(gpuBatchSize) { gpuBatchSize = 256 }
            if PerformanceProfile(rawValue: performanceProfileRaw) == nil {
                performanceProfileRaw = PerformanceProfile.balanced.rawValue
                cpuWorkers = maximumWorkers == 0 ? 0 : max(1, maximumWorkers / 2)
                gpuBatchSize = 512
            }
        }
        .onChange(of: performanceProfileRaw) { _, rawValue in
            let profile = PerformanceProfile(rawValue: rawValue) ?? .balanced
            switch profile {
            case .eco:
                cpuWorkers = 0
                gpuBatchSize = 128
            case .normal:
                cpuWorkers = min(1, maximumWorkers)
                gpuBatchSize = 256
            case .balanced:
                cpuWorkers = maximumWorkers == 0 ? 0 : max(1, maximumWorkers / 2)
                gpuBatchSize = 512
            case .high:
                cpuWorkers = maximumWorkers
                gpuBatchSize = 1024
            case .custom:
                break
            }
        }
    }
}

private struct OverviewScreen: View {
    @ObservedObject var miner: IOSMinerController
    let cpuWorkers: Int
    let onSelfTest: () -> Void

    private var thermalText: String {
        switch miner.snapshot.thermalState {
        case ProcessInfo.ThermalState.nominal.rawValue: "Normal"
        case ProcessInfo.ThermalState.fair.rawValue: "Warm"
        case ProcessInfo.ThermalState.serious.rawValue: "Hot"
        case ProcessInfo.ThermalState.critical.rawValue: "Critical"
        default: "Unknown"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("VerusMetal").font(.largeTitle.bold())
                    Text("Native CPU + Metal VerusHash miner").font(.subheadline).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 9) {
                    HStack {
                        Circle().fill(miner.isRunning ? .green : .secondary).frame(width: 9, height: 9)
                        Text(miner.isRunning ? "MINING SESSION" : "MINER STATUS")
                            .font(.caption.bold()).tracking(1)
                        Spacer()
                        Text(miner.isRunning ? "LIVE" : "IDLE")
                            .font(.caption.bold()).foregroundStyle(miner.isRunning ? .green : .secondary)
                    }
                    Text(miner.status).font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("minerStatus")
                    if !miner.snapshot.device.isEmpty {
                        Label(miner.snapshot.device, systemImage: "memorychip")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 20))

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 148), spacing: 12)], spacing: 12) {
                    MetricCard(title: "GPU hashrate",
                               value: String(format: "%.3f MH/s", miner.snapshot.hashrate / 1_000_000),
                               icon: "memorychip")
                    MetricCard(title: "CPU hashrate",
                               value: String(format: "%.1f H/s", miner.snapshot.cpuHashrate),
                               icon: "cpu")
                    MetricCard(title: "Pool accepted", value: "\(miner.snapshot.accepted)",
                               icon: "checkmark.circle")
                    MetricCard(title: "Pool rejected", value: "\(miner.snapshot.rejected)",
                               icon: "xmark.circle")
                    MetricCard(title: "Pending replies",
                               value: "\(miner.snapshot.pendingShares)",
                               icon: "hourglass")
                    MetricCard(title: "Stale candidates", value: "\(miner.snapshot.stale)",
                               icon: "clock.arrow.circlepath")
                }
                Text("Hashrate measures attempted hashes per second only. It does not prove a valid share or successful mining. A share is counted as accepted only after the pool returns an explicit positive response.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))

                VStack(alignment: .leading, spacing: 10) {
                    Label("On-chain wallet balance", systemImage: "wallet.pass")
                        .font(.headline)
                    LabeledContent(
                        "Confirmed balance",
                        value: miner.walletBalance.map { "\($0.formattedConfirmedBalance) VRSC" }
                            ?? (miner.isWalletBalanceRefreshing ? "Checking…" : "Unavailable")
                    )
                    LabeledContent(
                        "Total received",
                        value: miner.walletBalance.map { "\($0.formattedTotalReceived) VRSC" } ?? "—"
                    )
                    Text(miner.walletBalanceStatus)
                        .font(.footnote).foregroundStyle(.secondary)
                    Text("This is the public address's confirmed blockchain balance, not unpaid pool rewards. The address is queried over HTTPS; no private keys are sent.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .padding(16).background(Color(uiColor: .secondarySystemBackground),
                                        in: RoundedRectangle(cornerRadius: 18))

                VStack(alignment: .leading, spacing: 10) {
                    Label("Device", systemImage: "iphone").font(.headline)
                    LabeledContent("CPU workers", value: "\(cpuWorkers)")
                    LabeledContent("Logical processors",
                                   value: "\(ProcessInfo.processInfo.processorCount)")
                    LabeledContent("Thermal state", value: thermalText)
                    LabeledContent("Current job", value: miner.snapshot.jobID ?? "Waiting")
                    LabeledContent("Job generation", value: miner.snapshot.jobGeneration.map { String($0) } ?? "—")
                    LabeledContent("Submitted shares", value: "\(miner.snapshot.submitted)")
                    if let error = miner.snapshot.lastError {
                        LabeledContent("Last pool error", value: error)
                    }
                }
                .padding(16).background(Color(uiColor: .secondarySystemBackground),
                                        in: RoundedRectangle(cornerRadius: 18))
                Button(action: onSelfTest) {
                    Label(miner.isTesting ? "Testing…" : "Run device self-test",
                          systemImage: "checkmark.seal")
                        .frame(maxWidth: .infinity, minHeight: 50)
                }
                .accessibilityIdentifier("deviceSelfTestButton")
                .buttonStyle(.bordered)
                .disabled(miner.isRunning || miner.isStopping || miner.isTesting)
            }
            .padding()
        }
        .scrollIndicators(.hidden)
        .navigationTitle("Overview")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct MetricCard: View {
    let title: String
    let value: String
    let icon: String

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(title, systemImage: icon).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.monospacedDigit().weight(.semibold))
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, minHeight: 78, alignment: .leading)
        .padding(14)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct MiningScreen: View {
    @ObservedObject var miner: IOSMinerController
    let cpuWorkers: Int
    let gpuBatchSize: Int
    let onStart: (String, String, String) -> Void
    let onStop: () -> Void
    @State private var pool = ""
    @State private var wallet = ""
    @State private var password = "x"
    @FocusState private var focusedField: Field?

    private enum Field { case pool, wallet, password }

    var body: some View {
        Form {
            Section("Pool connection") {
                TextField("stratum+tls://host:port", text: $pool)
                    .accessibilityIdentifier("poolAddressField")
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .keyboardType(.URL).textContentType(.URL)
                    .submitLabel(.next).focused($focusedField, equals: .pool)
                    .onSubmit { focusedField = .wallet }
                    .accessibilityLabel("Mining pool address")
                Text("Enter the exact protocol and port supplied by your pool. TLS is preferred; the app never silently falls back to unencrypted TCP.")
                    .font(.footnote).foregroundStyle(.secondary)
                TextField("Verus transparent wallet address", text: $wallet)
                    .accessibilityIdentifier("walletAddressField")
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .keyboardType(.asciiCapable).submitLabel(.next)
                    .focused($focusedField, equals: .wallet)
                    .onSubmit { focusedField = .password }
                    .accessibilityLabel("Verus wallet address")
                SecureField("Pool password", text: $password)
                    .textInputAutocapitalization(.never).submitLabel(.done)
                    .focused($focusedField, equals: .password)
                    .onSubmit { focusedField = nil }
            }
            Section("Mining profile") {
                LabeledContent("CPU workers", value: "\(cpuWorkers)")
                LabeledContent("GPU batch", value: "\(gpuBatchSize)")
                Text("Change worker count and GPU batch size in Settings before starting.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Session") {
                LabeledContent("Status", value: miner.status)
                LabeledContent("GPU", value: miner.snapshot.device.isEmpty ? "Not initialized" : miner.snapshot.device)
                LabeledContent("Pool accepted", value: "\(miner.snapshot.accepted)")
                LabeledContent("Pool rejected", value: "\(miner.snapshot.rejected)")
                LabeledContent("Awaiting pool reply",
                               value: "\(miner.snapshot.pendingShares)")
                LabeledContent("Abandoned shares", value: "\(miner.snapshot.abandonedShares)")
                LabeledContent("Stale candidates", value: "\(miner.snapshot.stale)")
                LabeledContent("Current job", value: miner.snapshot.jobID ?? "Waiting")
                if let error = miner.snapshot.lastError {
                    LabeledContent("Last pool error", value: error)
                }
                Text("Hashrate is a throughput metric, not proof of mining success. Only a positive pool response increments Pool accepted.")
                    .font(.footnote).foregroundStyle(.secondary)
                if miner.isRunning {
                    Button(role: .destructive, action: onStop) {
                        Label("Stop mining", systemImage: "stop.fill")
                            .frame(maxWidth: .infinity, minHeight: 46)
                    }
                    .accessibilityIdentifier("stopMiningButton")
                } else {
                    Button {
                        focusedField = nil
                        onStart(pool, wallet, password)
                    } label: {
                        Label(miner.isStopping ? "Stopping workers…" : "Start mining",
                              systemImage: miner.isStopping ? "hourglass" : "play.fill")
                            .frame(maxWidth: .infinity, minHeight: 46)
                    }
                    .accessibilityIdentifier("startMiningButton")
                    .disabled(miner.isTesting || miner.isStopping)
                }
            }
            Section {
                Text("Mining is foreground-only. Keep the app open. iOS will stop the session when it backgrounds or the device becomes too hot.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { focusedField = nil }
                    .accessibilityIdentifier("keyboardDoneButton")
            }
        }
        .navigationTitle("Mining")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct SettingsScreen: View {
    @Binding var cpuWorkers: Int
    @Binding var gpuBatchSize: Int
    @Binding var performanceProfileRaw: String
    @Binding var appearanceRaw: String
    let maximumWorkers: Int
    let hardware: DeviceHardwareProfile
    let isMining: Bool
    let batteryLevel: Float
    let batteryState: String

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Color theme", selection: $appearanceRaw) {
                    Text("System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("appearancePicker")
                Text("The app theme changes independently of mining. Cards, forms, status indicators and charts use adaptive system colors for readable contrast in both themes.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Performance profile") {
                Picker("Profile", selection: $performanceProfileRaw) {
                    ForEach(PerformanceProfile.allCases) { profile in
                        Text(profile.title).tag(profile.rawValue)
                    }
                }
                .disabled(isMining)
                Text("Eco minimizes load. Normal uses a small CPU/GPU workload. Balanced uses about half of the available CPU worker budget. Maximum Performance uses the full permitted worker budget and largest GPU batch; thermal safeguards can still reduce or stop mining.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("CPU performance") {
                Picker("CPU worker threads", selection: Binding(
                    get: { cpuWorkers },
                    set: { cpuWorkers = $0; performanceProfileRaw = PerformanceProfile.custom.rawValue }
                )) {
                    Text("GPU only").tag(0)
                    if maximumWorkers > 0 {
                        ForEach(1...maximumWorkers, id: \.self) { count in
                            Text("\(count) worker\(count == 1 ? "" : "s")").tag(count)
                        }
                    }
                }
                .disabled(isMining || maximumWorkers == 0)
                LabeledContent("Logical processors reported by iOS",
                               value: "\(hardware.logicalCPUCount)")
                LabeledContent("Currently active processors",
                               value: "\(hardware.activeCPUCount)")
                LabeledContent("Maximum CPU worker threads",
                               value: "\(hardware.maximumCPUWorkerThreads)")
                Text("Worker threads are not pinned to physical cores by iOS. The app caps worker threads one below the currently active processor count to leave scheduling headroom for iOS and the UI; the system still decides where threads run.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("GPU performance") {
                LabeledContent("Metal GPU", value: hardware.gpuName)
                LabeledContent("Metal search workers", value: "1")
                LabeledContent("Maximum 1D threadgroup width",
                               value: hardware.gpuMaximumThreadsPerThreadgroup > 0 ? "\(hardware.gpuMaximumThreadsPerThreadgroup)" : "Unavailable")
                LabeledContent("GPU scratch upper bound",
                               value: ByteCountFormatter.string(
                                fromByteCount: Int64(gpuBatchSize) * 8_896,
                                countStyle: .memory
                               ))
                LabeledContent("Recommended GPU working set",
                               value: hardware.recommendedGPUWorkingSetBytes > 0
                                ? ByteCountFormatter.string(fromByteCount: Int64(clamping: hardware.recommendedGPUWorkingSetBytes), countStyle: .memory)
                                : "Unavailable")
                Picker("GPU batch size", selection: Binding(
                    get: { gpuBatchSize },
                    set: { gpuBatchSize = $0; performanceProfileRaw = PerformanceProfile.custom.rawValue }
                )) {
                    Text("128 · Coolest").tag(128)
                    Text("256 · Balanced").tag(256)
                    Text("512 · Faster batches").tag(512)
                    Text("1024 · Highest memory use").tag(1024)
                }
                .disabled(isMining)
                Text("iOS does not expose a reliable public GPU-core count. Metal threadgroup limits are shown instead; batch size controls work per dispatch, not the number of physical GPU cores.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Device safety") {
                LabeledContent("Device model identifier", value: hardware.modelIdentifier)
                LabeledContent("Product family", value: UIDevice.current.model)
                LabeledContent("Thermal state", value: thermalDescription)
                LabeledContent("Battery level",
                               value: batteryLevel >= 0 ? "\(Int(batteryLevel * 100))%" : "Unavailable")
                LabeledContent("Battery state", value: batteryState)
                LabeledContent("Low Power Mode",
                               value: ProcessInfo.processInfo.isLowPowerModeEnabled ? "On" : "Off")
                Text("At fair thermal pressure or Low Power Mode, CPU workers and GPU batch size are reduced automatically. At serious or critical thermal pressure, the session stops. Mining also stops when iOS backgrounds the app.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if isMining {
                Section {
                    Label("Stop mining before changing performance settings.",
                          systemImage: "pause.circle")
                        .foregroundStyle(.orange)
                }
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var thermalDescription: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "Normal"
        case .fair: "Warm"
        case .serious: "Hot"
        case .critical: "Critical"
        @unknown default: "Unknown"
        }
    }
}
