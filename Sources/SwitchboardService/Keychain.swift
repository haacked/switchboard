import Foundation
import SwitchboardCore

/// Reads and writes of the login Keychain through `security`.
enum Keychain {
  enum Read {
    /// What `security` printed to stdout, untrimmed.
    case found(String)
    /// The Keychain has no item for the service and account.
    case notFound
    /// `security` exited with another status. The message names the status and holds stderr, never stdout.
    /// `stdout` holds what `security` printed there anyway, so that a caller can redact a copy of it from other text.
    case failed(String, stdout: String)
    /// `security` did not start.
    case cannotRun(Error)
  }

  /// The exit status of `security find-generic-password` when no item matches.
  private static let itemNotFound: Int32 = 44

  /// Runs `<security> find-generic-password -s <service> [-a <account>] -w`, which prints the item's password.
  /// `timedOut` is true when the run outlasted its 10 s limit, which can cut stdout short whatever the status.
  static func genericPassword(service: String, account: String? = nil, security: String = "/usr/bin/security") -> (
    read: Read, timedOut: Bool
  ) {
    let r: CommandResult
    do {
      let accountArgs = account.map { ["-a", $0] } ?? []
      r = try runCommand(security, ["find-generic-password", "-s", service] + accountArgs + ["-w"], timeout: 10)
    } catch {
      return (.cannotRun(error), false)
    }
    if r.status == itemNotFound { return (.notFound, r.timedOut) }
    guard let failure = failure(status: r.status, stderr: r.stderr) else { return (.found(r.stdout), r.timedOut) }
    return (.failed(failure, stdout: r.stdout), r.timedOut)
  }

  /// The account of the service's item, or nil when the Keychain has none. An item without an account line answers
  /// an empty account, which no caller can pass on. It runs
  /// `<security> find-generic-password -s <service>`, which prints the item's attributes but not its password.
  static func account(service: String, security: String) throws -> String? {
    let r = try run(security, ["find-generic-password", "-s", service])
    if r.status == itemNotFound { return nil }
    if let failure = failure(status: r.status, stderr: r.stderr) { throw APIError(failure) }
    return account(attributes: r.stdout) ?? ""
  }

  /// The value of the `"acct"<blob>=` line of `find-generic-password`'s attributes: the text inside its quotes, or
  /// the rest of the line when it has none, such as `<NULL>` or a hex form. nil when no such line exists.
  static func account(attributes: String) -> String? {
    let prefix = "\"acct\"<blob>="
    for line in attributes.split(whereSeparator: \.isNewline) {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      guard trimmed.hasPrefix(prefix) else { continue }
      let value = trimmed.dropFirst(prefix.count)
      if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") { return String(value.dropFirst().dropLast()) }
      return String(value)
    }
    return nil
  }

  /// Runs `security` with a 10 s limit. It throws when `security` outlasts the limit.
  private static func run(_ security: String, _ args: [String], input: Data? = nil) throws -> CommandResult {
    let r = try runCommand(security, args, input: input, timeout: 10)
    if r.timedOut { throw APIError("\(security) did not answer within 10 s") }
    return r
  }

  /// The longest line, newline included, that `security -i` runs as one command with its own exit status. It reads
  /// 4096 bytes at most and runs the rest as another command, which prints that text to stderr. A line of exactly 4096
  /// bytes leaves the newline as an empty command, which resets the exit status to 0.
  static let maxLineBytes = 4095

  static let base64 = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+/=".utf8)

  /// The `security -i` line that adds or replaces the item. It throws when the line would pass the limit or holds a
  /// character that `security` could read as anything but part of a word: the value takes only `valueCharacters`,
  /// and the service and the account take letters, digits, and `._:-`. The error never holds the value.
  static func addCommandLine(
    service: String, account: String, value: String, valueCharacters: Set<UInt8> = base64
  ) throws -> String {
    let name = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:-".utf8)
    guard !service.isEmpty, service.utf8.allSatisfy(name.contains) else {
      throw APIError("the Keychain service has a character that security -i can't take")
    }
    guard !account.isEmpty, account.utf8.allSatisfy(name.contains) else {
      throw APIError("the Keychain account has a character that security -i can't take")
    }
    guard !value.isEmpty, value.utf8.allSatisfy(valueCharacters.contains) else {
      throw APIError("the Keychain value has a character that security -i can't take")
    }
    let line = "add-generic-password -U -s \(service) -a \(account) -w \(value)\n"
    guard line.utf8.count <= maxLineBytes else {
      throw APIError("the Keychain line is \(line.utf8.count) bytes, more than security -i reads")
    }
    return line
  }

  /// Adds or replaces the item. The value goes to `security -i` on stdin, so no process list shows it. The item
  /// trusts `security`, which reads it back, so a rebuilt sbd reads it without a Keychain prompt. A failure
  /// names the exit status only, because `security` can print the value.
  static func setGenericPassword(
    service: String, account: String, value: String, valueCharacters: Set<UInt8> = base64, security: String
  ) throws {
    let line = try addCommandLine(service: service, account: account, value: value, valueCharacters: valueCharacters)
    let r = try run(security, ["-i"], input: Data(line.utf8))
    guard r.status == 0 else { throw APIError("security exited with status \(r.status)") }
  }

  /// Deletes every item of the service, whatever its account. `security` deletes one item per run.
  static func deleteGenericPasswords(service: String, security: String) throws {
    // The limit ends the loop when `security` says that it deleted an item and didn't.
    for _ in 0..<20 {
      let r = try run(security, ["delete-generic-password", "-s", service])
      if r.status == itemNotFound { return }
      if let failure = failure(status: r.status, stderr: r.stderr) { throw APIError(failure) }
    }
    throw APIError("the Keychain still has an item \(service) after 20 deletions")
  }

  /// Why `security find-generic-password` failed, or nil when it succeeded or found no item.
  static func failure(status: Int32, stderr: String) -> String? {
    guard status != 0, status != itemNotFound else { return nil }
    return "security exited with status \(status): \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
  }
}
