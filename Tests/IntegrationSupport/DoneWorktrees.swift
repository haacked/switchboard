import Foundation
import SwitchboardCore

/// The config.json key that makes sbd remove the worktree of a session that is marked Done.
let doneWorktreesOn: [String: JSON] = ["doneWorktrees": ["remove": true]]

extension Instance {
  /// The `doneWorktree` record of `sb get --json`, or nil when the session has none.
  func doneWorktree(_ id: String) throws -> JSON? {
    let record = try summaryJSON(id)["doneWorktree"]
    return record == .null ? nil : record
  }

  func doneWorktreeState(_ id: String) throws -> String? { try doneWorktree(id)?["state"]?.string }

  /// A wait for `removed` fails as soon as sbd keeps the worktree, and the error has the reason.
  @discardableResult
  func waitForDoneWorktree(_ id: String, _ state: String, timeout: Double = 60) throws -> JSON {
    let record = try waitFor("\(id)'s worktree to be \(state)", timeout: timeout, fetch: { try doneWorktree(id) }) {
      $0["state"]?.string == state || (state == "removed" && $0["state"] == "kept")
    }
    guard record["state"]?.string == state else {
      throw TestError(description: "sbd kept the worktree of \(id): \(record["reason"]?.string ?? record.text)")
    }
    return record
  }
}
