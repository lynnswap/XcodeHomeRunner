import Darwin
import Foundation
import OSLog

extension HostInstallation {
    private var requestedStorageRecord: URL { hostRoot.appending(path: "requested-storage-directory") }
    private var migrationRecord: URL { hostRoot.appending(path: "storage-migration.json") }
    /// Runner folders of earlier storage that still hold moved runners the host could not remove.
    private var runnerCleanupRecord: URL { hostRoot.appending(path: "runner-cleanup.json") }

    package func requestedStorageDirectory() throws -> URL? {
        let data: Data
        do { data = try Data(contentsOf: requestedStorageRecord) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        guard let path = String(data: data, encoding: .utf8), path.hasPrefix("/") else {
            throw StorageMigrationError("Could not read the saved storage folder. Choose and save a folder again.")
        }
        return URL(filePath: path)
    }

    @concurrent package func requestStorageDirectory(_ directory: URL) async throws -> URL {
        let resolved = directory.resolvingSymlinksInPath()
        guard try resolved.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw StorageMigrationError("Choose an existing folder for storage.")
        }
        let physical = try resolved.compilerCanonicalURL()
        try await withStorageLock {
            _ = try activeStorageForChange()
            try Data(physical.path(percentEncoded: false).utf8).write(to: requestedStorageRecord, options: .atomic)
        }
        return physical
    }

    // The host calls this only after obtaining ownership of its runners, before starting services.
    @concurrent package func prepareStorageForLaunch() async throws -> Storage {
        try await withStorageLock { try prepareStorageWhileLocked(requested: requestedStorageDirectory()) }
    }

    @concurrent package func waitForStorageForLaunch(
        onRetry: @Sendable () async -> Void = {},
        onUnavailable: @Sendable (any Error) async -> Void
    ) async throws -> Storage {
        let requested = try await withStorageLock { try requestedStorageDirectory() }
        while true {
            do { return try await withStorageLock { try prepareStorageWhileLocked(requested: requested) } }
            catch {
                switch error {
                case let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile:
                    break
                case let error as POSIXError where error.code == .ENOENT:
                    break
                default:
                    throw error
                }
                await onUnavailable(error)
                try await Task.sleep(for: .seconds(2))
                await onRetry()
            }
        }
    }

    private func activeStorageForChange() throws -> Storage? {
        do { return try storage() }
        catch {
            throw StorageMigrationError("Could not read the current storage configuration. Restore the original storage-directory record or its read access before changing folders: \(error.localizedDescription)")
        }
    }

    private func prepareStorageWhileLocked(requested: URL?) throws -> Storage {
        let active = try activeStorageForChange()
        if let journal = try readMigrationJournal() {
            if active?.directory == journal.target {
                try cleanCommittedMigration(journal)
            } else {
                do { try rollBack(journal) }
                catch {
                    throw StorageMigrationError("The previous storage change was interrupted and could not be restored: \(error.localizedDescription). Runner services remain stopped.")
                }
                throw StorageMigrationError("The previous storage change was interrupted. The original storage and runner settings have been restored. Save a storage folder and restart the host to try again.")
            }
        }
        try Task.checkCancellation()
        if let active, let requested, requested != active.directory {
            // A storage change rewrites the registrations where the active storage keeps them.
            try active.requireAvailableParent()
            try relocateRunners(from: legacyRunnersRoot, to: runnersRoot(for: active))
            let migrated = try migrateStorage(from: active, to: requested)
            removeLeftRunners(movedTo: runnersRoot(for: migrated))
            try validateHostedWorkDirectories(storage: migrated)
            return migrated
        }
        let prepared = try prepareStorageDirectory(at: active == nil ? requested : nil, creatingParent: requested == nil)
        // Earlier versions kept every runner in the legacy folder.
        try relocateRunners(from: legacyRunnersRoot, to: runnersRoot(for: prepared))
        removeLeftRunners(movedTo: runnersRoot(for: prepared))
        try validateHostedWorkDirectories(storage: prepared)
        return prepared
    }

    private struct RegistrationBackup: Codable {
        let file: URL
        let data: Data
    }

    private struct MigrationJournal: Codable {
        let source: URL
        let target: URL
        let staging: URL
        let token: String
        let registrations: [RegistrationBackup]
        var directoryNames: [String] { ["Work", "CompilationCache", "Build"] }
        var ownershipName: String { ".xcode-runner-migration-\(token)" }
    }

    private func readMigrationJournal() throws -> MigrationJournal? {
        let data: Data
        do { data = try Data(contentsOf: migrationRecord) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        return try JSONDecoder().decode(MigrationJournal.self, from: data)
    }

    private func migrateStorage(from source: Storage, to directory: URL) throws -> Storage {
        let manager = FileManager.default
        try source.requireAvailableParent()
        let target = Storage(directory: try directory.resolvingSymlinksInPath().compilerCanonicalURL())
        let sourceDirectories = [source.workDirectory, source.compilationCacheDirectory, source.buildDirectory]
        let names = ["Work", "CompilationCache", "Build"]
        for name in names {
            let destination = target.directory.appending(path: name)
            if try migrationItemExists(at: destination) {
                throw StorageMigrationError("The chosen folder already contains \(name). Choose a different folder so existing files are preserved.")
            }
        }
        // Runners move after the commit, so check now that they can.
        let sourceRunners = runnersRoot(for: source)
        let targetRunners = runnersRoot(for: target)
        if try !Self.isSameDirectory(targetRunners, sourceRunners) {
            // Moving a runner would take a storage folder inside it along.
            let installations = normalizedPathComponents(of: sourceRunners)
            if try [target.directory, targetRunners].contains(where: { normalizedPathComponents(of: $0).starts(with: installations) }) {
                throw StorageMigrationError("The chosen folder is inside the runner installations. Choose a different folder.")
            }
            // The host would start runners that it finds there, so it must accept them before the commit.
            let existing = try RunnerDirectory.scan(targetRunners)
            if let unreadable = existing.unreadable.first { throw unreadable.error }
            if try !Self.managedRunners(in: existing).isEmpty {
                throw StorageMigrationError("\(targetRunners.path(percentEncoded: false)) already contains runner installations. Choose a different folder so existing files are preserved.")
            }
            // Ask the destination volume, which may compare names without case.
            for runner in try Self.managedRunners(in: RunnerDirectory.scan(sourceRunners))
            where try migrationItemExists(at: targetRunners.appending(path: runner.name)) {
                throw StorageMigrationError("\(targetRunners.path(percentEncoded: false)) already contains \(runner.name). Choose a different folder so existing files are preserved.")
            }
        }
        let registrations = try hostedRegistrationBackups(storage: source, changingStorage: true)
        let physicalSources = try sourceDirectories.map { try copySource(at: $0)?.directory }
        let runnerWorkCopies = try registrations.compactMap { registration -> (name: String, source: URL)? in
            let name = registration.file.deletingLastPathComponent().lastPathComponent
            let work = source.workDirectory.appending(path: name)
            guard let source = try copySource(at: work), source.isSymbolicLink else { return nil }
            return (name, source.directory)
        }
        for copiedDirectory in physicalSources.compactMap({ $0 }) + runnerWorkCopies.map({ $0.source }) {
            var relationship = FileManager.URLRelationship.other
            try manager.getRelationship(
                &relationship, ofDirectoryAt: copiedDirectory, toItemAt: target.directory
            )
            guard relationship == .other else {
                throw StorageMigrationError("Choose a storage folder outside the work, cache, and build folders being copied.")
            }
        }
        let token = UUID().uuidString
        let journal = MigrationJournal(
            source: source.directory, target: target.directory,
            staging: target.directory.appending(path: ".xcode-runner-migration-\(token)"),
            token: token, registrations: registrations
        )
        try JSONEncoder().encode(journal).write(to: migrationRecord, options: .atomic)
        var didCommit = false
        do {
            try manager.createDirectory(at: journal.staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            for (name, physical) in zip(names, physicalSources) {
                try Task.checkCancellation()
                let staged = journal.staging.appending(path: name)
                if let physical {
                    if name == "CompilationCache" {
                        try CompilationCacheMaintenance.copyCache(from: physical, to: staged)
                    } else {
                        try manager.copyItem(at: physical, to: staged)
                    }
                    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: staged.path(percentEncoded: false))
                    if name == "Work" {
                        for work in runnerWorkCopies {
                            let copiedWork = staged.appending(path: work.name)
                            try manager.removeItem(at: copiedWork)
                            try manager.copyItem(at: work.source, to: copiedWork)
                        }
                    }
                } else {
                    try manager.createDirectory(at: staged, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                }
                try Data(token.utf8).write(to: staged.appending(path: journal.ownershipName), options: .withoutOverwriting)
                try manager.moveItem(at: staged, to: target.directory.appending(path: name))
            }
            let workDirectory = try target.workDirectory.compilerCanonicalURL()
            for registration in registrations {
                try Task.checkCancellation()
                var object = try registrationObject(registration.data)
                let name = registration.file.deletingLastPathComponent().lastPathComponent
                object["workFolder"] = workDirectory.appending(path: name).path(percentEncoded: false)
                var data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
                if registration.data.starts(with: [0xEF, 0xBB, 0xBF]) { data = Data([0xEF, 0xBB, 0xBF]) + data }
                try data.write(to: registration.file, options: .atomic)
            }
            try Task.checkCancellation()
            let committed: Storage
            do { committed = try commitStorageDirectory(target.directory, creatingParent: false) }
            catch {
                // An atomic write can report failure after replacement. Read back before restoring runners.
                let saved: Storage?
                do { saved = try storage() }
                catch {
                    throw StorageCommitStateError("Could not confirm whether the storage change was saved: \(error.localizedDescription). Runner services remain stopped.")
                }
                if saved?.directory == target.directory { committed = target }
                else if saved?.directory == source.directory { throw error }
                else {
                    throw StorageCommitStateError("The saved storage folder changed during migration. Runner services remain stopped.")
                }
            }
            didCommit = true
            // Commit is complete. Cleanup may be retried on the next launch without reverting active storage.
            try cleanCommittedMigration(journal)
            return committed
        } catch let error as StorageCommitStateError {
            throw error
        } catch {
            if didCommit {
                throw StorageMigrationError("The new storage folder was saved, but migration cleanup failed: \(error.localizedDescription). Restart the host to finish cleanup before runner services start.")
            }
            do { try rollBack(journal) }
            catch let rollbackError {
                throw StorageMigrationError("Could not change the storage folder: \(error.localizedDescription). Restoring the original settings also failed: \(rollbackError.localizedDescription). Runner services remain stopped.")
            }
            throw StorageMigrationError("Could not change the storage folder: \(error.localizedDescription). The original storage and runner settings have been preserved.")
        }
    }

    private func copySource(at location: URL) throws -> (directory: URL, isSymbolicLink: Bool)? {
        let values: URLResourceValues
        do { values = try location.resourceValues(forKeys: [.isSymbolicLinkKey]) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        let physical = location.resolvingSymlinksInPath()
        guard try physical.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw StorageMigrationError("A work, cache, or build folder could not be accessed. Restore access to the original folder before changing storage.")
        }
        return (try physical.compilerCanonicalURL(), values.isSymbolicLink == true)
    }

    private func registrationObject(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw StorageMigrationError("A runner registration could not be read.")
        }
        return object
    }

    private func hostedRegistrationBackups(storage: Storage, changingStorage: Bool = false) throws -> [RegistrationBackup] {
        let scan = try runnerDirectories(for: storage)
        // A runner whose folder cannot be read might use this storage, so it stops the change.
        if let unreadable = scan.unreadable.first { throw unreadable.error }
        var backups: [RegistrationBackup] = []
        for runner in scan.directories {
            let directory = runner.url
            let hosted = try runner.isHosted()
            let individual = try runner.hasIndividualService()
            guard hosted || individual else { continue }
            if individual && !changingStorage { continue }
            guard try runner.hasRegistration() else { continue }
            // Keep the original bytes: rewriting preserves unknown keys and a BOM, and rollback restores them.
            let file = runner.registrationFile
            let data = try Data(contentsOf: file)
            let object = try registrationObject(data)
            if individual {
                if hosted {
                    throw StorageMigrationError("\(directory.lastPathComponent) still has an individual runner service. Remove that service before changing host storage.")
                }
                if let path = object["workFolder"] as? String {
                    let managed = normalizedPathComponents(of: storage.workDirectory)
                    let work = path.hasPrefix("/") ? URL(filePath: path) : directory.appending(path: path)
                    let individual = normalizedPathComponents(of: work)
                    if individual.starts(with: managed) {
                        throw StorageMigrationError("An individual runner service uses the current storage folder. Stop and remove that service before changing host storage.")
                    }
                }
                continue
            }
            guard let path = object["workFolder"] as? String, path.hasPrefix("/") else {
                throw StorageMigrationError("\(directory.lastPathComponent) uses a different work folder from the host. Correct its registration before starting runner services.")
            }
            let expected = normalizedPathComponents(of: storage.workDirectory.appending(path: directory.lastPathComponent))
            let registered = normalizedPathComponents(of: URL(filePath: path))
            guard expected == registered else {
                throw StorageMigrationError("\(directory.lastPathComponent) uses a different work folder from the host. Correct its registration before starting runner services.")
            }
            backups.append(RegistrationBackup(file: file, data: data))
        }
        return backups
    }

    private func normalizedPathComponents(of url: URL) -> [String] {
        // Resolve existing prefixes before appending a missing work-folder suffix.
        url.standardizedFileURL.pathComponents.dropFirst().reduce(URL(filePath: "/")) {
            $0.appending(path: $1).resolvingSymlinksInPath()
        }.pathComponents
    }

    private func validateHostedWorkDirectories(storage: Storage) throws {
        _ = try hostedRegistrationBackups(storage: storage)
    }

    private func rollBack(_ journal: MigrationJournal) throws {
        var failures: [String] = []
        for registration in journal.registrations {
            do {
                if try Data(contentsOf: registration.file) != registration.data {
                    try registration.data.write(to: registration.file, options: .atomic)
                }
            }
            catch { failures.append(error.localizedDescription) }
        }
        for name in journal.directoryNames {
            let directory = journal.target.appending(path: name)
            do {
                guard try migrationItemExists(at: directory) else { continue }
                let token = try String(contentsOf: directory.appending(path: journal.ownershipName), encoding: .utf8)
                guard token == journal.token else {
                    throw StorageMigrationError("The destination \(name) folder could not be identified as this host's copy.")
                }
                // A restart can remove a parked copy even if its marker was deleted during interrupted cleanup.
                try parkRollbackCopy(directory, in: journal.staging)
            } catch { failures.append(error.localizedDescription) }
        }
        do {
            if try migrationItemExists(at: journal.staging) { try removeTreeMakingDirectoriesWritable(at: journal.staging) }
        } catch { failures.append(error.localizedDescription) }
        do { try Storage(directory: journal.target).requireAvailableParent() }
        catch { failures.append(error.localizedDescription) }
        guard failures.isEmpty else { throw StorageMigrationError(failures.joined(separator: " ")) }
        try FileManager.default.removeItem(at: migrationRecord)
    }

    private func parkRollbackCopy(_ directory: URL, in staging: URL) throws {
        let path = staging.path(percentEncoded: false)
        if mkdir(path, 0o700) != 0, errno != EEXIST {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSURLErrorKey: staging])
        }
        let stagingDescriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard stagingDescriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSURLErrorKey: staging])
        }
        defer { close(stagingDescriptor) }
        guard renameat(AT_FDCWD, directory.path(percentEncoded: false), stagingDescriptor,
                       "rollback-\(directory.lastPathComponent)") == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSURLErrorKey: directory])
        }
    }

    private func migrationItemExists(at location: URL) throws -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: location.path(percentEncoded: false))
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return false }
    }

    /// Removes a copied tree, including folders that the copy left without write permission.
    func removeTreeMakingDirectoriesWritable(at directory: URL) throws {
        let manager = FileManager.default
        func makeDirectoriesRemovable(at location: URL) throws {
            let values = try location.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard values.isSymbolicLink == false, values.isDirectory == true else { return }
            let path = location.path(percentEncoded: false)
            guard let permissions = try manager.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber else {
                throw StorageMigrationError("A copied folder's permissions could not be read for cleanup.")
            }
            try manager.setAttributes([.posixPermissions: permissions.intValue | 0o300], ofItemAtPath: path)
            for child in try manager.contentsOfDirectory(at: location, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey]) {
                try makeDirectoriesRemovable(at: child)
            }
        }
        try makeDirectoriesRemovable(at: directory)
        try manager.removeItem(at: directory)
    }

    private func cleanCommittedMigration(_ journal: MigrationJournal) throws {
        // Wait for the new storage rather than recreating its folder on the parent volume.
        let target = Storage(directory: journal.target)
        try target.requireAvailableParent()
        for name in journal.directoryNames {
            let token = journal.target.appending(path: name).appending(path: journal.ownershipName)
            do { try FileManager.default.removeItem(at: token) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
        }
        if try migrationItemExists(at: journal.staging) {
            try FileManager.default.removeItem(at: journal.staging)
        }
        // Runners keep the previous storage until the new one is committed, and move before runner
        // services start. A missing folder would look empty, so wait for the previous storage.
        let source = Storage(directory: journal.source)
        let sourceRunners = runnersRoot(for: source)
        if sourceRunners.path != legacyRunnersRoot.path { try source.requireAvailableParent() }
        if try relocateRunners(from: sourceRunners, to: runnersRoot(for: target)) > 0, sourceRunners.path != legacyRunnersRoot.path {
            // Every launch moves runners out of the legacy folder, so only other folders need a record.
            var pending = try leftRunnerFolders()
            if !pending.contains(sourceRunners) {
                pending.append(sourceRunners)
                try JSONEncoder().encode(pending).write(to: runnerCleanupRecord, options: .atomic)
            }
        }
        try FileManager.default.removeItem(at: migrationRecord)
    }

    private func leftRunnerFolders() throws -> [URL] {
        do { return try JSONDecoder().decode([URL].self, from: Data(contentsOf: runnerCleanupRecord)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }

    /// Removes moved runners left in earlier storage folders that are available. The runners themselves
    /// are already in `destination`, so a failure here does not hold up the launch.
    private func removeLeftRunners(movedTo destination: URL) {
        let logger = Logger(subsystem: "lynnpd.xcodehomerunner", category: "Storage")
        do {
            let pending = try leftRunnerFolders()
            guard !pending.isEmpty else { return }
            var remaining: [URL] = []
            for folder in pending {
                // A folder whose storage is disconnected is retried when the storage returns.
                guard (try? Storage(directory: folder.deletingLastPathComponent()).requireAvailableParent()) != nil else {
                    remaining.append(folder)
                    continue
                }
                do {
                    if try relocateRunners(from: folder, to: destination, movingRunners: false) > 0 { remaining.append(folder) }
                } catch {
                    remaining.append(folder)
                    logger.error("""
                        Could not remove moved runners from \(folder.path(percentEncoded: false), privacy: .public) \
                        (1 error, retried at the next launch): \(error.localizedDescription, privacy: .public)
                        """)
                }
            }
            if remaining.isEmpty { try FileManager.default.removeItem(at: runnerCleanupRecord) }
            else if remaining != pending { try JSONEncoder().encode(remaining).write(to: runnerCleanupRecord, options: .atomic) }
        } catch {
            logger.error("""
                Could not update the record of moved runners to remove (1 error, retried at the next launch): \
                \(error.localizedDescription, privacy: .public)
                """)
        }
    }
}

private struct StorageMigrationError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private struct StorageCommitStateError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
