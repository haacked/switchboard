import Foundation

/// How an Inbox item ended.
public enum InboxOutcome: String, Codable, Sendable, CaseIterable {
  case option, reply, card, decisions, merge, ack, pause, done
  /// The user snoozed the item in an older version. Saved rows can still hold it.
  case snooze
  /// The user typed a prompt, or answered a prompt, in claude's terminal.
  case terminal
  case other
  /// The item left with no action by anyone, as when CI passed.
  case cleared
  /// Claude, such as the Manager, acted on the item.
  case agent
  case removed
  /// sbd wasn't watching when the item left.
  case unknown

  /// Whether the user resolved the item.
  public var isUsers: Bool {
    switch self {
    case .option, .reply, .card, .decisions, .merge, .ack, .snooze, .pause, .done, .terminal, .other: true
    case .cleared, .agent, .removed, .unknown: false
    }
  }

  /// How the request resolves the item of each session that it acts on, or nil for a request that resolves no item.
  public init?(op: String, args: JSON) {
    switch op {
    case "choose":
      switch args["action"]?.string.flatMap(TriageAction.init) {
      case .reply: self = .reply
      case .merge: self = .merge
      case .dismiss: self = .ack
      case .pause: self = .pause
      case .done: self = .done
      case .allow, .deny, .allowAutoMode, .answer: self = .card
      case .send, .requestReview, .wait, .evaluateThreads, .addressThreads, nil: self = .option
      }
    case "send": self = .reply
    case "answer": self = .card
    case "decision-submit", "decision-resend", "decision-discard": self = .decisions
    case "merge": self = args["dismiss"]?.bool == true ? .ack : .merge
    case "ack":
      guard args["undo"]?.bool != true else { return nil }
      self = .ack
    case "pause", "pause-keep-waiting", "pause-reminder": self = .pause
    case "done":
      guard args["done"]?.bool != false else { return nil }
      self = .done
    case "send-group":
      // An unconfirmed request only lists the targets, and one with `from` opens a card.
      guard args["confirmed"]?.bool == true, args["from"] == nil else { return nil }
      self = .reply
    case "review" where args["dismiss"]?.bool == true: self = .ack
    // Without reviewers, the request only lists suggestions.
    case "review" where args["reviewers"] == nil: return nil
    case "review", "resume", "followup-start", "stop", "wait", "clear-wait", "resolve-wait", "draft-post",
      "resolve-note", "rm-retry", "rm-keep":
      self = .other
    default: return nil
    }
  }
}

/// Where the user was when they acted on an item.
public enum ActionPlace: String, Codable, Sendable, CaseIterable {
  case inbox
  /// The Inbox, with claude's terminal in its right pane.
  case inboxTerminal = "inbox-terminal"
  case session, board, phone, cli, other

  public var isInbox: Bool { self == .inbox || self == .inboxTerminal }
}

/// One Inbox item from its arrival to its end. sbd keeps the rows after it removes the session. No field holds text
/// that a person or a model wrote.
public struct InboxItem: Codable, Equatable, Sendable {
  public var id: String
  public var session: String
  /// A keyed hash of `TriageItem.ref`, because a rule item's ref holds its title.
  public var ref: String
  public var kind: String
  public var source: String
  public var state: String
  public var entered: Int64
  /// When the Inbox first showed the item for a second.
  public var shown: Int64?
  public var resolved: Int64?
  public var outcome: InboxOutcome?
  public var place: ActionPlace?
  /// Whether the user opened the session while the item was open.
  public var opened = false
  /// Whether the session was on screen, with the app in front, when the item arrived. It is nil until sbd reads the
  /// `nav` events.
  public var alreadyThere: Bool?
  /// sbd's build when the item last changed.
  public var build: String?

  public init(
    id: String = UUID().uuidString, session: String, ref: String, kind: String, source: String, state: String,
    entered: Int64, build: String? = nil
  ) {
    self.id = id
    self.session = session
    self.ref = ref
    self.kind = kind
    self.source = source
    self.state = state
    self.entered = entered
    self.build = build
  }

  /// Whether the user resolved the item from the Inbox and did not open its session first.
  public var resolvedInInbox: Bool { outcome?.isUsers == true && place?.isInbox == true && !opened }

  /// Sets what the app's `nav`, `inbox.shown`, and `app` events say about the item. `events` can be a part of the
  /// log. `prior` is when the session's previous item ended.
  public mutating func join(_ events: [ActivityEvent], after prior: Int64? = nil) {
    join(ScreenTimeline(events, from: .max), after: prior)
  }

  /// Sets what the app's events say about the item. An `inbox.shown` event names only the session, so one from
  /// before `prior`, or from `next` on, which the session's next item takes, does not say when the Inbox first
  /// showed this item. While the timeline holds every event of the item's time, it alone says whether the Inbox
  /// showed the item and whether the user opened the session, because a request that succeeds can move the item's
  /// end back to before an event that an earlier join read. Otherwise the item also keeps what an earlier join
  /// found, which sbd may have deleted since. A count that saves the result passes `kept`, the time from which the
  /// log holds its events after the count. For an item from before that time, the join then reads the exposures and
  /// the visits before `kept` only, because a later end of the item can still exclude a later event.
  mutating func join(
    _ timeline: ScreenTimeline, after prior: Int64? = nil, before next: Int64? = nil, keeping kept: Int64? = nil
  ) {
    let end = resolved ?? .max
    let read = kept.map { entered - Self.clockSlackMs < $0 ? min(end, $0 - 1) : end } ?? end
    let from = max(entered - Self.clockSlackMs, prior ?? .min)
    let last = min(read, next.map { $0 - 1 } ?? .max)
    let exposure = from <= last ? timeline.exposure(of: session, in: from...last) : nil
    let first = exposure.map { max($0, entered) }
    let visited = timeline.visited(session, after: entered, through: read)
    if timeline.from <= entered - Self.clockSlackMs {
      (shown, opened) = (first, visited)
    } else {
      (shown, opened) = ([shown, first].compactMap { $0 }.min(), opened || visited)
    }
    alreadyThere = timeline.shows(session, at: entered) ?? alreadyThere ?? false
    if outcome == .terminal { place = timeline.place(of: session, at: end) ?? place ?? .other }
  }

  /// The app can show an item before sbd's next tick records its arrival, and after the tick that records its end.
  static let clockSlackMs: Int64 = 3000
}

/// What the app's events say is on its screen.
struct Screen: Codable, Equatable, Sendable {
  /// Whether the app recorded a `nav`, and the session of the last one's place.
  var hasNav = false
  var session: String?
  /// Whether the app's main window is out of sight: the app is in the background, or the window is closed.
  var away = false
  /// The session whose terminal the Inbox's right pane shows.
  var terminal: String?

  mutating func read(_ e: ActivityEvent) {
    switch e.kind {
    case "inbox.shown":
      away = false
      // The terminal pane is the session's, whichever of its items the Inbox listed.
      terminal = e.data["terminal"]?.bool == true ? e.session : nil
    case "nav":
      (hasNav, session) = (true, e.session)
      // The app can stamp a move into the Inbox and the start of the pane's stay with the same millisecond, in
      // either order. A move into the Inbox therefore says nothing about its right pane.
      if e.data["to"]?.string != "inbox" { terminal = nil }
    case "app":
      away = ["deactivate", "quit"].contains(e.data["event"]?.string)
      if away { terminal = nil }
    default: break
    }
  }

  func shows(_ id: String) -> Bool { hasNav && session == id && !away }

  func place(of id: String) -> ActionPlace { terminal == id ? .inboxTerminal : shows(id) ? .session : .other }
}

/// The app's `nav`, `inbox.shown`, and `app` events in time order, with the screen after each one.
struct ScreenTimeline {
  static let kinds: Set<String> = ["nav", "inbox.shown", "app"]

  /// The timeline holds every event that the app sent from this time on.
  let from: Int64
  private var times: [Int64] = []
  private var screens: [Screen] = []
  private let initial: Screen
  /// When the app moved to each session, and when the Inbox showed each session.
  private var visits: [String: [Int64]] = [:]
  private var exposures: [String: [Int64]] = [:]

  /// `events` can hold other kinds, in any order. `start` is `Store.activityCounted`. The events that sbd deleted
  /// read as one event at the time that the log starts, which leaves their screen. An event from before that time
  /// came late. It adds a visit or an exposure, and it does not change the screen. `from` is for events that are
  /// not the whole log.
  init(_ events: [ActivityEvent], after start: (through: Int64, screen: Screen)? = nil, from: Int64? = nil) {
    self.from = from ?? start?.through ?? .min
    initial = start?.screen ?? Screen()
    let deleted = start.map { [ActivityEvent(t: $0.through, kind: "deleted")] } ?? []
    var screen = initial
    for e in (deleted + events.filter { Self.kinds.contains($0.kind) })
      .sorted(by: { ($0.t, $0.id ?? 0) < ($1.t, $1.id ?? 0) })
    {
      if e.t >= start?.through ?? .min {
        screen.read(e)
        times.append(e.t)
        screens.append(screen)
      }
      guard let session = e.session else { continue }
      if e.kind == "nav" { visits[session, default: []].append(e.t) }
      if e.kind == "inbox.shown" { exposures[session, default: []].append(e.t) }
    }
  }

  /// The number of events before `t`.
  private func count(before t: Int64) -> Int {
    var (low, high) = (0, times.count)
    while low < high {
      let mid = (low + high) / 2
      if times[mid] < t { low = mid + 1 } else { high = mid }
    }
    return low
  }

  /// The number of events at or before `t`.
  private func count(through t: Int64) -> Int { t == .max ? times.count : count(before: t + 1) }

  /// The screen after the events before `t`.
  func screen(before t: Int64) -> Screen {
    let i = count(before: t)
    return i > 0 ? screens[i - 1] : initial
  }

  /// Whether the app showed the session's own view at `t`, or nil when no `nav` from before says where the app was.
  func shows(_ session: String, at t: Int64) -> Bool? {
    let i = count(through: t)
    return i > 0 && screens[i - 1].hasNav ? screens[i - 1].shows(session) : nil
  }

  /// Whether the app moved to the session after `start` and no later than `end`.
  func visited(_ session: String, after start: Int64, through end: Int64) -> Bool {
    visits[session]?.contains { $0 > start && $0 <= end } ?? false
  }

  /// When the Inbox first showed the session in `range`.
  func exposure(of session: String, in range: ClosedRange<Int64>) -> Int64? {
    exposures[session]?.first { range.contains($0) }
  }

  /// Where the user was when they answered the session in claude's terminal, for an answer that sbd saw at `end`, or
  /// nil when no event says. sbd can't see where the user typed. Only the session's terminal pane in the Inbox says
  /// the Inbox, and only the session's own view in front says the session. sbd's tick sees the answer up to
  /// `clockSlackMs` after the user gave it, so an event in that time that takes the user away came after the answer.
  func place(of session: String, at end: Int64) -> ActionPlace? {
    var i = count(through: end)
    while i > 0 {
      i -= 1
      let place = screens[i].place(of: session)
      if place != .other || times[i] < end - InboxItem.clockSlackMs { return place }
    }
    return nil
  }
}

extension SessionFacts {
  /// The dialogs that are open in claude's terminal. `byCard` names each card's dialog by the card's ref, `prompt`
  /// is the dialog that an item with no card asks about, and `all` holds every name. A card's dialog and the open
  /// prompt that the card asks about have one name, so the dialog keeps its name when sbd drops the card.
  public var terminalDialogs: (byCard: [String: String], prompt: String?, all: Set<String>) {
    let permission = openPermission.map { "permission:\($0.since)" }
    let question = openQuestion.map { "question:\($0.since)" }
    var byCard: [String: String] = [:]
    // A deferred card's dialog closed when sbd deferred it.
    for card in cards where card.kind.hasTerminalDialog && !card.deferred {
      let asksOpenPermission = openPermission.map { card.isCall($0.tool, $0.input) } == true
      byCard[card.ref] = (card.kind == .question ? question : asksOpenPermission ? permission : nil) ?? card.ref
    }
    return (byCard, permission ?? question, Set(byCard.values).union([permission, question].compactMap { $0 }))
  }
}

/// Follows each session's Inbox item and records how it ended. The caller stores each item that a call returns.
public struct InboxTracker {
  /// What a session's Inbox item is now.
  public struct Sighting: Equatable, Sendable {
    public var ref: String
    public var kind: String
    public var source: String
    public var state: String
    /// The dialog in claude's terminal that asks what the item asks, by the name that `observe` gets for it, or nil
    /// for an item that shows only in the app.
    public var dialog: String?

    public init(ref: String, kind: String, source: String, state: String, dialog: String? = nil) {
      self.ref = ref
      self.kind = kind
      self.source = source
      self.state = state
      self.dialog = dialog
    }
  }

  /// A request that can resolve an item.
  public struct Act: Equatable, Sendable {
    public var outcome: InboxOutcome
    public var place: ActionPlace
    public var t: Int64

    public init(_ outcome: InboxOutcome, place: ActionPlace, t: Int64) {
      self.outcome = outcome
      self.place = place
      self.t = t
    }
  }

  /// One row of `inbox_items` that can still change.
  private struct Row {
    var item: InboxItem
    var dialog: String?
    /// The session's count of user prompts when sbd first saw the item, or nil for an item from before a restart.
    var prompts: Int?
    var act: (act: Act, finished: Int64)?
    /// When the item left the Inbox, or nil while it is the session's item.
    var left: Int64?
    /// Whether the user had answered the item in claude's terminal when it left.
    var typed = false
    /// Whether the row's end is final. A row that left while a request on it runs is saved as `unknown` at the
    /// time it left, and it is not ended. The tracker keeps an ended row only while it is the session's newest.
    var ended = false

    /// Whether an item with `ref` at `t` is this row's item: it never left, or it left within `windowMs` and
    /// nothing resolved it. A request that still runs has not resolved it. A row that left after `t` is from before
    /// the clock stepped back, and sbd can have made another row since.
    func continues(as ref: String, at t: Int64) -> Bool {
      guard item.ref == ref, let left else { return item.ref == ref }
      return (0...InboxTracker.windowMs).contains(t - left)
        && (ended ? item.outcome == .cleared : act == nil && !typed)
    }
  }

  /// Names one request among all trackers, so a request that began on a tracker that sbd dropped ends nothing here.
  public typealias Token = UUID

  /// An act explains an item that leaves within this long after it, and an item that comes back within this long is
  /// the same item.
  public static let windowMs: Int64 = 120_000

  /// The rows of each session, oldest first. Only the last one can be the session's item. At most one has not left,
  /// once `observe` has seen the session.
  private var rows: [String: [Row]] = [:]
  private var running: [Token: (item: String, act: Act)] = [:]

  private let build: String?

  /// Starts with the items that were open when sbd stopped, and with the newest item of each session. `items` are
  /// in the order in which sbd made them. `build` is sbd's own.
  public init(restoring items: [InboxItem] = [], build: String? = nil) {
    self.build = build
    for (session, list) in Dictionary(grouping: items, by: \.session) {
      rows[session] = list.enumerated().filter { $1.resolved == nil || $0 == list.count - 1 }.map {
        Row(item: $1, left: $1.resolved, ended: $1.resolved != nil)
      }
    }
  }

  /// Notes that a request on the session started. The act belongs to the item that the session has now, also when
  /// the item leaves before the request ends. `finish` takes the token.
  public mutating func begin(_ act: Act, on session: String) -> Token {
    let token = Token()
    let current = rows[session]?.filter { $0.left == nil } ?? []
    if current.count == 1 { running[token] = (current[0].item.id, act) }
    return token
  }

  public mutating func finish(_ token: Token, succeeded: Bool, now: Int64) {
    guard let (id, act) = running.removeValue(forKey: token), succeeded else { return }
    for (session, list) in rows {
      if let i = list.firstIndex(where: { $0.item.id == id }) { rows[session]?[i].act = (act, now) }
    }
  }

  private func isRunning(_ row: Row) -> Bool { running.values.contains { $0.item == row.item.id } }

  /// Compares the session's item with its rows. `dialogs` names each dialog that is open in claude's terminal,
  /// `prompts` counts the user's prompts in the session, and `live` says whether its claude runs. The item takes
  /// the newest row when `Row.continues` or `isReworded` says so, or a new one. Every other row has left. It ends
  /// at the time that it left once no request runs on it, and until then it is saved as `unknown` at that time.
  public mutating func observe(
    _ session: String, _ now: Sighting?, dialogs: Set<String> = [], prompts: Int, live: Bool, at t: Int64
  ) -> [InboxItem] {
    var list = rows[session] ?? []
    for i in list.indices where list[i].left == nil {
      if let act = list[i].act, t - act.finished > Self.windowMs { list[i].act = nil }
    }
    var match: Int?
    if let now, let last = list.last, last.continues(as: now.ref, at: t) || isReworded(last, now, prompts) {
      match = list.count - 1
    }
    var changed: [InboxItem] = []
    for i in list.indices where i != match && !list[i].ended {
      let leaves = list[i].left == nil
      if leaves {
        // The item's own dialog closes while claude runs only when it gets its answer in the terminal. Another
        // dialog of the session says nothing about the item.
        let answered = live && list[i].dialog.map { !dialogs.contains($0) } == true
        list[i].typed = list[i].prompts.map { prompts > $0 || answered } ?? false
        list[i].left = t
      }
      // A merge can take minutes, and its item can leave before the request ends.
      if !isRunning(list[i]) {
        changed.append(end(&list[i]))
      } else if leaves {
        (list[i].item.resolved, list[i].item.outcome, list[i].item.build) = (t, .unknown, build)
        changed.append(list[i].item)
      }
    }
    if let now {
      if let i = match {
        var row = list[i]
        let before = row.item
        (row.item.ref, row.item.kind, row.item.source, row.item.state) = (now.ref, now.kind, now.source, now.state)
        (row.item.resolved, row.item.outcome) = (nil, nil)
        if row.item != before {
          row.item.build = build
          changed.append(row.item)
        }
        // A prompt that the user typed while the item was away answered something else.
        row.prompts = row.left == nil ? row.prompts ?? prompts : prompts
        (row.dialog, row.left, row.typed, row.ended) = (now.dialog, nil, false, false)
        list[i] = row
      } else {
        let item = InboxItem(
          session: session, ref: now.ref, kind: now.kind, source: now.source, state: now.state, entered: t,
          build: build)
        list.append(Row(item: item, dialog: now.dialog, prompts: prompts))
        changed.append(item)
      }
    }
    rows[session] = list.enumerated().filter { !$1.ended || $0 == list.count - 1 }.map(\.element)
    return changed
  }

  /// Ends the items of the sessions that `sessions` lacks.
  public mutating func removeAll(except sessions: Set<String>, at t: Int64) -> [InboxItem] {
    close(.removed, at: t) { !sessions.contains($0) }
  }

  /// Ends every item, as when the log turns off.
  public mutating func stop(at t: Int64) -> [InboxItem] {
    close(.unknown, at: t) { _ in true }
  }

  /// The session's item ends with `outcome` at `t`. A row that left earlier ends as it would have at the next
  /// `observe`, or stays `unknown` at the time it left when its request still runs.
  private mutating func close(_ outcome: InboxOutcome, at t: Int64, where matches: (String) -> Bool) -> [InboxItem] {
    let closed = rows.filter { matches($0.key) }.values.joined().filter { !$0.ended }
    rows = rows.filter { !matches($0.key) }
    return closed.map { row in
      var row = row
      if row.left != nil { return isRunning(row) ? row.item : end(&row) }
      (row.item.resolved, row.item.outcome, row.item.build) = (t, outcome, build)
      return row.item
    }
  }

  /// Whether the session's item is the row's item under a title that a rule reworded. The ref holds the title.
  /// A new title is another item while a request on the row runs or after one succeeded, because the user acted
  /// on the old title.
  private func isReworded(_ row: Row, _ now: Sighting, _ prompts: Int) -> Bool {
    let rule = TriageSource.rule.rawValue
    guard row.left == nil, row.act == nil, !isRunning(row) else { return false }
    return row.item.source == rule && now.source == rule && row.item.kind == now.kind
      && row.item.state == now.state && row.prompts == prompts && row.dialog == now.dialog
  }

  /// Ends the row at the time that its item left.
  private func end(_ row: inout Row) -> InboxItem {
    row.ended = true
    row.item.build = build
    row.item.resolved = row.left
    // A request such as `resume` can come before the prompt that resolves the item.
    if let act = row.act?.act, !(act.outcome == .other && row.typed) {
      row.item.outcome = act.outcome
      row.item.place = act.outcome == .agent ? nil : act.place
      row.item.resolved = max(act.t, row.item.entered)
    } else {
      row.item.outcome = row.typed ? .terminal : row.prompts == nil ? .unknown : .cleared
    }
    return row.item
  }
}
