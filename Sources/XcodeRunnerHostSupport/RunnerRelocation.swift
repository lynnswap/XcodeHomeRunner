import Darwin
import Foundation
import OSLog

extension HostInstallation {
    /// Folders that the host recreates from the installation when a job needs them.
    private static let regeneratedRunnerEntries: Set<String> = [".xcode-home-runner-job", ".xcode-home-runner-installing"]
    /// The official updater replaces these with absolute links to versioned folders beside them.
    private static let linkedRunnerComponents = ["bin", "externals"]
    /// Written into a copy once it is complete, before the copy is published in the destination.
    private static let completeCopyMarker = ".xcode-runner-copied"
    /// Written into a moved runner whose folder could not be removed. See `RunnerDirectory.isRelocated()`.
    private static let relocatedMarker = ".xcode-runner-relocated"
    /// Identifies the staging and removal folders that the host created, so that it removes no other folder.
    private static let ownedFolderMarker = ".xcode-runner-relocation-folder"
    private static let relocationLogger = Logger(subsystem: "lynnpd.xcodehomerunner", category: "Storage")

    /// The runners in `scan` that the host moves with its storage: those that opted in to the host and
    /// installations it started. A runner with its own launchd service stays, because that service names
    /// its folder, and so does any other folder.
    static func managedRunners(in scan: RunnerDirectoryScan) throws -> [RunnerDirectory] {
        try scan.directories.filter { runner in
            guard try !runner.hasIndividualService(), try !runner.isRelocated() else { return false }
            return try runner.isHosted() || runner.incompleteInstallationOwner() != nil
        }
    }

    /// Moves the runner installations that the host manages from `source` to `destination`, and returns
    /// how many moved runners are still in `source` because their folders could not be removed.
    ///
    /// Call while holding storage.lock, before runner services start. Each runner is copied to a staging
    /// folder on the destination volume, marked complete, renamed into place, and only then removed from
    /// `source`, so a later call resumes an interrupted move. A moved runner that could not be removed is
    /// marked, so a later call removes it instead of moving it again. Runners that could not be copied, or
    /// whose name another installation takes in `destination`, stay in `source`, and the call throws after
    /// trying the others. With `movingRunners` false, the call only removes runners that an earlier call
    /// moved, so a folder reused for other runners keeps them.
    @discardableResult
    package func relocateRunners(from source: URL, to destination: URL, movingRunners: Bool = true) throws -> Int {
        let source = source.resolvingSymlinksInPath().standardizedFileURL
        let destination = destination.resolvingSymlinksInPath().standardizedFileURL
        guard try !Self.isSameDirectory(source, destination) else { return 0 }
        // Removing a runner would also remove a destination inside it.
        if destination.path.hasPrefix(source.path + "/") {
            throw RunnerRelocationError("\(destination.path(percentEncoded: false)) is inside the runner installations it would receive.")
        }
        let scan = try RunnerDirectory.scan(source)
        // An unreadable entry may be a runner, and the host would lose track of it.
        if let unreadable = scan.unreadable.first { throw unreadable.error }
        // Host-reserved folders beside each runners root, on the same volumes, so that renames are atomic.
        let staging = destination.deletingLastPathComponent().appending(path: ".xcode-runner-relocation", directoryHint: .isDirectory)
        let removal = source.deletingLastPathComponent().appending(path: ".xcode-runner-relocated", directoryHint: .isDirectory)
        var leftovers = 0
        if try Self.isOwnedFolder(removal) {
            do { try removeTreeMakingDirectoriesWritable(at: removal) }
            catch {
                leftovers += 1
                logRemovalFailure(of: removal.lastPathComponent, movedTo: destination, error: error)
            }
        }
        for runner in scan.directories where try runner.isRelocated() {
            do {
                if try setAside(runner, in: removal) { try removeTreeMakingDirectoriesWritable(at: removal) }
                else { leftovers += 1 }
            } catch {
                leftovers += 1
                logRemovalFailure(of: runner.name, movedTo: destination, error: error)
            }
        }
        let managed = movingRunners ? try Self.managedRunners(in: scan) : []
        let manager = FileManager.default
        if !managed.isEmpty {
            try manager.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var failures: [String] = []
        for runner in managed.sorted(by: { $0.name < $1.name }) {
            try Task.checkCancellation()
            let target = destination.appending(path: runner.name)
            do {
                if try Self.itemExists(at: target) {
                    // An earlier call published this copy and stopped before removing the source.
                    guard try Self.isCompleteCopy(target, of: runner.url) else {
                        failures.append("\(runner.name): the destination already has a different installation with this name")
                        continue
                    }
                } else {
                    let staged = staging.appending(path: runner.name)
                    try Self.prepareOwnedFolder(staging)
                    if try Self.itemExists(at: staged) { try removeTreeMakingDirectoriesWritable(at: staged) }
                    try Self.copyRunnerInstallation(runner.url, to: staged)
                    try Data().write(to: staged.appending(path: Self.completeCopyMarker))
                    try manager.moveItem(at: staged, to: target)
                }
            } catch {
                failures.append("\(runner.name): \(error.localizedDescription)")
                continue
            }
            let isSetAside: Bool
            do { isSetAside = try setAside(runner, in: removal) }
            catch {
                failures.append("\(runner.name): \(error.localizedDescription)")
                continue
            }
            guard isSetAside else {
                // Without the mark, a later call would copy this folder again if the moved runner were removed.
                do { try Data().write(to: runner.url.appending(path: Self.relocatedMarker)) }
                catch {
                    failures.append("\(runner.name) was copied, but the previous folder could not be removed or marked: \(error.localizedDescription)")
                    continue
                }
                leftovers += 1
                logRemovalFailure(of: runner.name, movedTo: destination, error: nil)
                continue
            }
            // A folder set aside is removed by a later call if this fails.
            do { try removeTreeMakingDirectoriesWritable(at: removal) }
            catch {
                leftovers += 1
                logRemovalFailure(of: runner.name, movedTo: destination, error: error)
            }
        }
        do {
            if try Self.isOwnedFolder(staging) { try removeTreeMakingDirectoriesWritable(at: staging) }
        } catch {
            Self.relocationLogger.error("""
                Could not remove the runner staging folder \(staging.path(percentEncoded: false), privacy: .public) \
                (1 error, replaced at the next move): \(error.localizedDescription, privacy: .public)
                """)
        }
        guard failures.isEmpty else {
            throw RunnerRelocationError(
                "Could not move \(failures.count) runner installation(s) to \(destination.path(percentEncoded: false)). "
                    + "They stay in \(source.path(percentEncoded: false)): " + failures.joined(separator: "; ")
            )
        }
        if leftovers == 0 { removeEmptyRunnersRootLoggingFailure(source) }
        return leftovers
    }

    /// Renames a moved runner into the removal folder outside its runners root, so that a removal that
    /// stops partway leaves nothing that reads as a runner. Returns false if the runner could not be renamed.
    private func setAside(_ runner: RunnerDirectory, in removal: URL) throws -> Bool {
        let removed = removal.appending(path: runner.name)
        do {
            try Self.prepareOwnedFolder(removal)
            if try Self.itemExists(at: removed) { try removeTreeMakingDirectoriesWritable(at: removed) }
            try FileManager.default.moveItem(at: runner.url, to: removed)
        } catch {
            Self.relocationLogger.error("""
                Could not set aside \(runner.name, privacy: .public) for removal: \(error.localizedDescription, privacy: .public)
                """)
            return false
        }
        return true
    }

    /// Creates a staging or removal folder, or confirms that an existing one is the host's.
    private static func prepareOwnedFolder(_ folder: URL) throws {
        let manager = FileManager.default
        if try isOwnedFolder(folder) { return }
        // An empty folder is one that an interrupted call created before marking it.
        if try itemExists(at: folder), rmdir(folder.path(percentEncoded: false)) != 0 {
            throw RunnerRelocationError("\(folder.path(percentEncoded: false)) was not created by the runner host. Move it elsewhere to continue.")
        }
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data().write(to: folder.appending(path: ownedFolderMarker))
    }

    private static func isOwnedFolder(_ folder: URL) throws -> Bool {
        try itemExists(at: folder.appending(path: ownedFolderMarker))
    }

    /// Whether two folders are the same, even when their paths differ only in case on a case-insensitive volume.
    static func isSameDirectory(_ first: URL, _ second: URL) throws -> Bool {
        if first.standardizedFileURL.path == second.standardizedFileURL.path { return true }
        func identifier(_ location: URL) throws -> (any NSObjectProtocol)? {
            do { return try location.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        }
        guard let first = try identifier(first), let second = try identifier(second) else { return false }
        return first.isEqual(second)
    }

    private func logRemovalFailure(of name: String, movedTo destination: URL, error: (any Error)?) {
        Self.relocationLogger.error("""
            Moved \(name, privacy: .public) to \(destination.path(percentEncoded: false), privacy: .public), \
            but could not remove the previous folder (1 error, retried at the next launch)\
            \(error.map { ": \($0.localizedDescription)" } ?? "", privacy: .public)
            """)
    }

    /// Whether `copy` is a complete copy of `runner` with the same registration, credentials and
    /// installation owner.
    private static func isCompleteCopy(_ copy: URL, of runner: URL) throws -> Bool {
        func contents(_ location: URL) throws -> Data? {
            do { return try Data(contentsOf: location) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        }
        guard try itemExists(at: copy.appending(path: completeCopyMarker)) else { return false }
        for name in [".runner", ".credentials", ".xcode-runner-installation"] {
            guard try contents(copy.appending(path: name)) == contents(runner.appending(path: name)) else { return false }
        }
        return true
    }

    /// Copies a runner without the folders that the host or the official updater recreates.
    private static func copyRunnerInstallation(_ runner: URL, to staged: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: staged, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let entries = try manager.contentsOfDirectory(at: runner, includingPropertiesForKeys: nil)
        let names = Set(entries.map(\.lastPathComponent))
        for entry in entries {
            let name = entry.lastPathComponent
            if regeneratedRunnerEntries.contains(name) { continue }
            if isUpdaterVersion(name), let component = name.split(separator: ".").first, names.contains(String(component)) {
                continue
            }
            // Copy the current version itself. Its link names the previous folder.
            let item = linkedRunnerComponents.contains(name) ? entry.resolvingSymlinksInPath() : entry
            try manager.copyItem(at: item, to: staged.appending(path: name))
        }
    }

    /// Whether `name` is a versioned folder that the official updater creates, such as `bin.2.338.2`.
    private static func isUpdaterVersion(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count > 1, linkedRunnerComponents.contains(String(parts[0])) else { return false }
        return parts.dropFirst().allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }
    }

    /// The runners are all in place by now, so a folder that could not be removed only stays behind.
    private func removeEmptyRunnersRootLoggingFailure(_ root: URL) {
        do { try removeEmptyRunnersRoot(root, scan: RunnerDirectory.scan(root)) }
        catch {
            Self.relocationLogger.error("""
                Could not remove the empty runner folder \(root.path(percentEncoded: false), privacy: .public) \
                (1 error, retried at the next launch): \(error.localizedDescription, privacy: .public)
                """)
        }
    }

    /// Removes a runners root that no longer holds runners, with the lock that earlier hosts kept there.
    private func removeEmptyRunnersRoot(_ root: URL, scan: RunnerDirectoryScan) throws {
        guard scan.directories.isEmpty, scan.unreadable.isEmpty else { return }
        let leftovers: Set<String> = [".xcode-runner-host.lock", ".DS_Store"]
        guard scan.otherEntries.allSatisfy({ leftovers.contains($0.lastPathComponent) }) else { return }
        for entry in scan.otherEntries { try FileManager.default.removeItem(at: entry) }
        if rmdir(root.path(percentEncoded: false)) != 0, errno != ENOENT {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSURLErrorKey: root])
        }
    }

    private static func itemExists(at location: URL) throws -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: location.path(percentEncoded: false))
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return false }
    }
}

private struct RunnerRelocationError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
