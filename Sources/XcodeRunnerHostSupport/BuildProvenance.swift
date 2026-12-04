import Foundation
import MachO

package struct BuildProvenance: Codable, Equatable, Sendable {
    package let sourceCommit: String?
    package let builtAt: String
    package let hasUncommittedChanges: Bool?

    // Read the running executable's mapped bytes so replacing the app on disk cannot change its report.
    package static let current: Self? = {
        guard let image = _dyld_get_image_header(0) else { return nil }
        let header = UnsafeRawPointer(image).assumingMemoryBound(to: mach_header_64.self)
        var size: UInt = 0
        guard let bytes = getsectiondata(header, "__TEXT", "__xhr_build", &size) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: Data(bytes: bytes, count: Int(size)))
    }()
}
