import Foundation

@testable import SwitchboardCore
@testable import SwitchboardService

/// Runs ssh as sbd does, and lets a test change sbd's state just after the host answered one command.
final class AnswerHookSSH: SSHRunner, @unchecked Sendable {
  private let base = SSHProcess()
  private let lock = NSLock()
  private var armed: (argument: String, action: () -> Void)?
  private var fired = false

  var ran: Bool { lock.withLock { fired } }

  var runtime: ServiceRuntime {
    var runtime = ServiceRuntime()
    runtime.ssh = self
    return runtime
  }

  /// Runs `action` once, after the next answered command that has `argument`. It runs on the thread that sent the
  /// command. A command that the state queue sends therefore runs it on the state queue.
  func afterAnswer(to argument: String, _ action: @escaping () -> Void) {
    lock.withLock { armed = (argument, action) }
  }

  fileprivate func answered(_ argv: [String]) {
    let action: (() -> Void)? = lock.withLock {
      guard let hook = armed, argv.contains(hook.argument) else { return nil }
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

private final class AnswerHookShell: HostShell {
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
    let result = try base.run(argv, env: env, input: input, timeout: timeout, deadline: deadline, sendBy: sendBy)
    hook.answered(argv)
    return result
  }

  func close() { base.close() }
}
