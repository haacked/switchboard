import Foundation

@testable import SwitchboardCore

/// The text of the error that `body` throws, or nil when it returns.
public func refusal<T>(_ body: () throws -> T) -> String? {
  do {
    _ = try body()
    return nil
  } catch {
    return String(describing: error)
  }
}

/// A new empty folder under the temporary folder.
public func scratchFolder() throws -> String {
  let path = "\(NSTemporaryDirectory())attachments-\(UUID().uuidString)"
  try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
  return path
}
