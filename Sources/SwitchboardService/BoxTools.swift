import Foundation
import SwitchboardCore

/// The coder and hogli commands that sbd runs on this Mac for its hogli hosts. A `Service` gets `refusing` unless
/// sbd's main passes `real`, so a test that builds a `Service` never reaches a real devbox.
public struct BoxTools: Sendable {
  /// `coder list -o json`, parsed.
  var list: @Sendable () throws -> [CoderWorkspace]
  /// Runs hogli with the arguments, stdin from /dev/null, and returns how it exited.
  var start: @Sendable ([String]) throws -> CommandResult
  /// `coder whoami`: the first line it prints, or its error when Coder has no login or can't be reached.
  var whoami: @Sendable () throws -> String = { throw BoxTools.refusal }
  /// `coder users show me -o json`: the user name of Coder's login.
  var me: @Sendable () throws -> String = { throw BoxTools.refusal }
  /// `coder delete <workspace> --yes`. It throws what coder printed when the delete fails.
  var delete: @Sendable (String) throws -> Void = { _ in throw BoxTools.refusal }

  private static let refusal = APIError("this process runs no coder or hogli")

  public static let refusing = BoxTools(list: { throw refusal }, start: { _ in throw refusal })

  /// The tools that config.json's `coder` and `hogli` name. Each call finds its command again, so a tool that
  /// the user installs later is found.
  public static func real(_ config: Config) -> BoxTools {
    let coder = config.coder
    let hogli = config.hogli
    return BoxTools(
      list: {
        let r = try runCommand(try find(coder, "coder"), ["list", "-o", "json"], timeout: HostTimeouts.coderSeconds)
        guard r.status == 0, !r.timedOut else { throw APIError("coder list failed: \(r.problem)") }
        return try CoderWorkspace.parse(Data(r.stdout.utf8))
      },
      start: { argv in try runCommand(try find(hogli, "hogli"), argv, timeout: HostTimeouts.boxStartSeconds) },
      whoami: {
        let r = try runCommand(try find(coder, "coder"), ["whoami"], timeout: HostTimeouts.coderSeconds)
        guard r.status == 0, !r.timedOut else { throw APIError("coder whoami failed: \(r.problem)") }
        return oneLine(r.stdout, max: 200)
      },
      me: {
        let r = try runCommand(
          try find(coder, "coder"), ["users", "show", "me", "-o", "json"], timeout: HostTimeouts.coderSeconds)
        guard r.status == 0, !r.timedOut else { throw APIError("coder users show me failed: \(r.problem)") }
        guard let name = JSON.parse(r.stdout)?["username"]?.string, !name.isEmpty else {
          throw APIError("coder users show me printed no username")
        }
        return name
      },
      delete: { workspace in
        let r = try runCommand(
          try find(coder, "coder"), ["delete", workspace, "--yes"], timeout: HostTimeouts.coderDeleteSeconds)
        guard r.status == 0, !r.timedOut else { throw APIError("coder delete \(workspace) failed: \(r.problem)") }
      })
  }

  private static func find(_ command: String, _ name: String) throws -> String {
    guard let path = findExecutable(command) else { throw APIError("\(name) not found: \(command)") }
    return path
  }
}

/// The last read of `coder list`, which every hogli site shares. A read is fresh for `freshMs` of sbd's clock.
final class CoderList: @unchecked Sendable {
  struct Read {
    /// When the read started.
    var at: Int64
    var workspaces: [CoderWorkspace]?
    /// Why the read failed, when it did.
    var error: String?

    func workspace(_ name: String) -> CoderWorkspace? { workspaces?.first { $0.name == name } }
  }

  static let freshMs: Int64 = 30_000
  /// The statuses of a box that hogli starts.
  static let startable: Set<String> = ["stopped", "failed", "canceled"]

  private let lock = NSLock()
  private var last: Read?
  private var reading = false

  var read: Read? { lock.withLock { last } }

  /// Keeps the read unless the list holds one that started later.
  func keep(_ read: Read) {
    lock.withLock { if read.at >= last?.at ?? .min { last = read } }
  }

  func isFresh(now: Int64) -> Bool { read.map { now - $0.at < Self.freshMs } ?? false }

  /// The workspace's status as `HostStatus.box` shows it, or nil before the first read.
  func status(of workspace: String) -> String? {
    guard let read else { return nil }
    if read.error != nil { return "unread" }
    return read.workspace(workspace)?.status ?? "absent"
  }

  /// Whether a fresh read shows the workspace running.
  func showsRunning(_ workspace: String, now: Int64) -> Bool {
    guard let read, now - read.at < Self.freshMs else { return false }
    return read.workspace(workspace)?.status == "running"
  }

  /// Takes the one background read. It returns false while another runs. `release` ends it.
  func claim() -> Bool {
    lock.withLock {
      if reading { return false }
      reading = true
      return true
    }
  }

  func release() { lock.withLock { reading = false } }
}
