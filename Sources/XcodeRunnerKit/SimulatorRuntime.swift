import Foundation

/// The installation unit accepted by xcodebuild. One OS release can have several installed builds.
package struct SimulatorRuntimeVersion: Hashable, Codable, Sendable, Identifiable {
    package enum Platform: String, CaseIterable, Codable, Sendable {
        case iOS, watchOS, tvOS, visionOS

        package init?(catalogIdentifier: String) {
            switch catalogIdentifier {
            case "com.apple.platform.iphoneos": self = .iOS
            case "com.apple.platform.watchos": self = .watchOS
            case "com.apple.platform.appletvos": self = .tvOS
            case "com.apple.platform.xros": self = .visionOS
            default: return nil
            }
        }
    }

    package let platform: Platform
    package let version: String
    package var id: Self { self }
    package var name: String { "\(platform.rawValue) \(version)" }
    var downloadArguments: [String] { ["-downloadPlatform", platform.rawValue, "-buildVersion", version] }

    // Device-specific runtimes can have the same OS version as the generic platform download.
    init?(runtimeIdentifier: String) {
        let prefix = "com.apple.CoreSimulator.SimRuntime."
        guard runtimeIdentifier.hasPrefix(prefix) else { return nil }
        let parts = runtimeIdentifier.dropFirst(prefix.count).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count >= 3, let name = parts.first, name != "visionOS",
              let platform = Platform(rawValue: name == "xrOS" ? "visionOS" : String(name)),
              parts.dropFirst().allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return nil }
        self.init(platform: platform, version: parts.dropFirst().joined(separator: "."))
    }

    package init(platform: Platform, version: String) {
        self.platform = platform
        self.version = version
    }
}

/// The build that simctl reports on the executing Mac.
package struct InstalledSimulatorRuntime: Codable, Sendable, Identifiable {
    package let identifier: String
    package let name: String
    package let version: String
    package let buildVersion: String
    package let platform: String?
    package let isAvailable: Bool
    package let availabilityError: String?
    package var id: String { identifier + "/" + buildVersion }

    enum CodingKeys: String, CodingKey {
        case identifier, name, version, platform, isAvailable, availabilityError
        case buildVersion = "buildversion"
    }

    package var displayName: String {
        let title = platform.map { "\($0 == "xrOS" ? "visionOS" : $0) \(version)" } ?? name
        let runtime = identifier.split(separator: ".").last ?? Substring(identifier)
        let variant = runtime.split(separator: "-").dropFirst().drop(while: { $0.allSatisfy(\.isNumber) })
        return variant.isEmpty ? title : "\(title) (\(variant.joined(separator: "-")))"
    }

    package func matches(_ release: SimulatorRuntimeVersion) -> Bool {
        // The identifier may omit a patch version that is present in simctl’s version field.
        SimulatorRuntimeVersion(runtimeIdentifier: identifier)?.platform == release.platform && version == release.version
    }
}

extension SimulatorTool {
    package init(managingRuntimesAt directory: URL) {
        self.init(developerDirectory: directory, componentTool: XcodeComponentTool(environment: [
            "DEVELOPER_DIR": directory.path(percentEncoded: false),
        ]))
    }

    package func installedRuntimes() async throws -> [InstalledSimulatorRuntime] {
        try await listRuntimes(InstalledSimulatorRuntime.self)
    }

    package func install(_ release: SimulatorRuntimeVersion, onOutput: @escaping @Sendable (Data) -> Void) async throws {
        guard release.version.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
            !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) }
        }), !release.version.isEmpty else {
            throw NSError(domain: "XcodeRunnerKit.simctl", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Expected an OS version such as 26.5.",
            ])
        }
        if try await installedRuntimes().contains(where: { $0.matches(release) && $0.isAvailable }) { return }
        guard let componentTool else { throw CocoaError(.executableNotLoadable) }
        try await componentTool.download(arguments: release.downloadArguments, onOutput: onOutput)
        let matches = try await installedRuntimes().filter { $0.matches(release) }
        guard matches.contains(where: \.isAvailable) else {
            throw NSError(domain: "XcodeRunnerKit.simctl", code: 1, userInfo: [
                NSLocalizedDescriptionKey: matches.compactMap(\.availabilityError).first
                    ?? "\(release.name) is unavailable after xcodebuild finished installing it.",
            ])
        }
    }
}
