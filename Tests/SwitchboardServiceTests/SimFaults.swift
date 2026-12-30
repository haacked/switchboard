import Foundation

@testable import SwitchboardCore
@testable import SwitchboardService

/// What goes wrong during one step. The counts start at 1 and cover the step's own request and the work that is due
/// when it ends.
enum LifecycleFault: Equatable, Sendable {
  enum Kind: String, CaseIterable, Sendable { case refuseWrites, crashAtWrite, crashAtCommand, failTmux, loseAnswer }

  var kind: Kind {
    switch self {
    case .refuseWrites: .refuseWrites
    case .crashAtWrite: .crashAtWrite
    case .crashAtCommand: .crashAtCommand
    case .failTmux: .failTmux
    case .loseAnswer: .loseAnswer
    }
  }

  /// The store refuses `count` writes from the `first` on.
  case refuseWrites(first: Int, count: Int)
  /// sbd dies before the write reaches the disk.
  case crashAtWrite(Int)
  /// sbd dies as it runs the command, before or after the command did its work.
  case crashAtCommand(Int, ran: Bool)
  /// The tmux command does nothing and fails.
  case failTmux(Int)
  /// sbd misses the answer of the command to the host, which ran or did not run.
  case loseAnswer(Int, ran: Bool, MissedAnswer)
}

/// What a fault or the environment did to sbd.
struct SimStrike: Sendable {
  var t: Int64
  /// It names no session, so that the effects of two runs compare.
  var effect: String
  /// The sessions whose write or command it struck, or nil when it struck sbd, the link, or a whole computer's command.
  /// A refused write struck the sessions that it names and those that its open transaction wrote before it, because
  /// the store rolls the transaction back. It struck none when neither names a session.
  var sessions: Set<String>?

  func struck(_ session: String) -> Bool { sessions?.contains(session) ?? true }
}

/// Counts the writes and the commands of the current step, and applies its fault.
final class SimFaults {
  private final class Scope {
    var fault: LifecycleFault?
    /// The only command that the fault counts and strikes, or nil when it counts them all.
    let command: String?
    /// The token of the step that brought the fault.
    let step: Int?
    var writes = 0
    var commands = 0
    var tmuxCommands = 0
    var hostCommands = 0

    init(_ fault: LifecycleFault? = nil, on command: String? = nil, step: Int? = nil) {
      self.fault = fault
      self.command = command
      self.step = step
    }

    func counts(_ name: String) -> Bool { fault != nil && (command == nil || command == name) }
  }

  static let refusal = APIError("database or disk is full (simulated)")
  private var scopes = [Scope()]
  /// The writes that the store refused, by session and kind of event.
  private(set) var refused: [String] = []
  /// The faults whose step is over and whose command did not come yet.
  private var waiting: [Scope] = []
  /// The tokens of the steps whose fault struck.
  private(set) var struck: Set<Int> = []
  private(set) var strikes: [SimStrike] = []
  /// The sessions that the open transaction wrote, or nil outside a transaction.
  private var transaction: Set<String>?
  var effects: [String] { strikes.map(\.effect) }
  private let sim: Simulation

  init(_ sim: Simulation) { self.sim = sim }

  /// A fault ends with the body, except that one on a named command waits for it.
  func during(_ fault: LifecycleFault?, on command: String? = nil, step: Int? = nil, _ body: () -> Void) {
    scopes.append(Scope(fault, on: command, step: step))
    body()
    let scope = scopes.removeLast()
    if scope.fault != nil, command != nil { waiting.append(scope) }
  }

  /// Notes a step that changes what sbd runs in, as a cause beside the faults.
  func noteEnvironment(_ effect: String) { strikes.append(SimStrike(t: sim.now, effect: effect)) }

  private func strike(_ effect: String, on sessions: Set<String>? = nil, by scope: Scope) {
    if let step = scope.step { struck.insert(step) }
    strikes.append(SimStrike(t: sim.now, effect: effect, sessions: sessions))
    // A refusal of several writes goes on until its last one.
    guard scope.command != nil else { return }
    scope.fault = nil
    waiting.removeAll { $0 === scope }
  }

  func stop() {
    for scope in scopes { scope.fault = nil }
    waiting = []
  }

  /// The store opens a transaction, or ends one with a rollback.
  func noteTransaction(open: Bool) { transaction = open ? [] : nil }

  /// Every statement that writes a session's row, events, snapshot, start or host event names the session in its
  /// arguments.
  func beforeWrite(_ sql: String, _ args: [Any], of sbd: SimSbd) throws {
    let isCommit = sql.hasPrefix("COMMIT")
    let named = Set(args.compactMap { $0 as? String }.filter { $0.wholeMatch(of: #/s\d/#) != nil })
    let written = (transaction ?? []).union(named)
    if isCommit { transaction = nil } else if transaction != nil { transaction = written }
    let scope = scopes.last!
    scope.writes += 1
    switch scope.fault {
    case .crashAtWrite(scope.writes):
      strike("crash at the write of \(Self.kind(sql, args))", by: scope)
      sbd.die()
      throw SimSbd.Died()
    case .refuseWrites(let first, let count) where scope.writes >= first && scope.writes - first < count:
      refused.append(Self.name(sql, args))
      strike("refused \(Self.kind(sql, args))", on: written, by: scope)
      throw Self.refusal
    default:
      break
    }
  }

  /// Whether the refused write is one that makes a refused resume keep the pause: the session's row, a message, or the
  /// commit of either.
  static func canKeepPause(_ write: String) -> Bool {
    write.hasPrefix("INSERT OR REPLACE INTO sessions") || write.hasSuffix(" sent") || write.hasPrefix("COMMIT")
  }

  private static func kind(_ sql: String, _ args: [Any]) -> String {
    sql.hasPrefix("INSERT INTO events") && args.count == 4
      ? "\(args[2])" : name(sql, args).prefix { $0 != "(" }.trimmingCharacters(in: .whitespaces)
  }

  private static func name(_ sql: String, _ args: [Any]) -> String {
    if sql.hasPrefix("INSERT INTO events"), args.count == 4 { return "\(args[0]) \(args[2])" }
    return sql.split(whereSeparator: \.isWhitespace).prefix(5).joined(separator: " ")
  }

  private func scopes(of name: String) -> [Scope] { ([scopes.last!] + waiting).filter { $0.counts(name) } }

  /// The answer of a command that the fault makes fail, or nil when the command runs.
  func beforeCommand(
    _ name: String, isTmux: Bool, for session: @autoclosure () -> String?, of sbd: SimSbd
  ) throws -> CommandResult? {
    let scopes = scopes(of: name)
    for scope in scopes {
      scope.commands += 1
      if isTmux { scope.tmuxCommands += 1 }
    }
    for scope in scopes {
      switch scope.fault {
      case .crashAtCommand(scope.commands, ran: false):
        strike("crash before \(name)", by: scope)
        sbd.die()
        throw SimSbd.Died()
      case .failTmux(scope.tmuxCommands) where isTmux:
        strike("tmux failed \(name)", on: session().map { [$0] }, by: scope)
        return CommandResult(status: 1, stdout: "", stderr: "server exited unexpectedly\n")
      default: break
      }
    }
    return nil
  }

  /// The commands to the host whose answer a fault took, by name.
  private(set) var missed: [String] = []

  /// Counts a command to the host, and returns how its answer gets lost, or nil when sbd gets it.
  func nextMissedAnswer(_ name: String, for session: @autoclosure () -> String?) -> (ran: Bool, answer: MissedAnswer)? {
    let scopes = scopes(of: name)
    for scope in scopes { scope.hostCommands += 1 }
    for scope in scopes {
      guard case .loseAnswer(scope.hostCommands, let ran, let answer) = scope.fault else { continue }
      missed.append(name)
      strike("lost answer of \(name) that \(ran ? "ran" : "did not run")", on: session().map { [$0] }, by: scope)
      return (ran, answer)
    }
    return nil
  }

  func afterCommand(_ name: String, of sbd: SimSbd) {
    for scope in scopes(of: name) {
      guard case .crashAtCommand(scope.commands, ran: true) = scope.fault else { continue }
      strike("crash after \(name)", by: scope)
      sbd.die()
      return
    }
  }
}
