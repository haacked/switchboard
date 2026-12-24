#if os(Linux)
  // Foundation on Linux leaves URLSession out. The export reaches every file of this module.
  @_exported import FoundationNetworking
  import Foundation
  import SwitchboardCore

  // SwitchboardCore can't export this name, because it would be ambiguous with Foundation's Process here.
  typealias Process = LinuxProcess

  // SwitchboardCore keeps its own internal, because it would be ambiguous with Foundation's here.
  extension NSString {
    var standardizingPath: String { standardizedKeepingSymlinks(self as String) }
  }
#endif
