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

    private static func failedRepositories(in log: URL) async throws -> [(repository: String, authenticationFailed: Bool)] {
        let file = try FileHandle(forReadingFrom: log)
        defer { try? file.close() }
        var resolving = false
        var candidate: (repository: String, indentation: Int)?
        var repositories: [String] = []
        var authenticationFailures: [String: Bool] = [:]
        for try await line in file.bytes.lines {
            if line.hasPrefix(resolutionError) || line == "Command line invocation:" {
                resolving = line.hasPrefix("xcodebuild:")
                candidate = nil
                repositories.removeAll()
                authenticationFailures.removeAll()
                continue
            }
            // SwiftPM prints cache failures as warnings before the terminal resolution error.
            guard resolving else { continue }
            let indentation = line.prefix(while: \.isWhitespace).count
            let detail = line.dropFirst(indentation)
            guard !detail.isEmpty else { continue }
            if indentation == 0 {
                resolving = false
                continue
            }
            if let match = detail.wholeMatch(of: #/Failed to (?:clone|fetch) repository https:\/\/github\.com\/([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+?)(?:\.git)?\/?:/#),
               match.1 != ".", match.1 != "..", match.2 != ".", match.2 != ".." {
                candidate = ("\(match.1)/\(match.2)", indentation)
            } else if let current = candidate {
                if indentation <= current.indentation {
                    candidate = nil
                } else {
                    let authenticationFailed = isAuthenticationFailure(detail)
                    guard authenticationFailed || isRepositoryNotFound(detail) else { continue }
                    let key = current.repository.lowercased()
                    if authenticationFailures[key] == nil { repositories.append(current.repository) }
                    authenticationFailures[key] = authenticationFailed || authenticationFailures[key] == true
                }
            }
        }
        return repositories.map { ($0, authenticationFailures[$0.lowercased()] == true) }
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
