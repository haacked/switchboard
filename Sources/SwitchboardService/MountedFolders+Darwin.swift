#if os(macOS)
  import Foundation

  extension Service {
    /// The folder of each mounted volume, or nil when the list can't be read.
    static func mountedFolders() -> [String]? {
      FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil)?.map(\.path)
    }
  }
#endif
