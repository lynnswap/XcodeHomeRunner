#if arch(arm64)
import Darwin
import Foundation
import XcodeRunnerHostSupport
import XcodeRunnerKit

@available(macOS 27, *)
extension VMImage {
    func serve(repositoryID: Int) async throws {
        let installation = HostInstallation()
        guard !installation.isPaused() else { throw HostSettingsError("This Mac is paused.") }
        let fd = open(installation.ownershipLock.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw HostSettingsError("Stop the native host before serving public VMs on this Mac.")
        }
        let store = KeychainSecretStore.managingHost(hostRoot: installation.hostRoot)
        guard let data = try store.read(),
              let manager = try JSONDecoder().decode(HostManagement.Record.self, from: data).manager else {
            throw HostSettingsError("Pair this Mac with a managing host first.")
        }
        let pool = HostExecutionPool(directory: root.appending(path: "Pool"))
        _ = try await pool.configure(maximumConcurrentJobs: PublicRunnerStatus.jobLimit)
        let timeline = GitHubJobTimeline(logsDirectory: installation.logsDirectory)
        let name = "xhr-public-\(manager.id.uuidString.lowercased())"
        let request: @MainActor @Sendable (GitHubRunnerAccess) async throws -> HostLinkReply = { access in
            try Task.checkCancellation()
            guard !installation.isPaused() else { throw HostSettingsError("This Mac is paused.") }
            return try await GitHubHostSettings.requestAdmission(from: manager, repositoryID: repositoryID, access: access)
        }
        let renew: @MainActor @Sendable () async throws -> GitHubRunnerScaleSet.Grant = {
            guard case .runnerGrant(let grant) = try await request(.connectPublicVM) else { throw HostLinkError.unexpectedReply }
            return grant
        }

        // Status is independent of admission. Losing a dashboard update must not abort a running job.
        var state: RunnerServiceState = .preparingVM
        weak var worker: VMListener?
        var sampler = RunnerMetricSampler()
        var history = RunnerMetricHistory()
        history.append(sampler.sample())
        let sampling = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: RunnerMetricSampler.interval) } catch { return }
                history.append(sampler.sample())
            }
        }
        let updates = Task {
            var delivered: RunnerMetricSample.SampleClock?
            while !Task.isCancelled, let sample = history.samples.last {
                let current = state == .startingJob && worker?.workerStarted == true ? .running : state
                let free = try? root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
                let details = PublicRunnerStatus.Details(
                    cpuCount: cpuCount, memoryBytes: memoryBytes, volumeFreeBytes: free.map(Int64.init),
                    guest: state == .preparingVM ? nil : worker?.guest, hostSample: sample
                )
                do {
                    let reply = try await manager.sendToManager(.publicRunnerReport(
                        repositoryID: repositoryID, state: current, details: details, activity: history.samples(after: delivered)
                    ))
                    if case .completed = reply { delivered = sample.clock }
                } catch HostLinkError.incompatible(.older) {
                    _ = try? await manager.sendToManager(.publicRunner(repositoryID: repositoryID, state: current))
                } catch {
                    // The next heartbeat includes undelivered samples still in the two-minute history.
                }
                do { try await Task.sleep(for: PairedMacs.settingsInterval) } catch { return }
            }
        }
        defer {
            updates.cancel()
            sampling.cancel()
        }

        var activeSet: GitHubRunnerScaleSet?
        try await Self.withCleanup {
            while !Task.isCancelled && !installation.isPaused() {
                try await withGuest { wire, listener in
                    worker = listener
                    defer { state = .preparingVM }
                    var dispatched = false
                    // GitHub may withdraw an offer before acquisition. Nothing has entered the guest in that case.
                    while !dispatched && !Task.isCancelled && !installation.isPaused() && wire.isWaiting {
                        let grant = try await renew()
                        let set = try await GitHubRunnerScaleSet.connect(
                            grant: grant, name: name, labels: ["self-hosted", "macOS", "ARM64", PublicRunnerStatus.label],
                            owner: name, sessionFile: root.appending(path: "Session-\(repositoryID).json"), renewGrant: renew, serviceOwned: true
                        )
                        activeSet = set
                        let trace = GitHubJobTimeline.Context(timeline: timeline, repositoryID: repositoryID, workload: .macOS,
                                                              listener: .init(name: name))
                        try await Self.withCleanup {
                            print("Waiting for one public job in \(grant.repository).")
                            state = .waitingForJob
                            try await set.listen(
                                pool: pool, trace: trace, hasCapacity: { !installation.isPaused() && wire.isWaiting },
                                isolatedGuest: true, workerIsRunning: { listener.workerStarted },
                                whileAuthorized: { access in
                                    guard wire.isWaiting else { throw HostSettingsError("The idle VM disconnected.") }
                                    let check: GitHubRunnerAccess = access == .acceptJob ? .acceptPublicVMJob : .checkConnection
                                    guard case .completed = try await request(check) else { throw HostLinkError.unexpectedReply }
                                },
                                begin: { try Task.checkCancellation() }, finish: {},
                                run: { _, registered, launched in
                                    dispatched = true
                                    state = .startingJob
                                    defer { state = .preparingVM }
                                    try await Self.dispatchJob(on: wire, set: set, name: name, registered: registered, launched: launched,
                                                               retire: { try await listener.retire() }) {
                                        guard case .completed = try await request(.acceptPublicVMJob) else { throw HostLinkError.unexpectedReply }
                                    }
                                }
                            )
                        } cleanup: {
                            try await set.close()
                        }
                    }
                }
            }
        } cleanup: {
            try await activeSet?.removeScaleSet()
        }
    }

    static func dispatchJob(
        on wire: VMWire, set: GitHubRunnerScaleSet, name: String,
        registered: (Int) -> Void, launched: () -> Void,
        retire: @escaping @MainActor @Sendable () async throws -> Void, authorize: () async throws -> Void
    ) async throws {
        let configuration = try await set.configuration(name: name, workFolder: "_work")
        registered(configuration.runner.id)
        try await withCleanup {
            try await authorize()
            try await wire.send(VMTask.run(jit: configuration.encodedJITConfig))
            launched()
            // GitHub permits five days of execution in addition to listener startup and pickup.
            let outcome = try await wire.receive(VMReport.self, timeout: .seconds(6 * 24 * 3600))
            if let message = outcome.error {
                let description = String(message.unicodeScalars.prefix(512).filter { !CharacterSet.controlCharacters.contains($0) })
                throw HostSettingsError("The guest Actions listener could not start. \(description)")
            }
            guard outcome.exitStatus == 0 else {
                throw HostSettingsError("The guest Actions listener failed.")
            }
        } cleanup: {
            try await withCleanup {
                try await retire()
            } cleanup: {
                try await set.removeRunner(configuration.runner.id)
            }
        }
    }

    static func withCleanup(
        _ body: () async throws -> Void, cleanup: @escaping @MainActor () async throws -> Void
    ) async throws {
        let failure: (any Error)?
        do { try await body(); failure = nil }
        catch { failure = error }
        do { try await Task { try await cleanup() }.value }
        catch {
            guard let failure else { throw error }
            throw HostSettingsError("\(failure.localizedDescription) Cleanup failed: \(error.localizedDescription)")
        }
        if let failure { throw failure }
    }
}
#endif
