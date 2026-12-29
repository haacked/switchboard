import Foundation
import Testing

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
  /// The session whose write or command it struck, or nil when it struck sbd, the link, or a whole computer's command.
  var session: String?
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
  /// The session of the last write, which a commit belongs to.
  private var written: String?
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

  private func strike(_ effect: String, on session: String? = nil, by scope: Scope) {
    if let step = scope.step { struck.insert(step) }
    strikes.append(SimStrike(t: sim.now, effect: effect, session: session))
    // A refusal of several writes goes on until its last one.
    guard scope.command != nil else { return }
    scope.fault = nil
    waiting.removeAll { $0 === scope }
  }

  func stop() {
    for scope in scopes { scope.fault = nil }
    waiting = []
  }

  func beforeWrite(_ sql: String, _ args: [Any], of sbd: SimSbd) throws {
    if !sql.hasPrefix("COMMIT") {
      written = args.lazy.compactMap { $0 as? String }.first { $0.wholeMatch(of: #/s\d/#) != nil }
    }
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
        strike("tmux failed \(name)", on: session(), by: scope)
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
      strike("lost answer of \(name) that \(ran ? "ran" : "did not run")", on: session(), by: scope)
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
  /// Whether sbd ticks by itself, as its timer in production does. Otherwise only `tick` does.
  var ticksByItself = false {
    didSet { if ticksByItself { tickLater() } }
  }
  private let tickQueue = DispatchQueue(label: "sim.tick")
  /// The number of the timer that ticks next.
  private var ticker = 0
  private var startedAt: Int64 = 0
  /// How often a restart found a queue, by session.
  private(set) var restartsWithQueue: [String: Int] = [:]
  /// The messages by token.
  var messages: [String: SimMessage] = [:]
  var paused: [String: SimPause] = [:]
  /// The token of the message that the session's pause keeps for its resume.
  var pauseMessage: [String: String] = [:]
  /// How many pauses and resumes the user asked for, by session.
  var pauseRequests: [String: Int] = [:]
  /// When each sbd after the first one started.
  private(set) var restartTimes: [Int64] = []
  /// The id of the newest event that each sbd left in the log, by the time of the restart that followed.
  private(set) var newestEvents: [Int64: Int64] = [:]
  /// The accepted messages that sbd lost in the way that it documents.
  var documentedLosses: Set<String> = []
  var tally: [String: Int] = [:]
  /// What each violation rests on, taken when a check found it.
  var evidence: [LifecycleViolation: LifecycleEvidence] = [:]
  /// The hooks that claude ran and that have not reached sbd, by session.
  private var outbox: [String: [SimHook]] = [:]
  /// The session whose claude event runs now and leaves its hook in the outbox.
  private var delaysHooks: String?

  /// `hosted` holds the numbers of the sessions on the host. The link to it is up when this returns.
  init(_ sim: Simulation, sessions: Int = 1, hosted: Set<Int> = [], liveCap: Int? = nil) throws {
    self.sim = sim
    self.liveCap = liveCap
    self.sessions = (1...sessions).map { "s\($0)" }
    world = try LifecycleWorld(sim, liveCap: liveCap, hosted: Set(hosted.map { "s\($0)" }))
    world.hook = { [unowned self] hook in
      if delaysHooks == hook.session {
        outbox[hook.session, default: []].append(hook)
      } else if hook.id == nil {
        outbox[hook.session, default: []].append(hook)
        deliverHooks(of: hook.session)
      } else {
        deliver(hook)
      }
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
    if !hosted.isEmpty {
      service.sites.site(LifecycleWorld.hostKey)?.openLink()
      advance(seconds: 1)
      tick()
      advance(seconds: 1)
      if !hostIsRead { sim.fail("the host did not connect") }
    }
  }

  /// Whether sbd finished a reconcile on the link's connection.
  var hostIsRead: Bool {
    guard let service, let site = service.sites.site(LifecycleWorld.hostKey) else { return false }
    return service.queue.sync { service.isReconciled(LifecycleWorld.hostKey, on: site.facts?.epoch) }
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
        startedAt = sim.now
        if ticksByItself { tickLater() }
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
  func revive(afterCrash: Bool = true) {
    while sbd?.dead != false, sim.harnessErrors.isEmpty {
      let newest = sessions.compactMap { try? sbd?.service.store.events(session: $0, limit: 1, newest: true).last?.id }
      sbd?.discard()
      sbd = nil
      restarts += 1
      sim.advance(to: sim.microseconds + (afterCrash ? downtime : Self.loadTime))
      noteRestart()
      newestEvents[sim.now] = newest.max() ?? 0
      start()
      for id in sessions {
        world.note(id, "restart")
        if !queued(id).isEmpty { restartsWithQueue[id, default: 0] += 1 }
      }
      sim.runDue()
    }
  }

  /// How long a restart takes at least, in microseconds.
  private static let loadTime: Int64 = 1_000_000
  /// launchd starts a crashed sbd again at once, but never within 10 seconds of the last start.
  private var downtime: Int64 { max(Self.loadTime, (startedAt + 10_000) * 1000 - sim.microseconds) }

  func noteRestart() { restartTimes.append(sim.now) }

  func restart() {
    sbd?.die()
    revive(afterCrash: false)
  }

  // MARK: Requests

  func request(_ op: String, _ args: [String: JSON], origin: RequestOrigin = .mac) -> Reply {
    guard let sbd, !sbd.dead, let service else { return .lost }
    let response = service.handle(Request(op: op, args: .object(args)), origin: origin)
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

  /// The next tick comes `tickSeconds` after the last one, as sbd's timer sets it. Once nothing has happened for longer
  /// than sbd's shorter delays, the ticks grow apart by an eighth of that quiet time, because a run can't pay for
  /// thousands of ticks that find nothing.
  private func tickLater() {
    guard let sbd, let service else { return }
    ticker += 1
    let number = ticker
    let quiet = Double(sim.now - sim.lastActivity) / 1000
    let wait = quiet < 15 ? service.tickSeconds : min(30, max(service.tickSeconds, quiet / 8))
    sim.send(on: tickQueue, after: wait, owner: sbd) { [self] in
      guard ticksByItself, ticker == number else { return }
      tick()
      tickLater()
    }
  }

  func advance(seconds: Double) { sim.advance(to: sim.microseconds + Int64(seconds * 1_000_000)) }

  // MARK: Claude

  /// Runs `event` on the session's claude. A claude on this Mac waits for its last hook before it goes on. The shim on
  /// a host only waits for the forward's socket, so a later hook can reach sbd first.
  func claude(_ session: String, delaysHooks: Bool = false, _ event: (SimClaude) -> Void) {
    if !world.computer(of: session).isHost { deliverHooks(of: session) }
    guard let claude = world.claude(session) else { return }
    self.delaysHooks = delaysHooks ? session : nil
    event(claude)
    self.delaysHooks = nil
  }

  /// `newestFirst` changes the order of a host's hooks only.
  func deliverHooks(of session: String, newestFirst: Bool = false) {
    while var hooks = outbox[session], !hooks.isEmpty {
      let hook = newestFirst && hooks[0].id != nil ? hooks.removeLast() : hooks.removeFirst()
      outbox[session] = hooks
      deliver(hook)
    }
  }

  private func deliver(_ hook: SimHook) {
    var args: [String: JSON] = ["session": .string(hook.session), "payload": hook.payload]
    var origin = RequestOrigin.mac
    if let id = hook.id {
      // The hook stays in the spool, and its copy on the closed connection is lost.
      guard let shell = hook.shell, shell.forwards else { return }
      if world.link.isSilent || sbd?.holdsHost == true {
        let wait = max(50_000, world.link.silentUntil - sim.microseconds)
        return sim.send(on: .global(), after: Double(wait) / 1_000_000, owner: nil) { [self] in deliver(hook) }
      }
      args["id"] = .string(id)
      origin = .remote(LifecycleWorld.hostKey)
    }
    // `sb hook` ignores a call that fails, so a hook of this Mac is lost while sbd is down.
    // The reason can name the run's temporary folder, so the trace leaves it out.
    let struck = world.faults.strikes.count
    let reply = request("hook", args, origin: origin)
    if case .refused = reply { world.note(hook.session, "hook refused") }
    // A hook of the host stays in the spool, where the next reconcile reads it.
    guard hook.id == nil else { return }
    if case .ok = reply, !world.faults.strikes[struck...].contains(where: { $0.effect == "refused \(hook.name)" }) {
      return
    }
    world.noteLost(hook)
  }

  // MARK: What it left

  func events(_ session: String) -> [Event] {
    guard let service else { return [] }
    return service.queue.sync { (try? service.store.events(session: session)) ?? [] }
  }

  /// What happened to the session in the world, and then sbd's log. It holds no time and no generated id, because
  /// they depend on what the other sessions did.
  func trace(_ session: String) -> [String] {
    (world.history[session]?.trace.map(\.line) ?? [])
      + events(session).map { event in
        "\(event.kind) \(MessageToken.all(in: event.data.text).joined(separator: ","))"
      }
  }
}

/// Where tests start from.
extension LifecycleRun {
  /// Sends the token to the first session, and returns whether sbd accepted it.
  func sendsToFirst(_ token: String) -> Bool {
    if case .ok = request("send", ["session": "s1", "text": .string("Do \(token)")]) { return true }
    return false
  }

  /// A run whose claude started, answered the message 1, and takes the next one as a paste.
  static func idle(_ sim: Simulation) throws -> LifecycleRun {
    let run = try LifecycleRun(sim)
    #expect(run.sendsToFirst(MessageToken.text(1)))
    run.claude("s1") { run.world.reportStart($0) }
    run.claude("s1") { run.world.submit($0) }
    run.claude("s1") { run.world.endTurn($0) }
    run.advance(seconds: 5)
    return run
  }

  /// The same on the host.
  static func idleOnTheHost(_ sim: Simulation) throws -> LifecycleRun {
    let run = try LifecycleRun(sim, hosted: [1])
    run.perform([
      LifecycleStep(.send, 1), LifecycleStep(.reportStart), LifecycleStep(.submit), LifecycleStep(.endTurn),
      LifecycleStep(.advance(milliseconds: 5000)),
    ])
    #expect(run.world.history["s1"]?.received == [MessageToken.text(1)])
    #expect(sim.harnessErrors == [])
    return run
  }
}

extension LifecycleStep {
  /// A step of the first session.
  init(
    _ action: LifecycleAction, _ token: Int = 9, _ fault: LifecycleFault? = nil, during: Int? = nil,
    delaysHook: Bool = false
  ) {
    self.init(action: action, session: 1, token: token, fault: fault, during: during, delaysHook: delaysHook)
  }
}
