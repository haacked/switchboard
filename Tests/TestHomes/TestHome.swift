import Foundation
import SwitchboardCore

/// The private homes that tests make. `make` names this test process as the home's owner and starts a watcher
/// process. The watcher runs Fixtures/reap on the home once this process exits, as when it crashes or is killed.
public enum TestHome {
  static let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("IntegrationTests/Fixtures/reap").path

  /// Runs once per test process, before the first home or folder.
  private static let watcher: Void = { _ = try? watch(getpid()) }()

  /// A new folder that this process owns. The caller ends it with `reap`. It is under /tmp, because a Unix socket
  /// path can't exceed 103 bytes.
  public static func make() throws -> String { try makeFolder("/tmp/sbt.XXXXXX") }

  /// A new folder from the mkdtemp `template` that this process owns. Fixtures/reap knows a folder by its name, so a
  /// new template needs a pattern there.
  public static func makeFolder(_ template: String) throws -> String {
    _ = watcher
    var template = Array(template.utf8CString)
    guard let folder = mkdtemp(&template) else { throw APIError("mkdtemp failed") }
    let path = String(cString: folder)
    try setOwner(getpid(), of: path)
    return path
  }

  /// Names the test process that owns the home or folder, for Fixtures/reap.
  public static func setOwner(_ pid: pid_t, of folder: String) throws {
    try String(pid).write(toFile: "\(folder)/owner.pid", atomically: true, encoding: .utf8)
  }

  /// Ends every process whose arguments name a path in the home, such as its tmux server, and removes the home.
  @discardableResult
  public static func reap(_ home: String) throws -> CommandResult {
    var env = ProcessInfo.processInfo.environment
    env["SB_HOME"] = home
    return try runCommand(script, [], env: env)
  }

  /// Reaps the homes and folders of test processes that exited.
  public static func reapOrphans(env: [String: String]? = nil) throws -> CommandResult {
    try runCommand(script, ["--orphans"], env: env)
  }

  /// Starts a process that reaps the homes and folders of test processes that exited, both now and after `pid` exits.
  /// Returns the pid of that process.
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
