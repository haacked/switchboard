#if os(Linux)
  import Foundation
  import SwitchboardCore

  extension Service {
    /// The folder of each mount, or nil when the list can't be read. Foundation leaves the kernel's escapes in the
    /// paths.
    static func mountedFolders() -> [String]? {
      FileManager.default.contents(atPath: "/proc/self/mounts").flatMap {
        MountTable.folders(in: String(decoding: $0, as: UTF8.self))
      }
    }
  }
#endif
