import Foundation
import SwitchboardCore

enum Browser {
  /// Runs the program at `command` with the URL as its one argument.
  static func open(_ url: String, with command: String) throws {
    let r = try runCommand(command, [url], timeout: 10)
    guard r.status == 0 else { throw APIError("\((command as NSString).lastPathComponent) failed: \(r.problem)") }
  }
}
