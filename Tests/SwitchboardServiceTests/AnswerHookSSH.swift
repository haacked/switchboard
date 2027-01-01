import Foundation

@testable import SwitchboardCore
@testable import SwitchboardService

/// Runs ssh as sbd does, and lets a test change sbd's state just after the host answered one command, or refuse one
/// command just before sbd sends it.
final class AnswerHookSSH: SSHRunner, @unchecked Sendable {
  private let base = SSHProcess()
  private let lock = NSLock()
  private var armed: (matches: ([String]) -> Bool, action: () -> Void)?
  private var refusing: (matches: ([String]) -> Bool, action: (any HostShell) throws -> Void)?
  private var fired = false

  var ran: Bool { lock.withLock { fired } }

  var runtime: ServiceRuntime {
    var runtime = ServiceRuntime()
    runtime.ssh = self
    return runtime
  }

  /// Runs `action` once, after the host next answers `command` with status 0. It runs on the thread that sent the
  /// command. A command that the state queue sends therefore runs it on the state queue.
  func afterAnswer(to command: [String], _ action: @escaping () -> Void) {
    afterAnswer(where: { $0 == command }, action)
  }

  /// As `afterAnswer(to:_:)`, for the next command that `matches` accepts.
  func afterAnswer(where matches: @escaping ([String]) -> Bool, _ action: @escaping () -> Void) {
    lock.withLock { armed = (matches, action) }
  }

  /// Runs `action` once, with the host's shell, before sbd sends the next command that `matches` accepts. When
  /// `action` throws, the command fails with that error and sbd sends nothing. When `action` closes the shell, the
  /// shell itself refuses the command, as it does when the link dropped just before.
  func beforeSend(where matches: @escaping ([String]) -> Bool, _ action: @escaping (any HostShell) throws -> Void) {
    lock.withLock { refusing = (matches, action) }
  }

  fileprivate func willSend(_ argv: [String], to shell: any HostShell) throws {
    let action: ((any HostShell) throws -> Void)? = lock.withLock {
      guard let hook = refusing, hook.matches(argv) else { return nil }
      refusing = nil
      fired = true
      return hook.action
    }
    try action?(shell)
  }

  fileprivate func answered(_ argv: [String], status: Int32) {
    let action: (() -> Void)? = lock.withLock {
      guard let hook = armed, status == 0, hook.matches(argv) else { return nil }
      armed = nil
      fired = true
      return hook.action
    }
    action?()
  }

  func run(_ ssh: String, _ args: [String], env: [String: String]?, timeout: Double) throws -> CommandResult {
    try base.run(ssh, args, env: env, timeout: timeout)
  }

  func open(
    _ ssh: String, _ args: [String], env: [String: String]?,
    onReady: @escaping @Sendable (RemoteShellProtocol.Ready) -> Void, onClose: @escaping @Sendable (String) -> Void
  ) throws -> any HostShell {
    AnswerHookShell(try base.open(ssh, args, env: env, onReady: onReady, onClose: onClose), hook: self)
  }
}

/// Why sbd does not send a command.
enum Unsent: CaseIterable {
  case linkDropped, shellBusy

  func refuse(on shell: any HostShell) throws {
    switch self {
    case .linkDropped: shell.close()
    case .shellBusy: throw RemoteShell.notSent
    }
  }
}

final class AnswerHookShell: HostShell {
  private let base: any HostShell
  private let hook: AnswerHookSSH

  init(_ base: any HostShell, hook: AnswerHookSSH) {
    self.base = base
    self.hook = hook
  }

  var pid: Int32 { base.pid }
  var isRunning: Bool { base.isRunning }
  var isOpen: Bool { base.isOpen }
  var ready: RemoteShellProtocol.Ready? { base.ready }

  func run(
    _ argv: [String], env: [String: String]?, input: Data?, timeout: Double?, deadline: Double?, sendBy: Date?
  ) throws -> RemoteResult {
    try hook.willSend(argv, to: base)
    let result = try base.run(argv, env: env, input: input, timeout: timeout, deadline: deadline, sendBy: sendBy)
    hook.answered(argv, status: result.status)
    return result
  }

  func close() { base.close() }
}
