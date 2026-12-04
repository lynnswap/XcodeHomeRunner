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
    private let hostRoot: URL
    private let quiet: Bool
    private let startingRelay: Relay?

    init(hostRoot: URL, quiet: Bool) {
        self.hostRoot = hostRoot
        self.quiet = quiet
        startingRelay = Self.relay(at: hostRoot)
    }

    func observe(_ data: Data) {
        output.withLock { output in
            guard !output.failedResolution else { return }
            output.tail.append(data)
            output.failedResolution = output.tail.range(of: Self.marker) != nil
            output.tail = Data(output.tail.suffix(Self.marker.count - 1))
        }
    }

    func report(in log: URL) async {
        guard !Task.isCancelled, output.withLock({ $0.failedResolution }) else { return }
        // The relay can stop after a revocation, before the job can ask the host about its grant.
        let relays = [startingRelay, Self.relay(at: hostRoot)].compactMap { $0 }
        guard let failures = try? await Self.failedRepositories(in: log, relays: relays) else { return }
        let repositories = failures.repositories.values.sorted { $0.repository < $1.repository }
        let grants: [String: Bool]? = if repositories.isEmpty {
            nil
        } else {
            try? await HostSettingsBridge.request(
                .packageGrants(hostRoot: hostRoot.path(percentEncoded: false), repositories: repositories.map(\.repository)), timeout: 6
            ).packageGrants
        }
        guard !Task.isCancelled else { return }
        var messages = repositories.compactMap { failure -> String? in
            let granted = grants?[failure.repository]
            // GitHub also hides inaccessible repositories behind "not found". A saved grant makes its app access worth checking.
            guard failure.authenticationFailed || granted == true else { return nil }
            return Self.diagnostic(for: failure.repository, granted: granted)
        }
        if failures.unidentifiedAuthenticationFailure {
            messages.append("XcodeRunner: Git reported an authentication failure during package updates without identifying the repository. Could not verify its private package grant. Check the GitHub dependencies under Private Package Access on the managing host or its paired dashboard.")
        }
        if quiet, failures.omittedUpdateDetails, messages.isEmpty {
            messages.append("XcodeRunner: Xcode did not include enough detail to identify the package update error. Rerun without -quiet to see the Git error.")
        }
        if failures.xcodeAuthenticationFailure {
            messages.append("XcodeRunner: Xcode reported rejected GitHub credentials without identifying the repository. Could not verify its private package grant. To fetch a dependency through the managing host's package relay, retry with -scmProvider system.")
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

    private struct Failures {
        var repositories: [String: Failure] = [:]
        var unidentifiedAuthenticationFailure = false
        var omittedUpdateDetails = false
        var xcodeAuthenticationFailure = false

        mutating func record(_ failure: Failure) {
            let key = failure.repository.lowercased()
            if repositories[key] == nil || failure.authenticationFailed { repositories[key] = failure }
        }
    }

    private struct Relay: Decodable {
        let origin: String
        let repositories: [String]?
    }

    private static func relay(at hostRoot: URL) -> Relay? {
        // The relay publishes its loopback URL next to the Git configuration. Other local mirrors can also use loopback.
        guard let data = try? Data(contentsOf: hostRoot.appending(path: "github-packages.json")),
              let relay = try? JSONDecoder().decode(Relay.self, from: data),
              relay.origin.wholeMatch(of: #/http:\/\/127\.0\.0\.1:[0-9]+\//#) != nil else { return nil }
        return relay
    }

    private static func failedRepositories(in log: URL, relays: [Relay]) async throws -> Failures {
        let file = try FileHandle(forReadingFrom: log)
        defer { try? file.close() }
        let relayOrigins = relays.map(\.origin)
        let routedRepositories = Set(relays.flatMap { $0.repositories ?? [] }.map { $0.lowercased() })
        var resolving = false
        var candidate: (repository: String, indentation: Int)?
        var failures = Failures()
        var updating: Set<String> = []
        var readingUpdateErrors = false
        var remoteRejected = false
        var updateFailures = Failures()
        for try await line in file.bytes.lines {
            if line == "Command line invocation:" || line == "Resolve Package Graph" {
                resolving = false
                readingUpdateErrors = false
                remoteRejected = false
                candidate = nil
                failures = Failures()
                updating.removeAll()
                updateFailures = Failures()
                continue
            }
            if line.hasPrefix(resolutionError) {
                resolving = true
                readingUpdateErrors = false
                remoteRejected = false
                candidate = nil
                failures = Failures()
                continue
            }
            if line.hasPrefix("Updating from ") {
                updating.insert(String(line.dropFirst("Updating from ".count)))
                remoteRejected = false
                continue
            }
            let indentation = line.prefix(while: \.isWhitespace).count
            let detail = line.dropFirst(indentation)
            guard !detail.isEmpty else { continue }
            // For cached dependencies, Xcode prints Git's error before repeating the update failure in the final block.
            if detail == "Couldn’t fetch updates from remote repositories:" || detail == "Couldn't fetch updates from remote repositories:" {
                if resolving {
                    for failure in updateFailures.repositories.values { failures.record(failure) }
                    failures.unidentifiedAuthenticationFailure = updateFailures.unidentifiedAuthenticationFailure
                    failures.omittedUpdateDetails = updating.isEmpty
                } else {
                    readingUpdateErrors = true
                }
                candidate = nil
                remoteRejected = false
                continue
            }
            if indentation == 0 {
                resolving = false
                readingUpdateErrors = false
                candidate = nil
                remoteRejected = false
                continue
            }
            if resolving, let header = detail.wholeMatch(of: #/Failed to (?:clone|fetch) repository (\S+):/#) {
                candidate = repository(in: header.1).map { ($0, indentation) }
                remoteRejected = false
                continue
            }
            if resolving, detail.hasPrefix("github.com: Authentication failed because the credentials were rejected") {
                failures.xcodeAuthenticationFailure = true
                continue
            }
            if let current = candidate, indentation <= current.indentation { candidate = nil }
            guard resolving || readingUpdateErrors else { continue }
            let previousRejection = remoteRejected
            remoteRejected = detail.hasPrefix("remote: ") && isRelayRejection(detail)
            // Git prints the relay's rejection text before the HTTP error that names the repository.
            if remoteRejected { continue }
            let authenticationFailed = isAuthenticationFailure(detail)
                || (previousRejection && isRelay502(detail, relayOrigins: relayOrigins))
            guard authenticationFailed || isRepositoryNotFound(detail) else { continue }
            let remote = GitRemote(detail, relayOrigins: relayOrigins)
            if resolving, let current = candidate {
                guard remote.matches(current.repository, routedRepositories: routedRepositories) else { continue }
                failures.record(Failure(repository: current.repository, authenticationFailed: authenticationFailed))
            } else if readingUpdateErrors {
                let names = updating.compactMap { repository(in: $0[...]) }
                switch remote {
                case .named:
                    if let name = names.first(where: { remote.matches($0, routedRepositories: routedRepositories) }) {
                        updateFailures.record(Failure(repository: name, authenticationFailed: authenticationFailed))
                    }
                case .hostOnly, .relayOnly:
                    let possible = names.filter { remote.matches($0, routedRepositories: routedRepositories) }
                    if updating.count == 1, let name = possible.first {
                        updateFailures.record(Failure(repository: name, authenticationFailed: authenticationFailed))
                    } else if !possible.isEmpty, authenticationFailed {
                        updateFailures.unidentifiedAuthenticationFailure = true
                    }
                case .other:
                    break
                }
            }
        }
        return failures
    }

    private enum GitRemote {
        case named(String)
        case hostOnly
        case relayOnly
        case other

        init(_ detail: Substring, relayOrigins: [String]) {
            guard let match = detail.firstMatch(of: #/'(https?:\/\/[^']+)'/#) else {
                self = isRelayRejection(detail) || isRPCPermissionError(detail) ? .relayOnly : .other
                return
            }
            var url = match.1
            if let relayOrigin = relayOrigins.first(where: { url.hasPrefix($0) }) {
                url = Substring("https://github.com/" + url.dropFirst(relayOrigin.count))
            } else if relayOrigins.contains(String(url) + "/") {
                url = "https://github.com"
            }
            if let name = repository(in: url) {
                self = .named(name)
            } else if url == "https://github.com" || url == "https://github.com/" {
                self = .hostOnly
            } else {
                self = .other
            }
        }

        func matches(_ name: String, routedRepositories: Set<String>) -> Bool {
            switch self {
            case .named(let repository): repository.caseInsensitiveCompare(name) == .orderedSame
            case .hostOnly: true
            case .relayOnly: routedRepositories.contains(name.lowercased())
            case .other: false
            }
        }
    }

    private static func repository(in url: Substring) -> String? {
        guard let match = url.wholeMatch(of: #/https:\/\/github\.com\/([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+?)(?:\.git)?\/?/#),
              match.1 != ".", match.1 != "..", match.2 != ".", match.2 != ".." else { return nil }
        return "\(match.1)/\(match.2)"
    }

    private static func isAuthenticationFailure(_ line: Substring) -> Bool {
        line.hasPrefix("fatal: could not read Username for ")
            || line.hasPrefix("fatal: could not read Password for ")
            || line.hasPrefix("fatal: Authentication failed for ")
            || isRelayRejection(line)
            || isRPCPermissionError(line)
            || line.wholeMatch(of: #/fatal: unable to access .+: The requested URL returned error: 40[13]/#) != nil
    }

    private static func isRPCPermissionError(_ line: Substring) -> Bool {
        line == "error: RPC failed; HTTP 403" || line.hasPrefix("error: RPC failed; HTTP 403 ")
    }

    private static func isRelayRejection(_ line: Substring) -> Bool {
        line.hasSuffix(": The host has not allowed this package repository.")
            || line.hasSuffix(": Sign in to GitHub on the managing host to fetch private packages.")
    }

    private static func isRelay502(_ line: Substring, relayOrigins: [String]) -> Bool {
        guard let match = line.wholeMatch(of: #/fatal: unable to access '(http:\/\/[^']+)': The requested URL returned error: 502/#) else {
            return false
        }
        return relayOrigins.contains { match.1.hasPrefix($0) }
    }

    private static func isRepositoryNotFound(_ line: Substring) -> Bool {
        line.hasPrefix("fatal: repository '") && line.hasSuffix("' not found")
    }

    private static func append(_ data: Data, to log: URL) throws {
        let file = try FileHandle(forWritingTo: log)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: data)
    }
}
