import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

// These tests never move `Clock`, because it is global to the test process.

private let id = "s1"
/// A message that Claude Code delivers from another session. `SessionFacts.prompts` leaves it out.
private let peerMessage = #"<cross-session-message from="sxyz12">Can you rebase on main?</cross-session-message>"#

/// One hook of the session's claude, or an event that sbd records itself.
enum SelfRemovalStep: Sendable {
  case hook(String, [String: JSON])
  case event(String, JSON)

  static func prompt(_ text: String, _ promptId: String) -> SelfRemovalStep {
    .hook("UserPromptSubmit", ["prompt": .string(text), "prompt_id": .string(promptId)])
  }

  static func stop(_ promptId: String) -> SelfRemovalStep { .hook("Stop", ["prompt_id": .string(promptId)]) }

  /// Makes the step reach the session "s1" of `service`.
  func reach(_ service: Service) throws {
    try service.queue.sync {
      switch self {
      case .hook(let kind, let fields):
        let payload = fields.merging(["hook_event_name": .string(kind), "session_id": "c-s1"]) { $1 }
        _ = try service.hook(["session": .string(id), "payload": .object(payload)])
      case .event(let kind, let data):
        _ = service.record(id, kind, data)
      }
    }
  }

  /// The Stop of the latest prompt once this step has arrived, so the Stop itself drops nothing.
  var stopOfTheLatestPrompt: SelfRemovalStep {
    if case .hook("UserPromptSubmit", let fields) = self, let prompt = fields["prompt_id"]?.string {
      return .stop(prompt)
    }
    return .stop("p1")
  }
}

private func queued(_ text: String, by author: String?) -> Service.QueuedMessage {
  Service.QueuedMessage(
    text: text, sent: author.map { Event(session: id, t: 1, kind: "sent", data: ["by": .string($0)]) })
}

/// An idle or working session "s1" whose first prompt, "p1", arrived. The `hold-removal` gate is closed, so the job
/// never gets to the checks and the stop.
private final class Bench {
  let h: FailedRemovalHarness
  var service: Service { h.service }

  /// `turn` holds the fields that name the first prompt's turn. The session asks during that turn, which clears the
  /// reason that every session starts with.
  init(
    slot: Bool = true, branch: Bool = false, remoteBranch: Bool = false, turn: [String: JSON] = ["prompt_id": "p1"]
  ) throws {
    h = try FailedRemovalHarness(config: ["testClock": true])
    FileManager.default.createFile(atPath: "\(h.home.path)/hold-removal", contents: nil)
    var s = Session(id: id, name: "self", cwd: try h.folder(), claudeSessionId: "c-\(id)", created: 5)
    s.started = true
    try h.add(s)
    try send(.hook("SessionStart", ["source": "startup"]))
    try send(.hook("UserPromptSubmit", turn.merging(["prompt": "Remove yourself."]) { $1 }))
    try service.queue.sync {
      _ = service.beginRemovalRequest(id)
      guard slot else { return }
      try service.setAtTurnEnd(
        id, .removal(.init(branch: branch, remoteBranch: remoteBranch, prompts: 1), requested: nowMs()))
    }
  }

  func send(_ step: SelfRemovalStep) throws { try step.reach(service) }

  /// An idle session whose first turn ended, with `removal` stored.
  convenience init(idleWith removal: Removal) throws {
    try self.init(slot: false)
    try send(.stop("p1"))
    change { $0.session.removal = removal }
  }

  /// A session whose request to remove itself got as far as `phase`.
  convenience init(at phase: RemovalPhase) throws {
    switch phase {
    case .checks:
      try self.init(slot: false)
      service.queue.sync {
        service.removing = [id]
        _ = service.beginRemovalRequest(id)
      }
    case .slot: try self.init()
    case .queued: try self.init(idleWith: storedRemoval())
    case .running: try self.init(idleWith: storedRemoval(.running))
    case .stopped:
      try self.init(idleWith: storedRemoval(.running))
      #expect(try reachStop(settlesAStopItMayMake: false))
    }
  }

  func request(_ op: String, _ extra: [String: JSON] = [:]) -> Response {
    service.handleOnLargeStack(Request(op: op, args: .object(extra.merging(["session": .string(id)]) { $1 })))
  }

  func joinProject() {
    service.queue.sync {
      service.groups["g"] = SessionGroup(id: "g", name: "G", created: 0)
      service.entries[id]?.session.group = "g"
    }
  }

  func perform(_ act: SelfRemovalAct) throws {
    switch act {
    case .resumeWithAMessage: _ = request("resume", ["message": "Keep going."])
    case .resumeWithoutAMessage: _ = request("resume")
    case .keep, .retry:
      // Keep and Retry show for a delete that failed earlier.
      if h.removal() == nil { change { $0.session.removal = storedRemoval(.failed, prompts: nil) } }
      _ = request(act == .keep ? "rm-keep" : "rm-retry")
    case .theUsersMessage:
      _ = request("send", ["text": "<task-notification>build failed</task-notification> Keep the session."])
    case .anotherSessionsMessage: _ = request("send", ["text": "Can you rebase?", "by": "claude"])
    case .aConfirmedProjectMessage:
      joinProject()
      _ = service.handleOnLargeStack(
        Request(
          op: "send-group",
          args: ["group": "g", "text": "Stay available this week.", "confirmed": true, "targets": [.string(id)]]))
    case .sbdsOwnMessage:
      service.queue.sync { _ = try? service.deliver(id, "Your PR merged.", by: .sbd, trigger: .merge) }
    case .open: _ = request("open")
    case .startNow: _ = request("live-next")
    case .aPause: _ = request("pause")
    case .itsOwnPause: _ = request("pause", ["from": .string(id), "by": "claude", "reason": "Wait for the deploy."])
    case .aPauseWithABadCondition: #expect(!request("pause", ["until": "someday maybe"]).ok)
    case .aPauseUntilAnUnreadableSlackReply:
      let thread: JSON = "https://example.slack.com/archives/C0EXAMPLE01/p1794965000000100"
      #expect(!request("pause", ["until": thread, "reason": "Wait for a reply."]).ok)
    case .aProjectPause:
      joinProject()
      _ = service.handleOnLargeStack(Request(op: "pause", args: ["group": "g"]))
    case .anAnswerToItsCard:
      try send(.hook("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "ls"]]))
      let card = try #require(service.queue.sync { service.entries[id]?.facts.cards.first?.id })
      _ = request("answer", ["card": .number(Double(card)), "behavior": "allow"])
    case .aDelayedPaste: change { $0.pastesOpen = 1 }
    case .aDelayedBuiltIn:
      change {
        $0.pastesOpen = 1
        $0.inFlight = Service.InFlight(nowMs() - Service.inFlightMs - 1, startsTurn: false)
      }
    default: try send(try #require(act.step))
    }
  }

  /// Whether the session's own request then removes it. The request's checks end, the turn ends with `turnEnd`, the
  /// tick hands the removal over, the job asks whether it may stop the session, and it asks again before the folder
  /// goes.
  func ownRemovalGoesAhead(from phase: RemovalPhase, turnEnd: SelfRemovalStep = .stop("p1")) throws -> Bool {
    if phase == .checks {
      defer { service.queue.sync { service.removing = [] } }
      do {
        try service.queue.sync {
          try service.storeSelfRemoval(id, .init(branch: false, remoteBranch: false, prompts: 1))
        }
      } catch {
        return false
      }
    }
    if phase != .stopped {
      try send(turnEnd)
      apply()
    }
    guard jobHoldsOwnRemoval else { return false }
    if phase != .stopped, try !reachStop(settlesAStopItMayMake: false) { return false }
    // The job asks once more in the block that moves the folder, and before it deletes one in place.
    return jobHoldsOwnRemoval
      && service.queue.sync {
        if (try? service.requireStillRemovable(service.entries[id]!.session)) != nil { return true }
        // The job drops a removal that fails after something cancelled it.
        _ = service.dropCancelledSelfRemoval(id)
        return false
      }
  }

  private var jobHoldsOwnRemoval: Bool { h.removal().map { $0.selfRequest != nil && $0.holdsSession } == true }

  /// Does what the job does at its stop: asks whether it may stop the session, then settles the removal. The job
  /// settles only a removal that it may not stop for, so a caller that goes on to the next step says so.
  func reachStop(settlesAStopItMayMake: Bool = true) throws -> Bool {
    try service.queue.sync {
      let entry = try #require(service.entries[id])
      let removal = try #require(entry.session.removal)
      let mayStop = service.selfRemovalMayStop(entry, prompts: 1)
      if !mayStop || settlesAStopItMayMake { service.settleSelfRemoval(id, removal) }
      return mayStop
    }
  }

  func apply() { service.queue.sync { service.applyAtTurnEnd(id, now: nowMs()) } }

  /// Makes the snapshot show the process as the session's claude in a live pane.
  func runs(_ claude: Process) {
    let pid = Int(claude.processIdentifier)
    service.queue.sync {
      service.mac.snapshot.panes[service.paneName(id, .claude)] = live(pid)
      service.mac.snapshot.claudePids[id] = pid
    }
  }

  func change(_ body: (inout Service.Entry) -> Void) { service.queue.sync { body(&service.entries[id]!) } }

  /// Does what `sb rm` does for a caller inside the session: it reads the prompt count, the events arrive while the
  /// request's git checks run off the state queue, and it then stores the removal. It throws the refusal.
  func request(during steps: [SelfRemovalStep] = []) throws {
    let prompts = service.queue.sync {
      service.removing = [id]
      return service.beginRemovalRequest(id)
    }
    defer { service.queue.sync { service.removing = [] } }
    for step in steps { try send(step) }
    try service.queue.sync {
      try service.storeSelfRemoval(id, .init(branch: false, remoteBranch: false, prompts: prompts))
    }
  }

  var asked: TurnEndAction.SelfRemoval? { h.session()?.atTurnEnd?.value.removal }

  /// It reads on the state queue, because the removal job can use the store at the same time.
  func cancellations() throws -> [Event] {
    try service.queue.sync { try service.store.events(session: id, kinds: ["turn-end-cancelled"]) }
  }
}

private func storedRemoval(
  _ state: Removal.State = .queued, remoteBranch: Bool = false, prompts: Int? = 1
) -> Removal {
  var removal = Removal(
    requested: 1_000, notBefore: 1_000, worktree: true, branch: false, remoteBranch: remoteBranch, resolve: [],
    prompts: prompts)
  removal.state = state
  return removal
}

/// How far the session's request to remove itself got.
enum RemovalPhase: String, CaseIterable, Sendable, CustomTestStringConvertible {
  /// The request's git checks run, and sbd has stored nothing.
  case checks
  /// The request waits in the turn-end slot.
  case slot
  /// The job has the removal in its queue.
  case queued
  /// The job runs the removal and hasn't stopped the session.
  case running
  /// The job stopped the session, and hasn't moved its folder to the trash or deleted it in place.
  case stopped
}

/// Something that reaches the session after it asked to remove itself: an act that shows that the session is wanted,
/// or a message that sbd still holds for it.
enum SelfRemovalAct: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case resumeWithAMessage
  case resumeWithoutAMessage
  /// `sb open`, or a key in the terminal of a stopped session.
  case open
  /// The app's Start Now.
  case startNow
  case aPause
  /// It comes from the session's own Claude, or from the user in the session's shell pane.
  case itsOwnPause
  case aPauseWithABadCondition
  /// sbd's Slack poll is off, so the request fails before it reaches the pause.
  case aPauseUntilAnUnreadableSlackReply
  case aProjectPause
  case anAnswerToItsCard
  case keep
  case retry
  /// Its text reads as a job's report.
  case theUsersMessage
  case anotherSessionsMessage
  /// Claude Code delivers it, so sbd sees only the prompt.
  case anotherSessionsPrompt
  /// The user confirmed it for the session's project.
  case aConfirmedProjectMessage
  case sbdsOwnMessage
  case aTypedPrompt
  case aJobsReportTurn
  /// Claude Code sends no hook for Escape, so the tick's idle check finds it.
  case escape
  case interrupt
  case aStopOfAnUnseenTurn
  /// `/clear` in the terminal starts another conversation.
  case aTypedClear
  case aTypedResume
  /// The message left sbd's queue, and an unrelated prompt cleared `inFlight` before the paste ran.
  case aDelayedPaste
  /// A built-in command starts no turn, so nothing but the paste's end confirms it.
  case aDelayedBuiltIn

  /// Every act in every phase. No paste begins after the job stopped the session, because `deliver` refuses the
  /// message.
  static let rows: [(SelfRemovalAct, RemovalPhase)] = allCases.flatMap { act in
    RemovalPhase.allCases.filter { !(act.isPaste && $0 == .stopped) }.map { (act, $0) }
  }

  var isPaste: Bool { self == .aDelayedPaste || self == .aDelayedBuiltIn }

  /// The hook or the event that the act reaches sbd as, or nil for a request, a message, and a paste.
  var step: SelfRemovalStep? {
    switch self {
    case .anotherSessionsPrompt: .prompt(peerMessage, "p2")
    case .aTypedPrompt: .prompt("Wait, one more thing.", "p2")
    case .aJobsReportTurn: .prompt("<task-notification>done</task-notification>", "p2")
    case .escape: .event("idle", [:])
    case .interrupt: .hook("Interrupt", [:])
    case .aStopOfAnUnseenTurn: .stop("p2")
    case .aTypedClear: .hook("SessionStart", ["source": "clear"])
    case .aTypedResume: .hook("SessionStart", ["source": "resume"])
    default: nil
    }
  }
}

/// How a paste ends.
enum PasteExit: String, CaseIterable, Sendable, CustomTestStringConvertible {
  /// claude's prompt box doesn't show empty, so the message goes back to the queue.
  case heldForThePromptBox
  /// The log lacks the message's `sent` event.
  case dropped
  /// tmux refuses the paste, so the message goes back to the queue.
  case failed
  case delivered
  /// The store's transaction around the send kept none of its writes, and sbd restores the session's state.
  case rolledBack

  var requeues: Bool { self == .heldForThePromptBox || self == .failed }
}

/// What came before the request in a turn where nothing reaches the session after it.
enum QuietTurn: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case nothingElse
  /// No UserPromptSubmit ever confirms the built-in command, so `inFlight` stays.
  case aLaunchWithCompactEarlier
  case aStoppedAgent
  /// `/compact` keeps the conversation.
  case aCompactInTheTerminal
  /// What the job's own stop makes the agent and sbd report.
  case theJobsOwnStop
  /// The app reads the terminals to show the session, and opens it with them.
  case theAppShowsTheSession
}

/// Which stored form of a removal a restart finds.
enum StoredSelfRemoval: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case atTurnEnd
  case queued
  case running
  /// An earlier run stopped claude and moved the folder, so the job has to finish it.
  case runningInTheTrash
  case failed
  /// A removal that the user queued has no `prompts`.
  case theUsersOwn

  /// What a restart leaves of it.
  var afterRestart: AfterRestart {
    switch self {
    case .atTurnEnd, .queued: .dropped
    case .running, .failed: .failed
    case .runningInTheTrash, .theUsersOwn: .held
    }
  }
}

enum AfterRestart: Sendable {
  case dropped
  /// It shows in Needs you with Retry and Keep.
  case failed
  /// The job still holds the session.
  case held
}

/// How the turn that ran across a restart of sbd ends.
enum TurnEndAfterRestart: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case stopOfTheLatestPrompt
  /// An older Claude names no turn, so the Stop of a later turn reads like the Stop of the turn that asked.
  case stopThatNamesNoTurn
  case apiError
  /// The report's turn starts before the next tick, and its Stop names the latest prompt in the log.
  case apiErrorThenAJobsReport
  case exit
}

/// What sbd's log says about the session's claude when sbd stops.
enum ClaudeAtRestart: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case inTheTurnThatAsked
  case idle
  case exited
}

/// Something that must keep a self-removal from starting after the turn ended.
enum RemovalBlocker: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case starting
  case merging
  case beingDeleted
  /// claude is stopped, so the message waits for the launch that the tick starts.
  case queuedMessage
  /// `sb open` at the live cap queues a start that has no message.
  case queuedStart

  fileprivate func set(_ on: Bool, _ b: Bench) {
    let ids: Set<String> = on ? [id] : []
    b.service.queue.sync {
      switch self {
      case .starting: b.service.starting = ids
      case .merging: b.service.merging = ids
      case .beingDeleted: b.service.removing = ids
      case .queuedMessage:
        b.service.entries[id]!.pending = on ? [Service.QueuedMessage(text: "Fix the lint error.")] : []
      case .queuedStart: b.service.entries[id]!.queuedSince = on ? 1 : nil
      }
    }
  }
}

/// A self-removal waits in the session's slot, then in the removal job. Each test shows that sbd drops it, holds it
/// back, or hands it over.
@Suite struct TurnEndRemovalServiceTests {
  // MARK: Handing over

  @Test(arguments: [(true, false), (false, true)])
  func theRemovalIsQueuedOnlyOnceTheTurnEnds(branch: Bool, remoteBranch: Bool) throws {
    let b = try Bench(branch: branch, remoteBranch: remoteBranch)

    b.apply()
    #expect(b.h.removal() == nil)
    #expect(b.asked != nil)
    try b.send(.stop("p1"))
    b.apply()

    let removal = try #require(b.h.removal())
    #expect(removal.worktree && removal.branch == branch && removal.remoteBranch == remoteBranch)
    #expect(removal.prompts == 1)
    #expect(removal.resolve.isEmpty)
    #expect(b.asked == nil)
    #expect(try b.h.stored()?.atTurnEnd == nil)
  }

  @Test(arguments: RemovalBlocker.allCases)
  func aBlockerHoldsTheRemovalBackUntilItGoes(_ blocker: RemovalBlocker) throws {
    let b = try Bench()
    try b.send(.stop("p1"))
    blocker.set(true, b)

    b.apply()
    #expect(b.h.removal() == nil)
    #expect(b.asked != nil)
    blocker.set(false, b)
    b.apply()

    #expect(b.h.removal()?.prompts == 1)
  }

  // MARK: Dropping

  static let drops: [Named<SelfRemovalStep>] = [
    Named("a user's prompt", .prompt("Wait, one more thing.", "p2")),
    Named("another session's message", .prompt(peerMessage, "p2")),
    Named("Escape, found by the idle check", .event("idle", [:])),
    Named("Interrupt", .hook("Interrupt", [:])),
    Named("a Stop of a turn whose prompt sbd never saw", .stop("p2")),
    Named(
      "the user's message that reads as a job's report",
      .event(
        "sent", ["text": "<task-notification>build failed</task-notification> Keep the session.", "by": "you"])),
    Named("another session's message through sbd", .event("sent", ["text": "Can you rebase?", "by": "claude"])),
    Named("a job's report", .prompt("<task-notification>done</task-notification>", "p2")),
    Named(
      "sbd's own message, or a project message that the user confirmed",
      .event("sent", ["text": "Your PR merged.", "by": "sbd"])),
    Named("a launch of the agent", .event("resumed", ["trigger": "open"])),
  ]

  // MARK: Every act in every phase

  /// Each message, open, start, pause, and answer goes through the request that a client sends, so the row also
  /// covers a request that sbd refuses before it records an event. The bench's agent is stopped.
  @Test(arguments: SelfRemovalAct.rows)
  func nothingRemovesTheSessionAfter(_ act: SelfRemovalAct, in phase: RemovalPhase) throws {
    let b = try Bench(at: phase)

    try b.perform(act)

    #expect(try !b.ownRemovalGoesAhead(from: phase, turnEnd: act.step?.stopOfTheLatestPrompt ?? .stop("p1")))
    let session = try #require(b.h.session())
    #expect(session.removal?.selfRequest == nil || session.removal?.holdsSession == false)
  }

  /// A request that sbd refuses, and whether it still ends the removal.
  static let refusedRequests: [Named<(String, JSON, Bool)>] = [
    Named(
      "a message with an image that sbd can't read",
      ("send", ["session": .string(id), "text": "See this.", "images": [["name": "a.png", "data": "!"]]], true)),
    Named("an answer to a closed card", ("answer", ["session": .string(id), "card": 99, "behavior": "allow"], true)),
    Named("a choice on an item that is gone", ("choose", ["session": .string(id), "option": "1", "ref": "old"], true)),
    Named(
      "a question about a decision", ("decision-ask", ["session": .string(id), "number": 1, "text": "Why?"], true)),
    Named("answers to decisions", ("decision-submit", ["session": .string(id), "ref": "old"], true)),
    Named("answers sent again", ("decision-resend", ["session": .string(id), "ref": "old"], true)),
    Named("a resume with two texts", ("resume", ["session": .string(id), "message": "a", "prompt": "b"], true)),
    Named(
      "a project message whose sessions changed",
      (
        "send-group", ["group": "g", "text": "Hi", "confirmed": true, "targets": [.string(id), "gone"]], true
      )),
    Named(
      "an answer that names the session as a project is named",
      ("answer", ["session": "self", "card": 99, "behavior": "allow"], true)),
    Named("a project pause with a bad condition", ("pause", ["group": "g", "until": "someday maybe"], true)),
    Named(
      "a project pause until a Slack reply that sbd can't read",
      ("pause", ["group": "g", "until": "https://example.slack.com/archives/C0EXAMPLE01/p1794965000000100"], true)),
    Named(
      "a project message that Claude says is confirmed",
      (
        "send-group",
        ["group": "g", "text": "Hi", "confirmed": true, "by": "claude", "targets": [.string(id), "gone"]], false
      )),
    Named(
      "a pause from a project that the session isn't in",
      ("pause", ["session": .string(id), "scope": "other"], false)),
    Named(
      "a resume from a project that the session isn't in",
      ("resume", ["session": .string(id), "scope": "other"], false)),
    Named("a project resume with two texts", ("resume", ["group": "g", "message": "a", "prompt": "b"], false)),
    Named("a message to no session", ("send", ["session": "nobody", "text": "Hi"], false)),
    Named("a note without text", ("note", ["session": .string(id)], false)),
  ]

  @Test(arguments: refusedRequests, RemovalPhase.allCases)
  func aRefusedRequestCancelsTheRemovalOnlyWhenItWantsTheSession(
    _ request: Named<(String, JSON, Bool)>, in phase: RemovalPhase
  ) throws {
    let (op, args, cancels) = request.value
    let b = try Bench(at: phase)
    b.joinProject()
    b.service.queue.sync {
      b.service.groups["other"] = SessionGroup(id: "other", name: "Other", created: 0)
      b.service.groups["same"] = SessionGroup(id: "same", name: "self", created: 0)
    }

    let response = b.service.handleOnLargeStack(Request(op: op, args: args))

    #expect(!response.ok)
    #expect(try b.ownRemovalGoesAhead(from: phase) == !cancels)
  }

  /// Another session's card holds the message, and the session is one of its targets.
  @Test(arguments: [(true, "allow"), (false, "allow"), (true, "deny")], RemovalPhase.allCases)
  func aRefusedApprovalOfAProjectMessageCancelsTheRemoval(
    _ answer: (expired: Bool, behavior: String), in phase: RemovalPhase
  ) throws {
    let b = try Bench(at: phase)
    b.joinProject()
    try b.h.add(Session(id: "s2", name: "sender", cwd: try b.h.folder("s2"), claudeSessionId: "c-s2", created: 6))
    let message = GroupMessage(
      group: "g", groupName: "G", text: "Stay available.", targets: [.init(id: id, name: "self")],
      expires: nowMs() + (answer.expired ? -1_000 : 600_000))
    let card = try b.service.queue.sync { b.service.record("s2", "send_pending", try JSON(encoding: message)).id }

    // An allow takes one extra, so sbd refuses the message that hasn't expired.
    let extras: [String: JSON] = answer.expired ? [:] : ["always": true, "autoMode": true]
    let response = b.service.handleOnLargeStack(
      Request(
        op: "answer",
        args: .object(
          extras.merging([
            "session": "s2", "card": .number(Double(card)), "behavior": .string(answer.behavior),
          ]) { $1 })))

    #expect(!response.ok)
    #expect(try b.ownRemovalGoesAhead(from: phase) == (answer.behavior == "deny"))
  }

  /// The last two rows name another session or none. An approved project message names only its card, so the
  /// request's fields don't show which sessions the user wants.
  static let unreadRequests: [Named<(String, JSON)>] = [
    Named("send", ("send", ["session": .string(id), "text": "Keep the session."])),
    Named("choose", ("choose", ["session": .string(id), "option": "1"])),
    Named("a project resume", ("resume", ["group": "g"])),
    Named("an answer to another session's card", ("answer", ["session": "s2", "card": 1, "behavior": "allow"])),
    Named("a request without a session", ("restore", [:])),
  ]

  /// Under load, sbd can fail to read the sender's processes. Only the app gets that refusal, so the user sent it.
  @Test(arguments: unreadRequests, RemovalPhase.allCases)
  func aRequestWhoseSenderSbdCannotReadCancelsTheRemoval(
    _ request: Named<(String, JSON)>, in phase: RemovalPhase
  ) throws {
    let (op, args) = request.value
    let b = try Bench(at: phase)
    b.joinProject()
    let folder = try AppFolder()
    defer { folder.remove() }
    let token = try ownAuditToken()
    b.service.appCode = FakeAppCode(appPath: folder.app, paths: [(token, folder.app)])

    let response = b.service.handleOnLargeStack(
      Request(op: op, args: args), caller: .client(pid: nil, auditToken: token))

    #expect(response.error == Service.unreadPlaceRefusal)
    #expect(try !b.ownRemovalGoesAhead(from: phase))
  }

  @Test(arguments: QuietTurn.allCases, RemovalPhase.allCases)
  func theRemovalGoesAheadWhenNothingReachedTheSession(_ turn: QuietTurn, in phase: RemovalPhase) throws {
    let b = try Bench(at: phase)
    switch turn {
    case .nothingElse: break
    case .aLaunchWithCompactEarlier:
      b.change { $0.inFlight = Service.InFlight(nowMs() - Service.inFlightMs - 1, startsTurn: false) }
    case .aStoppedAgent: try b.send(.event("exited", [:]))
    case .aCompactInTheTerminal: try b.send(.hook("SessionStart", ["source": "compact"]))
    case .theJobsOwnStop:
      try b.send(.hook("SessionEnd", ["reason": "other"]))
      try b.send(.event("stopped", ["reason": "removal"]))
      try b.send(.event("exited", [:]))
    case .theAppShowsTheSession:
      _ = b.request("terminals", ["launch": false])
      // The bench's agent is stopped, and an open starts a stopped agent whose request waits in the slot.
      if phase != .slot { _ = b.request("open", ["terminals": true]) }
    }

    #expect(try b.ownRemovalGoesAhead(from: phase))
    #expect(try b.cancellations().isEmpty)
  }

  /// The count that keeps a removal back while a paste is open must come back to 0 on every exit of the paste.
  @Test(arguments: PasteExit.allCases)
  func thePasteCountReturnsToZero(after exit: PasteExit) throws {
    let h = try FailedRemovalHarness(config: exit == .failed ? ["tmux": "/usr/bin/false"] : [:])
    var s = Session(id: id, name: "self", cwd: try h.folder(), claudeSessionId: "c-\(id)", created: 5)
    s.started = true
    // sbd reads no prompt box for Codex, so the paste gets past it.
    if exit != .heldForThePromptBox { s.agent = .codex }
    try h.add(s)
    let service = h.service
    service.showLivePane(id)

    try service.queue.sync {
      let before = service.entries[id]
      let sent =
        exit == .dropped
        ? Event(session: id, t: 1, kind: "sent", data: ["text": "hi"])
        : try service.recordSent(id, "hi", .pasted, by: .you, from: nil)
      service.paste(id, Service.QueuedMessage(text: "hi", sent: sent))
      #expect(service.entries[id]?.pastesOpen == 1)
      if exit == .rolledBack { service.restoreEntry(id, to: before) }
    }
    service.pasteQueue.sync {}

    let (open, pending) = service.queue.sync { (service.entries[id]?.pastesOpen, service.entries[id]?.pending.count) }
    #expect(open == 0)
    #expect(pending == (exit.requeues ? 1 : 0))
  }

  /// The rollback of a decision's send puts the session's state back. The attempt to send still cancels a removal.
  @Test(arguments: [RemovalPhase.slot, .queued, .running])
  func aSendThatTheStoreRolledBackStillCancelsTheRemoval(in phase: RemovalPhase) throws {
    let b = try Bench(at: phase)

    b.service.queue.sync { b.service.restoreEntry(id, to: b.service.entries[id]) }

    #expect(try !b.ownRemovalGoesAhead(from: phase))
  }

  /// A pause already waits in the slot, so `resume` has that to cancel and takes another branch.
  @Test(arguments: [false, true])
  func aResumeDuringTheRequestsChecksRefusesTheRequest(pauseStored: Bool) throws {
    let b = try Bench(at: .checks)
    if pauseStored {
      try b.service.queue.sync { try b.service.setAtTurnEnd(id, .pause(Pause(by: .claude, since: 5), requested: 5)) }
    }

    _ = b.request("resume")

    #expect(try !b.ownRemovalGoesAhead(from: .checks))
    #expect(b.asked == nil)
    #expect(try b.cancellations().count == (pauseStored ? 1 : 0))
    #expect(throws: Never.self) { try b.request() }
  }

  @Test(arguments: Self.drops)
  func anEventDropsTheRequest(_ drop: Named<SelfRemovalStep>) throws {
    let b = try Bench()

    try b.send(drop.value)

    #expect(b.asked == nil)
    #expect(try b.h.stored()?.atTurnEnd == nil)
    let cancelled = try b.cancellations()
    #expect(cancelled.count == 1)
    #expect(cancelled.first?.data["action"]?.string?.isEmpty == false)
    #expect(cancelled.first?.data["reason"]?.string?.isEmpty == false)
    try b.send(.stop("p1"))
    try b.send(.stop("p2"))
    b.apply()
    #expect(b.h.removal() == nil)
  }

  /// Nothing arrived since the request, so the job may stop the session. A stop that the job skips waits again.
  @Test func theJobMayStopAnIdleSessionAndASkippedStopWaitsAgain() throws {
    let b = try Bench(idleWith: storedRemoval(.running, remoteBranch: true))

    #expect(try b.reachStop())

    #expect(b.h.removal() == nil)
    #expect(b.asked == .init(branch: false, remoteBranch: true, prompts: 1))
  }

  /// The job has the removal in its queue and hasn't taken it.
  @Test(arguments: Self.drops)
  func anEventDropsAQueuedRemoval(_ drop: Named<SelfRemovalStep>) throws {
    let b = try Bench(idleWith: storedRemoval())

    try b.send(drop.value)

    #expect(b.h.removal() == nil)
    #expect(b.asked == nil)
    #expect(try b.cancellations().count == 1)
  }

  /// The job runs the checks and hasn't stopped claude. Escape and an unseen prompt leave the prompt count as it was.
  @Test(arguments: Self.drops)
  func anEventKeepsTheJobFromStoppingTheSession(_ drop: Named<SelfRemovalStep>) throws {
    let b = try Bench(idleWith: storedRemoval(.running))

    try b.send(drop.value)
    try b.send(drop.value.stopOfTheLatestPrompt)

    #expect(try !b.reachStop())
    #expect(b.h.removal() == nil)
    #expect(b.asked == nil)
    #expect(try b.cancellations().count == 1)
  }

  /// The removal waits in the job's queue behind another session's.
  @Test func resumeCancelsAQueuedRemoval() throws {
    let b = try Bench(idleWith: storedRemoval())

    let r = b.request("resume")

    #expect(r.ok, Comment(rawValue: r.error ?? ""))
    #expect(b.h.removal() == nil)
    #expect(try b.h.stored()?.removal == nil)
    #expect(try b.cancellations().count == 1)
  }

  /// The job already runs one removal, and the user queued the other, so a resume clears neither.
  @Test(arguments: [storedRemoval(.running), storedRemoval(prompts: nil)])
  func resumeLeavesARemovalThatItCannotCancel(_ removal: Removal) throws {
    let b = try Bench(idleWith: removal)

    let r = b.request("resume")

    #expect(!r.ok)
    #expect(r.error?.contains("being deleted") == true, Comment(rawValue: r.error ?? ""))
    #expect(b.h.removal() == removal)
    // The job hasn't stopped the session for its own request, so the resume still keeps it from that.
    if removal.selfRequest != nil { #expect(try !b.reachStop()) }
  }

  // MARK: Replacing

  /// A pause that kept the removal would stop claude, and the next tick would then remove the paused session.
  @Test func thePauseOfTheUserReplacesTheRemoval() throws {
    let b = try Bench()

    try b.service.queue.sync { try b.service.applyPause(id, Pause(by: .you, since: 5)) }
    try b.send(.stop("p1"))
    b.apply()

    #expect(b.asked == nil)
    #expect(b.h.removal() == nil)
    #expect(b.h.session()?.pause != nil)
    #expect(try b.cancellations().count == 1)
  }

  /// The pending pause held the messages for a resume that no longer comes.
  @Test func aRemovalThatReplacesAPendingPauseDeliversTheHeldMessages() throws {
    let b = try Bench(slot: false)

    try b.service.queue.sync {
      try b.service.setAtTurnEnd(id, .pause(Pause(by: .claude, since: 5), requested: 5))
      b.service.entries[id]!.pending = [Service.QueuedMessage(text: "Fix the lint error.")]
      let deliveries = b.service.entries[id]!.deliveryGeneration
      try b.service.setAtTurnEnd(
        id, .removal(.init(branch: false, remoteBranch: false, prompts: 1), requested: 6))
      #expect(b.service.entries[id]!.deliveryGeneration == deliveries + 1)
    }

    #expect(b.asked != nil)
    #expect(b.h.session()?.pendingPause == nil)
  }

  /// Undo clears only the user's removal, so a request that stayed would then remove the session.
  @Test func theDeleteOfTheUserReplacesTheRequest() throws {
    let b = try Bench()

    let queued = b.service.queue.sync {
      b.service.enqueueRemovals([id], scope: .work, .init(worktree: false, remoteBranch: false))
    }
    #expect(queued.queued == [id])
    #expect(b.asked == nil)
    let r = b.service.handleOnLargeStack(Request(op: "rm-cancel", args: ["sessions": [.string(id)]]))
    #expect(r.ok, Comment(rawValue: r.error ?? ""))
    try b.send(.stop("p1"))
    b.apply()

    #expect(b.h.removal() == nil)
    #expect(try b.cancellations().count == 1)
  }

  /// The user's delete failed during the turn, and the session then asked for its own removal.
  @Test(arguments: ["rm-keep", "rm-retry"])
  func theUsersChoiceAfterAFailedDeleteReplacesTheRequest(_ op: String) throws {
    let b = try Bench()
    b.change { $0.session.removal = storedRemoval(.failed, prompts: nil) }

    let r = b.request(op)

    #expect(r.ok, Comment(rawValue: r.error ?? ""))
    #expect(b.asked == nil)
    #expect(try b.cancellations().count == 1)
    guard op == "rm-keep" else { return }
    try b.send(.stop("p1"))
    b.apply()
    #expect(b.h.removal() == nil)
  }

  /// A removal without `prompts` is one that the user queued, so the session's events don't drop it here.
  @Test func aPromptLeavesTheUsersOwnQueuedRemoval() throws {
    let b = try Bench(slot: false)
    try b.send(.stop("p1"))
    let removal = storedRemoval(prompts: nil)
    b.change { $0.session.removal = removal }

    try b.send(.prompt("Wait, one more thing.", "p2"))

    #expect(b.h.removal() == removal)
    #expect(try b.cancellations().isEmpty)
  }

  /// The store can refuse the event, the cancel, or both. Nothing may go once the store works again. Escape and an
  /// unseen prompt leave the prompt count as it was, so only the reason that sbd keeps in memory stops the removal.
  @Test(arguments: Self.drops, [["sessions"], ["events"], ["sessions", "events"]])
  func aDropThatTheStoreRefusesStillStopsTheRemoval(_ drop: Named<SelfRemovalStep>, _ tables: [String]) throws {
    let b = try Bench()
    for table in tables {
      try b.h.home.blockWrites(to: table)
    }

    try b.send(drop.value)
    try b.send(drop.value.stopOfTheLatestPrompt)
    b.apply()
    #expect(b.h.removal() == nil)
    for table in tables { try b.h.home.unblockWrites(to: table) }
    b.apply()

    #expect(b.h.removal() == nil)
    #expect(b.asked == nil)
  }

  // MARK: Keeping

  static let kept: [Named<[SelfRemovalStep]>] = [
    Named(
      "a subagent's prompt",
      [
        .hook("UserPromptSubmit", ["prompt": "Look in Sources.", "prompt_id": "p9", "agent_id": "a1"]),
        .hook("SubagentStop", ["agent_id": "a1"]), .stop("p1"),
      ]),
    Named("an API error", [.hook("StopFailure", ["error": "server_error"])]),
    Named("claude's exit during the turn", [.event("exited", [:])]),
  ]

  @Test(arguments: Self.kept)
  func anEventKeepsTheRequest(_ steps: Named<[SelfRemovalStep]>) throws {
    let b = try Bench()

    for step in steps.value { try b.send(step) }

    #expect(b.asked != nil)
    #expect(try b.cancellations().isEmpty)
    b.apply()
    #expect(b.h.removal()?.prompts == 1)
  }

  @Test func aRunningSubagentHoldsTheRemovalBack() throws {
    let b = try Bench()
    try b.send(.hook("SubagentStart", ["agent_id": "a1"]))
    try b.send(.stop("p1"))

    b.apply()
    #expect(b.h.removal() == nil)
    try b.send(.hook("SubagentStop", ["agent_id": "a1"]))
    b.apply()

    #expect(b.h.removal()?.prompts == 1)
  }

  /// The subagent lost its SubagentStop or waits on a long tool call. sbd can't tell which, so the removal waits.
  @Test(arguments: [false, true])
  func aSubagentThatWentQuietStillHoldsTheRemovalBack(atTheStop: Bool) throws {
    let b = try atTheStop ? Bench(idleWith: storedRemoval(.running)) : Bench()
    try b.send(.hook("SubagentStart", ["agent_id": "a1"]))
    if !atTheStop { try b.send(.stop("p1")) }
    b.change { $0.facts.lastSubagentEvent = nowMs() - Attention.subagentQuietMs - 1 }

    if atTheStop { #expect(try !b.reachStop()) }
    b.apply()
    #expect(b.h.removal() == nil)
    #expect(b.asked != nil)
    try b.send(.hook("SubagentStop", ["agent_id": "a1"]))
    b.apply()

    #expect(b.h.removal()?.prompts == 1)
    #expect(try b.cancellations().isEmpty)
  }

  // MARK: The request's checks

  /// sbd stores the request only after its git checks, so the event finds nothing to drop.
  @Test(arguments: Self.drops)
  func anEventDuringTheRequestsChecksRefusesTheRequest(_ drop: Named<SelfRemovalStep>) throws {
    let b = try Bench(slot: false)

    #expect(throws: APIError.self) { try b.request(during: [drop.value]) }

    #expect(b.asked == nil)
    try b.send(.stop("p1"))
    try b.send(.stop("p2"))
    b.apply()
    #expect(b.h.removal() == nil)
    #expect(throws: Never.self) { try b.request() }
    #expect(b.asked != nil)
  }

  @Test(arguments: Self.kept)
  func anEventThatKeepsARequestLetsTheChecksFinish(_ steps: Named<[SelfRemovalStep]>) throws {
    let b = try Bench(slot: false)

    #expect(throws: Never.self) { try b.request(during: steps.value) }

    #expect(b.asked != nil)
  }

  /// The store kept the request that Escape dropped. A new request must not put it back in force.
  @Test func aNewRequestDoesNotReviveOneWhoseDropTheStoreRefused() throws {
    let b = try Bench()
    try b.h.home.blockWrites(to: "sessions")
    try b.send(.hook("Interrupt", [:]))
    try b.h.home.unblockWrites(to: "sessions")

    #expect(throws: APIError.self) { try b.request() }
    b.apply()

    #expect(b.asked == nil)
    #expect(b.h.removal() == nil)
    #expect(throws: Never.self) { try b.request() }
  }

  /// What waits for the session when it asks: a queued message, a message that claude has not confirmed, and the
  /// pastes that have not ended. The last value says whether sbd refuses the request. A message that waited before
  /// the request has its `sent` event before it too, so nothing later would cancel the request for it.
  static let waiting: [Named<(Service.QueuedMessage?, Service.InFlight?, Int, Bool)>] = [
    Named("nothing", (nil, nil, 0, false)),
    Named(
      "the user's message that reads as a job's report",
      (queued("<task-notification>build failed</task-notification> Keep the session.", by: "you"), nil, 0, true)),
    Named("another session's message", (queued("Can you rebase?", by: "claude"), nil, 0, true)),
    Named("a message that sbd restored from the log", (queued("Can you rebase?", by: nil), nil, 0, true)),
    Named("sbd's own message", (queued("Your PR merged.", by: "sbd"), nil, 0, true)),
    Named("a message that claude has not confirmed", (nil, Service.InFlight(1), 0, true)),
    Named("a built-in command that claude never confirms", (nil, Service.InFlight(1, startsTurn: false), 0, false)),
    Named("a paste that has not ended, after an unrelated prompt cleared inFlight", (nil, nil, 1, true)),
    Named("a built-in command whose paste has not ended", (nil, Service.InFlight(1, startsTurn: false), 1, true)),
  ]

  @Test(arguments: waiting)
  func aMessageThatWaitedBeforeTheRequestRefusesIt(
    _ row: Named<(Service.QueuedMessage?, Service.InFlight?, Int, Bool)>
  ) throws {
    let (message, inFlight, pastesOpen, refused) = row.value
    let b = try Bench(slot: false)
    b.change {
      $0.pending = message.map { [$0] } ?? []
      $0.inFlight = inFlight
      $0.pastesOpen = pastesOpen
    }

    var refusal: String?
    do { try b.request() } catch { refusal = "\(error)" }

    #expect((refusal != nil) == refused, "\(refusal ?? "accepted")")
    #expect((b.asked == nil) == refused)
  }

  /// Whether the agent runs, whether it sent a hook since its launch, whether sbd marked its hooks missing, and
  /// whether sbd then refuses its request to remove itself.
  @Test(arguments: [
    (true, true, false, false), (true, false, false, true), (true, true, true, true), (true, false, true, true),
    (false, true, false, false), (false, false, false, false), (false, false, true, false),
  ])
  func aRequestFromASessionWhoseTurnsSbdCanNotSeeIsRefused(
    runs: Bool, hook: Bool, missing: Bool, refused: Bool
  ) throws {
    try withSleepingChild { claude in
      let b = try Bench(slot: false)
      if runs { b.runs(claude) }
      b.change {
        $0.facts.hookSinceLaunch = hook
        $0.facts.hooksMissing = missing
      }

      var refusal: String?
      do { try b.request() } catch { refusal = "\(error)" }

      #expect((refusal != nil) == refused, "\(refusal ?? "accepted")")
      #expect((b.asked == nil) == refused)
      if let refusal, refused { #expect(refusal.contains("no hook"), "\(refusal)") }
    }
  }

  // MARK: A failed removal

  /// What arrived while the job held the session, the removal's `prompts`, whether an earlier run moved the folder
  /// to the trash, and whether the job drops the removal instead of failing it.
  static let failures: [Named<(SelfRemovalStep?, Int?, Bool, Bool)>] = [
    Named("nothing cancelled it", (nil, 1, false, false)),
    Named("a prompt cancelled it", (.prompt("Wait, one more thing.", "p2"), 1, false, true)),
    Named("Escape cancelled it", (.hook("Interrupt", [:]), 1, false, true)),
    Named("a prompt arrived for the user's own removal", (.prompt("Wait, one more thing.", "p2"), nil, false, false)),
    Named("a prompt arrived after the folder moved", (.prompt("Wait, one more thing.", "p2"), 1, true, false)),
  ]

  @Test(arguments: failures)
  func aRemovalThatFailsAfterItWasCancelledIsDropped(_ row: Named<(SelfRemovalStep?, Int?, Bool, Bool)>) throws {
    let (cancel, prompts, inTrash, dropped) = row.value
    let b = try Bench(idleWith: storedRemoval(.running, prompts: prompts))
    if inTrash {
      let trash = b.h.trashPath()
      try FileManager.default.createDirectory(atPath: trash, withIntermediateDirectories: true)
      b.change { $0.session.removal?.trash = trash }
    }
    if let cancel { try b.send(cancel) }

    let did = b.service.queue.sync { b.service.dropCancelledSelfRemoval(id) }

    #expect(did == dropped)
    #expect((b.h.removal() == nil) == dropped)
    #expect(try b.cancellations().count == (dropped ? 1 : 0))
  }

  // MARK: Messages on their way

  /// Which message sbd still holds for the session when the removal would start.
  enum HeldMessage: String, CaseIterable, Sendable, CustomTestStringConvertible {
    /// claude never reported its prompt, and its in-flight window passed.
    case neverConfirmed
    /// It left sbd's queue for the paste queue, and an unrelated prompt cleared `inFlight`.
    case pasteNotEnded
    case builtInPasteNotEnded
    case queued
  }

  /// sbd accepted a message for the session, and the job would drop it with the session. So the removal waits, at
  /// the hand-over and at the job's stop, until the message is delivered or back in the queue.
  @Test(arguments: HeldMessage.allCases, [false, true])
  func aMessageThatSbdStillHoldsHoldsTheRemovalBack(_ message: HeldMessage, atTheStop: Bool) throws {
    let b = try atTheStop ? Bench(idleWith: storedRemoval(.running)) : Bench()
    if !atTheStop { try b.send(.stop("p1")) }
    b.change {
      switch message {
      case .neverConfirmed: $0.inFlight = Service.InFlight(nowMs() - Service.inFlightMs - 1)
      case .pasteNotEnded: $0.pastesOpen = 1
      case .builtInPasteNotEnded:
        $0.pastesOpen = 1
        $0.inFlight = Service.InFlight(nowMs() - Service.inFlightMs - 1, startsTurn: false)
      case .queued: $0.pending = [queued("Fix the lint error.", by: "you")]
      }
    }

    if atTheStop { #expect(try !b.reachStop()) }
    b.apply()
    #expect(b.h.removal() == nil)
    #expect(b.asked != nil)
    #expect(try b.cancellations().isEmpty)
    b.change {
      $0.inFlight = nil
      $0.pastesOpen = 0
      $0.pending = []
    }
    b.apply()

    #expect(b.h.removal()?.prompts == 1)
  }

  /// A launch with a built-in command such as `/compact` starts no turn, so no UserPromptSubmit ever confirms it.
  @Test(arguments: [false, true])
  func aBuiltInCommandThatClaudeNeverConfirmsDoesNotKeepTheSession(atTheStop: Bool) throws {
    let b = try atTheStop ? Bench(idleWith: storedRemoval(.running)) : Bench()
    if !atTheStop { try b.send(.stop("p1")) }
    b.change { $0.inFlight = Service.InFlight(nowMs() - Service.inFlightMs - 1, startsTurn: false) }

    if atTheStop { #expect(try b.reachStop()) }
    b.apply()

    #expect(b.h.removal()?.prompts == 1)
    #expect(try b.cancellations().isEmpty)
  }

  @Test func aMessageOnItsWayHoldsTheRemovalBack() throws {
    let b = try Bench()
    try b.send(.stop("p1"))
    b.change { $0.inFlight = Service.InFlight(nowMs()) }

    b.apply()

    #expect(b.h.removal() == nil)
    #expect(b.asked != nil)
    #expect(try b.cancellations().isEmpty)
  }

  // MARK: The turn of a Stop

  /// The fields that name the turn on the latest prompt and on the Stop, and whether the Stop ends another turn.
  /// Claude Code sends `prompt_id`, Codex sends `turn_id`, and older Claude versions send neither. A value that
  /// isn't a non-empty string names no turn, so it proves nothing.
  static let turns: [Named<([String: JSON], [String: JSON], Bool)>] = [
    Named("the same prompt_id", (["prompt_id": "p2"], ["prompt_id": "p2"], false)),
    Named("another prompt_id", (["prompt_id": "p2"], ["prompt_id": "p3"], true)),
    Named("the same turn_id", (["turn_id": "t2"], ["turn_id": "t2"], false)),
    Named("another turn_id", (["turn_id": "t2"], ["turn_id": "t3"], true)),
    Named("a turn_id on the Stop alone", ([:], ["turn_id": "t3"], true)),
    Named("a turn_id on the prompt alone", (["turn_id": "t2"], [:], true)),
    Named("neither", ([:], [:], false)),
    Named("two different numbers", (["turn_id": 41], ["turn_id": 42], true)),
    Named("the same number", (["turn_id": 41], ["turn_id": 41], true)),
    Named("a number on the prompt alone", (["turn_id": 41], [:], true)),
    Named("a number on the Stop alone", ([:], ["prompt_id": 42], true)),
    Named("a number and its text", (["prompt_id": 41], ["prompt_id": "41"], true)),
    Named("two empty strings", (["prompt_id": ""], ["prompt_id": ""], true)),
    Named("two nulls", (["turn_id": .null], ["turn_id": .null], true)),
    Named("a null on the Stop alone", ([:], ["turn_id": .null], true)),
    Named(
      "the same prompt_id and different numbers",
      (["prompt_id": "p2", "turn_id": 1], ["prompt_id": "p2", "turn_id": 2], true)),
  ]

  @Test(arguments: Self.turns)
  func twoEventsBelongToOneTurnOnlyWhenTheirIdsAgree(_ turn: Named<([String: JSON], [String: JSON], Bool)>) {
    let (prompt, stop, differs) = turn.value
    let same = Service.sameTurn(
      Event(session: id, t: 1, kind: "UserPromptSubmit", data: .object(prompt)),
      Event(session: id, t: 2, kind: "Stop", data: .object(stop)))

    #expect(same == !differs)
  }

  /// The session asks in the turn of the latest prompt in the log. A Stop that names another turn ends a turn whose
  /// prompt never reached sbd.
  @Test(arguments: Self.turns)
  func aStopOfAnotherTurnThanTheLatestPromptDropsTheRequest(
    _ turn: Named<([String: JSON], [String: JSON], Bool)>
  ) throws {
    let (prompt, stop, drops) = turn.value
    let b = try Bench(turn: prompt)

    try b.send(.hook("Stop", stop))

    #expect((b.asked == nil) == drops)
    #expect(try b.cancellations().count == (drops ? 1 : 0))
    b.apply()
    #expect((b.h.removal() == nil) == drops)
  }

  // MARK: Restarts

  /// Stores the removal in the given form and loads a new service on the same home, where no claude runs.
  private func restart(_ b: Bench, _ form: StoredSelfRemoval) throws -> Service {
    var s = try #require(b.h.session())
    s.atTurnEnd = nil
    switch form {
    case .atTurnEnd:
      s.atTurnEnd = Box(.removal(.init(branch: false, remoteBranch: false, prompts: 1), requested: 1_000))
    case .queued: s.removal = storedRemoval()
    case .running: s.removal = storedRemoval(.running)
    case .runningInTheTrash:
      var removal = storedRemoval(.running)
      removal.trash = b.h.trashPath()
      try FileManager.default.createDirectory(atPath: b.h.trashPath(), withIntermediateDirectories: true)
      s.removal = removal
    case .failed: s.removal = storedRemoval(.failed)
    case .theUsersOwn: s.removal = storedRemoval(.running, prompts: nil)
    }
    try b.service.store.save(s)
    let restarted = try Service(home: b.h.home, sbPath: "/usr/bin/true")
    try restarted.load()
    return restarted
  }

  private func session(of service: Service) -> Session? { service.queue.sync { service.entries[id]?.session } }

  /// claude's hooks from while sbd was down are lost, so no state in the log shows that nothing reached the session.
  /// The turn that ran across the restart then ends with its own Stop, which proves nothing either. A removal that
  /// the job ran may have deleted part of the worktree in place, so it fails where the user sees it.
  @Test(arguments: StoredSelfRemoval.allCases, ClaudeAtRestart.allCases)
  func aRestartEndsEachSelfRemovalWhoseFolderIsInPlace(_ form: StoredSelfRemoval, _ claude: ClaudeAtRestart) throws {
    let b = try Bench(slot: false)
    if claude != .inTheTurnThatAsked { try b.send(.stop("p1")) }
    if claude == .exited { try b.send(.event("exited", [:])) }

    let restarted = try restart(b, form)
    try SelfRemovalStep.stop("p1").reach(restarted)
    restarted.queue.sync { restarted.applyAtTurnEnd(id, now: nowMs()) }

    let session = try #require(self.session(of: restarted))
    #expect(session.atTurnEnd == nil)
    switch form.afterRestart {
    case .dropped:
      #expect(session.removal == nil)
      #expect(try b.cancellations().count == 1)
    case .failed:
      #expect(session.removal?.state == .failed)
      #expect((session.removal?.error?.contains("restarted") ?? false) == (form == .running))
      #expect(try b.cancellations().isEmpty)
    case .held:
      #expect(session.removal?.holdsSession == true)
      #expect(try b.cancellations().isEmpty)
    }
    #expect(try b.h.stored()?.removal?.state == session.removal?.state)
  }

  /// claude still runs a turn when sbd comes back. That turn may be a later one than the turn that asked, because
  /// its prompt can have arrived while sbd was down. So no end of it lets the removal go ahead.
  @Test(arguments: [StoredSelfRemoval.atTurnEnd, .queued, .running], TurnEndAfterRestart.allCases)
  func noEndOfATurnThatRanAcrossARestartRemovesTheSession(
    _ form: StoredSelfRemoval, _ end: TurnEndAfterRestart
  ) throws {
    try withSleepingChild { claude in
      let b = try Bench(slot: form == .atTurnEnd)
      if form != .atTurnEnd { b.change { $0.session.removal = storedRemoval(form == .running ? .running : .queued) } }
      b.runs(claude)

      b.service.queue.sync { b.service.dropSelfRemovalsAfterRestart() }
      switch end {
      case .stopOfTheLatestPrompt: try b.send(.stop("p1"))
      case .stopThatNamesNoTurn:
        try b.send(.hook("UserPromptSubmit", ["prompt": "<task-notification>done</task-notification>"]))
        try b.send(.hook("Stop", [:]))
      case .apiError: try b.send(.hook("StopFailure", ["error": "server_error"]))
      case .apiErrorThenAJobsReport:
        try b.send(.hook("StopFailure", ["error": "server_error"]))
        try b.send(.prompt("<task-notification>done</task-notification>", "p2"))
        try b.send(.stop("p2"))
      case .exit: try b.send(.event("exited", [:]))
      }
      b.apply()

      #expect(b.asked == nil)
      #expect(b.h.removal()?.holdsSession != true)
      // A prompt after the restart clears the failed removal, as it clears any failed removal whose folder is in place.
      let prompted = end == .stopThatNamesNoTurn || end == .apiErrorThenAJobsReport
      #expect((b.h.removal()?.state == .failed) == (form == .running && !prompted))
      #expect(b.h.session() != nil)
    }
  }

  /// The store refuses the drop that `load` makes, so the slot stays. The reason that every session starts with
  /// still keeps the removal from starting, and a later tick saves the drop. Nothing else in the session's facts
  /// speaks against the removal here.
  @Test func aRestartWhoseDropTheStoreRefusesKeepsTheSession() throws {
    let h = try FailedRemovalHarness(config: ["testClock": true])
    var s = Session(id: id, name: "self", cwd: try h.folder(), claudeSessionId: "c-\(id)", created: 5)
    s.started = true
    s.atTurnEnd = Box(.removal(.init(branch: false, remoteBranch: false, prompts: 0), requested: 1_000))
    try h.add(s)
    try h.home.blockWrites(to: "sessions")
    let apply = { h.service.queue.sync { h.service.applyAtTurnEnd(id, now: nowMs()) } }

    h.service.queue.sync { h.service.dropSelfRemovalsAfterRestart() }
    apply()

    #expect(h.session()?.atTurnEnd != nil)
    #expect(h.removal() == nil)
    try h.home.unblockWrites(to: "sessions")
    apply()
    #expect(h.session()?.atTurnEnd == nil)
    #expect(h.removal() == nil)
    #expect(try h.stored()?.atTurnEnd == nil)
  }

  @Test func everySessionStartsWithAReasonThatRefusesItsRemoval() {
    #expect(Service.Entry(session: makeSession(id, name: "t")).selfRemovalDropped == Service.restartDropReason)
  }

  // MARK: Retry and decoding

  enum RemovalOrigin: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case user = "the user queued it"
    case session = "the session asked for it"
    case sweep = "the sweep of Done sessions queued it"
  }

  /// The user asks for the retry. So a later prompt must not drop it as the session's own request, and a turn or a
  /// waiting message must not drop it as the sweep's.
  @Test(arguments: RemovalOrigin.allCases)
  func retryMakesTheRemovalTheUsers(_ origin: RemovalOrigin) throws {
    let b = try Bench(slot: false)
    try b.send(.stop("p1"))
    b.change {
      var removal = storedRemoval(.failed, prompts: origin == .session ? 1 : nil)
      removal.auto = origin == .sweep
      removal.error = "the worktree has uncommitted files: notes.txt"
      $0.session.removal = removal
    }

    let r = b.request("rm-retry")

    #expect(r.ok, Comment(rawValue: r.error ?? ""))
    let removal = try #require(b.h.removal())
    #expect(removal.state != .failed)
    #expect(removal.prompts == nil)
    #expect(!removal.auto)
  }
}
