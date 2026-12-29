import Foundation
import SwitchboardCore

/// A copy of Fixtures/security-stub for config.json's `selfDriving.security`, so no test reads or writes the login
/// Keychain. The fixture's header says how it answers.
struct FakeSecurity {
  /// How `security -i` answers.
  enum WriteMode: String, CaseIterable, Sendable {
    /// Stores the item and exits 0.
    case store
    /// Stores nothing and exits 0, as `security -i` does when its command fails.
    case silent
    /// Exits 1 with stderr that echoes the command line, key included.
    case failEcho
    /// Prints the command line on stdout, then stores the item.
    case stdoutEcho
    /// Prints the command line on stdout, stores nothing, and exits 0.
    case stdoutEchoNoStore
    /// Sleeps 30 s, past sbd's 10 s limit.
    case hang
  }

  let path: String
  private let state: String

  /// A stub whose store holds `key` under `account`, or nothing when `key` is nil.
  init(in dir: String, key: String?, account: String = NSUserName()) throws {
    path = "\(dir)/security-stub"
    state = "\(dir)/security-state"
    try FileManager.default.createDirectory(atPath: state, withIntermediateDirectories: true)
    try FileManager.default.copyItem(
      atPath: Instance.root.appendingPathComponent("Tests/IntegrationTests/Fixtures/security-stub").path, toPath: path)
    if let key { try answer(key: key, account: account) }
  }

  /// Makes the store hold only `key` under `account`, and ends any `fail`.
  func answer(key: String, account: String = NSUserName()) throws {
    try remove("fail.sh")
    try clearItems()
    try seed(account: account, key: key)
  }

  /// Adds an item to the store.
  func seed(account: String, key: String, service: String = SelfDriving.keychainService) throws {
    try FileManager.default.createDirectory(atPath: "\(state)/items/\(service)", withIntermediateDirectories: true)
    try key.write(toFile: "\(state)/items/\(service)/\(account)", atomically: true, encoding: .utf8)
  }

  func clearItems() throws { try remove("items") }

  /// Makes every run exit with the status after it prints the text to stdout and stderr.
  func fail(status: Int32, stdout: String = "", stderr: String = "") throws {
    try "printf '%s' '\(stdout)'\nprintf '%s' '\(stderr)' >&2\nexit \(status)\n".write(
      toFile: "\(state)/fail.sh", atomically: true, encoding: .utf8)
  }

  /// Makes every run print the text and exit 0 while a child keeps stdout open for 14 s, past sbd's 10 s limit.
  func stall(stdout: String) throws {
    try "printf '%s' '\(stdout)'\nsleep 14 &\nexit 0\n".write(
      toFile: "\(state)/fail.sh", atomically: true, encoding: .utf8)
  }

  func write(_ mode: WriteMode) throws {
    try mode.rawValue.write(toFile: "\(state)/write-mode", atomically: true, encoding: .utf8)
  }

  /// Makes every `-w` read print this value in place of the stored password.
  func readBack(_ value: String) throws {
    try value.write(toFile: "\(state)/read-value", atomically: true, encoding: .utf8)
  }

  /// Prints this text for every `find-generic-password` without `-w`, whatever the store holds.
  func attributes(_ text: String) throws {
    try text.write(toFile: "\(state)/attributes", atomically: true, encoding: .utf8)
  }

  /// The arguments of each run, one line per run.
  var calls: [String] {
    ((try? String(contentsOfFile: "\(state)/calls.log", encoding: .utf8)) ?? "").split(separator: "\n").map(
      String.init)
  }

  /// The `-i` runs.
  var writes: [String] { calls.filter { $0 == "-i" || $0.hasPrefix("-i ") } }

  /// What each `-i` run read from stdin.
  var stdin: [String] {
    let text = (try? String(contentsOfFile: "\(state)/stdin.log", encoding: .utf8)) ?? ""
    return text.components(separatedBy: "\n--end--\n").filter { !$0.isEmpty }
  }

  /// The `switchboard-posthog` items by account.
  var items: [String: String] {
    let folder = "\(state)/items/\(SelfDriving.keychainService)"
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
    return Dictionary(
      uniqueKeysWithValues: names.map {
        ($0, (try? String(contentsOfFile: "\(folder)/\($0)", encoding: .utf8)) ?? "")
      })
  }

  private func remove(_ name: String) throws {
    let target = "\(state)/\(name)"
    if FileManager.default.fileExists(atPath: target) { try FileManager.default.removeItem(atPath: target) }
  }
}
