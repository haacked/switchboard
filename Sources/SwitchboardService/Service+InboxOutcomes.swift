import Foundation
import SwitchboardCore

extension Service {
  /// Runs `observeInbox` on the state queue. Building an item takes much of the tick thread's 512 KB of stack.
  func observeInboxSoon() {
    guard !loading, !inboxObserving, activityOn || !inboxStopped else { return }
    inboxObserving = true
    work.async(on: queue) { [self] in
      inboxObserving = false
      logFailure("can't record the Inbox items") { try observeInbox() }
    }
  }

  /// Saves each Inbox item that arrived, changed, or left since the last call, while the activity log is on. `only`
  /// limits the call to those sessions. While the log is off, the call ends every open item.
  func observeInbox(only: Set<String>? = nil) throws {
    guard activityOn else { return try stopInbox() }
    let now = nowMs()
    let recent = now - InboxTracker.windowMs
    var tracker = try inboxTracker ?? InboxTracker(restoring: store.inboxItems(since: recent), build: build)
    var changed: [InboxItem] = only == nil ? tracker.removeAll(except: Set(entries.keys), at: now) : []
    for (id, e) in entries where only?.contains(id) != false {
      changed += tracker.observe(
        id, try inboxSighting(e, now: now), dialogs: e.facts.terminalDialogs.all, prompts: e.facts.prompts,
        live: e.facts.live, at: now)
    }
    // A failed save throws before this line, so the next tick finds the same changes again.
    try save(changed)
    inboxTracker = tracker
  }

  /// Whether no item from before the log turned off is still open. It is false until sbd has checked.
  private var inboxStopped: Bool { inboxTracker != nil && inboxOff == nil }

  /// Ends every open item as `unknown` at the time that the log turned off. It reads the open rows of an sbd that
  /// started with the log off, which has no tracker and ends them now. It leaves an empty tracker, so a row that
  /// cleared before the log was off does not open again after it.
  func stopInbox() throws {
    guard !activityOn, !inboxStopped else { return }
    var tracker = try inboxTracker ?? InboxTracker(restoring: store.inboxItems(since: .max), build: build)
    try save(tracker.stop(at: inboxOff ?? nowMs()))
    (inboxTracker, inboxOff) = (InboxTracker(build: build), nil)
  }

  private func save(_ items: [InboxItem]) throws {
    guard !items.isEmpty else { return }
    try store.transaction { for item in items { try store.save(inboxItem: item) } }
  }

  /// The session's item with its dialog in claude's terminal. Some cards show only in the app and expire, so a
  /// card that goes away isn't always answered.
  private func inboxSighting(_ e: Entry, now: Int64) throws -> InboxTracker.Sighting? {
    guard let (item, verdict) = inboxItem(e, now: now) else { return nil }
    let dialogs = e.facts.terminalDialogs
    return InboxTracker.Sighting(
      ref: try textHash(item.ref), kind: item.kind.rawValue, source: item.source.rawValue,
      state: verdict.state.rawValue, dialog: item.source == .card ? dialogs.byCard[item.ref] : dialogs.prompt)
  }

  private func inboxItem(_ e: Entry, now: Int64) -> (item: TriageItem, verdict: Verdict)? {
    let verdict = shown(e.session.id, evaluate(e.session, e.facts, now: now), now: now)
    return Triage.inboxItem(e.facts, verdict, kind: e.session.kind).map { ($0, verdict) }
  }

  /// Runs `body`, which does the request, and tells the tracker about a request that can resolve an Inbox item.
  func notingInboxAct(_ request: Request, sender: Sender, caller: Caller, _ body: () throws -> Response) throws
    -> Response
  {
    guard let outcome = InboxOutcome(op: request.op, args: request.args) else { return try body() }
    let args = request.args
    let place: ActionPlace =
      caller.isWeb
      ? .phone : args["place"]?.string.flatMap(ActionPlace.init) ?? (sender == .app ? .other : .cli)
    let act = InboxTracker.Act(Self.isUser(args) ? outcome : .agent, place: place, t: nowMs())
    // sbd runs the request on the item that each session has now, which can be newer than the one that the last
    // tick saw. The state queue runs this block before the next one. Its thread has the stack that an item needs.
    let begun = Begun()
    queue.async { [self] in
      guard activityOn, !loading else { return }
      let sessions = sessionsActedOn(request)
      // When sbd can't save the items of now, the tracker still has the earlier ones, and the request acts on none
      // of those.
      guard logFailure("can't record the Inbox items", { try observeInbox(only: Set(sessions)) }) else { return }
      for id in sessions { begun.tokens[id] = inboxTracker?.begin(act, on: id) }
    }
    let tokens = queue.sync { begun.tokens }
    guard !tokens.isEmpty else { return try body() }
    var succeeded: Set<String> = []
    defer {
      queue.sync {
        for (id, token) in tokens { inboxTracker?.finish(token, succeeded: succeeded.contains(id), now: nowMs()) }
      }
    }
    let response = try body()
    succeeded = Self.projectSessionsActedOn(request, response) ?? (response.ok ? Set(tokens.keys) : [])
    return response
  }

  /// The state queue writes `tokens` in one block and reads it in a later one.
  private final class Begun: @unchecked Sendable {
    var tokens: [String: InboxTracker.Token] = [:]
  }

  /// The sessions whose items the request can resolve. A pause, a resume, or a message can act on each session of a
  /// project. A request that ends a wait acts only on the sessions whose items list that wait, which another
  /// session can hold. The session that the request names is one of them only when its own item lists the wait.
  private func sessionsActedOn(_ request: Request) -> [String] {
    if let id = try? sessionByPR(request.args) {
      let ended = waitsEnded(by: request, on: id)
      guard !ended.isEmpty else { return [id] }
      let (now, op) = (nowMs(), operatorID(quiet: true))
      let owners = entries.values.filter { e in
        inboxItem(e, now: now).map { Self.lists($0.item, of: e.session.id, operator: op, anyOf: ended) } == true
      }
      return owners.map(\.session.id)
    }
    if request.op == "send-group" { return request.args["targets"]?.array?.compactMap(\.string) ?? [] }
    guard ["pause", "resume"].contains(request.op), case .group(let group)? = try? pauseTarget(request.args) else {
      return []
    }
    return members(group).workMembers.map(\.id)
  }

  /// Whether the item of `session` lists one of the waits `ended`. The Operator holds the waits of a `held:` item,
  /// and the session holds those of any other. Two holders can each have a wait with the same id.
  static func lists(
    _ item: TriageItem, of session: String, operator op: String?, anyOf ended: [(holder: String, ids: [String])]
  ) -> Bool {
    let holder = Triage.isHeldRef(item.ref) ? op : session
    return ended.contains { $0.holder == holder && !Set($0.ids).isDisjoint(with: item.details.overdueWaits) }
  }

  /// The sessions that a request for a project succeeded on, or nil when the request names no project. An answer to
  /// a project message's card also returns a `GroupSend`, which lists the message's targets and not the card's
  /// session.
  private static func projectSessionsActedOn(_ request: Request, _ response: Response) -> Set<String>? {
    guard ["send-group", "pause", "resume"].contains(request.op), let result = response.result else { return nil }
    if let report = try? JSONCoding.convert(result, to: PauseReport.self) {
      return Set(report.sessions.filter { [.paused, .resumed].contains($0.result) }.map(\.session))
    }
    if let send = try? JSONCoding.convert(result, to: GroupSend.self) {
      return Set((send.deliveries ?? []).filter { $0.error == nil }.map(\.session))
    }
    return nil
  }
}
