import Darwin
import Foundation
import Observation
import XcodeRunnerHostSupport
import XcodeRunnerKit

@MainActor @Observable
final class PublicRunnerControls {
    struct Paused: Error {}
    let installation: HostInstallation
    private(set) var isPaused: Bool
    private(set) var receipt: PublicRunnerChange.Receipt?

    init(installation: HostInstallation) {
        self.installation = installation
        isPaused = installation.isPaused()
    }

    func apply(_ change: PublicRunnerChange) {
        guard receipt?.id != change.id else { return }
        do {
            switch change.operation {
            case .setPaused(let paused):
                try installation.savePaused(paused)
                isPaused = paused
            }
            receipt = .init(id: change.id, error: nil)
        } catch {
            receipt = .init(id: change.id, error: error.localizedDescription)
        }
    }

    func checkAdmission() throws {
        try Task.checkCancellation()
        if isPaused { throw Paused() }
    }

    func reportedState(_ state: RunnerServiceState) -> RunnerServiceState {
        guard isPaused else { return state }
        return state == .running || state == .startingJob ? .finishing : .paused
    }
}

#if arch(arm64)
@available(macOS 27, *)
extension VMImage {
    func serve(repositoryID: Int) async throws {
        let installation = HostInstallation()
        let controls = PublicRunnerControls(installation: installation)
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
            // Pause gates acquisition. An acquired job still needs authorization for dispatch and cleanup.
            try Task.checkCancellation()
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
                    guest: state == .preparingVM ? nil : worker?.guest, hostSample: sample,
                    isPaused: controls.isPaused, receipt: controls.receipt
                )
                let reported = controls.reportedState(current)
                do {
                    let reply = try await manager.sendToManager(.publicRunnerReport(
                        repositoryID: repositoryID, state: reported, details: details, activity: history.samples(after: delivered)
                    ))
                    if case .publicRunnerChange(let change) = reply {
                        controls.apply(change)
                        delivered = sample.clock
                        continue
                    }
                    if case .completed = reply { delivered = sample.clock }
                } catch HostLinkError.incompatible(.older) {
                    _ = try? await manager.sendToManager(.publicRunner(repositoryID: repositoryID, state: reported))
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

        let startedPaused = controls.isPaused
        var activeSet: GitHubRunnerScaleSet?
        try await Self.withCleanup {
            while !Task.isCancelled {
                if controls.isPaused {
                    try await Task.sleep(for: .seconds(1))
                    continue
                }
                do {
                    try await withGuest { wire, listener in
                        worker = listener
                        defer { state = .preparingVM }
                        var dispatched = false
                        // GitHub may withdraw an offer before acquisition. Nothing has entered the guest in that case.
                        while !dispatched && !Task.isCancelled && !controls.isPaused && wire.isWaiting {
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
                                    pool: pool, trace: trace, hasCapacity: { !controls.isPaused && wire.isWaiting },
                                    isolatedGuest: true, stopWhenIdle: { controls.isPaused }, workerIsRunning: { listener.workerStarted },
                                    whileAuthorized: { access in
                                        guard wire.isWaiting else { throw HostSettingsError("The idle VM disconnected.") }
                                        let check: GitHubRunnerAccess = access == .acceptJob ? .acceptPublicVMJob : .checkConnection
                                        guard case .completed = try await request(check) else { throw HostLinkError.unexpectedReply }
                                    },
                                    begin: {
                                        try controls.checkAdmission()
                                        state = .startingJob
                                    },
                                    finish: { state = dispatched ? .preparingVM : .waitingForJob },
                                    run: { _, registered, launched in
                                        dispatched = true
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
                } catch is PublicRunnerControls.Paused {
                    continue
                }
            }
        } cleanup: {
            if let activeSet {
                try await activeSet.removeScaleSet()
            } else if startedPaused {
                // A previous process may have exited before deleting the set. Never open a session to remove it.
                let grant = try await renew()
                try await GitHubRunnerScaleSet.remove(name: name, repository: grant.repository,
                    registrationToken: grant.registrationToken, transport: { try await URLSession.shared.data(for: $0) })
            }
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
