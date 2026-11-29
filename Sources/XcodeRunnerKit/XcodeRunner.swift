import Darwin
import Foundation
import Subprocess

/// Runs native Xcode operations with per-operation logs and result bundles.
public struct XcodeRunner: Sendable {
    public var developerDirectory: URL?
    /// A custom build service executable, overriding inherited service selection.
    ///
    /// The path is passed directly to each xcodebuild child process. It does not
    /// require a launchd environment setting or restarting the calling process.
    public var buildServiceExecutableURL: URL?
    package var packageWorkspacesDirectory: URL?
    public var executionPool: HostExecutionPool?
    /// A shared Simulator pool. When nil, runs use executionPool.simulatorPool,
    /// or SimulatorPool.defaultDirectory when no execution pool is configured.
    public var simulatorPool: SimulatorPool?
    private let executableURL: URL
    private var simulatorExecutableURL = URL(filePath: "/usr/bin/xcrun")

    public init(developerDirectory: URL? = nil) {
        self.developerDirectory = developerDirectory
        self.executableURL = URL(filePath: "/usr/bin/xcodebuild")
    }

    init(executableURL: URL, developerDirectory: URL? = nil, simulatorExecutableURL: URL = URL(filePath: "/usr/bin/xcrun")) {
        self.executableURL = executableURL
        self.developerDirectory = developerDirectory
        self.simulatorExecutableURL = simulatorExecutableURL
    }

    /// Runs an operation and waits for execution and cleanup.
    ///
    /// Throws XcodeBuildFailure for every unsuccessful operation, including
    /// cancellation, failures before xcodebuild starts, and cleanup failures.
    /// Cancellation terminates the operation's process group. Failures retain
    /// the job's artifact locations once its directory exists, including
    /// incomplete output. Waiting operations start in arrival order when an
    /// executionPool is configured.
    /// Missing managed Simulator runtimes are downloaded before device creation.
    /// If compilation fails because the Metal Toolchain is missing, downloads
    /// it and retries once, preserving both attempts in the job directory.
    /// Download progress is delivered to onOutput using the selected Xcode.
    public func run(
        _ action: XcodeBuildAction,
        request: XcodeBuildRequest,
        onOutput: (@Sendable (Data) throws -> Void)? = nil
    ) async throws -> XcodeBuildResult {
        guard let executionPool else {
            return try await runManaged(action, request: request, onOutput: onOutput).get()
        }
        let slot = await executionPool.slotOutcome {
            await runManaged(action, request: request, onOutput: onOutput)
        }
        let outcome: XcodeBuildOutcome
        switch slot.value {
        case .success(let operation): outcome = operation
        case .failure(let error): outcome = .failure(wrapping: error)
        }
        return try outcome.addingCleanupErrors(slot.cleanupErrors).get()
    }

    private func runManaged(
        _ action: XcodeBuildAction,
        request: XcodeBuildRequest,
        onOutput: (@Sendable (Data) throws -> Void)?
    ) async -> XcodeBuildOutcome {
        let configuration: SimulatorConfiguration
        switch request.destination {
        case .specifier(let destination):
            return await runUnrestricted(action, request: request, destination: destination, onOutput: onOutput)
        case .managedSimulator(let managed):
            configuration = managed
        }
        let tool: SimulatorTool
        let selectedXcode: URL
        do {
            try Task.checkCancellation()
            selectedXcode = try await SimulatorTool.selectedDeveloperDirectory(
                developerDirectory ?? (request.environment["DEVELOPER_DIR"] ?? ProcessInfo.processInfo.environment["DEVELOPER_DIR"])
                    .map { URL(filePath: $0) }
            )
            var componentEnvironment = request.environment
            componentEnvironment["DEVELOPER_DIR"] = selectedXcode.path(percentEncoded: false)
            tool = SimulatorTool(
                executableURL: simulatorExecutableURL, developerDirectory: selectedXcode,
                componentTool: XcodeComponentTool(executableURL: executableURL, environment: componentEnvironment),
                componentOutput: onOutput
            )
            try await tool.prepareRuntime(configuration.runtimeIdentifier)
        } catch {
            return .failure(wrapping: error)
        }
        var selectedRequest = request
        selectedRequest.environment["DEVELOPER_DIR"] = selectedXcode.path(percentEncoded: false)
        let simulatorRequest = selectedRequest
        var pool = simulatorPool ?? executionPool?.simulatorPool ?? SimulatorPool()
        if let executionPool { pool.executionPool = executionPool }
        return await pool.withSimulator(action: action, configuration: configuration, developerDirectory: selectedXcode, tool: tool) { identifier, leaseDescriptor in
            await runOnSimulator(
                action, request: simulatorRequest, identifier: identifier,
                inheritedLeaseDescriptor: leaseDescriptor, onOutput: onOutput
            )
        }
    }

    private func runOnSimulator(
        _ action: XcodeBuildAction, request: XcodeBuildRequest, identifier: String,
        inheritedLeaseDescriptor: Int32? = nil,
        onOutput: (@Sendable (Data) throws -> Void)?
    ) async -> XcodeBuildOutcome {
        var simulatorRequest = request
        if !request.arguments.contains("-parallel-testing-enabled") {
            simulatorRequest.arguments = ["-parallel-testing-enabled", "NO"] + request.arguments
        }
        // The UDID alone selects the device, whatever platform its runtime belongs to.
        return await runUnrestricted(
            action, request: simulatorRequest, destination: "id=" + identifier, simulatorIdentifier: identifier,
            inheritedLeaseDescriptor: inheritedLeaseDescriptor, onOutput: onOutput
        )
    }

    private func runUnrestricted(
        _ action: XcodeBuildAction,
        request: XcodeBuildRequest,
        destination: String,
        simulatorIdentifier: String? = nil,
        inheritedLeaseDescriptor: Int32? = nil,
        onOutput: (@Sendable (Data) throws -> Void)?
    ) async -> XcodeBuildOutcome {
        let directory = request.outputDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let derived = request.derivedDataDirectory ?? directory.appending(path: "DerivedData", directoryHint: .isDirectory)
        let logURL = directory.appending(path: "xcodebuild.log")
        let bundleURL = directory.appending(path: "Results.xcresult")
        do {
            try Task.checkCancellation()
            try Self.createDirectory(request.outputDirectory, ifMissing: true)
            try Self.createDirectory(directory, ifMissing: false)
        } catch {
            return .failure(wrapping: error)
        }

        var status = XcodeBuildResult.Status.executionFailed
        var executionError: (any Error)?
        var cleanupErrors: [any Error] = []
        var log: FileHandle?
        var packageWorkspace: PackageWorkspace?
        do {
            try Data().write(to: logURL)
            let handle = try FileHandle(forWritingTo: logURL)
            log = handle

            var environment = request.environment
            if let developerDirectory {
                environment["DEVELOPER_DIR"] = developerDirectory.path(percentEncoded: false)
            }
            if let buildServiceExecutableURL {
                environment["SWBBUILDSERVICE_PATH"] = buildServiceExecutableURL.path(percentEncoded: false)
            }
            if let packageWorkspacesDirectory, request.source.hasResolvedPackageVersions, !request.arguments.contains(where: {
                $0 == "-clonedSourcePackagesDirPath" || $0.hasPrefix("-clonedSourcePackagesDirPath=")
            }) {
                packageWorkspace = try PackageWorkspace.acquire(in: packageWorkspacesDirectory)
            }
            let packageArguments = packageWorkspace.map { ["-clonedSourcePackagesDirPath", $0.directory.path(percentEncoded: false)] } ?? []
            var cacheSettings: [String: String] = [:]
            var commandSource = request.source
            var commandDerivedData = derived
            if var cache = request.compilationCache {
                if let packageWorkspace {
                    cache.prefixMappings.append(.init(source: packageWorkspace.directory, replacement: "/^xcodeRunnerDerivedData/SourcePackages"))
                }
                if let parent = cache.parentDirectory {
                    try Self.createDirectory(parent, ifMissing: true)
                }
                try Self.createDirectory(cache.directory, ifMissing: true)
                try FileManager.default.createDirectory(at: derived, withIntermediateDirectories: request.derivedDataDirectory != nil)
                commandSource = try request.source.canonicalized()
                commandDerivedData = try derived.compilerCanonicalURL()
                cacheSettings = cache.buildSettings(sourceDirectory: commandSource.workingDirectory, derivedDataDirectory: commandDerivedData)
            }
            // xcodebuild uses the last assignment: shared-cache defaults, host and job arguments, then --setting.
            func assignments(_ settings: [String: String]) -> [String] {
                settings.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            }
            let arguments = [action.rawValue] + commandSource.arguments + [
                "-scheme", request.scheme,
                "-destination", destination,
                "-derivedDataPath", commandDerivedData.path(percentEncoded: false),
                "-resultBundlePath", bundleURL.path(percentEncoded: false),
            ] + packageArguments + assignments(cacheSettings) + request.arguments + assignments(request.buildSettings)

            var options = PlatformOptions()
            options.createSession = true
            // SIGINT can stop the group leader while background children ignore it.
            options.teardownSequence = [
                .send(signal: .kill, toProcessGroup: true, allowedDurationToNextStep: .zero),
            ]
            let leases = [inheritedLeaseDescriptor, packageWorkspace?.lock.fileDescriptor].compactMap { $0 }
            if !leases.isEmpty {
                // An xcodebuild that outlives its parent still owns its Simulator and package working copies.
                options.preSpawnProcessConfigurator = { _, fileActions in
                    for descriptor in leases {
                        let error = posix_spawn_file_actions_addinherit_np(&fileActions, descriptor)
                        guard error == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(error)) }
                    }
                }
            }
            for attempt in 0..<2 {
                try Task.checkCancellation()
                let execution = try await Subprocess.run(
                    .path(.init(executableURL.path(percentEncoded: false))),
                    arguments: .init(arguments),
                    environment: .inherit.updating(Dictionary(uniqueKeysWithValues: environment.map { (Environment.Key(stringLiteral: $0.key), Optional($0.value)) })),
                    workingDirectory: .init(commandSource.workingDirectory.path(percentEncoded: false)),
                    platformOptions: options,
                    input: .none,
                    output: .sequence,
                    error: .combinedWithOutput
                ) { execution in
                    let diagnostic = Data("cannot execute tool 'metal' due to missing Metal Toolchain".utf8)
                    var tail = Data()
                    var needsMetalToolchain = false
                    for try await buffer in execution.standardOutput {
                        let data = buffer.withUnsafeBytes { Data($0) }
                        try handle.write(contentsOf: data)
                        try onOutput?(data)
                        tail.append(data)
                        if tail.range(of: diagnostic) != nil { needsMetalToolchain = true }
                        tail = Data(tail.suffix(diagnostic.count))
                    }
                    return needsMetalToolchain
                }
                switch execution.terminationStatus {
                case .exited(let code): status = .exited(code)
                case .signaled(let signal): status = .terminated(signal)
                }
                if Task.isCancelled { status = .cancelled }
                guard attempt == 0, case .exited(let code) = status, code != 0,
                      action != .testWithoutBuilding, execution.closureResult else { break }
                let components = XcodeComponentTool(executableURL: executableURL, environment: environment)
                try await components.download(arguments: ["-downloadComponent", "MetalToolchain"]) { data in
                    try handle.write(contentsOf: data)
                    try onOutput?(data)
                }
                if FileManager.default.fileExists(atPath: bundleURL.path(percentEncoded: false)) {
                    try FileManager.default.moveItem(
                        at: bundleURL, to: directory.appending(path: "Results-before-component-download.xcresult")
                    )
                }
            }
        } catch {
            status = Task.isCancelled ? .cancelled : .executionFailed
            executionError = error
        }

        if status == .exited(0) {
            do { try packageWorkspace?.complete() } catch { cleanupErrors.append(error) }
        }
        do { try packageWorkspace?.lock.close() } catch { cleanupErrors.append(error) }
        do { try log?.close() } catch { cleanupErrors.append(error) }
        let result = XcodeBuildResult(
            status: status,
            jobDirectory: directory,
            derivedDataDirectory: derived,
            logURL: logURL,
            resultBundleURL: bundleURL,
            simulatorIdentifier: simulatorIdentifier
        )
        guard result.succeeded else {
            return .failure(XcodeBuildFailure(result: result, underlyingError: executionError, cleanupErrors: cleanupErrors))
        }
        return XcodeBuildOutcome.success(result).addingCleanupErrors(cleanupErrors)
    }

    /// Creates a user-only directory without creating missing ancestors.
    ///
    /// Running at execution time, after any wait for a pool slot, this fails the
    /// operation when a removable volume holding the parent has gone, instead of
    /// recreating its folders on the startup volume.
    fileprivate static func createDirectory(_ url: URL, ifMissing: Bool) throws {
        guard mkdir(url.path(percentEncoded: false), 0o700) != 0 else { return }
        let code = errno
        if ifMissing && code == EEXIST { return }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSURLErrorKey: url])
    }
}

/// The first successful operation populates the seed in its final location. Its Git object
/// directories remain at those paths for as long as any cloned working copy can reference them.
private struct PackageWorkspace {
    let directory: URL
    let lock: FileHandle
    let seed: URL
    let dirty: URL

    func complete() throws {
        // Each successful job can publish its working copy. The first link wins, and that
        // directory stays read-only at the path recorded in Git alternates and origin URLs.
        if symlink(directory.lastPathComponent, seed.path) != 0, errno != EEXIST {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSURLErrorKey: seed])
        }
        try FileManager.default.removeItem(at: dirty)
    }

    static func acquire(in root: URL) throws -> Self {
        let manager = FileManager.default
        try XcodeRunner.createDirectory(root.deletingLastPathComponent(), ifMissing: true)
        try XcodeRunner.createDirectory(root, ifMissing: true)
        let seed = root.appending(path: "Seed")
        var index = 0
        while true {
            let name = String(index)
            index += 1
            guard let lock = try lock(in: root, name: name) else { continue }
            let frozen: String?
            do { frozen = try manager.destinationOfSymbolicLink(atPath: seed.path) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { frozen = nil }
            if frozen == name {
                try lock.close()
                continue
            }
            let destination = root.appending(path: name)
            let dirty = root.appending(path: name + ".in-use")
            // The kernel lock outlives a killed parent if xcodebuild is still running. When it
            // becomes available, an uncleared marker means even a half-written Git checkout is disposable.
            if manager.fileExists(atPath: dirty.path), manager.fileExists(atPath: destination.path) {
                try manager.removeItem(at: destination)
            }
            try Data().write(to: dirty)
            if !manager.fileExists(atPath: destination.path) {
                if let frozen {
                    try manager.copyItem(at: root.appending(path: frozen), to: destination)
                } else {
                    try XcodeRunner.createDirectory(destination, ifMissing: false)
                }
            }
            return Self(directory: destination, lock: lock, seed: seed, dirty: dirty)
        }
    }

    private static func lock(in root: URL, name: String) throws -> FileHandle? {
        let url = root.appending(path: name + ".lock")
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o600)
        if descriptor >= 0 { return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true) }
        if errno == EWOULDBLOCK { return nil }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSURLErrorKey: url])
    }
}
