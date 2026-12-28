import Foundation

@testable import SwitchboardCore
@testable import SwitchboardService

/// What goes wrong during one step. The counts start at 1 and cover the step's own request and the work that is due
/// when it ends.
enum LifecycleFault: Equatable, Sendable {
  /// The store refuses `count` writes from the `first` on.
  case refuseWrites(first: Int, count: Int)
  /// sbd dies before the write reaches the disk.
  case crashAtWrite(Int)
  /// sbd dies as it runs the command, before or after the command did its work.
  case crashAtCommand(Int, ran: Bool)
  /// The tmux command does nothing and fails.
  case failTmux(Int)
}

/// Counts the writes and the commands of the current step, and applies its fault.
final class SimFaults {
  private struct Scope {
    var fault: LifecycleFault?
    var writes = 0
    var commands = 0
    var tmuxCommands = 0
  }

  static let refusal = APIError("database or disk is full (simulated)")
  private var scopes = [Scope()]
  /// The writes that the store refused, by session and kind of event.
  private(set) var refused: [String] = []

  func during(_ fault: LifecycleFault?, _ body: () -> Void) {
    scopes.append(Scope(fault: fault))
    body()
    scopes.removeLast()
  }

  func stop() { for i in scopes.indices { scopes[i].fault = nil } }

  func beforeWrite(_ sql: String, _ args: [Any], of sbd: SimSbd) throws {
    scopes[scopes.count - 1].writes += 1
    let scope = scopes.last!
    switch scope.fault {
    case .crashAtWrite(scope.writes):
      sbd.die()
      throw SimSbd.Died()
    case .refuseWrites(let first, let count) where scope.writes >= first && scope.writes - first < count:
      refused.append(Self.name(sql, args))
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

  private static func name(_ sql: String, _ args: [Any]) -> String {
    if sql.hasPrefix("INSERT INTO events"), args.count == 4 { return "\(args[0]) \(args[2])" }
    return sql.split(whereSeparator: \.isWhitespace).prefix(5).joined(separator: " ")
  }

  /// The answer of a command that the fault makes fail, or nil when the command runs.
  func beforeCommand(isTmux: Bool, of sbd: SimSbd) throws -> CommandResult? {
    scopes[scopes.count - 1].commands += 1
    if isTmux { scopes[scopes.count - 1].tmuxCommands += 1 }
    let scope = scopes.last!
    switch scope.fault {
    case .crashAtCommand(scope.commands, ran: false):
      sbd.die()
      throw SimSbd.Died()
    case .failTmux(scope.tmuxCommands) where isTmux:
      return CommandResult(status: 1, stdout: "", stderr: "server exited unexpectedly\n")
    default:
      return nil
    }
  }

  func afterCommand(of sbd: SimSbd) {
    if case .crashAtCommand(scopes.last!.commands, ran: true) = scopes.last!.fault { sbd.die() }
  }
}

/// One run: the world, the sbd that runs now, and what the user sent.
final class LifecycleRun {
  enum Reply {
    case ok(JSON)
    case refused(String)
    /// sbd died before it answered.
    case lost
  }

  let sim: Simulation
  let world: LifecycleWorld
  let sessions: [String]
  private(set) var sbd: SimSbd?
  private(set) var restarts = 0
  private(set) var ticking = false
  let liveCap: Int?
  /// The messages by token.
  var messages: [String: SimMessage] = [:]
  var paused: [String: SimPause] = [:]
  /// The token of the message that the session's pause keeps for its resume.
  var pauseMessage: [String: String] = [:]
  /// How many pauses and resumes the user asked for, by session.
  var pauseRequests: [String: Int] = [:]
  /// When each sbd after the first one started.
  private(set) var restartTimes: [Int64] = []
  /// The accepted messages that sbd lost in the way that it documents.
  var documentedLosses: Set<String> = []
  var tally: [String: Int] = [:]
  /// The hooks that claude ran and that have not reached sbd, by session.
  private var outbox: [String: [JSON]] = [:]
  /// Whether the claude event that runs now leaves its hook in the outbox.
  private var delaysHooks = false

  init(_ sim: Simulation, sessions: Int = 1, liveCap: Int? = nil) throws {
    self.sim = sim
    self.liveCap = liveCap
    self.sessions = (1...sessions).map { "s\($0)" }
    world = try LifecycleWorld(sim, liveCap: liveCap)
    world.hook = { [unowned self] session, payload in
      outbox[session, default: []].append(payload)
      if !delaysHooks { deliverHooks(of: session) }
    }
    start()
    guard let service else { throw APIError("sbd did not start: \(sim.harnessErrors)") }
    try service.queue.sync {
      if service.activityOn { throw APIError("the simulation doesn't model the activity log") }
      for id in self.sessions {
        var session = world.session(id)
        session.launchSettings = service.config.launchSettings
        try service.addEntry(session)
      }
    }
    sim.runDue()
  }

  /// Ends the simulated sbd and deletes the home.
  func close() {
    sbd?.discard()
    sbd = nil
    world.delete()
  }

  var service: Service? { sbd.flatMap { $0.dead ? nil : $0.service } }

  // MARK: sbd's process

  private func start() {
    for attempt in 1... {
      do {
        sbd = try SimSbd(world)
        return
      } catch {
        // launchd starts sbd again after 10 seconds.
        sim.advance(to: sim.microseconds + 10_000_000)
        if attempt == 5 { world.faults.stop() }
        if attempt == 10 { return sim.fail("sbd can't start: \(error)") }
      }
    }
  }

  /// Starts sbd again when it died. Every call of the old sbd has returned.
  func revive() {
    while sbd?.dead != false, sim.harnessErrors.isEmpty {
      sbd?.discard()
      sbd = nil
      restarts += 1
      sim.advance(to: sim.microseconds + 1_000_000)
      noteRestart()
      start()
      for id in sessions { world.note(id, "restart") }
      sim.runDue()
    }
  }

  func noteRestart() { restartTimes.append(sim.now) }

  func restart() {
    sbd?.die()
    revive()
  }

  // MARK: Requests

  func request(_ op: String, _ args: [String: JSON]) -> Reply {
    guard let sbd, !sbd.dead, let service else { return .lost }
    let response = service.handle(Request(op: op, args: .object(args)))
    if sbd.dead { return .lost }
    return response.ok ? .ok(response.result ?? .null) : .refused(response.error ?? "")
  }

  /// Returns whether it ran. Only one tick runs at a time.
  @discardableResult
  func tick() -> Bool {
    guard !ticking, let service else { return false }
    ticking = true
    service.tick()
    ticking = false
    return true
  }

  func advance(seconds: Double) { sim.advance(to: sim.microseconds + Int64(seconds * 1_000_000)) }

  // MARK: Claude

  /// Runs `event` on the session's claude. A claude waits for its last hook before it goes on.
  func claude(_ session: String, delaysHooks: Bool = false, _ event: (SimClaude) -> Void) {
    deliverHooks(of: session)
    guard let claude = world.claude(session) else { return }
    self.delaysHooks = delaysHooks
    event(claude)
    self.delaysHooks = false
  }

  func deliverHooks(of session: String) {
    while let payload = outbox[session]?.first {
      outbox[session]!.removeFirst()
      // `sb hook` ignores a call that fails, so a hook is lost while sbd is down.
      if case .refused(let why) = request("hook", ["session": .string(session), "payload": payload]) {
        world.note(session, "hook refused: \(why)")
      }
    }
  }

  // MARK: What it left

  func events(_ session: String) -> [Event] {
    guard let service else { return [] }
    return service.queue.sync { (try? service.store.events(session: session)) ?? [] }
  }

  /// What happened to the session in the world, and then sbd's log. It holds no time and no generated id, because
  /// they depend on what the other sessions did.
  func trace(_ session: String) -> [String] {
    (world.history[session]?.trace ?? [])
      + events(session).map { event in
        "\(event.kind) \(MessageToken.all(in: event.data.text).joined(separator: ","))"
      }
  }
}
