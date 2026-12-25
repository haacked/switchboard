import Foundation
import SwitchboardCore

/// `type-held` types the text that the app held for a stopped session into claude's prompt, without Enter. It types
/// only while the launch is the one that the text was held for and claude's empty prompt box has the input. No event,
/// log line, reply, or error holds the text.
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
    if f.openPermission != nil || f.openQuestion != nil
      || f.cards.contains(where: { !$0.deferred && $0.kind.hasTerminalDialog })
    {
      return .refused(Self.heldAtDialog)
    }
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
    let reading = heldReading(target)
    let dead = terminals.isDead(target.pane)
    let verdict = queue.sync { heldVerdict(target.id, launch: target.launch, now: nowMs()) }
    if case .refused(let reason) = verdict { return refused(reason) }
    if dead == true { return refused("claude is not running") }
    if reading == .dialog { return refused(Self.heldAtDialog) }
    guard target.launch != nil, target.verdict == .ready, verdict == .ready, dead == false, reading != .unknown else {
      return HeldText.Reply(outcome: .wait, launch: target.launch)
    }
    if reading == .holdsText { return refused("claude's prompt already holds text") }
    guard Date().timeIntervalSince1970 * 1000 < Double(expires) else {
      return refused("claude's prompt took too long to show")
    }
    if text.isEmpty { return HeldText.Reply(outcome: .typed) }

    let failure = APIError("sbd can't tell whether it typed the text, which may be in claude's prompt")
    do { try terminals.insert(target.pane, text) } catch { throw failure }
    guard terminals.isDead(target.pane) == false else { throw failure }
    waitAtGate("hold-typed")
    // The next message's paste ends with Enter. It reads the box first, and a box that still showed empty would let
    // that Enter submit the typed text. White space never shows as text in the box.
    if !text.allSatisfy(\.isWhitespace) { poll(seconds: 1) { heldReading(target) == .holdsText } }
    return HeldText.Reply(outcome: .typed)
  }

  /// What the pane shows, or `unknown` when sbd can't read it.
  private func heldReading(_ target: HeldTarget) -> ClaudeScreen.PromptReading {
    (try? target.site.screenAndCursor(target.pane)).map {
      ClaudeScreen.promptReading($0.text, cursorRow: $0.cursorRow)
    } ?? .unknown
  }
}
