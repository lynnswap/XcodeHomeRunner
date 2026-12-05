import Darwin
import Foundation
import OSLog

/// The routing label is part of the registration: GitHub must select the queue before sending a job.
package enum RunnerWorkload: String, CaseIterable, Sendable {
    case simulator = "xcode-runnerkit-simulator"
    case macOS = "xcode-runnerkit-macos"
    case checks = "xcode-runnerkit-checks"

    package init(labels: [String]) {
        self = labels.compactMap { Self(rawValue: $0.lowercased()) }.first ?? .simulator
    }

    package init(destination: String, additionalArguments: [String]) {
        let forwarded = additionalArguments.indices.compactMap { index -> String? in
            let argument = additionalArguments[index]
            if argument.hasPrefix("-destination=") { return String(argument.dropFirst("-destination=".count)) }
            guard argument == "-destination", index + 1 < additionalArguments.count else { return nil }
            return additionalArguments[index + 1]
        }
        self = ([destination] + forwarded).allSatisfy(Self.isMacDestination) ? .macOS : .simulator
    }

    private static func isMacDestination(_ destination: String) -> Bool {
        let platform = destination.split(separator: ",").compactMap { part -> String? in
            let field = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard field.count == 2, field[0] == "platform" || field[0] == "generic/platform" else { return nil }
            return field[1]
        }.first
        return platform == "macOS"
    }

    package func pool(in base: HostExecutionPool) -> HostExecutionPool {
        self == .simulator ? base : HostExecutionPool(root: base.directory, workload: self)
    }

}

/// Shares an execution limit between cooperating processes on one Mac.
///
/// Repository runners share one local directory. Its saved maximum limits new
/// operations. Do not remove the directory or its lock files while jobs are running.
public struct HostExecutionPool: Sendable {
    /// The shared directory, with symlinks resolved when the pool is created.
    public let directory: URL
    private let root: URL
    private let workload: RunnerWorkload

    fileprivate init(root: URL, workload: RunnerWorkload) {
        self.root = root
        self.workload = workload
        directory = root.appending(path: workload.rawValue, directoryHint: .isDirectory)
    }

    /// Refers to a pool directory without reading or configuring it.
    public init(directory: URL) {
        root = directory.resolvingSymlinksInPath()
        self.directory = root
        workload = .simulator
    }

    /// How long a normally returned Simulator remains available for reuse.
    public enum SimulatorRetention: Sendable, Equatable, Codable {
        case forever
        case idleTimeout(minutes: Int)

        private enum CodingKeys: String, CodingKey { case mode, minutes }
        private enum Mode: String, Codable { case forever, idleTimeout }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            switch try values.decode(Mode.self, forKey: .mode) {
            case .forever: self = .forever
            case .idleTimeout: self = .idleTimeout(minutes: try values.decode(Int.self, forKey: .minutes))
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .forever: try values.encode(Mode.forever, forKey: .mode)
            case .idleTimeout(let minutes):
                try values.encode(Mode.idleTimeout, forKey: .mode)
                try values.encode(minutes, forKey: .minutes)
            }
        }
    }

    /// Settings shared by every client of this execution pool.
    public struct Configuration: Sendable, Equatable, Codable {
        public var maximumConcurrentJobs: Int
        public var simulatorRetention: SimulatorRetention
        // Absent in older pool files and in standalone execution pools.
        package var macOSJobs: Int?
        package var checkJobs: Int?

        package func limit(for workload: RunnerWorkload) -> Int {
            switch workload {
            case .simulator: maximumConcurrentJobs
            case .macOS: macOSJobs ?? 0
            case .checks: checkJobs ?? 0
            }
        }

        public init(maximumConcurrentJobs: Int, simulatorRetention: SimulatorRetention = .idleTimeout(minutes: 20)) {
            self.maximumConcurrentJobs = maximumConcurrentJobs
            self.simulatorRetention = simulatorRetention
        }

        fileprivate func validate() throws {
            if macOSJobs != nil || checkJobs != nil {
                let (builds, overflow) = maximumConcurrentJobs.addingReportingOverflow(macOSJobs ?? 0)
                guard maximumConcurrentJobs >= 0, (macOSJobs ?? 0) >= 0, (checkJobs ?? 0) >= 0,
                      !overflow, !builds.addingReportingOverflow(checkJobs ?? 0).overflow else {
                    throw ConfigurationError.invalidWorkloadLimits
                }
            } else if maximumConcurrentJobs <= 0 { throw ConfigurationError.invalidMaximumConcurrentJobs }
            if case .idleTimeout(let minutes) = simulatorRetention, minutes <= 0 {
                throw ConfigurationError.invalidSimulatorRetention
            }
        }
    }

    /// The configured limit, slots observed in use, and waiting operation count.
    public struct Status: Sendable, Equatable, Codable {
        public let configuration: Configuration
        public let activeJobCount: Int
        public let waitingJobCount: Int
    }

    /// Reads the pool without initializing an unconfigured directory.
    ///
    /// Running operations can finish while this snapshot is being read.
    public func status() async throws -> Status? {
        try await status(waitForLock: true)
    }

    /// An inventory sample can report contention immediately while other clients keep waiting for the coordinator.
    package func status(waitForLock: Bool) async throws -> Status? {
        let coordinator: FileHandle
        do {
            coordinator = try Self.open(root.appending(path: "pool.lock"), create: false)
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return nil
        }
        return try await Self.withHandle(coordinator) {
            if waitForLock { try await Self.lock(coordinator) }
            else if try !Self.tryLock(coordinator) { throw POSIXError(.EWOULDBLOCK) }
            guard let configuration = try configuration() else { return nil }
            if workload != .simulator && !FileManager.default.fileExists(atPath: directory.path) {
                return Status(configuration: configuration, activeJobCount: 0, waitingJobCount: 0)
            }
            let waiters = try inspectWaiters()
            return try Status(
                configuration: configuration, activeJobCount: inspectSlots().activeJobCount,
                waitingJobCount: waiters.count
            )
        }
    }

    /// Reads saved settings without creating the pool or migrating its files.
    public func configuration() throws -> Configuration? {
        if workload != .simulator {
            guard var shared = try HostExecutionPool(directory: root).configuration(),
                  shared.macOSJobs != nil || shared.checkJobs != nil else { return nil }
            shared.maximumConcurrentJobs = shared.limit(for: workload)
            return shared
        }
        let data: Data
        do {
            data = try Data(contentsOf: directory.appending(path: "configuration.json"))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            guard let capacity = try legacyCapacity() else { return nil }
            return Configuration(
                maximumConcurrentJobs: capacity,
                simulatorRetention: try legacySimulatorRetention() ?? .idleTimeout(minutes: 20)
            )
        }
        let configuration = try JSONDecoder().decode(Configuration.self, from: data)
        try configuration.validate()
        return configuration
    }

    /// Updates only the supplied settings and returns the saved configuration.
    ///
    /// A new pool requires an explicit maximum. Existing operations finish normally;
    /// subsequent admissions and Simulator maintenance read the new settings.
    /// Legacy settings are migrated on the first update. ConfigurationCleanupFailure
    /// preserves the saved settings if removing legacy files or Simulators fails.
    @discardableResult
    public func configure(
        maximumConcurrentJobs: Int? = nil, simulatorRetention: SimulatorRetention? = nil
    ) async throws -> Configuration {
        try await configure(
            maximumConcurrentJobs: maximumConcurrentJobs, simulatorRetention: simulatorRetention,
            executableURL: URL(filePath: "/usr/bin/xcrun")
        )
    }

    @discardableResult
    package func configureHosted(maximumConcurrentJobs: Int? = nil, macOSJobs: Int? = nil, checkJobs: Int? = nil,
                                 simulatorRetention: SimulatorRetention? = nil, defaultMaximum: Int? = nil) async throws -> Configuration {
        try await configure(maximumConcurrentJobs: maximumConcurrentJobs, simulatorRetention: simulatorRetention,
                            executableURL: URL(filePath: "/usr/bin/xcrun"), macOSJobs: macOSJobs, checkJobs: checkJobs, hosted: true, defaultMaximum: defaultMaximum)
    }

    @discardableResult
    func configure(
        maximumConcurrentJobs: Int? = nil, simulatorRetention: SimulatorRetention? = nil, executableURL: URL,
        macOSJobs: Int? = nil, checkJobs: Int? = nil, hosted: Bool = false, defaultMaximum: Int? = nil
    ) async throws -> Configuration {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let coordinator = try Self.open(root.appending(path: "pool.lock"))
        var saved: Configuration
        do {
            try await Self.lock(coordinator)
            let current = try configuration()
            guard let capacity = maximumConcurrentJobs ?? current?.maximumConcurrentJobs ?? defaultMaximum else {
                throw ConfigurationError.notConfigured(directory: directory)
            }
            saved = Configuration(
                maximumConcurrentJobs: capacity,
                simulatorRetention: try simulatorRetention ?? current?.simulatorRetention
                    ?? legacySimulatorRetention() ?? .idleTimeout(minutes: 20)
            )
            saved.macOSJobs = macOSJobs ?? current?.macOSJobs ?? (hosted ? 0 : nil)
            saved.checkJobs = checkJobs ?? current?.checkJobs ?? (hosted ? 0 : nil)
            try saved.validate()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(saved).write(to: directory.appending(path: "configuration.json"), options: .atomic)
        } catch {
            return try Self.withHandle(coordinator) { throw error }
        }
        var cleanupErrors: [any Error] = []
        for name in ["capacity", "simulator-idle-retention-minutes"] {
            do { try FileManager.default.removeItem(at: directory.appending(path: name)) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { }
            catch { cleanupErrors.append(error) }
        }
        do { try coordinator.close() } catch { cleanupErrors.append(error) }
        do { try await removeExcessSimulators(executableURL: executableURL) }
        catch { cleanupErrors.append(error) }
        guard cleanupErrors.isEmpty else {
            throw ConfigurationCleanupFailure(
                savedConfiguration: saved,
                underlyingError: HostExecutionCleanupFailure(operationError: nil, cleanupErrors: cleanupErrors)
            )
        }
        return saved
    }

    /// Removes abandoned Simulators, expired idle devices, and idle devices above
    /// the saved limit across the default and associated custom registries.
    /// Active devices finish normally. Indefinite retention applies only to clean idle devices.
    public func removeExcessSimulators() async throws {
        try await removeExcessSimulators(executableURL: URL(filePath: "/usr/bin/xcrun"))
    }

    func removeExcessSimulators(executableURL: URL, now: Date = Date()) async throws {
        var pool = simulatorPool
        pool.now = { now }
        try await pool.removeExcessSimulators(executableURL: executableURL)
    }

    /// The settings were saved, but subsequent cleanup failed.
    public struct ConfigurationCleanupFailure: Error, LocalizedError {
        public let savedConfiguration: Configuration
        public let underlyingError: any Error

        public var errorDescription: String? {
            "The pool configuration was saved, but cleanup failed: \(underlyingError.localizedDescription)"
        }
    }

    /// Holds a host slot until the operation, including its cleanup, finishes.
    ///
    /// Waiting is cancellable. Lock or configuration failures never bypass
    /// the limit. Processes use kernel locks, so no stale PID files are needed.
    /// Waiting operations share slots in request-time order, with registration order breaking ties.
    /// Failing to release the slot or its waiting record throws HostExecutionCleanupFailure.
    public func withSlot<Result: Sendable>(
        operation: @Sendable () async throws -> Result
    ) async throws -> Result {
        try await withSlotDescriptor { _ in try await operation() }
    }

    /// Gives a job supervisor the live descriptor so a surviving child keeps the job's slot.
    package func withSlotDescriptor<Result: Sendable>(
        requestedAt: Date = Date(), waiting job: WaitingJob? = nil,
        _ operation: @Sendable (Int32) async throws -> Result
    ) async throws -> Result {
        let outcome = await slotOutcomeWithDescriptor(requestedAt: requestedAt, waiting: job) { descriptor async -> Swift.Result<Result, any Error> in
            do { return .success(try await operation(descriptor)) }
            catch { return .failure(error) }
        }
        let operationResult = outcome.value.flatMap { $0 }
        guard outcome.cleanupErrors.isEmpty else {
            throw HostExecutionCleanupFailure(operationError: operationResult.failure, cleanupErrors: outcome.cleanupErrors)
        }
        return try operationResult.get()
    }

    /// Runs the operation in a slot and reports releasing failures without discarding its value.
    ///
    /// The value is a failure only when the operation did not start.
    func slotOutcome<Value: Sendable>(
        requestedAt: Date, operation: @Sendable () async -> Value
    ) async -> CleanupOutcome<Value> {
        await slotOutcomeWithDescriptor(requestedAt: requestedAt) { _ in await operation() }
    }

    private func slotOutcomeWithDescriptor<Value: Sendable>(
        requestedAt: Date = Date(), waiting job: WaitingJob? = nil,
        operation: @Sendable (Int32) async -> Value
    ) async -> CleanupOutcome<Value> {
        let waiter: Waiter
        let ownership: FileHandle
        do {
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let job {
                waiter = job.waiter
                ownership = job.ownership
            } else {
                (waiter, ownership) = try await registerWaiter(requestedAt: requestedAt)
            }
        } catch {
            return CleanupOutcome(value: .failure(error))
        }
        var outcome = await runWaiting(waiter, operation: operation)
        do { try Self.removeWaiter(waiter.url) } catch { outcome.cleanupErrors.append(error) }
        do { try ownership.close() } catch { outcome.cleanupErrors.append(error) }
        return outcome
    }

    private func runWaiting<Value: Sendable>(
        _ waiter: Waiter, operation: @Sendable (Int32) async -> Value
    ) async -> CleanupOutcome<Value> {
        while true {
            let slot: FileHandle?
            do {
                try Task.checkCancellation()
                slot = try await claimSlot(for: waiter)
                if slot == nil { try await Task.sleep(for: .milliseconds(100)) }
            } catch {
                return CleanupOutcome(value: .failure(error))
            }
            guard let slot else { continue }
            var outcome: CleanupOutcome<Value>
            if Task.isCancelled {
                outcome = CleanupOutcome(value: .failure(CancellationError()))
            } else {
                outcome = CleanupOutcome(value: .success(await operation(slot.fileDescriptor)))
            }
            do { try slot.close() } catch { outcome.cleanupErrors.append(error) }
            return outcome
        }
    }

    /// An execution slot held while a host receives a checkout and runs the CLI. The CLI inherits
    /// the lock so that it keeps its slot even if the host exits.
    package struct Reservation: Sendable {
        fileprivate let handle: FileHandle

        package func withDescriptor(_ operation: @Sendable (Int32) async throws -> Void) async throws {
            try await HostExecutionPool.withHandle(handle) { try await operation(handle.fileDescriptor) }
        }
    }

    /// Keeps a request visible between dashboard retries or while a listener waits for GitHub.
    /// Dropping the handle releases ownership. The next pool inspection removes abandoned records.
    package struct WaitingJob: Sendable {
        fileprivate let waiter: Waiter
        fileprivate let ownership: FileHandle
        package var identifier: String { waiter.url.lastPathComponent }
    }

    package func enqueue(requestedAt: Date) async throws -> WaitingJob {
        let (waiter, ownership) = try await registerWaiter(requestedAt: requestedAt)
        return WaitingJob(waiter: waiter, ownership: ownership)
    }

    package func eligibleWaitingJobs() async throws -> Set<String> {
        let coordinator = try Self.open(root.appending(path: "pool.lock"))
        return try await Self.withHandle(coordinator) {
            try await Self.lock(coordinator)
            guard let configuration = try configuration() else { return [] }
            let free = try configuration.maximumConcurrentJobs - inspectSlots().activeJobCount
            guard free > 0 else { return [] }
            return try Set(inspectWaiters().prefix(free).map { $0.url.lastPathComponent })
        }
    }

    package func reserve(_ job: WaitingJob) async throws -> Reservation? {
        try await claimSlot(for: job.waiter).map(Reservation.init)
    }

    /// Returns immediately when the pool is full or an earlier job is waiting.
    package func reserveAvailableSlot() async throws -> Reservation? {
        try await claimSlot(for: nil).map(Reservation.init)
    }

    /// The official runner closes unrelated descriptors before starting workflow steps. Its supervisor
    /// holds a separate lock so a nested CLI can verify that this particular job is still running.
    package static func withGitHubJob<Result: Sendable>(
        slot: Int32, operation: @Sendable (String) async throws -> Result
    ) async throws -> Result {
        let file = try slotFile(slot)
        let name = file.deletingPathExtension().lastPathComponent
        let marker = try open(file.deletingLastPathComponent().appending(path: "github-" + name))
        let token = UUID().uuidString
        return try await withHandle(marker) {
            // The caller already holds the unique slot lock. Publish its new token before marking it active.
            try marker.truncate(atOffset: 0)
            try marker.write(contentsOf: Data(token.utf8))
            try await lock(marker)
            return try await operation(name + ":" + token)
        }
    }

    package func hasGitHubJob(_ value: String) throws -> Bool {
        let parts = value.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let index = Int(parts[0].dropFirst(5)), index >= 0,
              parts[0] == "slot-\(index)", UUID(uuidString: String(parts[1])) != nil else { return false }
        let marker: FileHandle
        do { marker = try Self.open(directory.appending(path: "github-" + parts[0]), create: false) }
        catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) { return false }
        return try Self.withHandle(marker) {
            if flock(marker.fileDescriptor, LOCK_SH | LOCK_NB) == 0 { return false }
            guard errno == EWOULDBLOCK else { throw Self.posixError() }
            return try marker.readToEnd() == Data(parts[1].utf8)
        }
    }

    private static func slotFile(_ descriptor: Int32) throws -> URL {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &path) == 0 else { throw posixError() }
        return URL(filePath: String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
    }

    /// A direct submission may reserve any of this host's queues. Validate the descriptor in the owning pool.
    package func useHostedSlot(_ descriptor: Int32) throws {
        let directory = try Self.slotFile(descriptor).deletingLastPathComponent().standardizedFileURL.path
        guard let owner = RunnerWorkload.allCases.map({ $0.pool(in: self) }).first(where: { $0.directory.standardizedFileURL.path == directory }) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        try owner.useInheritedSlot(descriptor)
    }

    package func workloadForGitHubJob(_ job: String) throws -> RunnerWorkload? {
        try RunnerWorkload.allCases.first { try $0.pool(in: self).hasGitHubJob(job) }
    }

    /// Confirms that the inherited descriptor holds a slot of this pool before using it for the build.
    package func useInheritedSlot(_ descriptor: Int32) throws {
        let file = try Self.slotFile(descriptor)
        let name = file.lastPathComponent
        guard file.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path,
              let index = Int(name.dropFirst(5).dropLast(5)), index >= 0, name == "slot-\(index).lock" else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0, fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            throw Self.posixError()
        }
    }

    private func claimSlot(for waiter: Waiter?) async throws -> FileHandle? {
        let coordinator = try Self.open(root.appending(path: "pool.lock"))
        return try await Self.withHandle(coordinator) {
            try await Self.lock(coordinator)
            guard let configuration = try configuration() else {
                throw ConfigurationError.notConfigured(directory: directory)
            }
            if configuration.maximumConcurrentJobs == 0 {
                if waiter != nil { throw ConfigurationError.disabled(directory) }
                return nil
            }
            if workload != .simulator { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
            let slots = try inspectSlots()
            guard slots.activeJobCount < configuration.maximumConcurrentJobs else { return nil }
            let waiters = try inspectWaiters()
            let free = configuration.maximumConcurrentJobs - slots.activeJobCount
            if let waiter {
                guard waiters.prefix(free).contains(where: { $0.url.lastPathComponent == waiter.url.lastPathComponent }) else { return nil }
            } else if waiters.count >= free { return nil }
            let handle = try Self.open(directory.appending(path: "slot-\(slots.availableIndex).lock"))
            do {
                if try Self.tryLock(handle) {
                    if let waiter {
                        try Self.removeWaiter(waiter.url)
                        recordSlot(for: waiter, index: slots.availableIndex)
                    }
                    return handle
                }
            } catch {
                return try Self.withHandle(handle) { throw error }
            }
            try handle.close()
            return nil
        }
    }

    /// The coordinator lock serializes appends and rotation across the host and standalone CLI processes.
    private func recordSlot(for waiter: Waiter, index: Int) {
        struct Admission: Encodable {
            let requestedAt: Date
            let slotAcquiredAt = Date()
            let waiter: String
            let slot: Int
            let reason = "oldestEligible"
        }
        let url = directory.appending(path: "slot-admissions.jsonl")
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .custom { date, encoder in
                var value = encoder.singleValueContainer()
                try value.encode(date.ISO8601Format(.init(includingFractionalSeconds: true)))
            }
            var line = try encoder.encode(Admission(requestedAt: waiter.requestedAt, waiter: waiter.url.lastPathComponent, slot: index))
            line.append(0x0a)
            let file = try Self.open(url)
            try Self.withHandle(file) {
                if try file.seekToEnd() > 1024 * 1024 {
                    let previous = directory.appending(path: "slot-admissions.previous.jsonl")
                    guard rename(url.path, previous.path) == 0 else { throw Self.posixError() }
                    let next = try Self.open(url)
                    try Self.withHandle(next) { try next.write(contentsOf: line) }
                } else {
                    try file.write(contentsOf: line)
                }
            }
        } catch {
            Logger(subsystem: "lynnpd.xcodehomerunner", category: "Admission").error("Could not record a pool admission: \(error.localizedDescription)")
        }
    }

    fileprivate struct Waiter: Sendable {
        let requestedAt: Date
        let sequence: Int
        let url: URL
    }

    private func registerWaiter(requestedAt: Date) async throws -> (waiter: Waiter, ownership: FileHandle) {
        let coordinator = try Self.open(root.appending(path: "pool.lock"))
        return try await Self.withHandle(coordinator) {
            try await Self.lock(coordinator)
            guard try configuration() != nil else { throw ConfigurationError.notConfigured(directory: directory) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let previousSequence = try inspectWaiters().map(\.sequence).max() ?? -1
            let (sequence, overflow) = previousSequence.addingReportingOverflow(1)
            guard !overflow else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EOVERFLOW)) }
            let url = directory.appending(path: "waiter-\(sequence)-\(UUID().uuidString).lock")
            let handle = try Self.open(url)
            do {
                guard try Self.tryLock(handle) else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EAGAIN))
                }
                try FileManager.default.setAttributes([.modificationDate: requestedAt], ofItemAtPath: url.path)
                return (Waiter(requestedAt: requestedAt, sequence: sequence, url: url), handle)
            } catch {
                return try Self.withHandle(handle) { throw error }
            }
        }
    }

    private func inspectWaiters() throws -> [Waiter] {
        let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var waiters: [Waiter] = []
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.hasPrefix("waiter-"), name.hasSuffix(".lock") else { continue }
            let handle: FileHandle
            do { handle = try Self.open(entry, create: false) }
            catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
                // Cancellation can remove a waiting record while its directory snapshot is being inspected.
                continue
            }
            try Self.withHandle(handle) {
                if try Self.tryLock(handle) {
                    try Self.removeWaiter(entry)
                } else {
                    let parts = name.dropFirst(7).dropLast(5).split(separator: "-", maxSplits: 1)
                    guard parts.count == 2, let sequence = Int(parts[0]), sequence >= 0,
                          UUID(uuidString: String(parts[1])) != nil else {
                        throw ConfigurationError.invalidStoredWaiter(entry)
                    }
                    var info = stat()
                    guard fstat(handle.fileDescriptor, &info) == 0 else { throw Self.posixError() }
                    let modified = info.st_mtimespec
                    let date = Date(timeIntervalSince1970: Double(modified.tv_sec) + Double(modified.tv_nsec) / 1e9)
                    waiters.append(Waiter(requestedAt: date, sequence: sequence, url: entry))
                }
            }
        }
        return waiters.sorted { ($0.requestedAt, $0.sequence) < ($1.requestedAt, $1.sequence) }
    }

    private static func removeWaiter(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
    }

    private func legacyCapacity() throws -> Int? {
        let stored: Data
        do {
            stored = try Data(contentsOf: directory.appending(path: "capacity"))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        guard let value = String(data: stored, encoding: .utf8),
              let capacity = Int(value), capacity > 0 else {
            throw ConfigurationError.invalidStoredConfiguration(directory: directory)
        }
        return capacity
    }

    private func legacySimulatorRetention() throws -> SimulatorRetention? {
        let stored: Data
        do {
            stored = try Data(contentsOf: directory.appending(path: "simulator-idle-retention-minutes"))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        guard let value = String(data: stored, encoding: .utf8), let minutes = Int(value), minutes > 0 else {
            throw ConfigurationError.invalidStoredConfiguration(directory: directory)
        }
        return .idleTimeout(minutes: minutes)
    }

    private func inspectSlots() throws -> (activeJobCount: Int, availableIndex: Int) {
        let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let indices = Set(entries.compactMap { entry -> Int? in
            let name = entry.lastPathComponent
            guard name.hasPrefix("slot-"), name.hasSuffix(".lock"),
                  let index = Int(name.dropFirst(5).dropLast(5)), index >= 0 else { return nil }
            return index
        })
        var activeJobCount = 0
        var availableIndex: Int?
        for index in indices.sorted() {
            let handle = try Self.open(directory.appending(path: "slot-\(index).lock"), create: false)
            let isAvailable = try Self.withHandle(handle) { try Self.tryLock(handle) }
            if isAvailable {
                if availableIndex == nil { availableIndex = index }
            } else {
                activeJobCount += 1
            }
        }
        if let availableIndex { return (activeJobCount, availableIndex) }
        var nextIndex = 0
        while indices.contains(nextIndex) { nextIndex += 1 }
        return (activeJobCount, nextIndex)
    }

    public enum ConfigurationError: Error, LocalizedError {
        case invalidMaximumConcurrentJobs
        case invalidWorkloadLimits
        case invalidSimulatorRetention
        case disabled(URL)
        case notConfigured(directory: URL)
        case invalidStoredConfiguration(directory: URL)
        case invalidStoredWaiter(URL)

        public var errorDescription: String? {
            switch self {
            case .disabled(let directory): return "Jobs are disabled in the pool at \(directory.path)."
            case .invalidWorkloadLimits: return "Job limits must be nonnegative and their total must fit in an integer."
            case .invalidMaximumConcurrentJobs:
                return "The maximum concurrent job count must be positive."
            case .invalidSimulatorRetention:
                return "The Simulator idle retention period must be a positive whole number of minutes."
            case .notConfigured(let directory):
                return "The pool at \(directory.path(percentEncoded: false)) has no maximum concurrent job count. Configure the pool before starting jobs."
            case .invalidStoredConfiguration(let directory):
                return "The pool at \(directory.path(percentEncoded: false)) has invalid saved settings."
            case .invalidStoredWaiter(let url):
                return "The waiting record at \(url.path(percentEncoded: false)) has an invalid sequence or identifier."
            }
        }
    }

    private static func open(_ url: URL, create: Bool = true) throws -> FileHandle {
        let descriptor = Darwin.open(url.path(percentEncoded: false), O_RDWR | O_CLOEXEC | (create ? O_CREAT : 0), S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw posixError() }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private static func tryLock(_ handle: FileHandle) throws -> Bool {
        if flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 { return true }
        if errno == EWOULDBLOCK { return false }
        throw posixError()
    }

    private static func lock(_ handle: FileHandle) async throws {
        while true {
            try Task.checkCancellation()
            if try tryLock(handle) { return }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private static func withHandle<Result: Sendable>(
        _ handle: FileHandle,
        operation: @Sendable () async throws -> Result
    ) async throws -> Result {
        let result: Swift.Result<Result, any Error>
        do { result = .success(try await operation()) }
        catch { result = .failure(error) }
        return try withHandle(handle) { try result.get() }
    }

    private static func withHandle<Result>(
        _ handle: FileHandle,
        operation: () throws -> Result
    ) throws -> Result {
        let result: Swift.Result<Result, any Error>
        do { result = .success(try operation()) }
        catch { result = .failure(error) }
        do { try handle.close() }
        catch {
            let operationError: (any Error)?
            switch result {
            case .success: operationError = nil
            case .failure(let error): operationError = error
            }
            throw HostExecutionCleanupFailure(operationError: operationError, cleanupError: error)
        }
        return try result.get()
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}

private extension Swift.Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

/// An operation's result and the failures from releasing what it held.
struct CleanupOutcome<Value: Sendable>: Sendable {
    var value: Result<Value, any Error>
    var cleanupErrors: [any Error] = []
}

/// Failures releasing a host slot, with any preceding operation failure preserved.
public struct HostExecutionCleanupFailure: Error, LocalizedError {
    public let operationError: (any Error)?
    public let cleanupErrors: [any Error]

    init(operationError: (any Error)?, cleanupErrors: [any Error]) {
        self.operationError = operationError
        self.cleanupErrors = cleanupErrors
    }

    init(operationError: (any Error)?, cleanupError: any Error) {
        self.init(operationError: operationError, cleanupErrors: [cleanupError])
    }

    public var errorDescription: String? {
        let original = operationError.map { "Operation failed: \($0.localizedDescription) " } ?? ""
        let cleanup = cleanupErrors.map(\.localizedDescription).joined(separator: " ")
        return original + "Releasing the host execution lock failed: \(cleanup)"
    }
}
