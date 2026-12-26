import Foundation
import SwitchboardCore

/// `type-held` types the text that the app held for a stopped session into claude's prompt, without Enter. It types
/// only while the launch is the one that the text was held for and claude's empty prompt box has keyboard focus. No
/// event, log line, reply, or error holds the text.
extension Service {
  static let typeHeldAppOnly = "sbd types held text only from the Switchboard app"

  /// What sbd's state says about typing into a session's Claude pane.
  enum HeldVerdict: Equatable {
    case ready
    /// claude may take the text later in this launch.
    case wait
    case refused(String)
  }

  /// Whether `type-held` may type into the session's Claude pane now. A nil `launch` accepts any launch. A refusal
  /// comes before a wait. It runs on the state queue.
  func heldVerdict(_ id: String, launch: Int64?, now: Int64) -> HeldVerdict {
    guard let e = entries[id] else { return .refused("the session is gone") }
    let f = e.facts
    guard supports(.promptBox, e.session) else {
      return .refused(agentRefusal(e.session, "whose prompt sbd can't read"))
    }
    if let refusal = beingDeletedRefusal(id) { return .refused(refusal.description) }
    if let launch, launch != f.lastLaunch { return .refused("claude started again after you typed") }
    if let hold = e.session.messageHold ?? e.session.startHold { return .refused(hold) }
    if e.queuedSince != nil { return .refused("the session waits for another session to stop") }
    let state = claudeState(id)
    if state == .stopped { return .refused("claude is not running") }
    if f.turnRunning { return .refused("claude is working") }
    if !f.terminalDialogs.all.isEmpty { return .refused(Self.heldAtDialog) }
    guard case .running = state, e.pending.isEmpty, readyForPaste(id, now: now) else { return .wait }
    return .ready
  }

  private static let heldAtDialog = "claude shows a dialog that you must answer first"

  /// The pane that a `type-held` request types into, and the launch and the verdict of its first check.
  private struct HeldTarget {
    var id: String
    var pane: String
    var site: any SessionSite
    var launch: Int64?
    var running: Bool
    var verdict: HeldVerdict
  }

  /// Types the request's text, or answers why not and types nothing. The app sets `expires`, in ms since 1970, so sbd
  /// compares it with the system's clock and not with `Clock`, which a test can move. It runs off the state queue.
  func typeHeldRequest(_ request: Request, origin: RequestOrigin, caller: Caller) throws -> HeldText.Reply {
    let args = request.args
    try requireApp(args, caller: caller, Self.typeHeldAppOnly)
    guard let text = args["text"]?.string.map(HeldText.cleaned) else { throw APIError("type-held needs text") }
    guard let expires = args["expires"]?.int else { throw APIError("type-held needs expires in milliseconds") }
    let asked = try args["launch"].map { value -> Int64 in
      guard let launch = value.int else { throw APIError("type-held needs launch in milliseconds") }
      return Int64(launch)
    }
    let target = try prepared(request, origin: origin) {
      let id = try lookup(args)
      var running = false
      if case .running = claudeState(id) { running = true }
      return HeldTarget(
        id: id, pane: paneName(id, .claude), site: try site(of: id), launch: entries[id]?.facts.lastLaunch,
        running: running, verdict: heldVerdict(id, launch: asked, now: nowMs()))
    }
    if case .refused(let reason) = target.verdict { return HeldText.Reply(outcome: .refused, reason: reason) }
    guard target.running else { return HeldText.Reply(outcome: .wait, launch: target.launch) }
    return try withSiteUse(target.site) {
      try pasteQueue.sync {
        waitAtGate("hold-paste")
        return try typeHeld(text, into: target, expires: expires)
      }
    }
  }

  /// Checks the screen, then sbd's state again, and types. The reads of the pane come first, because a read of a host
  /// is slow and a new claude can start during it. It runs on the paste queue.
  private func typeHeld(_ text: String, into target: HeldTarget, expires: Int) throws -> HeldText.Reply {
    func refused(_ reason: String) -> HeldText.Reply { HeldText.Reply(outcome: .refused, reason: reason) }
    let terminals = try target.site.terminals()
    let checked = Int64(Date().timeIntervalSince1970 * 1000)
    let (reading, bracketedPaste, pane) = heldReading(target)
    let dead = pane.map { terminals.isDead(target.pane, paneId: $0) } ?? terminals.isDead(target.pane)
    let verdict = queue.sync { heldVerdict(target.id, launch: target.launch, now: nowMs()) }
    if case .refused(let reason) = verdict { return refused(reason) }
    if dead == true { return refused("claude is not running") }
    if reading == .dialog { return refused(Self.heldAtDialog) }
    guard let launch = target.launch, let pane, target.verdict == .ready, verdict == .ready, dead == false,
      reading != .unknown
    else { return HeldText.Reply(outcome: .wait, launch: target.launch) }
    if reading == .holdsText { return refused("claude's prompt already holds text") }
    // Without bracketed paste, tmux pastes each new line as a Return, which would send the text.
    if text.contains("\n"), !bracketedPaste { return refused("sbd can't tell that claude would keep the lines unsent") }
    let tooLate = refused("claude's prompt took too long to show")
    let inTime = { Date().timeIntervalSince1970 * 1000 < Double(expires) }
    guard inTime() else { return tooLate }
    if text.isEmpty {
      let pid = queue.sync { livePid(target.id, launch: launch) }
      return HeldText.Reply(outcome: .typed, launch: launch, at: checked, pid: pid)
    }

    let failure = APIError("sbd can't tell whether it typed the text, which may be in claude's prompt")
    waitAtGate("hold-insert")
    // The mark comes before the paste, because a paste that reports a failure can still have reached claude.
    let earlier = markUnseen(target.id, UnseenHeldText(launch: launch, since: nowMs()))
    // tmux loads the text before it pastes, and a load to a host is slow. claude can stop or start again meanwhile
    // in the same pane, so the check right before the paste asks sbd's state again.
    var unwanted = tooLate
    let wanted = { [self] in
      switch queue.sync(execute: { heldVerdict(target.id, launch: launch, now: nowMs()) }) {
      // The state queue can be busy for a while, so the deadline check comes last.
      case .ready: return inTime()
      case .wait: unwanted = HeldText.Reply(outcome: .wait, launch: launch)
      case .refused(let reason): unwanted = refused(reason)
      }
      return false
    }
    let typed: Bool
    do { typed = try terminals.insert(target.pane, text, paneId: pane, while: wanted) } catch { throw failure }
    guard typed else {
      // The box can still hold the text of an earlier request.
      markUnseen(target.id, earlier)
      return unwanted
    }
    waitAtGate("hold-typed")
    // tmux keeps the pane alive while a claude that sbd stopped exits, so sbd's state must also say that claude runs.
    let alive = Int64(Date().timeIntervalSince1970 * 1000)
    guard let pid = queue.sync(execute: { livePid(target.id, launch: launch) }),
      terminals.isDead(target.pane, paneId: pane) == false
    else { throw failure }
    // A message's paste reads the box first, so the paste queue stays taken until the box shows the text. White
    // space never shows as text in the box, so its mark stays.
    if !text.allSatisfy(\.isWhitespace) {
      poll(seconds: 1) {
        guard heldReading(target, pane: pane).reading == .holdsText else { return false }
        markUnseen(target.id, nil)
        return true
      }
    }
    return HeldText.Reply(outcome: .typed, launch: launch, at: alive, pid: pid)
  }

  /// The pid of the claude that sbd's state says is live in `launch`, or nil. It runs on the state queue.
  private func livePid(_ id: String, launch: Int64) -> Int? {
    guard let facts = entries[id]?.facts, facts.live, facts.lastLaunch == launch,
      case .running(let pid) = claudeState(id)
    else { return nil }
    return pid
  }

  /// Sets the mark and returns the one that it replaces.
  @discardableResult
  private func markUnseen(_ id: String, _ unseen: UnseenHeldText?) -> UnseenHeldText? {
    queue.sync {
      let earlier = entries[id]?.unseenHeldText
      entries[id]?.unseenHeldText = unseen
      return earlier
    }
  }

  /// What the pane shows, whether its program has bracketed paste on, and the pane's tmux id. The reading is
  /// `unknown` when sbd can't read the pane, when the tmux session has another pane that the text could reach, or
  /// when the pane is not `expected`, the one that an earlier read of this request gave.
  private func heldReading(_ target: HeldTarget, pane expected: String? = nil) -> (
    reading: ClaudeScreen.PromptReading, bracketedPaste: Bool, pane: String?
  ) {
    guard let capture = try? target.site.screenAndCursor(target.pane), capture.solePane,
      expected == nil || expected == capture.paneId
    else { return (.unknown, false, nil) }
    return (
      ClaudeScreen.promptReading(capture.text, cursorRow: capture.cursorRow), capture.bracketedPaste, capture.paneId
    )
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
  /// paste ends with Enter, which would send that text, so the message waits. The wait ends when `box` shows typed
  /// text, when claude starts again, or after `unseenHeldMs`. No hook says that a prompt came from the box, so a prompt
  /// does not end it. It runs on the state queue.
  func awaitsHeldText(_ id: String, box: ClaudeScreen.PromptBoxState?, now: Int64) -> Bool {
    guard let unseen = entries[id]?.unseenHeldText else { return false }
    if unseen.launch == entries[id]?.facts.lastLaunch, box != .typed, now - unseen.since < Self.unseenHeldMs {
      return true
    }
    entries[id]?.unseenHeldText = nil
    return false
  }
}
