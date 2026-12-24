import Foundation
import VerusMetalCore
import Darwin

private struct Configuration: Decodable {
    var pool: String
    var wallet: String
    var worker: String?
}

@main enum VerusMetalCLI {
    static func main() {
        do {
            let raw = Array(CommandLine.arguments.dropFirst())
            if raw.contains("--quiet") { try silenceOutput() }
            let args = try Arguments(raw)
            if args.has("help"), let help = commandUsage(args.command) {
                try args.validate(flagOptions: ["help"])
                print(help)
                return
            }
            switch args.command {
            case "help", "--help", "-h":
                try args.validate()
                print(usage)
            case "version", "--version":
                try args.validate()
                print("VerusMetal \(version)")
            case "devices": try devices(args)
            case "verify": try verify(args)
            case "benchmark": try benchmark(args)
            case "mine": try mine(args)
            default: throw CLIError.invalidArgument(args.command)
            }
        } catch {
            FileHandle.standardError.write(Data("error: \(error.localizedDescription)\nUse 'verusmetal --help' for usage.\n".utf8)); exit(2)
        }
    }

    /// Redirect before parsing so quiet mode also covers errors and library output.
    private static func silenceOutput() throws {
        let sink = open("/dev/null", O_WRONLY)
        guard sink >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(sink) }
        guard dup2(sink, STDOUT_FILENO) >= 0, dup2(sink, STDERR_FILENO) >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func printJSON<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(value))
        print()
    }

    private static func devices(_ args: Arguments) throws {
        try args.validate(flagOptions: ["json"])
        let devices = MetalVerusSolver.devices()
        if args.has("json") { try printJSON(devices) }
        else if devices.isEmpty { print("No Metal devices found") }
        else {
            for device in devices {
                print("\(device.name) unified=\(device.unifiedMemory) working-set=\(device.recommendedWorkingSetBytes) bytes")
            }
        }
    }

    private static func verify(_ args: Arguments) throws {
        try args.validate(valueOptions:["fixtures"])
        struct Fixture: Decodable { let input: String; let digest: String }
        struct File: Decodable { let algorithm: String; let vectors: [Fixture] }
        let file = try JSONDecoder().decode(File.self,from: Data(contentsOf: URL(fileURLWithPath:args.require("fixtures"))))
        let hashVersion: VerusHashVersion
        switch file.algorithm {
        case "VerusHash v2.2": hashVersion = .v22
        case "VerusHash v2.3": hashVersion = .v23
        default: throw CLIError.fixture("unsupported algorithm")
        }
        guard !file.vectors.isEmpty else { throw CLIError.fixture("empty vector list") }
        let solver = try MetalVerusSolver(batchSize: 1,validation: true)
        for (index, fixture) in file.vectors.enumerated() {
            guard let input = [UInt8](hex:fixture.input), let expected = [UInt8](hex:fixture.digest) else { throw CLIError.fixture("hex") }
            let result = try solver.search(input: input,nonceOffset:0,nonceBytes:0,target:.max,version:hashVersion)
            guard VerusHash.digest(input,version:hashVersion) == expected,
                  try PreparedVerusHash(input:input,nonceOffset:0,nonceBytes:0,version:hashVersion).digest() == expected,
                  result.candidates.first?.digest == expected else { throw CLIError.fixture("digest mismatch at vector \(index + 1)") }
        }
        print("Verified \(file.vectors.count) \(file.algorithm) CPU/GPU reference vectors with Metal validation.")
    }
    private static func benchmark(_ args: Arguments) throws {
        try args.validate(valueOptions:["duration","batch-nonces","hash-version"],flagOptions:["json"])
        guard let hashVersion = VerusHashVersion(rawValue: args.string("hash-version") ?? "2.3")
        else { throw CLIError.invalidArgument("--hash-version must be 2.2 or 2.3") }
        let duration = try args.int("duration",default:10,in:1...3600)
        let solver = try MetalVerusSolver(batchSize:args.int("batch-nonces",default:32768,in:1...32768))
        let stats = StatisticsStore(); var accumulator = SearchStatisticsAccumulator()
        let input = [UInt8](repeating:0,count:1487)
        let warmup = ProcessInfo.processInfo.systemUptime
        while ProcessInfo.processInfo.systemUptime-warmup < 0.75 {
            _ = try solver.search(input:input,nonceOffset:1479,nonceBytes:8,target:.zero,version:hashVersion)
        }
        let start = ProcessInfo.processInfo.systemUptime; var nonce: UInt64 = 0
        while ProcessInfo.processInfo.systemUptime-start < Double(duration) {
            let batch = try solver.search(input:input,nonceOffset:1479,nonceBytes:8,target:.zero,version:hashVersion,firstNonce:nonce)
            nonce += UInt64(batch.nonceCount)
            accumulator.append(batch)?.record(in:stats)
        }
        accumulator.flush()?.record(in:stats)
        let s = stats.snapshot()
        let elapsed = ProcessInfo.processInfo.systemUptime-start
        let gpuHashrate = s.gpuSeconds > 0 ? Double(s.nonces)/s.gpuSeconds : 0
        let effectiveHashrate = elapsed > 0 ? Double(s.nonces)/elapsed : 0
        if args.has("json") {
            struct Report: Encodable {
                let schemaVersion: Int
                let version: String
                let hashVersion: VerusHashVersion
                let device: String
                let batchNonces: Int
                let requestedDurationSeconds: Int
                let durationSeconds: Double
                let nonces: UInt64
                let dispatches: UInt64
                let gpuSeconds: Double
                let commandWallSeconds: Double
                let gpuHashrate: Double
                let averageHashrate: Double
                let effectiveHashrate: Double
            }
            try printJSON(Report(schemaVersion:1,version:version,hashVersion:hashVersion,device:solver.device.name,
                                 batchNonces:solver.batchSize,requestedDurationSeconds:duration,
                                 durationSeconds:elapsed,nonces:s.nonces,dispatches:s.dispatches,
                                 gpuSeconds:s.gpuSeconds,commandWallSeconds:s.activeSeconds,
                                 gpuHashrate:gpuHashrate,averageHashrate:s.averageHashrate,
                                 effectiveHashrate:effectiveHashrate))
        } else {
            print(String(format:"VerusHash v\(hashVersion.rawValue) | GPU %.3f MH/s | dispatch/wait %.3f MH/s | whole loop %.3f MH/s",
                         gpuHashrate/1e6,s.averageHashrate/1e6,effectiveHashrate/1e6))
        }
    }
    private static func mine(_ args: Arguments) throws {
        try args.validate(valueOptions:["config","pool","wallet","worker","password","batch-nonces","duration","stats-file","stats-interval","telemetry-interval","api-bind","stop-after-shares"])
        var config: Configuration?
        if let path = args.string("config") { config = try JSONDecoder().decode(Configuration.self,from:Data(contentsOf:URL(fileURLWithPath:path))) }
        guard let pool = args.string("pool",default:config?.pool) else { throw CLIError.missing("--pool or --config") }
        guard let wallet = args.string("wallet",default:config?.wallet) else { throw CLIError.missing("--wallet or --config") }
        guard VerusAddress.isValid(wallet) else { throw CLIError.invalidAddress }
        let worker = args.string("worker",default:config?.worker)
        if let worker {
            guard !worker.isEmpty, worker.utf8.count <= 64, worker.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }) else { throw CLIError.invalidArgument("worker must be ASCII alphanumeric") }
        }
        let user = wallet + (worker.map { "." + $0 } ?? "")
        let password = args.string("password",default:ProcessInfo.processInfo.environment["VERUSMETAL_POOL_PASSWORD"] ?? "x")!
        let duration = try args.optionalInt("duration",in:1...604800)
        let shareLimit = try args.optionalInt("stop-after-shares",in:1...1_000_000)
        let interval = try args.int("stats-interval",default:10,in:1...3600)
        let telemetryInterval = try args.int("telemetry-interval",default:30,in:1...3600)
        let console = MiningConsole(statsInterval: Double(interval))
        defer { console.finish() }
        console.startup("Preparing GPU...")
        let solver = try MetalVerusSolver(batchSize:args.int("batch-nonces",default:32768,in:1...32768))
        let stats = StatisticsStore(); stats.update { $0.device = solver.device.name }
        let writer = JSONLEventWriter(path:args.string("stats-file"))
        if let error = writer.failure { throw error }
        let coordinator = MiningCoordinator(stats:stats,writer:writer,batchSize:solver.batchSize,telemetryInterval:telemetryInterval,
            onMessage: { console.message($0) }, onStartupStatus: { console.startup($0) })
        let client = try VerusStratumClient(url:pool,user:user,
                                           password:password) { [weak coordinator] event in coordinator?.handle(event) }
        coordinator.configure(client:client)
        let server = StatisticsHTTPServer(store:stats)
        if let bind = args.string("api-bind") { try server.start(bind:bind) }
        defer { server.stop() }
        signal(SIGINT,SIG_IGN); signal(SIGTERM,SIG_IGN)
        let signals = [SIGINT,SIGTERM].map { number in
            let source = DispatchSource.makeSignalSource(signal:number,queue:.global())
            source.setEventHandler { coordinator.stop() }; source.resume(); return source
        }
        defer { signals.forEach { $0.cancel() } }
        let start = ProcessInfo.processInfo.systemUptime
        var lastTelemetry = start
        let deadline = duration.map { start + Double($0) }
        func limitReached() -> Bool {
            if let deadline, ProcessInfo.processInfo.systemUptime >= deadline { return true }
            if let shareLimit, stats.snapshot().accepted >= UInt64(shareLimit) { return true }
            return false
        }
        var nonceSequence: NonceSequence?
        var nonceJob: VerusStratumJob?
        var accumulator = SearchStatisticsAccumulator()
        let workerDescription = worker.map { ", worker \($0)" } ?? ""
        console.message("Mining on \(client.redactedHost)\(workerDescription), device \(solver.device.name)")
        coordinator.start()
        do {
            while !coordinator.isStopped && !limitReached() {
                let now = ProcessInfo.processInfo.systemUptime
                if now-lastTelemetry >= Double(telemetryInterval) {
                    accumulator.flush()?.record(in:stats)
                    coordinator.recordTelemetry(); lastTelemetry = now
                }
                if console.statusDue(at: now) {
                    accumulator.flush()?.record(in: stats)
                    console.status(stats.snapshot())
                }
                guard let job = coordinator.nextWork() else { continue }
                if nonceJob?.generation != job.generation {
                    // A new target or job ID alone must never restart the same range.
                    if nonceJob?.extraNoncePrefix != job.extraNoncePrefix || nonceJob?.hashInput != job.hashInput {
                        let first = job.nonceBytes <= 4 ? 0 : UInt64.random(in: 0...job.maximumNonce/2)
                        nonceSequence = NonceSequence(start: first, maximum: job.maximumNonce)
                    }
                    nonceJob = job
                }
                guard let range = nonceSequence?.take(upTo: solver.batchSize) else {
                    accumulator.flush()?.record(in:stats)
                    coordinator.exhausted(job)
                    continue
                }
                let batch = try solver.search(job:job,firstNonce:range.first,count:range.count)
                accumulator.append(batch)?.record(in:stats)
                for candidate in batch.candidates {
                    if coordinator.isStopped || limitReached() { break }
                    try coordinator.submit(candidate,for:job,limitReached:limitReached)
                }
            }
            accumulator.flush()?.record(in:stats)
            if duration != nil && stats.snapshot().nonces == 0 && !coordinator.isStopped {
                throw VerusError.invalid("No mining work completed: \(stats.snapshot().lastError ?? "no job received")")
            }
            coordinator.finish()
            console.status(stats.snapshot())
            console.finish()
            if let duration, stats.snapshot().accepted == 0 {
                print("Timed run (\(duration)s) ended without an accepted share.")
            }
        } catch {
            accumulator.flush()?.record(in:stats); stats.update { $0.lastError = error.localizedDescription }
            coordinator.finish(failed:true); console.status(stats.snapshot()); throw error
        }
    }
}
