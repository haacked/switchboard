import Foundation
import SwitchboardCore

/// `type-held` types the text that the app held for a stopped session into claude's prompt, without Enter. It types
/// only while the launch is the one that the text was held for and claude's prompt box has keyboard focus. The box
/// must be empty, or hold only what earlier requests of the same hold typed. No event, log line, reply, or error
/// holds the text.
extension Service {
  static let typeHeldAppOnly = "sbd types held text only from the Switchboard app"

  /// What sbd's state says about typing into a session's Claude pane.
  enum HeldVerdict: Equatable {
    case ready
    /// claude may take the text later in this launch.
    case wait
    /// claude's start waits behind the live cap since `since`, and the request ties the text to no launch and to no
    /// other queued start.
    case queued(since: Int64)
    case refused(String)
  }

  /// Whether `type-held` may type into the session's Claude pane now. A nil `launch` accepts any launch. A refusal
  /// comes before a wait. `continues` says that the prompt already holds text of the same hold. A message that
  /// arrived since then waits for that prompt to empty, so the rest of the text does not wait for the message.
  /// `fromQueue` is the `queuedSince` of the start that the text was held for, so only the launch that ran that start
  /// may get it. It runs on the state queue.
  func heldVerdict(_ id: String, launch: Int64?, continues: Bool = false, fromQueue: Int64? = nil, now: Int64)
    -> HeldVerdict
  {
    guard let e = entries[id] else { return .refused("the session is gone") }
    let f = e.facts
    guard supports(.promptBox, e.session) else {
      return .refused(agentRefusal(e.session, "whose prompt sbd can't read"))
    }
    if let refusal = beingDeletedRefusal(id) { return .refused(refusal.description) }
    if let launch, launch != f.lastLaunch { return .refused(Self.startedAgain) }
    if let hold = e.session.messageHold ?? e.session.startHold { return .refused(hold) }
    if let since = e.queuedSince {
      guard launch == nil, !continues else { return .refused("the session waits for another session to stop") }
      if let fromQueue, fromQueue != since { return .refused(Self.otherStart) }
      return .queued(since: since)
    }
    let state = claudeState(id)
    if state == .stopped { return .refused("claude is not running") }
    if let fromQueue, fromQueue != e.startedFromQueue { return .refused(Self.otherStart) }
    if f.turnRunning { return .refused("claude is working") }
    if !f.terminalDialogs.all.isEmpty { return .refused(Self.heldAtDialog) }
    guard case .running = state, continues || e.pending.isEmpty, readyForPaste(id, now: now) else { return .wait }
    return .ready
  }

  private static let startedAgain = "claude started again after you typed"
  private static let otherStart = "claude's start is not the one that your text waited for"
  private static let heldAtDialog = "claude shows a dialog that you must answer first"

  /// The pane that a `type-held` request types into, and the launch and the verdict of its first check.
  private struct HeldTarget {
    var id: String
    var pane: String
    var site: any SessionSite
    var launch: Int64?
    var running: Bool
    var fromQueue: Int64?
    /// When the start that waits queued, or else when the start that the launch ran queued.
    var queuedStart: Int64?
    var verdict: HeldVerdict
  }

  /// Types the request's text or presses its Deletes, or answers why not and types nothing. The app sets `expires`,
  /// in ms since 1970, so sbd compares it with the system's clock and not with `Clock`, which a test can move. A
  /// request with `pane` adds to text that an earlier request of the same hold typed there. It runs off the state
  /// queue.
  func typeHeldRequest(_ request: Request, origin: RequestOrigin, caller: Caller) throws -> HeldText.Reply {
    let args = request.args
    try requireApp(args, caller: caller, Self.typeHeldAppOnly)
    let action: TerminalHost.HeldAction
    switch (args["text"], args["deletes"]) {
    case (let text?, nil):
      guard let text = text.string.map(HeldText.cleaned), !text.isEmpty else {
        throw APIError("type-held needs text that is not empty")
      }
      action = .paste(text)
    case (nil, let deletes?):
      guard let count = deletes.int, (1...HeldText.maxDeletes).contains(count) else {
        throw APIError("type-held needs deletes from 1 to \(HeldText.maxDeletes)")
      }
      action = .delete(count)
    default: throw APIError("type-held needs either text or deletes")
    }
    guard let expires = args["expires"]?.int else { throw APIError("type-held needs expires in milliseconds") }
    func milliseconds(_ name: String) throws -> Int64? {
      try args[name].map { value -> Int64 in
        guard let time = value.int else { throw APIError("type-held needs \(name) in milliseconds") }
        return Int64(time)
      }
    }
    let asked = try milliseconds("launch")
    let earlier = try args["pane"].map { value -> String in
      guard let pane = value.string, asked != nil else { throw APIError("type-held needs pane with its launch") }
      return pane
    }
    if case .delete = action, earlier == nil { throw APIError("type-held needs the pane that deletes apply to") }
    let fromQueue = try milliseconds("fromQueue")
    let target = try prepared(request, origin: origin) {
      let id = try lookup(args)
      var running = false
      if case .running = claudeState(id) { running = true }
      return HeldTarget(
        id: id, pane: paneName(id, .claude), site: try site(of: id), launch: entries[id]?.facts.lastLaunch,
        running: running, fromQueue: fromQueue,
        queuedStart: entries[id]?.queuedSince ?? entries[id]?.startedFromQueue,
        verdict: heldVerdict(id, launch: asked, continues: earlier != nil, fromQueue: fromQueue, now: nowMs()))
    }
    if case .queued(let since) = target.verdict { return HeldText.Reply(outcome: .wait, queued: since) }
    var reply: HeldText.Reply
    if case .refused(let reason) = target.verdict {
      reply = HeldText.Reply(outcome: .refused, reason: reason)
    } else if !target.running {
      reply = HeldText.Reply(outcome: .wait, launch: target.launch)
    } else {
      reply = try withSiteUse(target.site) {
        try pasteQueue.sync {
          waitAtGate("hold-paste")
          return try typeHeld(action, into: target, after: earlier, expires: expires)
        }
      }
    }
    reply.queued = target.queuedStart
    return reply
  }

  /// Gives tmux the text, reads the pane, checks sbd's state again, and types only while the pane is as it was read.
  /// `startClaude` starts the pane's program and records the launch in one step on the state queue. So a launch that
  /// is unchanged at the second check is the launch that sbd itself last started in the session's pane. Another
  /// tmux client can put another session's pane in its place, as `swap-pane` does, or start another program in the
  /// pane, as `respawn-pane` does. sbd's list of processes then names that process for this session, and sbd records
  /// no launch. So the pane must also name this tmux session and its own process as the ones that sbd started
  /// (`TerminalHost.ownerOption`). When it does not, the request waits and the screen decides nothing, because it
  /// is not this session's. tmux compares the option again as it types, and types only while the pane still runs
  /// the process that was read. It runs on the paste queue.
  private func typeHeld(
    _ action: TerminalHost.HeldAction, into target: HeldTarget, after earlier: String?, expires: Int
  ) throws -> HeldText.Reply {
    func refused(_ reason: String) -> HeldText.Reply { HeldText.Reply(outcome: .refused, reason: reason) }
    let waits = HeldText.Reply(outcome: .wait, launch: target.launch)
    let terminals = try target.site.terminals()
    var prepared = false
    var typed = false
    defer { if prepared, !typed { terminals.forgetHeld(target.pane, action) } }
    if target.verdict == .ready {
      // No error of tmux reaches the reply, so that no text can leak.
      do { try terminals.prepareHeld(target.pane, action) } catch { return refused("tmux did not take the text") }
      prepared = true
    }
    let capture = try? target.site.screenAndCursor(target.pane)
    let verdict = queue.sync {
      heldVerdict(
        target.id, launch: target.launch, continues: earlier != nil, fromQueue: target.fromQueue, now: nowMs())
    }
    if case .refused(let reason) = verdict { return refused(reason) }
    guard let capture, capture.ownPane else { return waits }
    if capture.dead { return refused("claude is not running") }
    let reading = heldReading(capture)
    if reading == .dialog { return refused(Self.heldAtDialog) }
    if let earlier, capture.process != earlier {
      return refused("claude's pane changed after sbd typed the first part")
    }
    guard let launch = target.launch, capture.takesKeys, prepared, verdict == .ready, reading != .unknown
    else { return waits }
    if reading == .holdsText, earlier == nil { return refused("claude's prompt already holds text") }
    // Without bracketed paste, tmux pastes each new line as a Return, which would send the text.
    if case .paste(let text) = action, text.contains("\n"), !capture.bracketedPaste {
      return refused("sbd can't tell that claude would keep the lines unsent")
    }
    guard Date().timeIntervalSince1970 * 1000 < Double(expires) else {
      return refused("claude's prompt took too long to show")
    }

    let failure = APIError("sbd can't tell whether it typed the text, which may be in claude's prompt")
    // The mark comes before the paste, because a paste that reports a failure can still have reached claude.
    let earlierMark = markUnseen(target.id, UnseenHeldText(launch: launch, since: nowMs()))
    waitAtGate("hold-insert")
    let result: TerminalHost.HeldResult
    do { result = try terminals.typeHeld(target.pane, action, ifStill: capture) } catch { throw failure }
    guard result == .typed else {
      // The box can still hold the text of an earlier request.
      markUnseen(target.id, earlierMark)
      return result == .changed ? waits : refused("this tmux can't check the pane as it types")
    }
    typed = true
    waitAtGate("hold-typed")
    // tmux keeps the pane alive while a claude that sbd stopped exits, so sbd's state must also say that claude runs.
    let live = queue.sync { entries[target.id].map { $0.facts.live && $0.facts.lastLaunch == launch } ?? false }
    guard live, terminals.isDead(target.pane, paneId: capture.paneId) == false else { throw failure }
    // A message's paste reads the box first, so the paste queue stays taken until the box shows the text. White
    // space never shows as text in the box, and the box can hold only white space after a Delete, so those marks
    // stay. So does a mark that an earlier request left.
    if case .paste(let text) = action, !text.allSatisfy(\.isWhitespace) {
      poll(seconds: 1) {
        guard let now = try? target.site.screenAndCursor(target.pane), now.process == capture.process,
          heldReading(now) == .holdsText
        else { return false }
        if earlierMark == nil { markUnseen(target.id, nil) }
        return true
      }
    }
    return HeldText.Reply(outcome: .typed, launch: launch, pane: capture.process)
  }

  /// Sets the mark and returns the one that it replaces, or nil when that one no longer made a message wait.
  @discardableResult
  private func markUnseen(_ id: String, _ unseen: UnseenHeldText?) -> UnseenHeldText? {
    queue.sync {
      let earlier = currentUnseen(id, now: nowMs())
      entries[id]?.unseenHeldText = unseen
      return earlier
    }
  }

  /// What the pane shows. The reading is `unknown` when the tmux session has another pane that the text could reach.
  private func heldReading(_ capture: TerminalHost.PromptCapture) -> ClaudeScreen.PromptReading {
    capture.solePane ? ClaudeScreen.promptReading(capture.text, cursorRow: capture.cursorRow) : .unknown
  }

  /// Held text that `type-held` pasted, or can have pasted, into the prompt of `launch` and that no screen read has
  /// shown.
  struct UnseenHeldText {
    var launch: Int64
    var since: Int64
  }

  /// How long a session's messages wait for held text that the prompt box never showed.
  static let unseenHeldMs: Int64 = 30_000

  /// Whether the session's prompt box can hold text that `type-held` pasted and claude has not drawn. A message's
  /// paste ends with Enter, which would send that text, so the message waits. The wait ends when `type-held` itself
  /// reads the text in the pane that got it, when claude starts again, or after `unseenHeldMs`. No hook says that a
  /// prompt came from the box, so a prompt does not end it. Another pane can show a draft, so a message's own read of
  /// the box does not end it either. It runs on the state queue.
  func awaitsHeldText(_ id: String, now: Int64) -> Bool { currentUnseen(id, now: now) != nil }

  /// The session's mark. It forgets and leaves out a mark of another launch and one older than `unseenHeldMs`. It
  /// runs on the state queue.
  private func currentUnseen(_ id: String, now: Int64) -> UnseenHeldText? {
    guard let unseen = entries[id]?.unseenHeldText else { return nil }
    if unseen.launch == entries[id]?.facts.lastLaunch, now - unseen.since < Self.unseenHeldMs { return unseen }
    entries[id]?.unseenHeldText = nil
    return nil
  }
}
