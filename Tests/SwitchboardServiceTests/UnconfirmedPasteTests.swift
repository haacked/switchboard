import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

// These tests never move `Clock`, because it is global to the test process.

private let id = "s1"

/// An idle Codex session "s1". sbd reads no prompt box for Codex, so the stub tmux takes each paste.
///
/// A new paste also sets `inFlight`, which any UserPromptSubmit clears. So a test sends another prompt before it
/// expects the session to wait.
private final class PasteBench {
  let h: FailedRemovalHarness
  var service: Service { h.service }

  convenience init(config: [String: JSON] = [:]) throws {
    try self.init(agent: .codex, thread: "c-\(id)", config: config)
    try send(.hook("SessionStart", ["source": "startup"]))
    try takeTurn("Start.", "p1")
    try #require(notIdle == nil && !dropsMessage)
  }

  /// A session of the agent that sbd has recorded nothing for.
  private init(agent: Agent?, thread: String, config: [String: JSON] = [:]) throws {
    h = try FailedRemovalHarness(config: config.merging(["testClock": true]) { $1 })
    // The removal job never gets to its checks and its stop.
    close("hold-removal")
    var s = Session(id: id, name: "self", cwd: try h.folder(), claudeSessionId: thread, created: 5)
    s.started = true
    s.agent = agent
    if agent == .codex {
      s.claudeConfigDir = "\(h.home.path)/codex"
      try FileManager.default.createDirectory(atPath: "\(h.home.path)/codex", withIntermediateDirectories: true)
    }
    try h.add(s)
    // sbd starts no paste into a stopped pane, and a read of the processes would show no pane.
    close("hold-snapshot")
    service.showLivePane(id)
  }

  /// A session whose agent runs as `child`, after the events. A SessionStart hook would make sbd read the processes
  /// again and lose `child`, so the caller passes SessionStart as an event.
  convenience init(
    running child: Process, agent: Agent? = .codex, thread: String = "c-\(id)", after events: [SelfRemovalStep]
  ) throws {
    try self.init(agent: agent, thread: thread)
    let pid = Int(child.processIdentifier)
    service.queue.sync {
      service.mac.snapshot.panes[service.paneName(id, .claude)] = live(pid)
      service.mac.snapshot.claudePids[id] = pid
    }
    for event in events { try send(event) }
    // sbd takes a prompt that has the launch's time for the launch's own prompt.
    let launched = nowMs()
    while nowMs() == launched { usleep(200) }
  }

  /// A Codex session that launched without a prompt and sent no hook, with an adopted thread whose rollout holds
  /// `rollout`. `missing` says whether sbd recorded `hooks-missing`.
  static func hookless(_ child: Process, missing: Bool = true, rollout: [String] = []) throws -> PasteBench {
    let b = try PasteBench(
      running: child, thread: "",
      after: [.event("started", ["prompt": .null]), .event("running", [:])]
        + (missing ? [.event("hooks-missing", [:])] : []))
    try b.adoptThread(rollout)
    return b
  }

  static let thread = "01941d3a-7c00-7000-8000-000000000001"

  var rolloutPath: String {
    "\(h.home.path)/codex/sessions/2026/12/02/rollout-2026-12-02T10-00-00-\(Self.thread).jsonl"
  }

  /// Gives the session its thread, whose rollout holds the lines.
  func adoptThread(_ lines: [String]) throws {
    let folder = (rolloutPath as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    try lines.joined().write(toFile: rolloutPath, atomically: true, encoding: .utf8)
    service.queue.sync { service.entries[id]!.session.claudeSessionId = Self.thread }
    try send(.event("thread-adopted", ["thread": .string(Self.thread), "transcript_path": .string(rolloutPath)]))
  }

  /// Adds the lines to the thread's rollout, and makes sbd read it as the tick does.
  func readRollout(adding lines: [String]) throws {
    try addToRollout(lines)
    service.followCodexRollouts()
  }

  /// Reads the rollout as the tick does, and calls `paste` after the tick chose what to read and before it reads.
  func readRollout(after paste: () throws -> Void) throws {
    let due = service.codexReads()
    try paste()
    service.applyCodexReads(due.map(service.readRollouts))
  }

  func addToRollout(_ lines: [String]) throws {
    let file = try #require(FileHandle(forWritingAtPath: rolloutPath))
    defer { try? file.close() }
    try file.seekToEnd()
    try file.write(contentsOf: Data(lines.joined().utf8))
  }

  func close(_ gate: String) { FileManager.default.createFile(atPath: "\(h.home.path)/\(gate)", contents: nil) }

  func open(_ gate: String) throws { try FileManager.default.removeItem(atPath: "\(h.home.path)/\(gate)") }

  func send(_ step: SelfRemovalStep) throws { try step.reach(service) }

  func takeTurn(_ prompt: String, _ promptId: String) throws {
    try send(.prompt(prompt, promptId))
    try send(.stop(promptId))
  }

  func queuePaste(_ text: String) {
    service.queue.sync { service.paste(id, Service.QueuedMessage(text: text, sent: nil)) }
  }

  /// Waits for the open pastes. No gate may be closed.
  func finishPastes() throws {
    service.pasteQueue.sync {}
    try #require(
      service.queue.sync { service.entries[id]?.pastesOpen == 0 && service.entries[id]?.pending.isEmpty == true })
  }

  func paste(_ text: String) throws {
    queuePaste(text)
    try finishPastes()
  }

  /// Pastes the text and returns while `hold-delivered` keeps the paste from returning.
  func pasteWithoutReturning(_ text: String) throws {
    close("hold-delivered")
    queuePaste(text)
    try #require(
      waitUntil(seconds: 30) {
        service.queue.sync { (try? service.store.events(session: id, kinds: ["pasting"]))?.isEmpty == false }
      })
  }

  func endWindows() {
    service.queue.sync {
      service.entries[id]!.unconfirmedPastes.restart(now: nowMs() - Service.inFlightMs - 1)
    }
  }

  /// Ends each window, and also the one of the last message, which a UserPromptSubmit would clear.
  func endEveryWindow() {
    endWindows()
    service.queue.sync { service.entries[id]!.inFlight = nil }
  }

  /// Checks that only the hold for a Codex without hooks is left, and that the schedules, the idle stop, and the
  /// delivery do not read it.
  func expectOnlyARemovalWaits(_ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
    endEveryWindow()
    expectAMessageWaits(comment, sourceLocation: sourceLocation)
    let (inFlight, waiting) = service.queue.sync {
      let e = service.entries[id]!
      return (service.promptInFlight(e, now: nowMs()), service.messageWaiting(e, now: nowMs()))
    }
    #expect(!inFlight, comment, sourceLocation: sourceLocation)
    #expect(!waiting, comment, sourceLocation: sourceLocation)
  }

  /// Why each caller that waits for a message would leave the session alone long after its last activity.
  func waiters() -> (schedule: String?, idleStop: Bool, liveCap: Bool) {
    service.queue.sync {
      let e = service.entries[id]!
      let now = nowMs() + Int64(service.config.idleStopSeconds) * 1000 + 60_000
      let input = service.stopInput(e, jobs: 0, now: now)
      return (
        service.pasteBlocker(id, e, now: now), !service.stopPolicy.idleStopDue(input, now: now),
        service.stopPolicy.capOrder([input], now: now).isEmpty
      )
    }
  }

  /// Reads the end of a turn in the rollout, past the size that the last `pasting` event holds.
  func noteRolloutTurnEnd() {
    noteRolloutTurnEnd(at: .max, earlier: nil)
    #expect(service.queue.sync { service.entries[id]?.inFlight == nil })
  }

  /// A read of the rollout whose newest turn end starts at `start`, after a read that reached the one at `earlier`.
  func noteRolloutTurnEnd(at start: UInt64?, earlier: UInt64?, running: Bool = true) {
    let end = { (start: UInt64?) in start.map { CodexRollout.TurnEnd(start: $0, t: nil) } }
    service.queue.sync { service.noteRolloutTurnEnd(id, end(start), earlier: end(earlier), running: running) }
  }

  /// Pastes the text with that many images attached.
  func paste(_ text: String, images: Int) throws {
    let paths = (0..<images).map { "\(h.home.attachmentsFolder(id))/shot\($0).png" }.joined(separator: " ")
    let full = images == 0 ? text : text.isEmpty ? paths : "\(text)\n\(paths)"
    try paste(full)
    try #require(unconfirmed == [full])
  }

  /// Opens a permission card for a call whose PreToolUse sbd missed, and returns the card's id.
  func openPermissionCard() throws -> Int {
    try send(.event("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "make test"]]))
    return Int(try #require(service.queue.sync { service.entries[id]?.facts.cards.last?.id }))
  }

  var promptOnItsWaySince: Int64? { service.queue.sync { service.entries[id]?.facts.promptOnItsWaySince } }

  var turnRunning: Bool { service.queue.sync { service.entries[id]?.facts.turnRunning == true } }

  var unconfirmed: [String]? { service.queue.sync { service.entries[id]?.unconfirmedPastes.texts } }

  var notIdle: String? { service.queue.sync { service.notIdle(service.entries[id]!)?.description } }

  var dropsMessage: Bool { service.queue.sync { service.removalDropsMessage(service.entries[id]!) } }

  func expectAMessageWaits(_ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(notIdle == "a message waits for self", comment, sourceLocation: sourceLocation)
    #expect(dropsMessage, comment, sourceLocation: sourceLocation)
  }

  func expectNoMessageWaits(_ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(notIdle == nil, comment, sourceLocation: sourceLocation)
    #expect(!dropsMessage, comment, sourceLocation: sourceLocation)
  }

  func mayStop(prompts: Int) -> Bool {
    service.queue.sync { service.selfRemovalMayStop(service.entries[id]!, prompts: prompts) }
  }

  func storeSelfRemoval(prompts: Int) throws {
    try service.queue.sync {
      try service.storeSelfRemoval(id, .init(branch: false, remoteBranch: false, prompts: prompts))
    }
  }

  func applyAtTurnEnd() { service.queue.sync { service.applyAtTurnEnd(id, now: nowMs()) } }
}

/// When Codex wrote a rollout line.
private enum RolloutTime: Sendable {
  /// A millisecond after sbd's clock, so that a line is never older than a paste that came before it.
  case now
  /// A millisecond after `now`, for the reply to a prompt that the test writes with it.
  case next
  case minuteAgo
  /// The line has no time.
  case none

  var stamp: String? {
    let format = ISO8601DateFormatter()
    format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    switch self {
    case .now: return format.string(from: Date(timeIntervalSince1970: Double(nowMs() + 1) / 1000))
    case .next: return format.string(from: Date(timeIntervalSince1970: Double(nowMs() + 2) / 1000))
    case .minuteAgo: return format.string(from: Date(timeIntervalSince1970: Double(nowMs() - 60_000) / 1000))
    case .none: return nil
    }
  }
}

/// A line of a Codex rollout.
private func rolloutLine(_ payload: JSON, at time: RolloutTime = .now) -> String {
  var line: [String: JSON] = ["type": "event_msg", "payload": payload]
  if let stamp = time.stamp { line["timestamp"] = .string(stamp) }
  return JSON.object(line).text + "\n"
}

/// The rollout lines of a turn that the prompt started and that ended.
private func rolloutTurn(_ prompt: String, at time: RolloutTime = .now) -> [String] {
  [
    rolloutLine(["type": "user_message", "message": .string(prompt)], at: time),
    rolloutLine(["type": "agent_message", "message": "Done."], at: time),
    rolloutLine(["type": "task_complete", "last_agent_message": "Done."], at: time),
  ]
}

/// What sbd pasted into a Codex without hooks, what its rollout held and gained, and the pastes that stay
/// unconfirmed. `{image}` in a paste stands for the path of an attached image.
struct RolloutWalkRow: Sendable, CustomTestStringConvertible {
  var testDescription: String
  /// Whether sbd knew the thread when it pasted. Without it, the paste has no measured size of the rollout.
  var adopted = true
  /// The prompts of the turns that the rollout held a minute before the pastes.
  var before: [String] = []
  var pastes: [String]
  /// The prompts of the turns that one read finds.
  var turns: [String]
  /// Whether the lines of those turns have a time.
  var timed = true
  /// The prompts of the turns that a second read finds.
  var later: [String] = []
  var left: [String]
}

private let rolloutWalks = [
  RolloutWalkRow(
    testDescription: "the paste's own turn, with a measured size", pastes: ["continue"], turns: ["continue"], left: []),
  RolloutWalkRow(
    testDescription: "the paste's own turn, without a measured size", adopted: false, pastes: ["continue"],
    turns: ["continue"], left: []),
  RolloutWalkRow(
    testDescription: "an older turn with the text, without a measured size", adopted: false, before: ["continue"],
    pastes: ["continue"], turns: ["another message"], left: ["continue"]),
  RolloutWalkRow(
    testDescription: "a turn without a time, with a measured size", pastes: ["continue"], turns: ["continue"],
    timed: false, left: ["continue"]),
  RolloutWalkRow(
    testDescription: "a turn without a time, without a measured size", adopted: false, pastes: ["continue"],
    turns: ["continue"], timed: false, left: ["continue"]),
  RolloutWalkRow(
    testDescription: "two texts that differ in white space", pastes: ["ok", " ok "], turns: ["ok"], left: [" ok "]),
  RolloutWalkRow(
    testDescription: "the same text with and without an image", pastes: ["ok", "ok\n{image}"], turns: ["ok"],
    left: ["ok\n{image}"]),
  RolloutWalkRow(
    testDescription: "one read of two turns, then a third paste with the first one's text", pastes: ["A", "B", "A"],
    turns: ["A", "B"], later: ["another message"], left: ["A"]),
  RolloutWalkRow(
    testDescription: "one read of two turns with the same text", pastes: ["ok", "ok"], turns: ["ok", "ok"], left: []),
  RolloutWalkRow(
    testDescription: "one turn for two pastes with the same text, then another turn", pastes: ["ok", "ok"],
    turns: ["ok"], later: ["another message"], left: ["ok"]),
  RolloutWalkRow(
    testDescription: "the turn of the second of three pastes", pastes: ["first", "second", "third"], turns: ["second"],
    left: ["third"]),
  RolloutWalkRow(
    testDescription: "a turn that the user typed, then the paste's own", pastes: ["continue"],
    turns: ["another message", "continue"], left: []),
]

/// A local machine whose read with the number `failing` gives nothing.
private final class FailingRead: ForwardingMachine, @unchecked Sendable {
  var reads = 0
  var failing = 0

  func read(_ path: String, from offset: UInt64, count: Int?) -> Data? {
    reads += 1
    return reads == failing ? nil : LocalMachine().read(path, from: offset, count: count)
  }
}

/// What happens to the session in a test that compares the running sbd with a replay of its log.
enum PasteMove: Sendable {
  case paste(String)
  case send(SelfRemovalStep)
  /// The answer to a new permission card.
  case answerCard(JSON)
}

private func history(_ name: String, _ moves: [PasteMove]) -> Named<[PasteMove]> { Named(name, moves) }

private let histories: [Named<[PasteMove]>] = [
  history("its own prompt", [.paste("one"), .send(.prompt("one", "p2")), .send(.stop("p2"))]),
  history("another prompt", [.paste("one"), .send(.prompt("two", "p2")), .send(.stop("p2"))]),
  history(
    "two pastes with the same text",
    [.paste("ok"), .paste("ok"), .send(.prompt("ok", "p2")), .send(.stop("p2")), .send(.prompt("ok", "p3"))]),
  history("a failed paste", [.paste("one"), .paste("two"), .send(.event("requeued", ["text": "two"])), .paste("two")]),
  history("an unknown delivery", [.paste("one"), .send(.event("delivery_unknown", ["text": "one"]))]),
  history("delivered twice", [.paste("one"), .paste("one"), .send(.event("delivered", ["text": "one"]))]),
  history("a denial", [.paste("one"), .send(.prompt("two", "p2")), .answerCard(["behavior": "deny"])]),
  history("an interrupt", [.paste("one"), .answerCard(["interrupted": true])]),
  history(
    "a subagent",
    [
      .paste("one"), .send(.hook("UserPromptSubmit", ["prompt": "one", "agent_id": "agent-1"])),
      .send(.hook("Stop", ["agent_id": "agent-1"])),
    ]),
  history("/clear", [.paste("one"), .send(.hook("SessionEnd", ["reason": "clear"]))]),
  history("an exit and a relaunch", [.paste("one"), .send(.event("exited", [:])), .send(.event("resumed", [:]))]),
  history("a built-in command", [.paste("one"), .paste("/compact"), .send(.prompt("two", "p2"))]),
]

/// Whether a session's log and its pane show a claude when sbd starts, and whether the windows then start again.
enum LoadedClaude: String, CaseIterable, Sendable, CustomTestStringConvertible {
  /// The log shows a live claude, and tmux lists no pane, as when the read of the processes failed.
  case liveInTheLog
  /// sbd missed the SessionStart after a `/clear`.
  case onlyInItsPane
  case clearedWithoutAPane
  case exited

  var restarts: Bool { self == .liveInTheLog || self == .onlyInItsPane }

  var lastEvent: (kind: String, data: JSON)? {
    switch self {
    case .liveInTheLog: nil
    case .onlyInItsPane, .clearedWithoutAPane: ("SessionEnd", ["reason": "clear"])
    case .exited: ("exited", [:])
    }
  }
}

private let turnEnds: [Named<SelfRemovalStep>] = [
  Named("Stop", .stop("p2")),
  Named("StopFailure", .hook("StopFailure", ["prompt_id": "p2", "error": "server_error"])),
  Named("Interrupt", .hook("Interrupt", [:])),
  Named("the tick's idle check", .event("idle", [:])),
  Named("the SessionEnd of /clear", .hook("SessionEnd", ["reason": "clear"])),
  Named("the SessionEnd of /resume", .hook("SessionEnd", ["reason": "resume"])),
]

/// A pasted message, a prompt that claude submits after it, and whether that prompt is the message.
struct PastePromptRow: Sendable, CustomTestStringConvertible {
  var text: String
  var images = 0
  var prompt: String
  var testDescription: String {
    "\(String(reflecting: prompt)) after \(String(reflecting: text)) with \(images) image(s)"
  }
}

private let promptsOfThePaste = [
  PastePromptRow(text: "ok", prompt: "ok"),
  PastePromptRow(text: "ok", prompt: "ok\n"),
  PastePromptRow(text: "ok\n", prompt: "ok"),
  PastePromptRow(text: "  ok", prompt: "  ok"),
  PastePromptRow(text: "a\n\nb\nc", prompt: wrapped("a\n\nb\nc")),
  PastePromptRow(text: "a\nb\n", prompt: wrapped("a\nb\n")),
  PastePromptRow(text: "  a\nb", prompt: wrapped("  a\nb")),
  PastePromptRow(text: "a <b> </pasted_content>", prompt: wrapped("a <b> </pasted_content>")),
]

/// The form in which Claude Code submits a long paste.
private func wrapped(_ text: String) -> String {
  "\n\n<pasted_content id=\"e6a8\">\n\(text)\n</pasted_content id=\"e6a8\">"
}

private let promptsThatOnlyContainTheMessage =
  ["look at the tokens", "ok, and rebase too", "say ok", "is this ok?", "OK", "/plan ok", " ok", ""].map {
    PastePromptRow(text: "ok", prompt: $0)
  } + [
    PastePromptRow(text: "ok", prompt: "<task-notification>ok</task-notification>"),
    PastePromptRow(text: "ok", prompt: "ok [Image #1]"),
    PastePromptRow(text: "ok", prompt: "ok [Image #1] #later"),
    PastePromptRow(text: "ok", prompt: "ok [Image #oops"),
    PastePromptRow(text: "ok", images: 1, prompt: "ok"),
    PastePromptRow(text: "ok", images: 1, prompt: "ok [Image #1] #later"),
    PastePromptRow(text: "ok", images: 1, prompt: "ok [Image #1] and more"),
    PastePromptRow(text: "ok", images: 1, prompt: "ok [Image #1] [Image"),
    PastePromptRow(text: "ok", images: 1, prompt: "ok [Image #]"),
    PastePromptRow(text: "ok", images: 1, prompt: "ok [Image #1] [Image #2]"),
    PastePromptRow(text: "ok", images: 2, prompt: "ok [Image #1]"),
    PastePromptRow(text: "", images: 1, prompt: ""),
    PastePromptRow(text: "    review this", prompt: "review this"),
    PastePromptRow(text: "ok", prompt: wrapped("ok, and rebase too")),
    PastePromptRow(text: "ok", prompt: wrapped("say ok")),
    PastePromptRow(text: "ok", prompt: wrapped(" ok")),
    PastePromptRow(text: "ok", prompt: wrapped("ok") + " and more"),
    PastePromptRow(text: "ok", prompt: "look at " + wrapped("ok")),
    PastePromptRow(text: "ok", prompt: "<pasted_content id=\"e6a8\">\nok"),
    PastePromptRow(text: "ok", images: 1, prompt: wrapped("ok")),
    PastePromptRow(text: "Look at this", images: 1, prompt: "Look at this\n[Image #1]"),
    PastePromptRow(text: "Look at this", images: 1, prompt: "Look at this [Image #12] "),
    PastePromptRow(text: "Look at this", images: 2, prompt: "Look at this\n[Image #1] [Image #2]"),
    PastePromptRow(text: "", images: 1, prompt: "[Image #1]"),
    PastePromptRow(text: "a\nb", images: 1, prompt: wrapped("a\nb") + "\n[Image #1]"),
    PastePromptRow(text: "ok", prompt: "\n\n<pasted_content_example>\nok\n</pasted_content_example>"),
    PastePromptRow(
      text: "ok", prompt: "\n\n<pasted_content_example id=\"e6a8\">\nok\n</pasted_content_example id=\"e6a8\">"),
    PastePromptRow(
      text: "ok", prompt: "\n\n<pasted_content id=\"e6a8\" ignore this>\nok\n</pasted_content id=\"e6a8\">"),
    PastePromptRow(text: "ok", prompt: "\n\n<pasted_content id=\"e6a8\">\nok\n</pasted_content id=\"b7c9\">"),
    PastePromptRow(text: "ok", prompt: "\n\n<pasted_content id=\"\">\nok\n</pasted_content id=\"\">"),
    PastePromptRow(text: "ok", prompt: "<pasted_content>ok</pasted_content>"),
    PastePromptRow(text: "ok", prompt: "ok\u{00A0}"),
    PastePromptRow(text: "ok", images: 1, prompt: "ok [Image #\u{0661}]"),
    PastePromptRow(text: "caf\u{E9}", prompt: "cafe\u{301}"),
    PastePromptRow(text: " ", prompt: "  "),
    PastePromptRow(text: "[Image #1]", prompt: "[Image #1]"),
    PastePromptRow(text: "ok [Image #1]", prompt: "ok [Image #1]"),
    PastePromptRow(text: "ok [Image #1]", prompt: wrapped("ok [Image #1]")),
    PastePromptRow(text: " ", prompt: wrapped(" ")),
    PastePromptRow(text: "review this", prompt: "    review this"),
    PastePromptRow(text: "review this", prompt: "\nreview this"),
  ]

private let hooksWithoutAPrompt: [Named<(PastePromptRow, JSON?)>] = [
  Named("no prompt, an image-only paste", (PastePromptRow(text: "", images: 1, prompt: ""), nil)),
  Named("no prompt, a blank paste", (PastePromptRow(text: " ", prompt: ""), nil)),
  Named("a prompt that is no string, a blank paste", (PastePromptRow(text: " ", prompt: ""), .number(5))),
]

/// The answer to a permission card, whether sbd saw the turn start, and whether the windows start again.
private let cardAnswers: [Named<(JSON, Bool, Bool)>] = [
  Named("an interrupt, start missed", (["interrupted": true], false, true)),
  Named("a denial, start missed", (["behavior": "deny"], false, true)),
  Named("an interrupt, turn ran", (["interrupted": true], true, true)),
  Named("a denial, turn ran", (["behavior": "deny"], true, true)),
  Named("a denial with a message", (["behavior": "deny", "message": "not now"], false, false)),
  Named("a denial that continues", (["behavior": "deny", "continues": true], false, false)),
  Named("an allow", (["behavior": "allow"], false, false)),
  Named("a denial of a card that is not open", (["behavior": "deny", "card": 987_654], false, false)),
]

/// The newest turn end of a read, the one of the read before it, whether codex runs, and whether the windows start
/// again.
private let rolloutReads: [Named<(UInt64?, UInt64?, Bool, Bool)>] = [
  Named("a later turn end", (900, 800, true, true)),
  Named("the turn end of the read before", (800, 800, true, false)),
  Named("no turn end", (nil, nil, true, false)),
  Named("a later turn end after codex exited", (900, 800, false, false)),
]

/// sbd counts a pasted message as on its way until claude confirms it with a UserPromptSubmit, or until 10 s pass
/// after the later of the paste's return and the end of a turn. No automatic removal stops the session meanwhile
/// (#1157).
@Suite struct UnconfirmedPasteTests {
  // MARK: The window

  @Test func aPasteThatLandsAfterAnotherTurnEndedWaits() throws {
    let b = try PasteBench()
    b.close("hold-paste")
    b.queuePaste("keep this session")
    try b.takeTurn("<task-notification>done</task-notification>", "p2")

    try b.open("hold-paste")
    try b.finishPastes()

    b.expectAMessageWaits()
  }

  @Test func theWindowStartsAgainWhenThePasteReturns() throws {
    let b = try PasteBench()
    try b.pasteWithoutReturning("keep this session")
    try b.takeTurn("another prompt", "p2")
    b.endWindows()

    try b.open("hold-delivered")
    try b.finishPastes()

    b.expectAMessageWaits()
  }

  /// claude keeps the message in its own queue until the turn ends.
  @Test(arguments: turnEnds)
  func theWindowStartsAgainWhenATurnEnds(_ end: Named<SelfRemovalStep>) throws {
    let b = try PasteBench()
    try b.send(.prompt("a long task", "p2"))
    try b.paste("keep this session")
    try b.send(.prompt("another prompt", "p2"))
    b.endWindows()
    try #require(!b.dropsMessage)

    try b.send(end.value)

    b.expectAMessageWaits()
  }

  /// sbd can miss the UserPromptSubmit of a turn that makes no tool call, so it sees no turn run.
  @Test(arguments: [
    Named("Stop", SelfRemovalStep.stop("p3")),
    Named("StopFailure", .hook("StopFailure", ["prompt_id": "p3", "error": "server_error"])),
    Named("Interrupt", .hook("Interrupt", [:])),
    Named("the SessionEnd of /clear", .hook("SessionEnd", ["reason": "clear"])),
    Named("the SessionEnd of /resume", .hook("SessionEnd", ["reason": "resume"])),
  ])
  func theWindowStartsAgainWhenATurnEndsWhoseStartSbdMissed(_ end: Named<SelfRemovalStep>) throws {
    let b = try PasteBench()
    try b.paste("keep this session")
    try b.takeTurn("another prompt", "p2")
    b.endWindows()
    try #require(!b.dropsMessage)

    try b.send(end.value)

    b.expectAMessageWaits()
  }

  @Test(arguments: [
    Named("a subagent's Stop", SelfRemovalStep.hook("Stop", ["prompt_id": "p2", "agent_id": "agent-1"])),
    Named("the idle prompt", .hook("Notification", ["notification_type": "idle_prompt"])),
    Named("claude's exit hook", .hook("SessionEnd", ["reason": "other"])),
    Named("claude's exit hook without a reason", .hook("SessionEnd", [:])),
    Named("sbd's stop", .event("stopped", ["reason": "removal"])),
    Named("the tick's exit check", .event("exited", [:])),
  ])
  func anEventAfterWhichClaudeSubmitsNothingStartsNoWindow(_ event: Named<SelfRemovalStep>) throws {
    let b = try PasteBench()
    try b.paste("keep this session")
    try b.takeTurn("another prompt", "p2")
    b.endWindows()

    try b.send(event.value)

    b.expectNoMessageWaits()
  }

  /// An answer that interrupts the turn, or that denies the call with no message, ends the turn with no hook after it.
  @Test(arguments: cardAnswers)
  func theWindowStartsAgainOnlyWhenACardsAnswerEndsTheTurn(_ row: Named<(JSON, Bool, Bool)>) throws {
    let (answer, turnRan, restarts) = row.value
    let b = try PasteBench()
    try b.paste("keep this session")
    try b.send(.prompt("another prompt", "p2"))
    if !turnRan { try b.send(.stop("p2")) }
    let card = try b.openPermissionCard()
    try #require(b.turnRunning == turnRan)
    b.endWindows()

    try b.send(.event("answered", .object(["card": .number(Double(card))].merging(answer.object ?? [:]) { $1 })))

    #expect(b.dropsMessage == restarts)
    #expect(!b.turnRunning)
  }

  @Test(arguments: ["SessionEnd", "stopped", "exited"])
  func theExitOfAClaudeWhoseTurnRanStartsNoWindow(_ exit: String) throws {
    let b = try PasteBench()
    try b.paste("keep this session")
    try b.send(.prompt("another prompt", "p2"))
    b.endWindows()

    try b.send(.event(exit, [:]))

    b.expectNoMessageWaits()
  }

  @Test func aMessageThatClaudeNeverConfirmsStopsWaitingWhenItsWindowEnds() throws {
    let b = try PasteBench()
    try b.paste("keep this session")
    try b.takeTurn("another prompt", "p2")
    b.expectAMessageWaits()

    b.endWindows()

    b.expectNoMessageWaits()
  }

  @Test func aNewPasteToAnIdleSessionDropsTheOnesWhoseWindowEnded() throws {
    let b = try PasteBench()
    try b.paste("first")
    try b.takeTurn("another prompt", "p2")
    b.endWindows()

    try b.paste("second")

    #expect(b.unconfirmed == ["second"])
  }

  // MARK: Pastes that no prompt can confirm

  @Test func aLaunchForgetsThePastesOfTheLastClaude() throws {
    let b = try PasteBench()
    try b.paste("keep this session")
    try b.takeTurn("another prompt", "p2")
    b.expectAMessageWaits("before the launch")

    b.service.queue.sync { _ = b.service.record(id, "started") }

    b.expectNoMessageWaits("after the launch")
  }

  /// The rollout of a Codex without hooks can show the end of the turn that ran before the paste.
  @Test func aCodexTurnEndBeforeThePasteReturnsLeavesTheMessageWaiting() throws {
    let b = try PasteBench()
    try b.pasteWithoutReturning("keep this session")
    b.noteRolloutTurnEnd()
    b.endWindows()

    try b.open("hold-delivered")
    try b.finishPastes()

    b.expectAMessageWaits()
  }

  /// Codex submits the message that it held when a turn ends. The first turn end records `rollout-turn-ended`, and
  /// each later one is a turn that ran with the paste behind it.
  @Test(arguments: rolloutReads)
  func onlyANewTurnEndOfARunningCodexStartsTheWindowAgain(_ row: Named<(UInt64?, UInt64?, Bool, Bool)>) throws {
    let (end, earlier, running, restarts) = row.value
    let b = try PasteBench()
    try b.paste("keep this session")
    b.noteRolloutTurnEnd()
    b.endWindows()

    b.noteRolloutTurnEnd(at: end, earlier: earlier, running: running)

    #expect(b.dropsMessage == restarts)
  }

  /// The read after codex exited can reach the end of the paste's turn first.
  @Test func theFirstTurnEndOfACodexThatExitedStartsNoWindow() throws {
    let b = try PasteBench()
    try b.paste("keep this session")
    b.endWindows()

    b.noteRolloutTurnEnd(at: .max, earlier: nil, running: false)

    #expect(b.service.queue.sync { b.service.entries[id]?.inFlight == nil })
    b.expectNoMessageWaits()
  }

  @Test(arguments: [false, true])
  func aCodexTurnEndAfterThePasteReturnedLeavesTheMessageWaiting(windowEnded: Bool) throws {
    let b = try PasteBench()
    try b.paste("keep this session")
    if windowEnded { b.endWindows() }

    b.noteRolloutTurnEnd()

    b.expectAMessageWaits()
  }

  /// The message goes back to the queue, and its retry adds a record of its own.
  @Test func aPasteThatTmuxFailsLeavesNoRecord() throws {
    let folder = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let tmux = "\(folder)/tmux"
    try writeStub(tmux, "case \" $* \" in *\" load-buffer \"*) exit 1 ;; esac")
    let b = try PasteBench(config: ["tmux": .string(tmux)])

    b.queuePaste("keep this session")

    #expect(
      waitUntil(seconds: 30) {
        b.service.queue.sync {
          (try? b.service.store.events(session: id, kinds: ["requeued"]))?.isEmpty == false
            && b.service.entries[id]?.unconfirmedPastes.pastes.isEmpty == true
        }
      })
  }

  // MARK: Confirmation

  @Test func theMessagesOwnPromptConfirmsIt() throws {
    let b = try PasteBench()
    try b.paste("keep this session")

    try b.takeTurn("keep this session", "p2")

    b.expectNoMessageWaits()
  }

  @Test func thePasteStaysConfirmedWhenItReturnsAfterItsOwnPrompt() throws {
    let b = try PasteBench()
    try b.pasteWithoutReturning("keep this session")
    try b.takeTurn("keep this session", "p2")

    try b.open("hold-delivered")
    try b.finishPastes()

    b.expectNoMessageWaits()
  }

  @Test(arguments: promptsOfThePaste)
  func aPromptThatIsThePastedMessageConfirmsIt(_ row: PastePromptRow) throws {
    let b = try PasteBench()
    try b.paste(row.text, images: row.images)

    try b.takeTurn(row.prompt, "p2")

    b.expectNoMessageWaits()
  }

  @Test(arguments: promptsThatOnlyContainTheMessage)
  func aPromptThatOnlyContainsTheMessageDoesNotConfirmIt(_ row: PastePromptRow) throws {
    let b = try PasteBench()
    try b.paste(row.text, images: row.images)

    try b.takeTurn(row.prompt, "p2")

    b.expectAMessageWaits()
  }

  @Test func thePromptOfAnImageDoesNotConfirmALaterMessageThatReadsTheSame() throws {
    let b = try PasteBench()
    try b.paste("", images: 1)
    try b.paste("[Image #1]")

    try b.takeTurn("[Image #1]", "p2")

    #expect(b.unconfirmed == ["\(b.h.home.attachmentsFolder(id))/shot0.png", "[Image #1]"])
    b.expectAMessageWaits()
  }

  /// The payload shows no text that claude submitted. An image-only paste and a blank one both type no text.
  @Test(arguments: hooksWithoutAPrompt)
  func aHookWithoutAPromptConfirmsNoPaste(_ row: Named<(PastePromptRow, JSON?)>) throws {
    let b = try PasteBench()
    try b.paste(row.value.0.text, images: row.value.0.images)

    var payload: [String: JSON] = ["prompt_id": "p2"]
    payload["prompt"] = row.value.1
    try b.send(.hook("UserPromptSubmit", payload))
    try b.send(.stop("p2"))

    b.expectAMessageWaits()
  }

  @Test func aPromptWithThePlanCommandConfirmsAMessageThatHasIt() throws {
    let b = try PasteBench()
    try b.paste("/plan ok")

    try b.takeTurn("/plan ok", "p2")

    b.expectNoMessageWaits()
  }

  @Test func aSubagentsPromptDoesNotConfirmTheMessage() throws {
    let b = try PasteBench()
    try b.paste("ok")

    try b.send(.hook("UserPromptSubmit", ["prompt": "ok", "prompt_id": "p2", "agent_id": "agent-1"]))

    b.expectAMessageWaits()
  }

  @Test func onePromptConfirmsOnlyOneOfTwoIdenticalMessages() throws {
    let b = try PasteBench()
    try b.paste("ok")
    try b.paste("ok")

    try b.takeTurn("ok", "p2")
    b.expectAMessageWaits("after the first prompt")

    try b.takeTurn("ok", "p3")
    b.expectNoMessageWaits("after the second prompt")
  }

  @Test func thePromptOfTheFirstMessageLeavesTheSecondWaiting() throws {
    let b = try PasteBench()
    try b.paste("first")
    try b.paste("second")

    try b.takeTurn("first", "p2")

    b.expectAMessageWaits()
  }

  /// claude takes messages in order, so sbd missed the prompt of the first one.
  @Test func thePromptOfTheSecondMessageConfirmsTheFirstToo() throws {
    let b = try PasteBench()
    try b.paste("first")
    try b.paste("second")

    try b.takeTurn("second", "p2")

    b.expectNoMessageWaits()
  }

  // MARK: A restart of sbd

  @Test(arguments: histories) func theLogRebuildsTheListOfTheRunningSbd(_ history: Named<[PasteMove]>) throws {
    let b = try PasteBench()

    for (i, move) in history.value.enumerated() {
      switch move {
      case .paste(let text): try b.paste(text)
      case .send(let step): try b.send(step)
      case .answerCard(let answer):
        let card: JSON = ["card": .number(Double(try b.openPermissionCard()))]
        try b.send(.event("answered", .object((card.object ?? [:]).merging(answer.object ?? [:]) { $1 })))
      }

      let events = try b.service.queue.sync { try b.service.store.events(session: id) }
      let rebuilt = SessionReplay.replaying(events, session: try #require(b.h.session())).unconfirmedPastes
      #expect(rebuilt.texts == b.unconfirmed, "after step \(i + 1)")
    }
  }

  /// The windows of the log ended long ago. claude can still submit the message, unless it stopped.
  /// Without `delivered` in the log, the restart itself records the paste's outcome. That gives more time unless the log
  /// shows that claude ended.
  @Test(arguments: LoadedClaude.allCases, [true, false])
  func aRestartGivesTheMessageOfAClaudeThatMayRunMoreTime(_ claude: LoadedClaude, delivered: Bool) throws {
    try withSleepingChild { child in
      let folder = try makeShortTempFolder()
      defer { try? FileManager.default.removeItem(atPath: folder) }
      let tmux = "\(folder)/tmux"
      let pane = claude == .onlyInItsPane ? "\(id)-claude\\t\(child.processIdentifier)\\t0\\t0\\n" : ""
      try writeStub(tmux, "case \" $* \" in *\" list-panes \"*) printf '\(pane)' ;; esac")
      try withService(config: ["tmux": .string(tmux)]) { service, home in
        let start = nowMs() - 120_000
        try service.store.save(session(id, .work))
        var events: [(String, JSON)] =
          [
            ("SessionStart", ["source": "startup"]), ("sent", ["text": "keep this session", "delivery": "queued"]),
            ("pasting", ["text": "keep this session"]),
          ]
          + (delivered ? [("delivered", ["text": "keep this session"])] : [])
          + [("UserPromptSubmit", ["prompt": "another prompt"])]
        if let last = claude.lastEvent { events.append(last) }
        for (i, (kind, data)) in events.enumerated() {
          _ = try service.store.append(Event(session: id, t: start + Int64(i), kind: kind, data: data))
        }
        let restarted = try Service(home: home, sbPath: "/usr/bin/true")
        defer { for link in restarted.sites.all.values.map(\.link) { link.disconnect() } }

        try restarted.load()

        let entry = try #require(restarted.queue.sync { restarted.entries[id] })
        let settled = try restarted.store.events(session: id, kinds: ["delivery_unknown"])
        #expect(settled.count == (delivered ? 0 : 1))
        #expect(entry.unconfirmedPastes.texts == ["keep this session"])
        let waits = claude.restarts || (claude == .clearedWithoutAPane && !delivered)
        #expect(entry.unconfirmedPastes.waits(now: nowMs()) == waits)
      }
    }
  }

  // MARK: A Codex without hooks

  /// sbd can't see whether codex took the message, so no time limit ends the wait. It recorded `hooks-missing`, or
  /// codex has not sent a SessionStart since its launch.
  @Test(arguments: [true, false])
  func aMessageToACodexWithoutHooksHoldsARemovalPastItsWindow(missing: Bool) throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, missing: missing)
      b.expectNoMessageWaits("before the paste")

      try b.paste("keep this session")

      b.expectOnlyARemovalWaits()
    }
  }

  @Test func theLaunchPromptOfACodexWithoutHooksHoldsARemovalUntilItsTurnEnds() throws {
    try withSleepingChild { child in
      let b = try PasteBench(
        running: child,
        after: [.event("started", ["prompt": "go"]), .event("running", [:]), .event("hooks-missing", [:])])
      b.expectOnlyARemovalWaits("while the prompt is on its way")

      try b.send(.event("rollout-turn-ended", [:]))

      b.expectNoMessageWaits("after its turn")
    }
  }

  /// The user can type a message ahead of sbd's in Codex's own queue, and its turn can run for long.
  @Test(arguments: ["another message", "keep this session, please"])
  func theEndOfAnotherTurnLeavesTheMessageOfACodexWithoutHooksWaiting(_ prompt: String) throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start."))
      try b.paste("keep this session")

      try b.readRollout(adding: rolloutTurn(prompt))

      try #require(b.promptOnItsWaySince == nil, "the read noted no turn end")
      #expect(b.unconfirmed == ["keep this session"])
      b.expectOnlyARemovalWaits()

      let turn = rolloutTurn("keep this session")
      try b.readRollout(adding: Array(turn.prefix(1)))
      b.expectOnlyARemovalWaits("while codex works on it")

      try b.readRollout(adding: Array(turn.dropFirst()))
      #expect(b.unconfirmed == [])
      b.expectNoMessageWaits("after its turn")
    }
  }

  /// `adopted` says whether sbd knew the thread when it pasted. A first message starts the thread.
  @Test(arguments: [true, false])
  func theRolloutsUserMessageConfirmsTheMessageOfACodexWithoutHooks(adopted: Bool) throws {
    try withSleepingChild { child in
      let b = try PasteBench(
        running: child, thread: "",
        after: [.event("started", ["prompt": .null]), .event("running", [:]), .event("hooks-missing", [:])])
      if adopted { try b.adoptThread(rolloutTurn("Start.")) }
      try b.paste("keep this session")
      if !adopted { try b.adoptThread([]) }
      b.expectOnlyARemovalWaits("before codex took it")

      try b.readRollout(adding: rolloutTurn("keep this session"))

      #expect(b.unconfirmed == [])
      b.expectNoMessageWaits("after its turn")
    }
  }

  /// A removal would stop codex while it works on the message.
  @Test func theUserMessageDoesNotConfirmTheMessageBeforeItsTurnEnds() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start."))
      try b.paste("keep this session")

      try b.readRollout(adding: Array(rolloutTurn("keep this session").prefix(1)))

      #expect(b.unconfirmed == ["keep this session"])
      b.expectOnlyARemovalWaits("while the turn runs")
    }
  }

  @Test func theSameTextBeforeThePasteDoesNotConfirmIt() throws {
    try withSleepingChild { child in
      let before = rolloutTurn("keep this session")
      let b = try PasteBench.hookless(child, rollout: before)
      try b.paste("keep this session")
      let pasting = try b.service.queue.sync { try b.service.store.events(session: id, kinds: ["pasting"]) }
      try #require(pasting.last?.data["transcript_bytes"]?.int == before.joined().utf8.count)

      try b.readRollout(adding: rolloutTurn("another message"))

      #expect(b.unconfirmed == ["keep this session"])
      b.expectOnlyARemovalWaits()
    }
  }

  @Test func oneUserMessageOfTheRolloutConfirmsOneOfTwoIdenticalMessages() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start."))
      try b.paste("ok")
      try b.paste("ok")

      try b.readRollout(adding: rolloutTurn("ok"))
      #expect(b.unconfirmed == ["ok"])
      b.expectOnlyARemovalWaits("after the first")

      try b.readRollout(adding: rolloutTurn("another message"))
      #expect(b.unconfirmed == ["ok"], "a later read found the first one again")
      b.expectOnlyARemovalWaits("after another turn")

      try b.readRollout(adding: rolloutTurn("ok"))
      #expect(b.unconfirmed == [])
      b.expectNoMessageWaits("after the second")
    }
  }

  /// One read walks the rollout's user messages in order, and each one confirms at most one paste.
  @Test(arguments: rolloutWalks) func aReadOfTheRolloutConfirmsThePastesThatCodexTook(_ row: RolloutWalkRow) throws {
    try withSleepingChild { child in
      let b = try PasteBench(
        running: child, thread: "",
        after: [.event("started", ["prompt": .null]), .event("running", [:]), .event("hooks-missing", [:])])
      let image = "\(b.h.home.attachmentsFolder(id))/shot.png"
      let full = { (text: String) in text.replacingOccurrences(of: "{image}", with: image) }
      let before = row.before.flatMap { rolloutTurn($0, at: .minuteAgo) }
      if row.adopted { try b.adoptThread(before) }
      for text in row.pastes { try b.paste(full(text)) }
      if !row.adopted { try b.adoptThread(before) }

      try b.readRollout(adding: row.turns.flatMap { rolloutTurn($0, at: row.timed ? .now : .none) })
      if !row.later.isEmpty { try b.readRollout(adding: row.later.flatMap { rolloutTurn($0) }) }

      #expect(b.unconfirmed == row.left.map(full))
      if row.left.isEmpty { b.expectNoMessageWaits() } else { b.expectOnlyARemovalWaits() }
    }
  }

  /// The tail is the new one, so sbd applies what it shows. The next read looks for the messages again.
  @Test func aReadOfTheMessagesThatFailsIsDoneAgain() throws {
    let path = "\(try tempFolder())/rollout.jsonl"
    try rolloutTurn("ok").joined().write(toFile: path, atomically: true, encoding: .utf8)
    let machine = FailingRead()
    let rollout = CodexRollout(path: path, machine: machine)
    let paste = UnconfirmedPastes.Paste(text: "ok", at: 0, since: 0, offset: 0)
    let read = { (earlier: CodexRollout.Followed?, searched: CodexRollout.TurnEnd?) in
      Service.readTail(of: rollout, after: earlier, searched: searched, pastes: [paste]) { $0 }
    }
    let whole = read(nil, nil)
    try #require(whole.taken == paste && !whole.failed)
    try #require(whole.searched != nil && whole.searched == whole.tail?.turnEnd)

    // The read of the messages is the last read of a call.
    machine.failing = machine.reads * 2
    let failed = read(nil, nil)

    #expect(failed.failed)
    #expect(failed.tail == whole.tail)
    #expect(failed.taken == nil)
    #expect(failed.searched == nil)
    let again = read(failed.tail, failed.searched)
    #expect(again.taken == paste)
    #expect(again.searched == whole.searched)
    let reads = machine.reads
    let done = read(again.tail, again.searched)
    #expect(done.taken == nil && !done.failed)
    #expect(machine.reads == reads, "it looked for the messages before the same turn end twice")
  }

  /// The first one's message lies past the size that the second one measured.
  @Test func aPasteThatStartsDuringAReadNeedsAMessageOfItsOwn() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start."))
      try b.paste("ok")
      try b.readRollout {
        try b.paste("ok")
        try b.addToRollout(rolloutTurn("ok"))
      }

      try b.readRollout(adding: rolloutTurn("another message"))
      #expect(b.unconfirmed == ["ok"])
      b.expectOnlyARemovalWaits("while codex holds the second")

      try b.readRollout(adding: rolloutTurn("ok"))
      #expect(b.unconfirmed == [])
    }
  }

  /// The idle stop reads that time on the next tick, before the next read of the rollout.
  @Test func aTurnEndStartsThePastesTimeAgainWhenAPasteStartedDuringTheRead() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start."))
      try b.paste("keep this session")
      try b.readRollout {
        try b.paste("a second message")
        b.endEveryWindow()
        try b.addToRollout(rolloutTurn("another message"))
      }

      #expect(b.service.queue.sync { b.service.entries[id]!.unconfirmedPastes.waits(now: nowMs()) })
      #expect(b.unconfirmed == ["keep this session", "a second message"])
    }
  }

  /// The read looked only for the first paste. Confirming it would move the second one's offset past its own message.
  @Test func aReadConfirmsNoPasteWhenAnotherOnesTurnEndedDuringIt() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start."))
      try b.paste("first")
      try b.readRollout {
        try b.paste("ok")
        try b.addToRollout(rolloutTurn("first") + rolloutTurn("ok"))
      }
      #expect(b.unconfirmed == ["first", "ok"])

      b.service.followCodexRollouts()

      #expect(b.unconfirmed == [])
    }
  }

  @Test func theNextReadConfirmsAPasteWhoseTurnEndedDuringARead() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start."))
      try b.readRollout {
        try b.paste("ok")
        try b.addToRollout(rolloutTurn("ok"))
      }

      b.service.followCodexRollouts()

      #expect(b.unconfirmed == [])
      b.expectNoMessageWaits()
    }
  }

  /// Codex takes messages in order.
  @Test func theRolloutsUserMessageConfirmsTheOlderMessagesToo() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start."))
      for text in ["first", "second", "third"] { try b.paste(text) }

      try b.readRollout(adding: rolloutTurn("second"))

      #expect(b.unconfirmed == ["third"])
      b.expectOnlyARemovalWaits()
    }
  }

  /// The rollout holds the text of a message without the paths of its images.
  @Test func theRolloutConfirmsAMessageWithAnImageByItsText() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start."))
      try b.paste("look at this", images: 1)

      try b.readRollout(adding: rolloutTurn("look at this"))

      #expect(b.unconfirmed == [])
      b.expectNoMessageWaits()
    }
  }

  @Test func anotherUserMessageDoesNotConfirmAMessageThatIsOnlyAnImage() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start."))
      try b.paste("", images: 1)

      try b.readRollout(adding: rolloutTurn("another message"))

      #expect(b.unconfirmed?.count == 1)
      b.expectOnlyARemovalWaits()
    }
  }

  @Test func aCodexWithHooksHoldsNoRemovalPastTheWindow() throws {
    try withSleepingChild { child in
      let b = try PasteBench(
        running: child, after: [.event("started", ["prompt": .null]), .event("SessionStart", ["source": "startup"])])
      try b.paste("keep this session")

      b.endEveryWindow()

      b.expectNoMessageWaits()
    }
  }

  /// Claude Code runs sbd's hooks, so only Codex can hold a removal without a time limit.
  @Test func aClaudeWithoutASessionStartHoldsNoRemovalPastTheWindow() throws {
    try withSleepingChild { child in
      let b = try PasteBench(
        running: child, agent: nil, after: [.event("started", ["prompt": .null]), .event("running", [:])])
      try b.send(.event("pasting", ["text": "keep this session"]))
      try b.send(.event("delivered", ["text": "keep this session"]))
      try #require(b.dropsMessage)

      b.endEveryWindow()

      b.expectNoMessageWaits()
    }
  }

  @Test func aCodexThatExitedHoldsNoRemovalPastTheWindow() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child)
      try b.paste("keep this session")
      b.expectOnlyARemovalWaits("while codex runs")

      b.service.queue.sync {
        b.service.mac.snapshot.panes[b.service.paneName(id, .claude)] = nil
        b.service.mac.snapshot.claudePids[id] = nil
      }
      try b.send(.event("exited", [:]))

      b.expectNoMessageWaits("after codex exited")
    }
  }

  @Test func aBuiltInCommandToACodexWithoutHooksHoldsNoRemoval() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child)

      try b.paste("/compact")

      b.expectNoMessageWaits()
    }
  }

  // MARK: An open paste

  /// The paste can wait behind others for longer than its window.
  @Test func anOpenPasteHoldsTheSchedulesTheIdleStopAndTheLiveCap() throws {
    try withSleepingChild { child in
      let b = try PasteBench(
        running: child, after: [.event("started", ["prompt": .null]), .event("SessionStart", ["source": "startup"])])
      b.close("hold-paste")
      b.queuePaste("keep this session")
      let old = nowMs() - Service.inFlightMs - 1
      b.service.queue.sync { b.service.entries[id]!.inFlight?.since = old }

      let open = b.waiters()
      #expect(open.schedule == "a message is on its way")
      #expect(open.idleStop)
      #expect(open.liveCap)
      let (waiting, inFlight) = b.service.queue.sync {
        let e = b.service.entries[id]!
        return (b.service.messageWaiting(e, now: nowMs()), b.service.promptInFlight(e, now: nowMs()))
      }
      #expect(waiting)
      #expect(!inFlight, "the end of a turn reads this, and an open paste does not count there")

      try b.open("hold-paste")
      try b.finishPastes()
      try b.takeTurn("keep this session", "p2")

      let done = b.waiters()
      #expect(done.schedule == nil)
      #expect(!done.idleStop)
      #expect(!done.liveCap)
    }
  }

  // MARK: Built-in commands

  /// Claude Code runs a built-in command without a UserPromptSubmit.
  @Test(arguments: ["/compact", "/compact keep the plan", "/clear"])
  func aBuiltInCommandDoesNotWaitOnceItsPasteReturned(_ command: String) throws {
    let b = try PasteBench()

    try b.paste(command)
    b.expectNoMessageWaits("after the paste")

    try b.takeTurn("another prompt", "p2")
    b.expectNoMessageWaits("after the next turn")
  }

  // MARK: A session's removal of itself

  @Test func theJobMayNotStopTheSessionWhileAMessageIsOnItsWay() throws {
    let b = try PasteBench()
    try b.paste("keep this session")
    try b.takeTurn("another prompt", "p2")
    let prompts = b.service.queue.sync { b.service.beginRemovalRequest(id) }

    #expect(!b.mayStop(prompts: prompts))

    b.endWindows()
    #expect(b.mayStop(prompts: prompts))
  }

  /// The session can ask within the window of the message that told it to.
  @Test func aRequestRightAfterAPasteIsStoredAndStartsOnceTheWindowEnds() throws {
    let b = try PasteBench()
    try b.paste("Remove yourself.")
    try b.send(.prompt("Remove yourself, please.", "p2"))
    let prompts = b.service.queue.sync { b.service.beginRemovalRequest(id) }
    try #require(b.dropsMessage)

    #expect(throws: Never.self) { try b.storeSelfRemoval(prompts: prompts) }
    try b.send(.stop("p2"))
    b.applyAtTurnEnd()
    #expect(b.h.removal() == nil)
    #expect(b.h.session()?.atTurnEnd?.value.removal != nil)

    b.endWindows()
    b.applyAtTurnEnd()
    #expect(b.h.removal()?.selfRequest != nil)
  }

  @Test func aRequestInTheTurnOfItsOwnMessageStartsWhenTheTurnEnds() throws {
    let b = try PasteBench()
    try b.paste("Remove yourself.")
    try b.send(.prompt("Remove yourself.", "p2"))
    let prompts = b.service.queue.sync { b.service.beginRemovalRequest(id) }

    try b.storeSelfRemoval(prompts: prompts)
    try b.send(.stop("p2"))
    b.applyAtTurnEnd()

    #expect(b.h.removal()?.selfRequest != nil)
  }
}

// MARK: Replies that sbd reads from the rollout

/// The reply of a Codex without hooks, which only its rollout shows (#1202).
@Suite struct RolloutReplyTests {
  private static let question = "Which database should I use?"

  private static func said(_ text: String, at time: RolloutTime = .next) -> String {
    rolloutLine(["type": "agent_message", "message": .string(text)], at: time)
  }

  private static func asked(at time: RolloutTime = .now) -> String {
    rolloutLine(["type": "user_message", "message": "go on"], at: time)
  }

  private static func facts(_ b: PasteBench) throws -> SessionFacts {
    try #require(b.service.queue.sync { b.service.entries[id]?.facts })
  }

  private static func writeCard(_ b: PasteBench) throws {
    try b.send(
      .event(Triage.sessionEvent, ["title": "Pick", "kind": "question", "summary": "It asks.", "options": []]))
    try #require(try facts(b).sessionSummary != nil)
    // The prompt of the next turn gets a later time than the card.
    usleep(5_000)
  }

  /// The Stop arrives after the tick chose what to read. The rollout then grows without a reply, and at last with one.
  @Test func aStopDuringTheReadKeepsItsReply() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start."))
      try b.addToRollout([Self.said("Older text.", at: .minuteAgo)])

      try b.readRollout { try b.send(.event("Stop", ["last_assistant_message": .string(Self.question)])) }
      let kept = try Self.facts(b)
      #expect(kept.lastReply == Self.question)

      try b.readRollout(adding: [])
      #expect(try Self.facts(b).lastReplyEvent == kept.lastReplyEvent, "the next tick")
      try b.readRollout(adding: [rolloutLine(["type": "token_count"])])
      #expect(try Self.facts(b).lastReplyEvent == kept.lastReplyEvent, "the rollout grew without a reply")

      try b.readRollout(adding: [Self.said("Newer text.")])
      #expect(try Self.facts(b).lastReply == "Newer text.")
    }
  }

  /// A Stop without text leaves its turn's text to the read.
  @Test func aBlankStopDuringTheReadGetsTheText() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start."))
      try b.addToRollout([Self.said("The text.", at: .minuteAgo)])

      try b.readRollout { try b.send(.event("Stop", ["last_assistant_message": "\n"])) }

      #expect(try Self.facts(b).lastReply == "The text.")
    }
  }

  /// Storing the earlier reply during the read gives it an id, and the rollout still holds a newer one.
  @Test func aRejectedReplyStoredDuringTheReadDoesNotHideTheNextOne() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start."))
      try b.h.home.blockWrites(to: "events")
      try b.readRollout(adding: [Self.said("Older text.")])
      try #require(try Self.facts(b).lastReplyEvent <= 0)
      try b.addToRollout([Self.said(Self.question)])

      try b.readRollout {
        try b.h.home.unblockWrites(to: "events")
        b.service.queue.sync { b.service.storeUnstoredReplies(id) }
        try #require(try Self.facts(b).lastReplyEvent > 0)
      }

      #expect(try Self.facts(b).lastReply == Self.question)
    }
  }

  /// The session has no reply when the read starts, and the store gives the Stop no id.
  @Test func aRejectedStopDuringTheReadKeepsItsReply() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start."))
      try #require(try Self.facts(b).lastReplyEvent <= 0)
      try b.addToRollout([Self.said("Older text.", at: .minuteAgo)])

      try b.readRollout {
        try b.h.home.blockWrites(to: "events")
        b.service.queue.sync {
          _ = b.service.record(id, "Stop", ["last_assistant_message": .string(Self.question)])
        }
      }

      #expect(try Self.facts(b).lastReply == Self.question)
    }
  }

  /// The host's clock is two minutes behind, so its prompt from a minute before the card came a minute after the card.
  @Test func aPromptOfAHostWhoseClockIsBehindEndsTheCard() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start.", at: .minuteAgo))
      try Self.writeCard(b)
      let known = b.service.queue.sync { b.service.knownReply(b.service.entries[id]!) }
      let card = try #require(known.card)
      try b.addToRollout([Self.said("Pushed.", at: .minuteAgo)])
      let rollout = CodexRollout(path: b.rolloutPath, machine: b.service.mac.machine)
      let tail = rollout.tail()

      #expect(known.endedCard(tail, in: rollout, offset: 0) == nil)
      #expect(known.endedCard(tail, in: rollout, offset: 120_000) == card.id)
    }
  }

  /// The line that was cut off can hold anything, so the prompt after it doesn't show that the card's turn ended.
  @Test func aRolloutWithAnUnreadableLineKeepsTheCard() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start.", at: .minuteAgo))
      try Self.writeCard(b)

      try b.readRollout(adding: [
        "{\"cut\n", Self.asked(), Self.said(Self.question),
      ])

      #expect(try Self.facts(b).lastReply == Self.question)
      #expect(try Self.facts(b).sessionSummary != nil)
    }
  }

  /// The next turn's question reaches the rollout after the Stop and before the read of the same tick.
  @Test(arguments: ["stored", "waits for the store", "dropped"])
  func aQuestionWrittenAfterTheStopOfTheSameReadShows(_ stop: String) throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start."))

      try b.readRollout {
        if stop != "stored" { try b.h.home.blockWrites(to: "events") }
        b.service.queue.sync { _ = b.service.record(id, "Stop", ["last_assistant_message": "Pushed."]) }
        if stop == "dropped" { b.service.queue.sync { b.service.entries[id]?.unstoredReplies = [] } }
        usleep(5_000)
        try b.addToRollout([Self.asked(), Self.said(Self.question)])
      }

      #expect(try Self.facts(b).lastReply == Self.question)
    }
  }

  /// The two Stops have the same text, and the store rejects both.
  @Test func aRejectedStopThatRepeatsTheReplyBeforeTheReadCounts() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start."))
      try b.h.home.blockWrites(to: "events")
      let stop = {
        b.service.queue.sync { _ = b.service.record(id, "Stop", ["last_assistant_message": .string("Pushed.")]) }
      }
      stop()
      try b.addToRollout([Self.said("Still working.", at: .minuteAgo)])

      try b.readRollout { stop() }

      #expect(try Self.facts(b).lastReply == "Pushed.")
    }
  }

  /// The hook of the Stop came late, so its event got the time of the session's last event.
  @Test func aLateStopCountsFromTheTimeThatItRan() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start."))
      let ran = nowMs() - 10_000

      try b.readRollout {
        b.service.queue.sync {
          _ = b.service.record(
            id, "Stop",
            ["last_assistant_message": "Pushed.", Event.raisedFromKey: .number(Double(ran - 60_000))])
        }
        try b.addToRollout([Self.said(Self.question, at: .minuteAgo)])
      }

      #expect(try Self.facts(b).lastReply == Self.question)
    }
  }

  /// A host's clock is two minutes behind, and a Stop arrived during the read of its transcript.
  @Test(arguments: [(-1_000, false), (0, false), (1_000, true)] as [(Int64, Bool)])
  func aHostsReplyCountsOnlyWhenItIsNewerThanTheStop(_ later: Int64, _ counts: Bool) throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start."))
      b.service.queue.sync {
        let known = b.service.knownReply(b.service.entries[id]!)
        let stop = b.service.record(id, "Stop", ["last_assistant_message": "Pushed."])
        let written = stop.t - 120_000 + later
        let tail = TranscriptTail(
          lastReply: Self.question, lastReplyAt: written, lastActivity: written, hasReplies: true)

        b.service.applyTail(tail, to: id, offset: 120_000, known: known)

        #expect(b.service.entries[id]?.facts.lastReply == (counts ? Self.question : "Pushed."))
      }
    }
  }

  /// Only a dated prompt between the card and the reply shows that another turn wrote the reply.
  @Test(
    arguments: [
      ("a prompt after the reply", nil, .now, .now), ("a prompt without a time", RolloutTime.none, .next, nil),
      ("a prompt from before the card", .minuteAgo, .next, nil), ("a reply without a time", .now, .none, nil),
    ] as [(String, RolloutTime?, RolloutTime, RolloutTime?)])
  private func aReplyWithoutAPromptSinceTheCardKeepsTheCard(
    _ name: String, _ before: RolloutTime?, _ reply: RolloutTime, _ after: RolloutTime?
  ) throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start.", at: .minuteAgo))
      try Self.writeCard(b)

      if let before { try b.addToRollout([Self.asked(at: before)]) }
      try b.addToRollout([Self.said("See the plan.", at: reply)])
      usleep(3_000)
      if let after { try b.addToRollout([Self.asked(at: after)]) }
      b.service.followCodexRollouts()

      #expect(try Self.facts(b).lastReply == "See the plan.")
      #expect(try Self.facts(b).sessionSummary != nil)
    }
  }

  @Test func theCardsOwnTurnKeepsItAndTheNextTurnsReplyDropsIt() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start.", at: .minuteAgo))
      try Self.writeCard(b)

      for text in ["One more check.", "Done. See the card."] {
        try b.readRollout(adding: [Self.said(text)])
        #expect(try Self.facts(b).lastReply == text)
        #expect(try Self.facts(b).sessionSummary != nil, "\(text)")
      }

      try b.readRollout(adding: [Self.asked(), Self.said(Self.question)])
      #expect(try Self.facts(b).lastReply == Self.question)
      #expect(try Self.facts(b).sessionSummary == nil)
    }
  }

  /// The read found a prompt after the first card, and the session wrote another card before sbd applied the read.
  @Test func aCardWrittenDuringTheReadStays() throws {
    try withSleepingChild { child in
      let b = try PasteBench.hookless(child, rollout: rolloutTurn("Start.", at: .minuteAgo))
      try Self.writeCard(b)
      try b.addToRollout([Self.asked(), Self.said(Self.question)])

      try b.readRollout { try Self.writeCard(b) }

      #expect(try Self.facts(b).lastReply == Self.question)
      #expect(try Self.facts(b).sessionSummary != nil)
    }
  }
}
