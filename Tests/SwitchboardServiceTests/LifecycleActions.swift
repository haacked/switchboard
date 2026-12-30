import Foundation

@testable import SwitchboardCore
@testable import SwitchboardService

/// One thing that the user, claude, or the machine does. An action whose precondition fails does nothing.
enum LifecycleAction: Equatable, Sendable {
  // The user.
  case send
  case waitUntil(seconds: Int)
  /// Resolves the session's nth open wait, modulo their number.
  case resolveWait(Int)
  case pause(message: Bool)
  case resume(message: Bool)
  case done, undone, open, stop
  // Claude and its terminal.
  case show(SimScreen)
  case reportStart, submit, endTurn
  case exit(reports: Bool)
  /// The user types into claude's prompt box, clears all of it, or presses Enter there.
  case typeDraft, clearBox, pressEnter
  // The environment.
  /// `newestFirst` changes the order of a host's hooks only.
  case deliverHooks(newestFirst: Bool)
  case tick, restart
  /// The network to the host is gone for this long, or until `restoreLink`.
  case dropLink(milliseconds: Int = 3_600_000)
  case restoreLink
  case advance(milliseconds: Int)

  /// The kinds that a plan picks from. Most of claude's own steps, of the keys that the user types into its terminal,
  /// and of the changes of the link do nothing at a random moment, so the ones of a group share one kind.
  enum Kind: CaseIterable, Sendable {
    case send, waitUntil, resolveWait, pause, resume, done, undone, open, stop
    case show, answerScreen, stepOfClaude, keys, deliverHooks, restart, link, time

    static let messages: Set<Kind> = [.send, .waitUntil, .pause, .resume]
    /// What can undo a kind that holds a session back. A plan with the first one also has the second.
    static let undoneBy: [(Kind, Kind)] = [(.pause, .resume), (.done, .undone), (.show, .answerScreen)]
  }
}

struct LifecycleStep: Equatable, Sendable {
  var action: LifecycleAction
  /// The session's place in the run.
  var session: Int
  /// The number of the token of the message that the step sends.
  var token: Int
  var fault: LifecycleFault?
  /// The only command that the fault strikes. The fault then waits for it, also after the step, because sbd reads the
  /// panes all the time and a fault at any command rarely strikes another one.
  var command: String?
  /// Starts the step inside the step before it, after this many of sbd's waits there.
  var during: Int?
  /// Leaves the claude's hook in the outbox.
  var delaysHook = false
  /// How much time passes after the action. The step's fault can still strike then.
  var gap = 0
}

/// How the claudes of a run work by themselves. Each draw depends only on the claude and its step, so a plan without
/// one of its steps keeps the behavior of the other claudes.
struct ClaudePace: Equatable, Sendable {
  var seed: UInt64 = 0
  /// About how long a claude takes to draw its screen and to report its start, to submit a prompt, and to finish a turn.
  var startMs = 500
  var submitMs = 500
  var turnMs = 500
  /// The chance that a claude takes its next step by itself. Otherwise it hangs until something else moves it.
  var reliability = 1.0
  /// The longest time that a hook takes from the host to sbd.
  var hookMs = 0

  func next(_ kind: SimClaude.OwnStep, _ claude: SimClaude) -> (after: Double, happens: Bool) {
    var random = draws(claude, salt: 1)
    let usual = [.draw: startMs, .start: startMs, .submit: submitMs, .endTurn: turnMs][kind]!
    return (
      Double(usual) * pow(2, Double.random(in: -1...1, using: &random)) / 1000,
      Double.random(in: 0..<1, using: &random) < reliability
    )
  }

  func hookDelay(_ claude: SimClaude) -> Double {
    var random = draws(claude, salt: 2)
    return Double(hookMs) * pow(Double.random(in: 0...1, using: &random), 3) / 1000
  }

  private func draws(_ claude: SimClaude, salt: UInt64) -> SeededGenerator {
    let session = UInt64(claude.session.dropFirst()) ?? 0
    var state = seed
    for part in [session, UInt64(claude.launch), UInt64(claude.steps), salt] {
      var mix = SeededGenerator(state: state ^ part)
      state = mix.next()
    }
    return SeededGenerator(state: state)
  }
}

/// The plain data of one run. The seed only names it: `steps` says all that happens.
struct LifecyclePlan: Equatable, Sendable, CustomStringConvertible {
  var seed: UInt64
  var sessions: Int
  /// The numbers of the sessions on the host.
  var hosted: Set<Int> = []
  var liveCap: Int?
  /// Nil in a plan written by hand, whose steps then place every tick and every act of claude.
  var pace: ClaudePace?
  var steps: [LifecycleStep]

  var description: String {
    let lines = steps.enumerated().map { i, step in
      let extra = [
        step.fault.map { "fault \($0)\(step.command.map { " of \($0)" } ?? "")" },
        step.during.map { "during the step before, after \($0) waits" },
        step.delaysHook ? "delays its hook" : nil, step.gap > 0 ? "then \(step.gap) ms pass" : nil,
      ].compactMap { $0 }
      return "  \(i). s\(step.session) \(step.action) \(MessageToken.text(step.token))"
        + (extra.isEmpty ? "" : " [\(extra.joined(separator: "; "))]")
    }
    return
      "seed \(seed), \(sessions) sessions, on the host \(hosted.sorted()), live cap \(liveCap.map(String.init) ?? "none"), "
      + (pace.map { "\($0)" } ?? "claudes that wait for the steps") + "\n"
      + lines.joined(separator: "\n")
  }

  /// Turns on a random half of the actions and of the faults, and then picks each step evenly from what is on. A
  /// sequence that needs a few kinds of actions many times is rare when every kind is always on. The user of each plan
  /// is quick or slow, and so are its claudes.
  init(seed: UInt64, steps count: Int = 50) {
    var random = SeededGenerator(state: seed)
    self.seed = seed
    sessions = Int.random(in: 1...3, using: &random)
    hosted = Set((1...sessions).filter { _ in Bool.random(using: &random) })
    let usesHost = !hosted.isEmpty
    liveCap = [nil, 1, 2].randomElement(using: &random)!
    pace = ClaudePace(
      seed: random.next(), startMs: Self.logUniform(500...30_000, &random),
      submitMs: Self.logUniform(50...1000, &random), turnMs: Self.logUniform(500...300_000, &random),
      reliability: Double.random(in: 0.8...1, using: &random), hookMs: Self.logUniform(20...30_000, &random))
    var kinds: [LifecycleAction.Kind] = []
    // A run without a message checks nothing.
    while LifecycleAction.Kind.messages.isDisjoint(with: kinds) {
      kinds = LifecycleAction.Kind.allCases.filter { _ in Bool.random(using: &random) }
      for (action, undo) in LifecycleAction.Kind.undoneBy where kinds.contains(action) && !kinds.contains(undo) {
        kinds.append(undo)
      }
      if !usesHost { kinds.removeAll { $0 == .link } }
    }
    let faults = LifecycleFault.Kind.allCases.filter {
      Bool.random(using: &random) && ($0 != .loseAnswer || usesHost)
    }
    let overlaps = Bool.random(using: &random)
    let delays = Bool.random(using: &random)
    let longestGap = Self.logUniform(10_000...1_000_000, &random)
    steps = []
    for i in 0..<count {
      let action = Self.action(kinds.randomElement(using: &random)!, &random)
      var step = LifecycleStep(action: action, session: Int.random(in: 1...sessions, using: &random), token: i + 1)
      step.gap = Self.logUniform(300...longestGap, &random)
      if !faults.isEmpty, Int.random(in: 0..<8, using: &random) == 0 {
        let kind = faults.randomElement(using: &random)!
        if Bool.random(using: &random) {
          step.command = Self.commands(for: kind, usesHost: usesHost).randomElement(using: &random)
        }
        step.fault = Self.fault(kind, means: step.command == nil ? 2...32 : 2...2, &random)
      }
      if overlaps, i > 0, Int.random(in: 0..<8, using: &random) == 0 {
        step.during = Self.position(&random) - 1
      }
      if delays { step.delaysHook = Int.random(in: 0..<4, using: &random) == 0 }
      steps.append(step)
    }
  }

  init(
    sessions: Int, hosted: Set<Int> = [], liveCap: Int? = nil, pace: ClaudePace? = nil, steps: [LifecycleStep]
  ) {
    seed = 0
    self.sessions = sessions
    self.hosted = hosted
    self.liveCap = liveCap
    self.pace = pace
    self.steps = steps
  }

  /// Evenly spread over the powers of ten, since sbd's own delays run from 0.2 s to 300 s.
  private static func logUniform(_ range: ClosedRange<Int>, _ random: inout SeededGenerator) -> Int {
    Int(exp(Double.random(in: log(Double(range.lowerBound))...log(Double(range.upperBound)), using: &random)))
  }

  private static func milliseconds(_ random: inout SeededGenerator) -> Int { logUniform(300...1_000_000, &random) }

  /// Where in a step something happens, from 1 on. The draw is geometric, and its mean is drawn first, because a
  /// request makes a few commands and the ticks of a long gap make many.
  private static func position(_ random: inout SeededGenerator, means: ClosedRange<Int> = 2...32) -> Int {
    let mean = Double(logUniform(means, &random))
    return 1 + Int(log(1 - Double.random(in: 0..<1, using: &random)) / log(1 - 1 / mean))
  }

  private static func action(_ kind: LifecycleAction.Kind, _ random: inout SeededGenerator) -> LifecycleAction {
    switch kind {
    case .send: .send
    case .waitUntil: .waitUntil(seconds: max(1, milliseconds(&random) / 1000))
    case .resolveWait: .resolveWait(Int.random(in: 0..<4, using: &random))
    case .pause: .pause(message: Bool.random(using: &random))
    case .resume: .resume(message: Bool.random(using: &random))
    case .done: .done
    case .undone: .undone
    case .open: .open
    case .stop: .stop
    case .show: .show([.blank, .unknown, .trust].randomElement(using: &random)!)
    case .answerScreen: .show(.box)
    case .stepOfClaude:
      [.reportStart, .submit, .endTurn, .exit(reports: Bool.random(using: &random))].randomElement(using: &random)!
    case .keys: [.typeDraft, .clearBox, .pressEnter].randomElement(using: &random)!
    case .deliverHooks: .deliverHooks(newestFirst: Bool.random(using: &random))
    case .restart: .restart
    case .link: [.dropLink(milliseconds: milliseconds(&random)), .restoreLink].randomElement(using: &random)!
    case .time: [.tick, .advance(milliseconds: milliseconds(&random))].randomElement(using: &random)!
    }
  }

  private static func commands(for kind: LifecycleFault.Kind, usesHost: Bool) -> [String] {
    switch kind {
    case .refuseWrites, .crashAtWrite: []
    case .failTmux: LifecycleWorld.tmuxCommands
    case .crashAtCommand, .loseAnswer: LifecycleWorld.tmuxCommands + (usesHost ? LifecycleWorld.hostCommands : [])
    }
  }

  private static func fault(
    _ kind: LifecycleFault.Kind, means: ClosedRange<Int>, _ random: inout SeededGenerator
  ) -> LifecycleFault {
    let isWrite = kind == .refuseWrites || kind == .crashAtWrite
    // A step that writes at all makes about 3 writes. One that runs commands makes about 18.
    let place = position(&random, means: isWrite ? 2...6 : means)
    return switch kind {
    case .refuseWrites: .refuseWrites(first: place, count: position(&random, means: 2...2))
    case .crashAtWrite: .crashAtWrite(place)
    case .crashAtCommand: .crashAtCommand(place, ran: Bool.random(using: &random))
    case .failTmux: .failTmux(place)
    case .loseAnswer: .loseAnswer(place, ran: Bool.random(using: &random), lost(&random))
    }
  }

  private static func lost(_ random: inout SeededGenerator) -> MissedAnswer {
    [.timeout, .silence(milliseconds: milliseconds(&random)), .drop].randomElement(using: &random)!
  }
}

extension LifecycleRun {
  static let draft = "half a thought"

  /// Runs the plan's steps. A step with `during` starts inside the step before it, or after it when that one never
  /// waits so many times.
  func perform(_ steps: [LifecycleStep]) {
    var i = 0
    while i < steps.count, sim.harnessErrors.isEmpty {
      let step = steps[i]
      var nested = false
      if i + 1 < steps.count, let during = steps[i + 1].during {
        let next = steps[i + 1]
        var waits = during
        sim.atWait = { [unowned self] in
          defer { waits -= 1 }
          guard waits <= 0, canNest(next) else { return }
          nested = true
          sim.atWait = nil
          perform(next, nested: true)
        }
      }
      perform(step, nested: false)
      sim.atWait = nil
      revive()
      i += nested ? 2 : 1
    }
  }

  /// A tick never runs inside another, and sbd's timers cannot fire while the clock itself moves. A request that needs
  /// the host waits while another thread prepares or reads it, so it runs after the step.
  private func canNest(_ step: LifecycleStep) -> Bool {
    switch step.action {
    case .tick: !ticking
    case .advance: false
    case .send, .pause, .resume, .open, .stop:
      !(sbd?.holdsHost == true && world.hosted.contains("s\(step.session)"))
    default: true
    }
  }

  private func perform(_ step: LifecycleStep, nested: Bool) {
    let id = "s\(step.session)"
    world.faults.during(step.fault, on: step.command, step: step.token) {
      act(step, on: id, nested: nested)
      sim.runDue()
      // The time after a nested step is that of the step around it.
      if step.gap > 0, !nested { advance(seconds: Double(step.gap) / 1000) }
    }
  }

  private func act(_ step: LifecycleStep, on id: String, nested: Bool) {
    let token = MessageToken.text(step.token)
    let session: [String: JSON] = ["session": .string(id)]
    let with = { (more: [String: JSON]) in session.merging(more) { $1 } }
    switch step.action {
    case .send:
      send(token, to: id, "send", with(["text": .string("Do \(token)")]))
    case .waitUntil(let seconds):
      note(token, for: id, .deferred)
      _ = request(
        "wait", with(["kind": "date", "until": .string("\(seconds)s"), "note": .string(token), "then": "resume"]))
    case .resolveWait(let n):
      guard let waits = openWaits(id), !waits.isEmpty else { return }
      _ = request("resolve-wait", with(["wait": .string(waits[n % waits.count]), "outcome": "it happened"]))
    case .pause(let message):
      if message { note(token, for: id, .deferred) }
      pause(id, message ? token : nil, with(message ? ["message": .string("After the pause \(token)")] : [:]))
    case .resume(let message):
      resume(id, message ? token : nil, with(message ? ["message": .string("Go on \(token)")] : [:]))
    case .done, .undone: _ = request("done", with(["done": .bool(step.action == .done)]))
    case .open: _ = request("open", session)
    case .stop: _ = request("stop", session)
    case .show(let screen):
      if let claude = world.claude(id), !claude.reported, !claude.ending {
        claude.screen = screen
        world.workSoon(claude)
      } else {
        world.nextScreen[id] = screen
      }
    case .reportStart: claude(id, delaysHooks: step.delaysHook) { world.reportStart($0) }
    case .submit: claude(id, delaysHooks: step.delaysHook) { world.submit($0) }
    case .endTurn: claude(id, delaysHooks: step.delaysHook) { world.endTurn($0) }
    case .exit(let reports): claude(id, delaysHooks: step.delaysHook) { world.end($0, reports: reports) }
    case .typeDraft: claude(id) { if $0.screen == .box { $0.box += Self.draft } }
    case .clearBox: claude(id) { world.clearBox($0) }
    case .pressEnter: claude(id) { world.pressEnter($0, byUser: true) }
    case .deliverHooks(let newestFirst): deliverHooks(of: id, newestFirst: newestFirst)
    case .tick: tick()
    case .dropLink(let milliseconds):
      world.faults.noteEnvironment("link lost")
      world.link.drop(milliseconds: milliseconds)
    case .restoreLink: world.link.restore()
    case .restart:
      world.faults.noteEnvironment("restart")
      if nested { sbd?.die() } else { restart() }
    case .advance(let milliseconds): advance(seconds: Double(milliseconds) / 1000)
    }
  }

  private func pause(_ id: String, _ token: String?, _ args: [String: JSON]) {
    pauseRequests[id, default: 0] += 1
    let number = pauseRequests[id]
    let missed = world.link.missed
    let reply = request("pause", args)
    // Another request ran inside this one, so the replies don't say which of the two sbd did last.
    guard pauseRequests[id] == number else { return overlapped(id) }
    switch reply {
    case .ok:
      paused[id] = .yes
      pauseMessage[id] = token
    // sbd changes nothing when it refuses a pause, unless the host's answer got lost on the way.
    case .refused: if world.link.missed != missed, paused[id] != .yes { paused[id] = .unknown }
    case .lost:
      // A second pause replaces the first one's message.
      if paused[id] != .yes { paused[id] = .unknown }
      pauseMessage[id] = nil
    }
  }

  /// Follows the doc comment of `Service.unpause`. A start that fails still ends the pause, and the message waits first
  /// in the queue. The pause stays only when the store can't keep the session or the message.
  private func resume(_ id: String, _ token: String?, _ args: [String: JSON]) {
    pauseRequests[id, default: 0] += 1
    let number = pauseRequests[id]
    let refusedWrites = world.faults.refused.count
    let missed = world.link.missed
    let isHosted = world.hosted.contains(id)
    let wasRead = world.link.isRead
    let reply = token.map { send($0, to: id, "resume", args) } ?? request("resume", args)
    guard pauseRequests[id] == number else { return overlapped(id) }
    let before = paused[id] ?? .no
    switch reply {
    case .ok: break
    case .refused:
      guard before != .no else { return }
      if isHosted {
        // `Service.requireRead` refuses a resume on a host that sbd has not read, before it ends the pause.
        if !wasRead, !world.link.isRead { return }
        if !wasRead || world.link.missed != missed {
          paused[id] = .unknown
          return
        }
      }
      if world.faults.refused[refusedWrites...].contains(where: SimFaults.canKeepPause) {
        paused[id] = .unknown
        return
      }
    case .lost:
      if before == .yes { paused[id] = .unknown }
      return
    }
    paused[id] = .no
    // The pause's own message goes out only when the resume brings none.
    if before == .yes, let sent = token ?? pauseMessage[id] { messages[sent]?.accept(at: sim.now) }
    pauseMessage[id] = nil
  }

  private func overlapped(_ id: String) {
    paused[id] = .unknown
    pauseMessage[id] = nil
  }

  @discardableResult
  private func send(_ token: String, to id: String, _ op: String, _ args: [String: JSON]) -> Reply {
    note(token, for: id, .unknown)
    let reply = request(op, args)
    switch reply {
    case .ok: messages[token]!.accept(at: sim.now)
    case .refused: messages[token]!.reply = .refused
    case .lost: break
    }
    return reply
  }

  private func note(_ token: String, for id: String, _ reply: SimMessage.Reply) {
    messages[token] = SimMessage(token: token, session: id, reply: reply)
  }

  private func openWaits(_ id: String) -> [String]? {
    guard let service else { return nil }
    return service.queue.sync { service.entries[id]?.session.waits?.map(\.id) }
  }
}
