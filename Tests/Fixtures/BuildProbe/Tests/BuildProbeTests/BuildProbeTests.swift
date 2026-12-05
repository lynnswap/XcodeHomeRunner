import BuildProbe
import Foundation
import Testing

@Test func countsAndCallsClangTarget() {
    let counter = Counter()
    counter.increment()
    #expect(counter.value == 1)
    #expect(doubled(4) == 8)
}

@Test func controlledPayload() async throws {
    let mode = ProcessInfo.processInfo.environment["PROBE_MODE"] ?? "success"
    try FileHandle.standardOutput.write(contentsOf: Data("BuildProbe payload ready pid=\(ProcessInfo.processInfo.processIdentifier)\n".utf8))
    if mode == "failure" { #expect(Bool(false)) }
    if mode == "source" { #expect(FileManager.default.fileExists(atPath: #filePath)) }
    if mode == "checkout" {
        let root = try #require(ProcessInfo.processInfo.environment["PROBE_CHECKOUT"])
        let expected = try #require(ProcessInfo.processInfo.environment["PROBE_EXPECTED_CHECKOUT"])
        let checkout = URL(filePath: root).resolvingSymlinksInPath()
        #expect(checkout.pathComponents == URL(filePath: expected).resolvingSymlinksInPath().pathComponents)
        let source = checkout.appending(path: "BuildProbe/Tests/BuildProbeTests/BuildProbeTests.swift")
        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(#filePath.hasPrefix("/^xcodeRunnerRepository/"))
    }
    if mode == "wait" { try await Task.sleep(for: .seconds(120)) }
}
