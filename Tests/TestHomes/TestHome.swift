import Foundation
import SwitchboardCore

/// The private homes that tests make. `make` names this test process as the home's owner and starts a watcher
/// process. The watcher runs Fixtures/reap on the home once this process exits, as when it crashes or is killed.
public enum TestHome {
  static let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("IntegrationTests/Fixtures/reap").path

  /// Runs once per test process, before the first home.
  private static let watcher: Void = { _ = try? watch(getpid()) }()

  /// A new folder that this process owns. The caller ends it with `reap`. It is under /tmp, because a Unix socket
  /// path can't exceed 103 bytes.
  public static func make() throws -> String {
    _ = watcher
    var template = Array("/tmp/sbt.XXXXXX".utf8CString)
    guard let folder = mkdtemp(&template) else { throw APIError("mkdtemp failed") }
    let home = String(cString: folder)
    try setOwner(getpid(), of: home)
    return home
  }

  /// Names the test process that owns the home, for Fixtures/reap.
  public static func setOwner(_ pid: pid_t, of home: String) throws {
    try String(pid).write(toFile: "\(home)/owner.pid", atomically: true, encoding: .utf8)
  }

  /// Ends every process whose arguments name a path in the home, such as its tmux server, and removes the home.
  @discardableResult
  public static func reap(_ home: String) throws -> CommandResult {
    var env = ProcessInfo.processInfo.environment
    env["SB_HOME"] = home
    return try runCommand(script, [], env: env)
  }

  /// Reaps the homes of test processes that exited.
  public static func reapOrphans() throws -> CommandResult { try runCommand(script, ["--orphans"]) }

  /// Starts a process that reaps the homes of test processes that exited, both now and after `pid` exits.
  /// Returns the pid of that process.
  @discardableResult
  public static func watch(_ pid: pid_t) throws -> pid_t {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: script)
    p.arguments = ["--watch", String(pid)]
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try p.run()
    return p.processIdentifier
  }
}
