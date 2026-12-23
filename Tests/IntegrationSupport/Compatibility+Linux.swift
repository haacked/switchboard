#if os(Linux)
  import Foundation
  import SwitchboardCore

  // SwitchboardCore can't export this name, because it would be ambiguous with Foundation's Process here.
  typealias Process = LinuxProcess

  extension FileManager {
    /// Linux's Foundation warns about an unused result of its own `createFile`. Swift prefers this overload when the
    /// call gives no attributes.
    @discardableResult func createFile(atPath path: String, contents: Data?) -> Bool {
      createFile(atPath: path, contents: contents, attributes: nil)
    }
  }
#endif
