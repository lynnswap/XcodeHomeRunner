import Darwin
import Foundation
import Observation
import XcodeRunnerHostSupport

/// The service command identifies the installation. The selected disks can move independently of it.
@MainActor @Observable
final class VMStorage {
    private struct Location: Codable, Equatable, Sendable {
        let directory: URL
        let volume: String

        init(_ url: URL, new: Bool = false) throws {
            directory = url.standardizedFileURL
            let existing = new ? directory.deletingLastPathComponent() : directory
            var info = statfs()
            guard statfs(existing.path, &info) == 0 else {
                throw HostSettingsError("Mount the disk and make sure \(existing.path) exists.")
            }
            let type = withUnsafeBytes(of: info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard type == "apfs", info.f_flags & UInt32(MNT_LOCAL | MNT_IGNORE_OWNERSHIP) == UInt32(MNT_LOCAL),
                  let uuid = try existing.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString else {
                throw HostSettingsError("Choose a local APFS volume with ownership enabled.")
            }
            // A second local account must not be able to replace a template directory between jobs.
            var parent = existing.resolvingSymlinksInPath()
            while parent.path != "/" {
                var attributes = stat()
                guard lstat(parent.path, &attributes) == 0,
                      attributes.st_uid == geteuid() || attributes.st_uid == 0,
                      attributes.st_mode & 0o022 == 0 || attributes.st_mode & 0o1000 != 0 else {
                    throw HostSettingsError("Use a private folder. Other accounts can replace files in \(parent.path).")
                }
                parent.deleteLastPathComponent()
            }
            volume = uuid
        }

        func check(new: Bool = false) throws {
            guard try Self(directory, new: new).volume == volume else {
                throw HostSettingsError("The selected volume for \(directory.path) is no longer mounted.")
            }
        }
    }

    private struct Selection: Codable {
        var active: Location
        var pending: Location?
        var failure: String?
    }

    private let file: URL
    private var selection: Selection
    var directory: URL { selection.active.directory }
    var pending: URL? { selection.pending?.directory }
    private(set) var isCopying = false
    private(set) var saveFailure: String?

    init(initial: URL, record: URL) throws {
        file = record
        do {
            selection = try JSONDecoder().decode(Selection.self, from: Data(contentsOf: record))
        } catch CocoaError.fileReadNoSuchFile {
            selection = try Selection(active: Location(initial))
            try JSONEncoder().encode(selection).write(to: record, options: .atomic)
        }
    }

    func status(volumes: [RunnerVolume]?) -> PublicRunnerStatus.Storage {
        .init(directory: directory, pending: pending, volumes: volumes, copying: isCopying, error: saveFailure ?? selection.failure)
    }

    func checkActive() throws { try selection.active.check() }

    func request(_ path: String) throws {
        guard pending == nil else { throw HostSettingsError("A VM storage change is already in progress.") }
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw HostSettingsError("Enter an absolute folder path on the runner Mac.") }
        let url = URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL.resolvingSymlinksInPath()
        guard url.path != directory.path else { return }
        let current = directory.resolvingSymlinksInPath().pathComponents
        guard !url.pathComponents.starts(with: current) else {
            throw HostSettingsError("Choose a folder outside the active VM folder.")
        }
        let destination = try Location(url, new: true)
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw HostSettingsError("Choose a new folder. The runner keeps existing files intact.")
        }
        try save(Selection(active: selection.active, pending: destination))
    }

    private func save(_ next: Selection) throws {
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        selection = next
        saveFailure = nil
    }

    /// Called once every listener has closed its session and discarded its overlays.
    func moveIfNeeded(verify: (URL) async throws -> Void) async {
        guard let target = selection.pending, !isCopying else { return }
        isCopying = true
        defer { isCopying = false }
        do {
            try checkActive()
            try await Self.copyTemplate(from: directory, to: target)
            try target.check()
            try await verify(target.directory)
            try Task.checkCancellation()
            try target.check()
            try save(Selection(active: target))
        } catch {
            let message = "Could not move VM storage to \(target.directory.path). \(error.localizedDescription)"
            let previous = Selection(active: selection.active, failure: message)
            do { try save(previous) }
            catch {
                selection = previous
                saveFailure = "\(message) Could not clear the saved request: \(error.localizedDescription)"
            }
        }
    }

    @concurrent private static func copyTemplate(from source: URL, to target: Location) async throws {
        try target.check(new: true)
        let destination = target.directory
        guard mkdir(destination.path, 0o700) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        do {
            try target.check()
            // Do not copy session state, locks or disks written by a workflow. Stream ASIFs across volumes.
            for name in ["HardwareModel", "MachineID", "BootstrapMAC", "AuxiliaryStorage", "Cache.asif", "System.asif"] {
                let url = source.appending(path: name)
                let input: FileHandle
                do { input = try FileHandle(forReadingFrom: url) }
                catch CocoaError.fileNoSuchFile where name == "BootstrapMAC" { continue }
                defer { try? input.close() }
                let fd = open(destination.appending(path: name).path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o400)
                guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                while let chunk = try input.read(upToCount: 8 * 1024 * 1024) {
                    try Task.checkCancellation()
                    try output.write(contentsOf: chunk)
                }
                try output.synchronize()
                try output.close()
            }
        } catch {
            do {
                try target.check()
                try FileManager.default.removeItem(at: destination)
            } catch let cleanup {
                throw HostSettingsError("\(error.localizedDescription) Removing the partial copy failed: \(cleanup.localizedDescription)")
            }
            throw error
        }
    }
}
