import Foundation

@testable import SwitchboardCore

/// A new folder in the temporary folder. A database needs a folder of its
/// own, because WAL mode adds files next to it.
public func tempFolder() throws -> String {
  let dir = NSTemporaryDirectory() + "sb-test-\(UUID().uuidString)"
  try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  return dir
}
