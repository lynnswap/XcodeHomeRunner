import Darwin
import Dispatch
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
    private let startingRelayOrigin: String?

    init(hostRoot: URL, quiet: Bool) {
        self.hostRoot = hostRoot
        self.quiet = quiet
        startingRelayOrigin = Self.relayOrigin(at: hostRoot)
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
        let relayOrigins = [startingRelayOrigin, Self.relayOrigin(at: hostRoot)].compactMap { $0 }
        guard let failures = try? await Self.failedRepositories(in: log, relayOrigins: relayOrigins) else { return }
        let repositories = failures.repositories.values.sorted { $0.repository < $1.repository }
        let grants = await verifyGrants(for: repositories.map(\.repository))
        guard !Task.isCancelled else { return }
        var messages = repositories.compactMap { failure -> String? in
            let granted = grants?[failure.repository]
            // GitHub also hides inaccessible repositories behind "not found". A saved grant makes its app access worth checking.
            guard failure.authenticationFailed || granted == true else { return nil }
            return Self.diagnostic(for: failure, granted: granted)
        }
        if failures.unidentifiedAuthenticationFailure {
            messages.append("XcodeRunner: Git reported an authentication failure during package updates without identifying the repository. Could not verify its private package grant. Check the GitHub dependencies under Private Package Access on the managing host or its paired dashboard.")
        }
        if failures.unidentifiedServer {
            messages.append("XcodeRunner: Git reported an access error without identifying the server that refused the request. Could not verify the private package grant. Check which remote Git used and its access settings.")
        }
        if failures.xcodeAuthenticationFailure {
            messages.append("XcodeRunner: Xcode reported rejected GitHub credentials without identifying the repository. Could not verify its private package grant. To fetch a dependency through the managing host's package relay, retry with -scmProvider system.")
        }
        if quiet, failures.omittedUpdateDetails, messages.isEmpty {
            messages.append("XcodeRunner: Xcode did not include enough detail to identify the package update error. Rerun without -quiet to see the Git error.")
        }
        guard !messages.isEmpty else { return }
        let data = Data(("\n" + messages.joined(separator: "\n") + "\n").utf8)
        // Diagnostics are best effort. A settings or file error must not replace the build failure.
        try? Self.append(data, to: log)
        Self.writeLive(data)
    }

    private func verifyGrants(for repositories: [String]) async -> [String: Bool]? {
        guard !repositories.isEmpty, !Task.isCancelled else { return nil }
        // A cancelled build can stop waiting without holding up its exit while the XPC request times out.
        let (responses, reply) = AsyncStream<[String: Bool]?>.makeStream()
        let lookup = Task {
            let response = try? await HostSettingsBridge.request(
                .packageGrants(hostRoot: hostRoot.path(percentEncoded: false), repositories: repositories), timeout: 6
            )
            reply.yield(response?.packageGrants)
            reply.finish()
        }
        defer { lookup.cancel() }
        var iterator = responses.makeAsyncIterator()
        return await iterator.next() ?? nil
    }

    private static func writeLive(_ data: Data) {
        // Keep the result available even if the reader has closed the pipe or is waiting for this process to exit.
        signal(SIGPIPE, SIG_IGN)
        let write = DispatchGroup()
        DispatchQueue.global().async(group: write) {
            try? FileHandle.standardOutput.write(contentsOf: data)
        }
        _ = write.wait(timeout: .now() + .milliseconds(100))
    }

    private static func diagnostic(for failure: Failure, granted: Bool?) -> String {
        let repository = failure.repository
        let source = failure.reportedRepositoryPath ? "" : "Git reported only the host, so the repository it reached could not be verified. This check applies to the declared dependency URL. Verify Git reached that repository before changing access. "
        let guidance = switch granted {
        case false?:
            "The managing host has no private package grant for \(repository). If this is an intended private dependency, add it under Private Package Access in Settings on the host or its paired dashboard, then retry. Run `xcode-runner host settings package-access add \(repository) --local` on the managing host or `xcode-runner host settings package-access add \(repository)` on its paired dashboard."
        case true?:
            "The managing host grants private package access to \(repository). Check the GitHub App installation and its Contents: read permission, and verify the managing host is signed in to GitHub. Use a URL starting with https://github.com/ and match the repository spelling saved in Private Package Access so Git can route it through the host."
        case nil:
            "Could not verify the private package grant for \(repository). Check Private Package Access in Settings on the managing host or its paired dashboard."
        }
        return "XcodeRunner: " + source + guidance
    }

    private struct Failure {
        let repository: String
        let authenticationFailed: Bool
        let reportedRepositoryPath: Bool
    }

    private struct Failures {
        var repositories: [String: Failure] = [:]
        var unidentifiedAuthenticationFailure = false
        var unidentifiedServer = false
        var omittedUpdateDetails = false
        var xcodeAuthenticationFailure = false

        mutating func record(_ failure: Failure) {
            let key = failure.repository.lowercased()
            let previous = repositories[key]
            repositories[key] = Failure(
                repository: previous?.repository ?? failure.repository,
                authenticationFailed: failure.authenticationFailed || previous?.authenticationFailed == true,
                reportedRepositoryPath: failure.reportedRepositoryPath || previous?.reportedRepositoryPath == true
            )
        }
    }

    private static func relayOrigin(at hostRoot: URL) -> String? {
        // The relay publishes its loopback URL next to the Git configuration. Other local mirrors can also use loopback.
        struct Relay: Decodable { let origin: String }
        guard let data = try? Data(contentsOf: hostRoot.appending(path: "github-packages.json")),
              let relay = try? JSONDecoder().decode(Relay.self, from: data),
              relay.origin.wholeMatch(of: #/http:\/\/127\.0\.0\.1:[0-9]+\//#) != nil else { return nil }
        return relay.origin
    }

    private static func failedRepositories(in log: URL, relayOrigins: [String]) async throws -> Failures {
        let file = try FileHandle(forReadingFrom: log)
        defer { try? file.close() }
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
                    failures.unidentifiedServer = failures.unidentifiedServer || updateFailures.unidentifiedServer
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
            let repositoryNotFound = isRepositoryNotFound(detail)
            // A route that was valid when Git started may return 404 after the relay reloads its grants.
            let relayNotFound = repositoryNotFound && relayOrigins.contains { detail.hasPrefix("fatal: repository '\($0)") }
            let authenticationFailed = isAuthenticationFailure(detail)
                || (previousRejection && isRelay502(detail, relayOrigins: relayOrigins))
                || relayNotFound
            guard authenticationFailed || repositoryNotFound else { continue }
            let remote = GitRemote(detail, relayOrigins: relayOrigins)
            if resolving, let current = candidate {
                if case .unknownServer = remote {
                    failures.unidentifiedServer = true
                } else if remote.matches(current.repository) {
                    failures.record(Failure(repository: current.repository, authenticationFailed: authenticationFailed,
                                            reportedRepositoryPath: remote.reportedRepositoryPath))
                }
            } else if readingUpdateErrors {
                let names = updating.compactMap { repository(in: $0[...]) }
                switch remote {
                case .named:
                    if let name = names.first(where: { remote.matches($0) }) {
                        updateFailures.record(Failure(repository: name, authenticationFailed: authenticationFailed, reportedRepositoryPath: true))
                    }
                case .hostOnly:
                    if updating.count == 1, let name = names.first {
                        updateFailures.record(Failure(repository: name, authenticationFailed: authenticationFailed, reportedRepositoryPath: false))
                    } else if !names.isEmpty, authenticationFailed {
                        updateFailures.unidentifiedAuthenticationFailure = true
                    }
                case .unknownServer:
                    if !names.isEmpty { updateFailures.unidentifiedServer = true }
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
        case unknownServer
        case other

        init(_ detail: Substring, relayOrigins: [String]) {
            guard let match = detail.firstMatch(of: #/'(https?:\/\/[^']+)'/#) else {
                self = isRelayRejection(detail) || isRPCPermissionError(detail) ? .unknownServer : .other
                return
            }
            guard var components = URLComponents(string: String(match.1)) else {
                self = .other
                return
            }
            // Git may include its configured username in a credential prompt. Use only the server and path for attribution.
            components.user = nil
            components.password = nil
            guard let endpoint = components.string else {
                self = .other
                return
            }
            var url = endpoint[...]
            if let relayOrigin = relayOrigins.first(where: { url.hasPrefix($0) }) {
                url = Substring("https://github.com/" + url.dropFirst(relayOrigin.count))
            } else if relayOrigins.contains(String(url) + "/") {
                url = "https://github.com"
            }
            if let name = repository(in: url) {
                self = .named(name)
            } else if let github = githubURL(url), github.percentEncodedPath.isEmpty || github.percentEncodedPath == "/" {
                self = .hostOnly
            } else {
                self = .other
            }
        }

        func matches(_ name: String) -> Bool {
            switch self {
            case .named(let repository): repository.caseInsensitiveCompare(name) == .orderedSame
            case .hostOnly: true
            case .unknownServer, .other: false
            }
        }

        var reportedRepositoryPath: Bool {
            if case .named = self { return true }
            return false
        }
    }

    private static func repository(in url: Substring) -> String? {
        guard let github = githubURL(url),
              let match = github.percentEncodedPath.wholeMatch(of: #/\/([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+?)(?:\.git)?\/?/#),
              match.1 != ".", match.1 != "..", match.2 != ".", match.2 != ".." else { return nil }
        return "\(match.1)/\(match.2)"
    }

    private static func githubURL(_ url: Substring) -> URLComponents? {
        guard let github = URLComponents(string: String(url)), github.scheme?.lowercased() == "https",
              github.host?.lowercased() == "github.com", github.port == nil || github.port == 443,
              github.user == nil, github.password == nil, github.query == nil, github.fragment == nil else { return nil }
        return github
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
