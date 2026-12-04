import Darwin
import Foundation
import Synchronization
import XcodeRunnerHostSupport

final class PrivatePackageFailure: Sendable {
    private static let resolutionError = "xcodebuild: error: Could not resolve package dependencies:"
    private static let marker = Data(resolutionError.utf8)
    private struct Output {
        var tail = Data()
        var failedResolution = false
    }
    private let output = Mutex(Output())

    func observe(_ data: Data) {
        output.withLock { output in
            guard !output.failedResolution else { return }
            output.tail.append(data)
            output.failedResolution = output.tail.range(of: Self.marker) != nil
            output.tail = Data(output.tail.suffix(Self.marker.count - 1))
        }
    }

    func report(in log: URL, hostRoot: URL) async {
        guard !Task.isCancelled, output.withLock({ $0.failedResolution }),
              let failures = try? await Self.failedRepositories(in: log), !failures.isEmpty else { return }
        let response = try? await HostSettingsBridge.request(
            .packageGrants(hostRoot: hostRoot.path(percentEncoded: false), repositories: failures.map(\.repository)), timeout: 6
        )
        guard !Task.isCancelled else { return }
        let messages = failures.compactMap { failure -> String? in
            let granted = response?.packageGrants?[failure.repository]
            // GitHub also hides inaccessible repositories behind "not found". A saved grant makes its app access worth checking.
            guard failure.authenticationFailed || granted == true else { return nil }
            return Self.diagnostic(for: failure.repository, granted: granted)
        }
        guard !messages.isEmpty else { return }
        let data = Data(("\n" + messages.joined(separator: "\n") + "\n").utf8)
        // Diagnostics are best effort. A settings or file error must not replace the build failure.
        try? Self.append(data, to: log)
        // Xcode has exited. If a log consumer leaves during the lookup, still return Xcode's exit status.
        signal(SIGPIPE, SIG_IGN)
        try? FileHandle.standardOutput.write(contentsOf: data)
    }

    private static func diagnostic(for repository: String, granted: Bool?) -> String {
        switch granted {
        case false?:
            "XcodeRunner: The managing host has no private package grant for \(repository). If this is an intended private dependency, add it under Private Package Access in Settings on the host or its paired dashboard, then retry. Run `xcode-runner host settings package-access add \(repository) --local` on the managing host or `xcode-runner host settings package-access add \(repository)` on its paired dashboard."
        case true?:
            "XcodeRunner: The managing host grants private package access to \(repository). Check the GitHub App installation and its Contents: read permission, and verify the managing host is signed in to GitHub. If the dependency URL uses different capitalization, use the spelling from Private Package Access so Git can route it through the host."
        case nil:
            "XcodeRunner: Could not verify the private package grant for \(repository). Check Private Package Access in Settings on the managing host or its paired dashboard."
        }
    }

    private struct Failure {
        let repository: String
        let authenticationFailed: Bool
    }

    private static func failedRepositories(in log: URL) async throws -> [Failure] {
        let file = try FileHandle(forReadingFrom: log)
        defer { try? file.close() }
        var resolving = false
        var candidate: (repository: String, indentation: Int)?
        var failures: [String: Failure] = [:]
        var updating: Set<String> = []
        var readingUpdateErrors = false
        var updateFailures: [String: Failure] = [:]
        for try await line in file.bytes.lines {
            if line == "Command line invocation:" || line == "Resolve Package Graph" {
                resolving = false
                readingUpdateErrors = false
                candidate = nil
                failures.removeAll()
                updating.removeAll()
                updateFailures.removeAll()
                continue
            }
            if line.hasPrefix(resolutionError) {
                resolving = true
                readingUpdateErrors = false
                candidate = nil
                failures.removeAll()
                continue
            }
            if line.hasPrefix("Updating from ") {
                updating.insert(String(line.dropFirst("Updating from ".count)))
                continue
            }
            let indentation = line.prefix(while: \.isWhitespace).count
            let detail = line.dropFirst(indentation)
            guard !detail.isEmpty else { continue }
            // For cached dependencies, Xcode prints Git's error before repeating the update failure in the final block.
            if detail == "Couldn’t fetch updates from remote repositories:" || detail == "Couldn't fetch updates from remote repositories:" {
                if resolving {
                    for failure in updateFailures.values { record(failure, in: &failures) }
                } else {
                    readingUpdateErrors = true
                }
                candidate = nil
                continue
            }
            if indentation == 0 {
                resolving = false
                readingUpdateErrors = false
                candidate = nil
                continue
            }
            if resolving, let header = detail.wholeMatch(of: #/Failed to (?:clone|fetch) repository (\S+):/#) {
                candidate = repository(in: header.1).map { ($0, indentation) }
                continue
            }
            if let current = candidate, indentation <= current.indentation { candidate = nil }
            guard resolving || readingUpdateErrors else { continue }
            let authenticationFailed = isAuthenticationFailure(detail)
            guard authenticationFailed || isRepositoryNotFound(detail) else { continue }
            if resolving, let current = candidate {
                record(Failure(repository: current.repository, authenticationFailed: authenticationFailed), in: &failures)
            } else if readingUpdateErrors, let repository = updatedRepository(for: detail, updating: updating) {
                record(Failure(repository: repository, authenticationFailed: authenticationFailed), in: &updateFailures)
            }
        }
        return failures.values.sorted { $0.repository < $1.repository }
    }

    private static func record(_ failure: Failure, in failures: inout [String: Failure]) {
        let key = failure.repository.lowercased()
        if failures[key] == nil || failure.authenticationFailed { failures[key] = failure }
    }

    private static func updatedRepository(for detail: Substring, updating: Set<String>) -> String? {
        if let match = detail.firstMatch(of: #/'(https?:\/\/[^']+)'/#),
           let named = repository(in: match.1, includesRelay: true) {
            return updating.lazy.compactMap { repository(in: $0[...]) }.first { $0.lowercased() == named.lowercased() }
        }
        // Git may print only a host for credential errors. Associate it only when one remote was updating.
        guard updating.count == 1, let url = updating.first else { return nil }
        return repository(in: url[...])
    }

    private static func repository(in url: Substring, includesRelay: Bool = false) -> String? {
        guard let match = url.wholeMatch(of: #/(https:\/\/github\.com|http:\/\/127\.0\.0\.1:[0-9]+)\/([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+?)(?:\.git)?\/?/#),
              includesRelay || match.1 == "https://github.com",
              match.2 != ".", match.2 != "..", match.3 != ".", match.3 != ".." else { return nil }
        return "\(match.2)/\(match.3)"
    }

    private static func isAuthenticationFailure(_ line: Substring) -> Bool {
        line.hasPrefix("fatal: could not read Username for ")
            || line.hasPrefix("fatal: could not read Password for ")
            || line.hasPrefix("fatal: Authentication failed for ")
            || line.hasPrefix("remote: Invalid username or token.")
            || line.hasPrefix("remote: Write access to repository not granted.")
            || line.hasSuffix(": The host has not allowed this package repository.")
            || line.hasSuffix(": Sign in to GitHub on the managing host to fetch private packages.")
            || line.wholeMatch(of: #/fatal: unable to access .+: The requested URL returned error: 40[13]/#) != nil
    }

    private static func isRepositoryNotFound(_ line: Substring) -> Bool {
        line.hasPrefix("remote: Repository not found.")
            || (line.hasPrefix("fatal: repository '") && line.hasSuffix("' not found"))
    }

    private static func append(_ data: Data, to log: URL) throws {
        let file = try FileHandle(forWritingTo: log)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: data)
    }
}
