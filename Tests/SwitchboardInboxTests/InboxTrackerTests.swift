import Foundation
import Testing

@testable import SwitchboardCore

private let second: Int64 = 1000
private let minute: Int64 = 60 * second
private let session = "sab2cd"

/// Feeds a tracker and keeps the items that it returns.
private struct Harness {
  var tracker: InboxTracker
  var rows: [InboxItem] = []

  init(open: [InboxItem] = []) {
    tracker = InboxTracker(restoring: open)
    rows = open
  }

  var row: InboxItem? { rows.last }

  /// A card's item is about the card's dialog in the terminal, unless `appOnly` says the card has none.
  static func item(
    _ ref: String = "stop:1", source: TriageSource = .summary, kind: TriageKind = .question, appOnly: Bool = false
  ) -> InboxTracker.Sighting {
    InboxTracker.Sighting(
      ref: "hash of \(ref)", kind: kind.rawValue, source: source.rawValue, state: "needs_you",
      dialog: source == .card && !appOnly ? ref : nil)
  }

  /// `dialogs` are the dialogs that are open in the terminal. Without it, only the item's own is.
  mutating func see(
    _ item: InboxTracker.Sighting?, at t: Int64, session id: String = session, dialogs: Set<String>? = nil,
    prompts: Int = 1, live: Bool = true
  ) {
    let open = dialogs ?? Set([item?.dialog].compactMap { $0 })
    keep(tracker.observe(id, item, dialogs: open, prompts: prompts, live: live, at: t))
  }

  mutating func begin(
    _ outcome: InboxOutcome, at t: Int64, session id: String = session, place: ActionPlace = .inbox
  ) -> InboxTracker.Token {
    tracker.begin(InboxTracker.Act(outcome, place: place, t: t), on: id)
  }

  mutating func finish(_ request: InboxTracker.Token, succeeded: Bool = true, at t: Int64) {
    tracker.finish(request, succeeded: succeeded, now: t)
  }

  /// A request that sbd accepts at once.
  mutating func act(
    _ outcome: InboxOutcome, at t: Int64, session id: String = session, place: ActionPlace = .inbox
  ) {
    finish(begin(outcome, at: t, session: id, place: place), at: t)
  }

  mutating func remove(at t: Int64) { keep(tracker.removeAll(except: [], at: t)) }

  mutating func stop(at t: Int64) { keep(tracker.stop(at: t)) }

  private mutating func keep(_ changes: [InboxItem]) {
    for row in changes {
      if let i = rows.firstIndex(where: { $0.id == row.id }) { rows[i] = row } else { rows.append(row) }
    }
  }
}

private func shown(_ t: Int64, _ id: String = session, terminal: Bool? = nil) -> ActivityEvent {
  ActivityEvent(t: t, kind: "inbox.shown", session: id, data: terminal.map { ["terminal": .bool($0)] } ?? [:])
}

private func app(_ event: String, _ t: Int64) -> ActivityEvent {
  ActivityEvent(t: t, kind: "app", data: ["event": .string(event)])
}

private func nav(_ to: String, _ t: Int64, _ id: String? = nil) -> ActivityEvent {
  ActivityEvent(t: t, kind: "nav", session: id, data: ["to": .string(to)])
}

@Suite struct InboxTrackerTests {
  // MARK: Rows

  @Test func anItemThatEntersOpensOneRow() {
    var h = Harness()

    h.see(Harness.item(), at: 5 * second)

    #expect(h.rows.count == 1)
    #expect(h.row?.session == session)
    #expect(h.row?.entered == 5 * second)
    #expect(h.row?.outcome == nil)
    #expect(h.row?.resolved == nil)
  }

  /// The ticks that first see each of a session's items, with or without a row from before a restart. Each item
  /// arrived at its own tick, however long the session has been in its state.
  @Test(
    arguments: [
      (false, [minute]), (false, [minute, 2 * minute]), (true, [5 * minute]), (true, [5 * minute, 6 * minute]),
    ])
  func anItemArrivesAtTheTickThatFirstSeesIt(_ restored: Bool, _ ticks: [Int64]) throws {
    var before = Harness()
    before.see(Harness.item("stop:0"), at: second)
    var h = restored ? Harness(open: [try #require(before.row)]) : Harness()

    for (i, t) in ticks.enumerated() { h.see(Harness.item("stop:\(i + 1)"), at: t) }

    #expect(h.rows.suffix(ticks.count).map(\.entered) == ticks)
  }

  @Test func aSessionWithNoItemOpensNoRow() {
    var h = Harness()

    h.see(nil, at: 0)

    #expect(h.rows.isEmpty)
  }

  @Test func anItemThatStaysChangesNothing() {
    var h = Harness()
    h.see(Harness.item(), at: 0)

    let changes = h.tracker.observe(session, Harness.item(), prompts: 1, live: true, at: minute)

    #expect(changes.isEmpty)
  }

  @Test func eachSessionHasItsOwnRow() {
    var h = Harness()
    h.see(Harness.item(), at: 0, session: "sab2cd")
    h.see(Harness.item(), at: 0, session: "sab3cd")

    h.act(.reply, at: second, session: "sab2cd")
    h.see(nil, at: 2 * second, session: "sab2cd")

    #expect(h.rows.first { $0.session == "sab2cd" }?.outcome == .reply)
    #expect(h.rows.first { $0.session == "sab3cd" }?.outcome == nil)
  }

  // MARK: Outcomes

  @Test(arguments: [
    InboxOutcome.option, .reply, .card, .decisions, .merge, .ack, .snooze, .pause, .done, .other,
  ])
  func aRequestGivesTheItemItsOutcome(_ outcome: InboxOutcome) {
    var h = Harness()
    h.see(Harness.item(), at: 0)

    h.act(outcome, at: 10 * second)
    h.see(nil, at: 11 * second)

    #expect(h.row?.outcome == outcome)
    #expect(h.row?.resolved != nil)
  }

  @Test(arguments: ActionPlace.allCases)
  func aRequestGivesTheItemItsPlace(_ place: ActionPlace) {
    var h = Harness()
    h.see(Harness.item(), at: 0)

    h.act(.reply, at: second, place: place)
    h.see(nil, at: 2 * second)

    #expect(h.row?.place == place)
  }

  @Test func anAgentsAnswerIsNotTheUsers() {
    var h = Harness()
    h.see(Harness.item(), at: 0)

    h.act(.agent, at: second)
    h.see(nil, at: 2 * second, prompts: 2)

    #expect(h.row?.outcome == .agent)
    #expect(h.row?.place == nil)
  }

  @Test func anItemThatLeavesWithNoRequestAndNoPromptIsCleared() {
    var h = Harness()
    h.see(Harness.item(), at: 0)

    h.see(nil, at: minute)

    #expect(h.row?.outcome == .cleared)
  }

  @Test func aRemovedSessionClosesItsItem() {
    var h = Harness()
    h.see(Harness.item(), at: 0)

    h.remove(at: minute)

    #expect(h.row?.outcome == .removed)
    #expect(h.row?.resolved == minute)
  }

  // MARK: Terminal

  @Test func aNewUserPromptWithNoRequestIsTheTerminal() {
    var h = Harness()
    h.see(Harness.item(), at: 0, prompts: 3)

    h.see(nil, at: minute, prompts: 4)

    #expect(h.row?.outcome == .terminal)
  }

  @Test func aCardAnsweredInThePaneIsTheTerminal() {
    var h = Harness()
    h.see(Harness.item("card:7", source: .card, kind: .approval), at: 0)

    h.see(nil, at: minute)

    #expect(h.row?.outcome == .terminal)
  }

  @Test func aCardThatEndsWithItsClaudeIsCleared() {
    var h = Harness()
    h.see(Harness.item("card:7", source: .card, kind: .approval), at: 0)

    h.see(nil, at: minute, live: false)

    #expect(h.row?.outcome == .cleared)
  }

  struct Dialog: Sendable, CustomTestStringConvertible {
    var testDescription: String
    /// The item, and the dialogs that are open beside it.
    var item: InboxTracker.Sighting
    var open: Set<String>
    /// The item and the dialogs a minute later.
    var next: InboxTracker.Sighting?
    var left: Set<String>
    var live = true
    var outcome: InboxOutcome
  }

  private static let message = Harness.item("card:1", source: .card, kind: .approval, appOnly: true)
  private static let permission = Harness.item("card:2", source: .card, kind: .approval)

  /// How an item ends when it leaves with no request and no new prompt.
  static let dialogs: [Dialog] = [
    Dialog(
      testDescription: "an app-only card expires beside a dialog that stays open", item: message, open: ["card:2"],
      next: permission, left: ["card:2"], outcome: .cleared),
    Dialog(
      testDescription: "an app-only card leaves as another card's dialog closes", item: message, open: ["card:2"],
      next: nil, left: [], outcome: .cleared),
    Dialog(
      testDescription: "an app-only card expires with no dialog open", item: message, open: [], next: nil, left: [],
      outcome: .cleared),
    Dialog(
      testDescription: "the card's dialog closes", item: permission, open: ["card:2"], next: nil, left: [],
      outcome: .terminal),
    Dialog(
      testDescription: "the card's dialog closes and the next card's stays open", item: permission,
      open: ["card:2", "card:3"], next: Harness.item("card:3", source: .card, kind: .approval), left: ["card:3"],
      outcome: .terminal),
    Dialog(
      testDescription: "another item replaces the card while its dialog stays open", item: permission,
      open: ["card:2"], next: Harness.item("rule:Sign in", source: .rule, kind: .action), left: ["card:2"],
      outcome: .cleared),
    Dialog(
      testDescription: "the card's dialog closes with its claude", item: permission, open: ["card:2"], next: nil,
      left: [], live: false, outcome: .cleared),
    Dialog(
      testDescription: "an item with no dialog leaves", item: Harness.item(), open: [], next: nil, left: [],
      outcome: .cleared),
  ]

  enum CardState: CaseIterable {
    case asksTheOpenPermission, asksAnotherCall, noOpenPermission, deferred
  }

  /// A permission card beside the session's open permission. sbd drops a card whose hook closed, and the dialog
  /// that stays open keeps its name, so the item's dialog does not look answered.
  @Test(arguments: CardState.allCases)
  func aDialogKeepsItsNameWhenSbdDropsItsCard(_ state: CardState) {
    var card = Card(event("PermissionRequest", minute, tool("Bash", ["command": "ls"])))
    card.deferred = state == .deferred
    var facts = SessionFacts()
    facts.cards = [card]
    if state != .noOpenPermission {
      let input: JSON? = state == .asksAnotherCall ? ["command": "pwd"] : card.input
      facts.openPermission = ToolCall(tool: card.tool, summary: "Bash", since: minute, input: input)
    }
    let before = facts.terminalDialogs
    facts.cards = []
    let after = facts.terminalDialogs

    switch state {
    case .asksTheOpenPermission:
      #expect(before.byCard[card.ref] == after.prompt)
      #expect(before.all == after.all)
    case .asksAnotherCall:
      #expect(before.byCard[card.ref] == card.ref)
      #expect(before.all == after.all.union([card.ref]))
    case .noOpenPermission:
      #expect(before.byCard[card.ref] == card.ref)
      #expect(after.all.isEmpty)
    case .deferred:
      #expect(before.byCard.isEmpty)
      #expect(before.all == after.all)
    }
  }

  @Test(arguments: dialogs)
  func anItemWasAnsweredInTheTerminalOnlyWhenItsOwnDialogClosed(_ row: Dialog) {
    var h = Harness()
    h.see(row.item, at: 0, dialogs: row.open)

    h.see(row.next, at: minute, dialogs: row.left, live: row.live)

    #expect(h.rows.first?.outcome == row.outcome)
  }

  @Test func aReplyThatRaisesThePromptCountIsStillAReply() {
    var h = Harness()
    h.see(Harness.item(), at: 0, prompts: 1)

    h.act(.reply, at: second)
    h.see(nil, at: 2 * second, prompts: 2)

    #expect(h.row?.outcome == .reply)
  }

  @Test func aPromptTypedAfterAResumeIsTheTerminal() {
    var h = Harness()
    h.see(Harness.item(), at: 0, prompts: 1)

    h.act(.other, at: second, place: .session)
    h.see(nil, at: 10 * second, prompts: 2)

    #expect(h.row?.outcome == .terminal)
  }

  @Test func promptsFromBeforeTheItemDoNotCount() {
    var h = Harness()
    h.see(nil, at: 0, prompts: 1)
    h.see(Harness.item(), at: second, prompts: 5)

    h.see(nil, at: minute, prompts: 5)

    #expect(h.row?.outcome == .cleared)
  }

  // MARK: Requests in flight

  @Test func anItemThatLeavesWhileItsRequestRunsIsSavedAsUnknownAtOnce() {
    var h = Harness()
    h.see(Harness.item(), at: 0)
    _ = h.begin(.merge, at: second)

    h.see(nil, at: 10 * minute)

    #expect(h.row?.outcome == .unknown)
    #expect(h.row?.resolved == 10 * minute)
  }

  struct Waiting: Sendable, CustomTestStringConvertible {
    var testDescription: String
    /// The item that the session shows at 60 s.
    var next: String?
    /// Whether sbd restarts at 50 s, which ends the merge with no result.
    var restarts = false
    /// Whether sbd accepted the merge at 70 s, or nil when the merge still runs.
    var merged: Bool?
    var outcomes: [InboxOutcome?]
    /// When each row ended, in seconds.
    var ended: [Int64?]
  }

  /// A merge begins on the item `stop:1` at 1 s, and the item leaves at 10 s with nothing in its place.
  static let waitings: [Waiting] = [
    Waiting(testDescription: "the merge still runs", outcomes: [.unknown], ended: [10]),
    Waiting(
      testDescription: "another item arrives, and the merge still runs", next: "stop:2", outcomes: [.unknown, nil],
      ended: [10, nil]),
    Waiting(
      testDescription: "the item comes back, and the merge still runs", next: "stop:1", outcomes: [nil],
      ended: [nil]),
    Waiting(testDescription: "sbd restarts", restarts: true, outcomes: [.unknown], ended: [10]),
    Waiting(
      testDescription: "sbd restarts, and another item arrives", next: "stop:2", restarts: true,
      outcomes: [.unknown, nil], ended: [10, nil]),
    Waiting(
      testDescription: "sbd restarts, and the item comes back", next: "stop:1", restarts: true,
      outcomes: [.unknown, nil], ended: [10, nil]),
    Waiting(
      testDescription: "another item arrives, and the merge succeeds", next: "stop:2", merged: true,
      outcomes: [.merge, nil], ended: [1, nil]),
    Waiting(
      testDescription: "another item arrives, and the merge fails", next: "stop:2", merged: false,
      outcomes: [.cleared, nil], ended: [10, nil]),
    Waiting(
      testDescription: "the item comes back, and the merge fails", next: "stop:1", merged: false, outcomes: [nil],
      ended: [nil]),
  ]

  /// The rows are the ones in the database, which a restart reads.
  @Test(arguments: waitings)
  func aRowThatLeftWhileItsRequestRunsHasItsEndInTheDatabase(_ row: Waiting) throws {
    try withStore { store in
      var tracker = InboxTracker()
      func see(_ ref: String?, at t: Int64) throws {
        let changed = tracker.observe(session, ref.map { Harness.item($0) }, prompts: 1, live: true, at: t * second)
        for item in changed { try store.save(inboxItem: item) }
      }
      try see("stop:1", at: 0)
      let merge = tracker.begin(InboxTracker.Act(.merge, place: .inbox, t: second), on: session)
      try see(nil, at: 10)
      if row.restarts {
        tracker = InboxTracker(restoring: try store.inboxItems(since: 50 * second - InboxTracker.windowMs))
      }
      try see(row.next, at: 60)
      if let merged = row.merged {
        tracker.finish(merge, succeeded: merged, now: 70 * second)
        try see(row.next, at: 71)
      }

      let rows = try store.inboxItems()
      #expect(rows.map(\.outcome) == row.outcomes)
      #expect(rows.map(\.resolved) == row.ended.map { $0.map { $0 * second } })
    }
  }

  /// The first item arrives at 10 s. The second arrives when the clock says `arrives`, which is earlier after the
  /// clock stepped back. sbd then restarts with the second item there.
  @Test(arguments: [(16, false), (6, false), (6, true), (16, true)] as [(Int64, Bool)])
  func aRestartRestoresTheRowsInTheOrderInWhichSbdMadeThem(_ arrives: Int64, _ merging: Bool) throws {
    try withStore { store in
      var tracker = InboxTracker()
      func see(_ ref: String?, at t: Int64) throws {
        let changed = tracker.observe(session, ref.map { Harness.item($0) }, prompts: 1, live: true, at: t)
        for item in changed { try store.save(inboxItem: item) }
      }
      try see("stop:1", at: 10 * second)
      if merging {
        _ = tracker.begin(InboxTracker.Act(.merge, place: .inbox, t: 10 * second + 500), on: session)
      } else {
        try see(nil, at: 11 * second)
      }
      try see("stop:2", at: arrives * second)

      tracker = InboxTracker(restoring: try store.inboxItems(since: arrives * second - InboxTracker.windowMs))
      try see("stop:2", at: (arrives + 2) * second)

      let rows = try store.inboxItems()
      #expect(rows.map(\.ref) == ["stop:1", "stop:2"].map { Harness.item($0).ref })
      #expect(rows.map(\.outcome) == [merging ? .unknown : .cleared, nil])
      #expect(rows.last?.entered == arrives * second)
    }
  }

  /// The first item clears at 3610 s. The clock then steps back an hour, and the second item comes and clears. sbd
  /// restarts more than two minutes later, so it reads only the first item's row, and the first item is back.
  @Test func anItemDoesNotContinueARowThatEndedLaterThanNow() throws {
    try withStore { store in
      var tracker = InboxTracker()
      func see(_ ref: String?, at t: Int64) throws {
        let now = ref.map { Harness.item($0) }
        for item in tracker.observe(session, now, prompts: 1, live: true, at: t * second) {
          try store.save(inboxItem: item)
        }
      }
      try see("stop:1", at: 3600)
      try see(nil, at: 3610)
      try see("stop:2", at: 60)
      try see(nil, at: 120)

      tracker = InboxTracker(restoring: try store.inboxItems(since: 600 * second - InboxTracker.windowMs))
      try see("stop:1", at: 600)

      let rows = try store.inboxItems()
      #expect(rows.map(\.entered) == [3600 * second, 60 * second, 600 * second])
      #expect(rows.map(\.outcome) == [.cleared, .cleared, nil])
    }
  }

  @Test func aSlowRequestThatSucceedsGivesItsOutcome() {
    var h = Harness()
    h.see(Harness.item(), at: 0)
    let merge = h.begin(.merge, at: second)
    h.see(nil, at: 5 * minute)

    h.finish(merge, at: 6 * minute)
    h.see(nil, at: 6 * minute + second)

    #expect(h.row?.outcome == .merge)
    #expect(h.row?.resolved == second)
  }

  @Test func aFailedRequestGivesNoOutcome() {
    var h = Harness()
    h.see(Harness.item(), at: 0)
    let merge = h.begin(.merge, at: second)

    h.finish(merge, succeeded: false, at: 2 * second)
    h.see(nil, at: 3 * second)

    #expect(h.row?.outcome == .cleared)
  }

  @Test func aFailedRequestThenATypedPromptIsTheTerminal() {
    var h = Harness()
    h.see(Harness.item(), at: 0, prompts: 1)
    let reply = h.begin(.reply, at: second)
    h.finish(reply, succeeded: false, at: 2 * second)
    h.see(Harness.item(), at: 3 * second, prompts: 1)

    h.see(nil, at: 10 * second, prompts: 2)

    #expect(h.row?.outcome == .terminal)
  }

  @Test func aRequestCountsWhenTheItemLeavesSoonAfterIt() {
    var h = Harness()
    h.see(Harness.item(), at: 0)
    h.act(.reply, at: second)
    h.see(Harness.item(), at: 30 * second)

    h.see(nil, at: 90 * second)

    #expect(h.row?.outcome == .reply)
  }

  @Test func aRequestDoesNotCountWhenTheItemLeavesMuchLater() {
    var h = Harness()
    h.see(Harness.item(), at: 0)
    h.act(.reply, at: second)
    h.see(Harness.item(), at: minute)

    h.see(nil, at: 10 * minute)

    #expect(h.row?.outcome == .cleared)
  }

  @Test func aRequestOnAnotherSessionDoesNotCount() {
    var h = Harness()
    h.see(Harness.item(), at: 0)

    h.act(.reply, at: second, session: "sab3cd")
    h.see(nil, at: 2 * second)

    #expect(h.row?.outcome == .cleared)
  }

  struct Replaced: Sendable, CustomTestStringConvertible {
    var testDescription: String
    /// Whether the user answers the card that replaced the first item, and whether sbd accepts the answer.
    var card: Bool?
    var merge: Bool
    var outcomes: [InboxOutcome?]
    /// When the first item ended, in seconds.
    var firstEnded: Int64
  }

  /// A merge begins on the first item at 1 s. A card replaces the item at 10 s and leaves at 13 s. The merge ends at
  /// 60 s.
  static let replaced: [Replaced] = [
    Replaced(
      testDescription: "the card's answer succeeds and the merge fails", card: true, merge: false,
      outcomes: [.cleared, .card], firstEnded: 10),
    Replaced(
      testDescription: "both succeed", card: true, merge: true, outcomes: [.merge, .card], firstEnded: 1),
    Replaced(
      testDescription: "the card's answer fails and the merge succeeds", card: false, merge: true,
      outcomes: [.merge, .cleared], firstEnded: 1),
    Replaced(
      testDescription: "no answer to the card and the merge succeeds", card: nil, merge: true,
      outcomes: [.merge, .cleared], firstEnded: 1),
    Replaced(
      testDescription: "no answer to the card and the merge fails", card: nil, merge: false,
      outcomes: [.cleared, .cleared], firstEnded: 10),
  ]

  @Test(arguments: replaced)
  func anActBelongsToTheItemThatTheSessionHadWhenItsRequestBegan(_ row: Replaced) {
    var h = Harness()
    h.see(Harness.item("stop:1"), at: 0)
    let merge = h.begin(.merge, at: second)
    h.see(Harness.item("card:2", source: .card, appOnly: true), at: 10 * second)
    #expect(h.rows.map(\.outcome) == [.unknown, nil])
    if let accepted = row.card {
      let card = h.begin(.card, at: 11 * second)
      h.finish(card, succeeded: accepted, at: 12 * second)
    }
    h.see(nil, at: 13 * second)

    h.finish(merge, succeeded: row.merge, at: minute)
    h.see(nil, at: minute + second)

    #expect(h.rows.map(\.outcome) == row.outcomes)
    #expect(h.rows.first?.resolved == row.firstEnded * second)
  }

  @Test func anItemThatLeavesAndReturnsWhileItsRequestRunsKeepsItsRow() {
    var h = Harness()
    h.see(Harness.item(), at: 0)
    let merge = h.begin(.merge, at: second)
    h.see(nil, at: 10 * second)
    h.see(Harness.item(), at: 20 * second)

    h.finish(merge, at: 30 * second)
    h.see(nil, at: 31 * second)

    #expect(h.rows.map(\.outcome) == [.merge])
  }

  /// A merge begins on the first item at 1 s. A card replaces the item at 10 s and gets its answer. The first item
  /// is back at 20 s, when the card's row is the newest, and the merge ends at 30 s.
  @Test(arguments: [(true, InboxOutcome.merge, 1), (false, .cleared, 10)] as [(Bool, InboxOutcome, Int64)])
  func anItemThatReturnsAfterAnotherReplacedItGetsANewRow(_ merged: Bool, _ outcome: InboxOutcome, _ ended: Int64) {
    var h = Harness()
    h.see(Harness.item("stop:1"), at: 0)
    let merge = h.begin(.merge, at: second)
    h.see(Harness.item("card:2", source: .card, appOnly: true), at: 10 * second)
    h.act(.card, at: 11 * second)
    h.see(Harness.item("stop:1"), at: 20 * second)

    h.finish(merge, succeeded: merged, at: 30 * second)
    h.see(nil, at: 31 * second)

    #expect(h.rows.map(\.outcome) == [outcome, .card, .cleared])
    #expect(h.rows.map(\.entered) == [0, 10 * second, 20 * second])
    #expect(h.rows.first?.resolved == ended * second)
  }

  /// A rule rewords its title at 10 s while a request on its item runs. The request ends at 20 s.
  @Test(arguments: [false, true])
  func aRetitleWhileARequestRunsIsANewItem(_ succeeded: Bool) {
    var h = Harness()
    let reworded = Harness.item("rule:2 checks failed", source: .rule, kind: .action)
    h.see(Harness.item("rule:1 check failed", source: .rule, kind: .action), at: 0)
    let request = h.begin(.merge, at: second)
    h.see(reworded, at: 10 * second)

    h.finish(request, succeeded: succeeded, at: 20 * second)
    h.see(reworded, at: 21 * second)

    #expect(h.rows.map(\.outcome) == [succeeded ? .merge : .cleared, nil])
    #expect(h.rows.map(\.entered) == [0, 10 * second])
    #expect(h.rows.first?.resolved == (succeeded ? second : 10 * second))
    #expect(h.rows.last?.ref == reworded.ref)
  }

  /// A pause begins on a rule's item at 1 s and ends at 30 s. The rule rewords its title at 10 s, and the user
  /// acknowledges the new title at 11 s. The new title leaves at 15 s or at 40 s.
  @Test(arguments: [false, true], [false, true])
  func aRequestOnARewordedTitleResolvesTheNewTitle(_ paused: Bool, _ leavesFirst: Bool) {
    var h = Harness()
    let reworded = Harness.item("rule:2 checks failed", source: .rule, kind: .action)
    h.see(Harness.item("rule:1 check failed", source: .rule, kind: .action), at: 0)
    let pause = h.begin(.pause, at: second)
    h.see(reworded, at: 10 * second)
    h.act(.ack, at: 11 * second)
    if leavesFirst { h.see(nil, at: 15 * second) }

    h.finish(pause, succeeded: paused, at: 30 * second)
    h.see(leavesFirst ? nil : reworded, at: 31 * second)
    h.see(nil, at: 40 * second)

    #expect(h.rows.map(\.outcome) == [paused ? .pause : .cleared, .ack])
    #expect(h.rows.map(\.entered) == [0, 10 * second])
  }

  struct Left: Sendable, CustomTestStringConvertible {
    enum After: Sendable { case nothing, done, prompt }
    var testDescription: String
    var after: After
    var merged: Bool
    var outcome: InboxOutcome
    /// When the row ended, in seconds.
    var ended: Int64
  }

  /// A merge begins on the item at 1 s, the item leaves at 10 s with nothing in its place, and the merge ends at
  /// 30 s.
  static let lefts: [Left] = [
    Left(testDescription: "the merge fails", after: .nothing, merged: false, outcome: .cleared, ended: 10),
    Left(testDescription: "the merge succeeds", after: .nothing, merged: true, outcome: .merge, ended: 1),
    Left(
      testDescription: "a done request begins after the item left, and the merge fails", after: .done, merged: false,
      outcome: .cleared, ended: 10),
    Left(
      testDescription: "a done request begins after the item left, and the merge succeeds", after: .done,
      merged: true, outcome: .merge, ended: 1),
    Left(
      testDescription: "the user types a prompt after the item left, and the merge fails", after: .prompt,
      merged: false, outcome: .cleared, ended: 10),
  ]

  @Test(arguments: lefts)
  func anItemThatLeftWhileItsRequestRanEndsWhenItLeftUnlessTheRequestSucceeds(_ row: Left) {
    var h = Harness()
    h.see(Harness.item(), at: 0)
    let merge = h.begin(.merge, at: second)
    h.see(nil, at: 10 * second)
    if row.after == .done { h.act(.done, at: 15 * second) }
    let prompts = row.after == .prompt ? 2 : 1
    h.see(nil, at: 20 * second, prompts: prompts)

    h.finish(merge, succeeded: row.merged, at: 30 * second)
    h.see(nil, at: 31 * second, prompts: prompts)

    #expect(h.rows.map(\.outcome) == [row.outcome])
    #expect(h.row?.resolved == row.ended * second)
  }

  /// A card replaces the item at 10 s while a request on it runs. The request fails, and the item comes back a
  /// second later, when the card's row is the newest.
  @Test(arguments: [100, 300] as [Int64])
  func aReplacedItemThatComesBackIsANewItem(_ failsAt: Int64) {
    var h = Harness()
    h.see(Harness.item("stop:1"), at: 0)
    let merge = h.begin(.merge, at: second)
    h.see(Harness.item("card:2", source: .card, appOnly: true), at: 10 * second)

    h.finish(merge, succeeded: false, at: failsAt * second)
    h.see(Harness.item("stop:1"), at: (failsAt + 1) * second)

    let first = h.rows.filter { $0.ref == Harness.item("stop:1").ref }
    #expect(first.count == 2)
    #expect(first.last?.resolved == nil)
    #expect(first.last?.entered == (failsAt + 1) * second)
    #expect(first.first?.resolved == 10 * second)
  }

  struct Return: Sendable, CustomTestStringConvertible {
    var testDescription: String
    /// Whether sbd accepted the acknowledgement, or nil when it still runs as the item comes back.
    var acked: Bool?
    /// Whether the user had typed a prompt when the item left.
    var typed = false
    /// When the item comes back, in seconds.
    var back: Int64 = 20
    var outcomes: [InboxOutcome]
  }

  /// An acknowledgement begins on the item at 1 s. The item leaves at 10 s, and the acknowledgement ends at 12 s. The
  /// item comes back, and the user marks it done 5 s later.
  static let returns: [Return] = [
    Return(testDescription: "the acknowledgement succeeded", acked: true, outcomes: [.ack, .done]),
    Return(
      testDescription: "the acknowledgement succeeded after a prompt", acked: true, typed: true,
      outcomes: [.ack, .done]),
    Return(
      testDescription: "the acknowledgement failed after a prompt", acked: false, typed: true,
      outcomes: [.terminal, .done]),
    Return(testDescription: "the acknowledgement failed", acked: false, outcomes: [.done]),
    Return(testDescription: "the acknowledgement still runs", acked: nil, outcomes: [.done]),
    Return(
      testDescription: "the acknowledgement failed, and the item comes back past the window", acked: false,
      back: 131, outcomes: [.cleared, .done]),
  ]

  @Test(arguments: returns)
  func anItemThatLeftComesBackToItsRowOnlyWhenNothingResolvedIt(_ row: Return) {
    var h = Harness()
    h.see(Harness.item(), at: 0, prompts: 1)
    let ack = h.begin(.ack, at: second)
    let prompts = row.typed ? 2 : 1
    h.see(nil, at: 10 * second, prompts: prompts)
    if let acked = row.acked { h.finish(ack, succeeded: acked, at: 12 * second) }

    h.see(Harness.item(), at: row.back * second, prompts: prompts)
    if row.acked == nil { h.finish(ack, at: (row.back + 1) * second) }
    h.act(.done, at: (row.back + 5) * second)
    h.see(nil, at: (row.back + 6) * second, prompts: prompts)

    #expect(h.rows.map(\.outcome) == row.outcomes)
  }

  /// A `review` or a `resume` succeeds on the item at 1 s and the item stays. A merge begins at 10 s, the item leaves
  /// at 20 s, and the merge ends at 30 s.
  @Test(arguments: [(true, InboxOutcome.merge, 10), (false, .other, 1)] as [(Bool, InboxOutcome, Int64)])
  func anEarlierRequestResolvesTheItemWhenTheLaterOneFails(_ merged: Bool, _ outcome: InboxOutcome, _ ended: Int64) {
    var h = Harness()
    h.see(Harness.item(), at: 0)
    h.act(.other, at: second)
    h.see(Harness.item(), at: 5 * second)
    let merge = h.begin(.merge, at: 10 * second)
    h.see(nil, at: 20 * second)

    h.finish(merge, succeeded: merged, at: 30 * second)
    h.see(nil, at: 31 * second)

    #expect(h.rows.map(\.outcome) == [outcome])
    #expect(h.row?.resolved == ended * second)
  }

  struct Closed: Sendable, CustomTestStringConvertible {
    var testDescription: String
    /// Whether the item leaves at 10 s, and whether another item takes its place.
    var leaves = true
    var replaced = false
    /// Whether sbd accepted the merge, or nil when it still runs at the close.
    var merged: Bool?
    /// The first row's outcome, or nil for the outcome of the close, and when the row ended, in seconds.
    var outcome: InboxOutcome?
    var ended: Int64
  }

  /// A merge begins on the item at 1 s and ends at 20 s. The session is removed, or the log turns off, at 30 s.
  static let closes: [Closed] = [
    Closed(testDescription: "the item is still there", leaves: false, merged: false, outcome: nil, ended: 30),
    Closed(testDescription: "the item left and the merge succeeded", merged: true, outcome: .merge, ended: 1),
    Closed(testDescription: "the item left and the merge failed", merged: false, outcome: .cleared, ended: 10),
    Closed(testDescription: "the item left and the merge still runs", merged: nil, outcome: .unknown, ended: 10),
    Closed(
      testDescription: "another item replaced it and the merge succeeded", replaced: true, merged: true,
      outcome: .merge, ended: 1),
    Closed(
      testDescription: "another item replaced it and the merge failed", replaced: true, merged: false,
      outcome: .cleared, ended: 10),
    Closed(
      testDescription: "another item replaced it and the merge still runs", replaced: true, merged: nil,
      outcome: .unknown, ended: 10),
  ]

  @Test(arguments: closes, [InboxOutcome.removed, .unknown])
  func onlyTheItemThatIsThereEndsWithItsSessionOrTheLog(_ row: Closed, _ close: InboxOutcome) {
    var h = Harness()
    h.see(Harness.item("stop:1"), at: 0)
    let merge = h.begin(.merge, at: second)
    if row.leaves { h.see(row.replaced ? Harness.item("stop:2") : nil, at: 10 * second) }
    if let merged = row.merged { h.finish(merge, succeeded: merged, at: 20 * second) }

    if close == .removed { h.remove(at: 30 * second) } else { h.stop(at: 30 * second) }

    #expect(h.rows.map(\.outcome) == [row.outcome ?? close] + (row.replaced ? [close] : []))
    #expect(h.rows.map(\.resolved) == [row.ended * second] + (row.replaced ? [30 * second] : []))
  }

  enum Running: CaseIterable { case nothing, merge, mergeAndRestart }

  /// The items that a session shows at 10 s, 20 s, and so on. A merge can run on the first one until the end, and
  /// sbd can restart before the last one.
  @Test(
    arguments: [
      ["stop:1", "stop:2", "stop:1", "stop:2"], ["stop:1", nil, "stop:1", "stop:2", "stop:1"],
      ["stop:1", "stop:2", nil, "stop:2", "stop:1"], ["stop:1", "stop:2", "stop:3", "stop:1"],
    ] as [[String?]], Running.allCases)
  func theRowsOfASessionNeverOverlap(_ refs: [String?], _ running: Running) throws {
    var h = Harness()
    var merge: InboxTracker.Token?
    for (i, ref) in refs.enumerated() {
      if i == refs.count - 1, running == .mergeAndRestart { h = Harness(open: h.rows) }
      h.see(ref.map { Harness.item($0) }, at: Int64(i + 1) * 10 * second)
      if i == 0, running != .nothing { merge = h.begin(.merge, at: 11 * second) }
    }
    let end = Int64(refs.count + 1) * 10 * second
    if let merge { h.finish(merge, at: end) }
    h.see(nil, at: end)

    for (row, next) in zip(h.rows, h.rows.dropFirst()) {
      let resolved = try #require(row.resolved)
      #expect(resolved <= next.entered)
    }
  }

  /// The first item cleared, and its ref came back in a new row while a request ran on the item that had replaced
  /// it. sbd then restarts with the last two rows open.
  @Test func aRestartContinuesTheNewestRow() {
    var before = Harness()
    before.see(Harness.item("stop:1"), at: 0)
    before.see(nil, at: 5 * second)
    before.see(Harness.item("stop:2"), at: 10 * second)
    _ = before.begin(.merge, at: 11 * second)
    before.see(Harness.item("stop:1"), at: 20 * second)

    var after = Harness(open: before.rows)
    after.see(Harness.item("stop:1"), at: 5 * minute)

    #expect(after.rows.map(\.outcome) == [.cleared, .unknown, nil])
    #expect(after.rows.map(\.entered) == [0, 10 * second, 20 * second])
    #expect(after.rows.map(\.resolved) == [5 * second, 20 * second, nil])
  }

  /// sbd stopped while a request ran on the first item. A card had replaced that item and got its answer, long before
  /// or just before the restart. The first item's ref is back after the restart.
  @Test(arguments: [11, 280] as [Int64])
  func anOlderOpenRowDoesNotTakeTheItemAfterARestart(_ answered: Int64) throws {
    try withStore { store in
      var before = Harness()
      before.see(Harness.item("stop:1"), at: 0)
      _ = before.begin(.merge, at: second)
      before.see(Harness.item("card:2", source: .card, appOnly: true), at: 10 * second)
      before.act(.card, at: answered * second)
      before.see(nil, at: (answered + 1) * second)
      for row in before.rows { try store.save(inboxItem: row) }

      var after = Harness(open: try store.inboxItems(since: 5 * minute - InboxTracker.windowMs))
      after.see(Harness.item("stop:1"), at: 5 * minute)
      for row in after.rows { try store.save(inboxItem: row) }

      let rows = try store.inboxItems()
      #expect(rows.map(\.outcome) == [.unknown, .card, nil])
      #expect(rows.map(\.entered) == [0, 10 * second, 5 * minute])
      #expect(rows.first?.resolved == 10 * second)
    }
  }

  @Test func aRequestThatBeganWithNoItemResolvesNone() {
    var h = Harness()
    let merge = h.begin(.merge, at: second)
    h.see(Harness.item(), at: 5 * second)

    h.finish(merge, at: 6 * second)
    h.see(nil, at: 7 * second)

    #expect(h.rows.map(\.outcome) == [.cleared])
  }

  /// An sbd that stops while a replaced item waits for its request leaves that item's row as `unknown`.
  @Test func aRestartEndsARowThatWaitedForItsRequest() throws {
    var before = Harness()
    before.see(Harness.item("stop:1"), at: 0)
    _ = before.begin(.merge, at: second)
    before.see(Harness.item("stop:2"), at: 10 * second)
    try #require(before.rows.map(\.resolved) == [10 * second, nil])

    var after = Harness(open: before.rows)
    after.see(Harness.item("stop:2"), at: 5 * minute)

    #expect(after.rows.map(\.outcome) == [.unknown, nil])
    #expect(after.rows.first?.resolved == 10 * second)
  }

  /// A request that began on the tracker that sbd had before the log went off and on, and whether sbd accepted it.
  @Test(arguments: [(false, true, InboxOutcome.merge), (true, false, .cleared), (false, false, .cleared)])
  func aTokenFromAnotherTrackerChangesNothing(_ oldSucceeds: Bool, _ newSucceeds: Bool, _ outcome: InboxOutcome) {
    var old = Harness()
    old.see(Harness.item(), at: 0)
    let stale = old.begin(.merge, at: second)
    var h = Harness()
    h.see(Harness.item(), at: 2 * second)
    let merge = h.begin(.merge, at: 3 * second)

    h.finish(stale, succeeded: oldSucceeds, at: 4 * second)
    h.finish(merge, succeeded: newSucceeds, at: 5 * second)
    h.see(nil, at: 6 * second)

    #expect(h.row?.outcome == outcome)
  }

  @Test func aRequestForOneItemDoesNotResolveTheNextOne() {
    var h = Harness()
    h.see(Harness.item("stop:1"), at: 0)
    h.act(.reply, at: second)
    h.see(nil, at: 2 * second)
    h.see(Harness.item("stop:2"), at: 20 * second)

    h.see(nil, at: 30 * second)

    #expect(h.rows.map(\.outcome) == [.reply, .cleared])
  }

  // MARK: The same item

  @Test func aSummaryThatReplacesTheFallbackKeepsItsRow() {
    var h = Harness()
    h.see(Harness.item("stop:1", source: .fallback, kind: .info), at: second)

    h.see(Harness.item("stop:1", source: .summary, kind: .question), at: 5 * second)

    #expect(h.rows.count == 1)
    #expect(h.row?.entered == second)
    #expect(h.row?.outcome == nil)
  }

  /// The plan keeps one row for a rule title that changes with no user action. The ref holds only the title, so sbd
  /// can't tell a reworded rule from a second problem of the same PR.
  @Test(arguments: [("2 checks failed", "3 checks failed"), ("Fix the checks", "Resolve the merge conflict")])
  func aRuleTitleThatChangesOnItsOwnKeepsItsRow(_ before: String, _ after: String) {
    var h = Harness()
    h.see(Harness.item("rule:\(before)", source: .rule, kind: .action), at: second)

    h.see(Harness.item("rule:\(after)", source: .rule, kind: .action), at: minute)

    #expect(h.rows.count == 1)
    #expect(h.row?.entered == second)
    #expect(h.row?.outcome == nil)
  }

  @Test func aRuleTitleThatChangesAfterAUserActionIsANewItem() {
    var h = Harness()
    h.see(Harness.item("rule:checks failed", source: .rule, kind: .action), at: 0)

    h.act(.option, at: second)
    h.see(Harness.item("rule:ready to merge", source: .rule, kind: .action), at: 2 * second)

    #expect(h.rows.map(\.outcome) == [.option, nil])
  }

  @Test func aRuleTitleThatChangesLongAfterAUserActionKeepsItsRow() {
    var h = Harness()
    h.see(Harness.item("rule:2 checks failed", source: .rule, kind: .action), at: 0)
    h.act(.other, at: second)

    h.see(Harness.item("rule:3 checks failed", source: .rule, kind: .action), at: 10 * minute)

    #expect(h.rows.map(\.outcome) == [nil])
  }

  @Test func aCardThatReplacesASummaryIsANewItem() {
    var h = Harness()
    h.see(Harness.item("stop:1"), at: 0)

    h.see(Harness.item("card:7", source: .card, kind: .approval), at: minute)

    #expect(h.rows.count == 2)
    #expect(h.rows.first?.resolved != nil)
    #expect(h.row?.outcome == nil)
  }

  @Test func anItemThatClearsAndReturnsSoonReopensItsRow() {
    var h = Harness()
    h.see(Harness.item(), at: second)
    h.see(nil, at: 10 * second)

    h.see(Harness.item(), at: 70 * second)

    #expect(h.rows.count == 1)
    #expect(h.row?.entered == second)
    #expect(h.row?.outcome == nil)
    #expect(h.row?.resolved == nil)
  }

  @Test func aReopenedRowTakesItsLaterOutcome() {
    var h = Harness()
    h.see(Harness.item(), at: second)
    h.see(nil, at: 10 * second)
    h.see(Harness.item(), at: 20 * second)

    h.act(.ack, at: 30 * second)
    h.see(nil, at: 31 * second)

    #expect(h.rows.map(\.outcome) == [.ack])
  }

  @Test func anItemThatReturnsMuchLaterOpensANewRow() {
    var h = Harness()
    h.see(Harness.item(), at: 0)
    h.see(nil, at: 10 * second)

    h.see(Harness.item(), at: 10 * minute)

    #expect(h.rows.map(\.outcome) == [.cleared, nil])
  }

  @Test func anotherItemSoonAfterAClearOpensANewRow() {
    var h = Harness()
    h.see(Harness.item("stop:1"), at: 0)
    h.see(nil, at: 10 * second)

    h.see(Harness.item("stop:2"), at: 20 * second)

    #expect(h.rows.map(\.outcome) == [.cleared, nil])
  }

  /// When the user typed a prompt around an item that cleared at 10 s and returned at 20 s, and how the row ends
  /// when the item leaves again at 30 s with no request.
  @Test(
    arguments: [
      ("no prompt", 1, 1, 1, InboxOutcome.cleared), ("in the gap", 1, 2, 2, .cleared),
      ("after the return", 1, 1, 2, .terminal), ("in the gap and after the return", 1, 2, 3, .terminal),
    ] as [(String, Int, Int, Int, InboxOutcome)])
  func aReopenedRowCountsPromptsFromItsReturn(
    _ name: String, _ atClear: Int, _ atReturn: Int, _ atEnd: Int, _ outcome: InboxOutcome
  ) {
    var h = Harness()
    h.see(Harness.item(), at: second, prompts: 1)
    h.see(nil, at: 10 * second, prompts: atClear)
    h.see(Harness.item(), at: 20 * second, prompts: atReturn)

    h.see(nil, at: 30 * second, prompts: atEnd)

    #expect(h.rows.map(\.outcome) == [outcome])
  }

  // MARK: Joined with the app's events

  private func joined(_ events: [ActivityEvent], entered: Int64 = minute, resolved: Int64? = 10 * minute) -> InboxItem {
    var item = InboxItem(
      session: session, ref: "hash", kind: "question", source: "summary", state: "needs_you", entered: entered)
    item.resolved = resolved
    item.outcome = .terminal
    item.join(events)
    return item
  }

  @Test func theFirstTimeOnScreenIsKept() {
    #expect(joined([shown(2 * minute), shown(3 * minute)]).shown == 2 * minute)
  }

  @Test func anItemOnScreenBeforeTheTickThatFoundItWasShownWhenItArrived() {
    #expect(joined([shown(minute - second)]).shown == minute)
  }

  @Test(arguments: [shown(0), shown(11 * minute), shown(2 * minute, "sab3cd")])
  func theEventsOfOtherItemsDoNotShowIt(_ event: ActivityEvent) {
    #expect(joined([event]).shown == nil)
  }

  /// When the Inbox showed the session, when the session's previous item ended, and when the item that arrived at
  /// one minute was first shown.
  @Test(
    arguments: [
      (minute - 2 * second, nil, minute), (minute - 4 * second, nil, nil),
      (minute - 2 * second, minute, nil), (minute - 2 * second, minute - second, nil),
      (minute - second, minute - 2 * second, minute), (minute - 2 * second, minute - 2 * second, minute),
      (minute - 2 * second, 10 * second, minute), (minute, minute, minute), (2 * minute, minute, 2 * minute),
      (2 * minute, nil, 2 * minute), (10 * minute, minute, 10 * minute), (10 * minute + 1, minute, nil),
    ] as [(Int64, Int64?, Int64?)])
  func anExposureBelongsToTheItemThatCouldHaveBeenOnScreen(_ t: Int64, _ prior: Int64?, _ shownAt: Int64?) {
    var item = InboxItem(
      session: session, ref: "hash", kind: "question", source: "summary", state: "needs_you", entered: minute)
    item.resolved = 10 * minute

    item.join([shown(t)], after: prior)

    #expect(item.shown == shownAt)
  }

  @Test func aVisitWhileTheItemIsOpenOpensIt() {
    #expect(joined([nav("session", 2 * minute, session)]).opened)
  }

  @Test(arguments: [nav("session", 11 * minute, session), nav("session", 2 * minute, "sab3cd")])
  func otherVisitsDoNotOpenIt(_ event: ActivityEvent) {
    #expect(!joined([event]).opened)
  }

  @Test func anItemThatArrivesInItsOwnSessionSaysSo() {
    #expect(joined([nav("session", 0, session)]).alreadyThere == true)
    #expect(joined([nav("session", 0, session), nav("board", second)]).alreadyThere == false)
  }

  struct Answer: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var events: [ActivityEvent]
    var place: ActionPlace?
  }

  private static let inTerminal = [nav("inbox", 0), shown(2 * minute, terminal: true)]

  /// The events before an item that was answered in claude's terminal at 10 minutes, and the place of the answer.
  static let answers: [Answer] = [
    Answer(testDescription: "the Inbox with no exposure", events: [nav("inbox", 0)], place: .other),
    Answer(testDescription: "the Inbox showed the item's terminal", events: inTerminal, place: .inboxTerminal),
    Answer(
      testDescription: "the Inbox showed the item's summary",
      events: [nav("inbox", 0), shown(2 * minute, terminal: false)], place: .other),
    Answer(
      testDescription: "an exposure that names no pane", events: [nav("inbox", 0), shown(2 * minute)],
      place: .other),
    Answer(
      testDescription: "the Inbox showed another session's terminal",
      events: [nav("inbox", 0), shown(2 * minute, "sab3cd", terminal: true)], place: .other),
    Answer(
      testDescription: "the app went to the background after the exposure",
      events: inTerminal + [app("deactivate", 3 * minute)], place: .other),
    Answer(
      testDescription: "the app came back and showed the terminal again",
      events: inTerminal + [
        app("deactivate", 3 * minute), app("activate", 4 * minute), shown(4 * minute, terminal: true),
      ], place: .inboxTerminal),
    Answer(
      testDescription: "the app came back and no exposure followed",
      events: inTerminal + [app("deactivate", 3 * minute), app("activate", 4 * minute)], place: .other),
    Answer(
      testDescription: "the user left the Inbox after the exposure",
      events: inTerminal + [nav("board", 3 * minute)], place: .other),
    Answer(
      testDescription: "the Inbox moved to another item long before the answer",
      events: inTerminal + [shown(3 * minute, "sab3cd", terminal: true)], place: .other),
    Answer(
      testDescription: "the Inbox moved on as the answer landed",
      events: inTerminal + [shown(10 * minute - second, "sab3cd", terminal: true)], place: .inboxTerminal),
    Answer(
      testDescription: "the pane changed to the summary",
      events: inTerminal + [shown(3 * minute, terminal: false)], place: .other),
    Answer(
      testDescription: "the pane changed to the terminal",
      events: [nav("inbox", 0), shown(2 * minute, terminal: false), shown(3 * minute, terminal: true)],
      place: .inboxTerminal),
    Answer(
      testDescription: "an exposure after the answer",
      events: [nav("inbox", 0), shown(11 * minute, terminal: true)], place: .other),
    Answer(
      testDescription: "the session's own view", events: [nav("inbox", 0), nav("session", 2 * minute, session)],
      place: .session),
    Answer(
      testDescription: "the session's own view with the app in the background",
      events: [nav("session", 2 * minute, session), app("deactivate", 3 * minute)], place: .other),
    Answer(
      testDescription: "another session's view", events: [nav("session", 2 * minute, "sab3cd")], place: .other),
    Answer(testDescription: "the Board", events: [nav("board", 0)], place: .other),
    Answer(
      testDescription: "the app went to the background before the tick saw the answer",
      events: inTerminal + [app("deactivate", 10 * minute - second)], place: .inboxTerminal),
    Answer(
      testDescription: "the user left the Inbox before the tick saw the answer",
      events: inTerminal + [nav("board", 10 * minute - second)], place: .inboxTerminal),
    Answer(
      testDescription: "the pane changed to the summary before the tick saw the answer",
      events: inTerminal + [shown(10 * minute - second, terminal: false)], place: .inboxTerminal),
    Answer(
      testDescription: "the app quit before the tick saw the answer",
      events: inTerminal + [app("quit", 10 * minute - second)], place: .inboxTerminal),
    Answer(
      testDescription: "the app went to the background longer before the answer than a tick takes",
      events: inTerminal + [app("deactivate", 10 * minute - 4 * second)], place: .other),
    Answer(
      testDescription: "the session's own view, left before the tick saw the answer",
      events: [nav("session", 2 * minute, session), app("deactivate", 10 * minute - second)], place: .session),
    Answer(
      testDescription: "the session's own view, then the Inbox before the tick saw the answer",
      events: [nav("session", 2 * minute, session), nav("inbox", 10 * minute - second)], place: .session),
    Answer(
      testDescription: "the Inbox showed the terminal just before the answer",
      events: [nav("board", 0), nav("inbox", 10 * minute - 2 * second), shown(10 * minute - second, terminal: true)],
      place: .inboxTerminal),
    Answer(
      testDescription: "the user opened the session just before the answer",
      events: inTerminal + [nav("session", 10 * minute - second, session)], place: .session),
    Answer(testDescription: "no events", events: [], place: .other),
    Answer(
      testDescription: "the move into the Inbox is stamped after the pane's stay began",
      events: [nav("board", 0), shown(2 * minute, terminal: true), nav("inbox", 2 * minute + 100)],
      place: .inboxTerminal),
    Answer(
      testDescription: "the move into the Inbox and the exposure have one time",
      events: [nav("board", 0), shown(2 * minute, terminal: true), nav("inbox", 2 * minute)], place: .inboxTerminal),
    Answer(
      testDescription: "the user left the Inbox and came back with no new exposure",
      events: inTerminal + [nav("board", 3 * minute), nav("inbox", 4 * minute)], place: .other),
    Answer(
      testDescription: "a move into the Inbox after the session's own view",
      events: [nav("session", 2 * minute, session), nav("inbox", 3 * minute)], place: .other),
  ]

  @Test(arguments: answers)
  func aTerminalAnswerTakesThePlaceThatTheEventsShow(_ row: Answer) {
    #expect(joined(row.events).place == row.place)
  }

  /// The Inbox showed the terminal pane for the session's previous item, which ended as this one arrived. The pane
  /// is the same one, so the answer in it was given in the Inbox. Only the time of the first exposure is unknown.
  @Test(arguments: [minute - 2 * second, minute - 30 * second])
  func anExposureOfThePreviousItemsTerminalStillPlacesTheAnswer(_ exposure: Int64) {
    var item = InboxItem(
      session: session, ref: "hash", kind: "approval", source: "card", state: "needs_you", entered: minute)
    (item.resolved, item.outcome) = (10 * minute, .terminal)

    item.join([nav("inbox", 0), shown(exposure, terminal: true)], after: minute)

    #expect(item.place == .inboxTerminal)
    #expect(item.shown == nil)
  }

  struct Arrival: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var first: [ActivityEvent]
    var second: [ActivityEvent]
    var there: Bool
  }

  private static let inSession = nav("session", 0, session)

  /// The events of two joins of one open item that arrived at one minute, and whether its session was on screen then.
  static let arrivals: [Arrival] = [
    Arrival(testDescription: "the nav arrives after the first join", first: [], second: [inSession], there: true),
    Arrival(
      testDescription: "a later nav arrives after the first join", first: [nav("board", 0)],
      second: [nav("board", 0), nav("session", 30 * second, session)], there: true),
    Arrival(
      testDescription: "a nav away arrives after the first join", first: [inSession],
      second: [inSession, nav("board", 30 * second)], there: false),
    Arrival(testDescription: "the nav is deleted before the second join", first: [inSession], second: [], there: true),
    Arrival(testDescription: "the same nav in both joins", first: [inSession], second: [inSession], there: true),
    Arrival(testDescription: "no nav in either join", first: [], second: [], there: false),
    Arrival(
      testDescription: "a nav to another session", first: [nav("session", 0, "sab3cd")],
      second: [nav("session", 0, "sab3cd")], there: false),
    Arrival(
      testDescription: "a nav after the arrival", first: [], second: [nav("session", 2 * minute, session)],
      there: false),
  ]

  @Test(arguments: arrivals)
  func eachJoinReadsWhereTheUserWasWhenTheItemArrived(_ row: Arrival) {
    var item = InboxItem(
      session: session, ref: "hash", kind: "question", source: "summary", state: "needs_you", entered: minute)

    item.join(row.first)
    item.join(row.second)

    #expect(item.alreadyThere == row.there)
  }

  /// The exposures that two joins of one open item read, and the time that the row keeps. The item arrived at 10 s.
  @Test(
    arguments: [
      ("an earlier exposure arrives after the first join", [30], [15, 30], 15),
      ("a later exposure arrives after the first join", [15], [15, 30], 15),
      ("the exposure is deleted before the second join", [30], [], 30),
      ("the earlier exposure is deleted before the second join", [15, 30], [30], 15),
      ("the only exposure arrives after the first join", [], [15], 15),
      ("no exposure", [], [], nil),
    ] as [(String, [Int64], [Int64], Int64?)])
  func shownIsTheEarliestExposureThatAnyJoinRead(
    _ name: String, _ before: [Int64], _ after: [Int64], _ kept: Int64?
  ) {
    var item = InboxItem(
      session: session, ref: "hash", kind: "question", source: "summary", state: "needs_you", entered: 10 * second)

    item.join(before.map { shown($0 * second) })
    item.join(after.map { shown($0 * second) })

    #expect(item.shown == kept.map { $0 * second })
  }

  /// A terminal answer keeps the place that an earlier join found when sbd has deleted the events.
  @Test func aSecondJoinWithoutTheEventsKeepsThePlaceOfATerminalAnswer() {
    var item = joined(Self.inTerminal)

    item.join([])

    #expect(item.place == .inboxTerminal)
  }

  @Test func aSecondJoinWithoutTheEventsKeepsWhatTheFirstFound() {
    var item = joined([nav("session", 0, session), nav("session", 2 * minute, session), shown(3 * minute)])
    let before = item

    item.join([])

    #expect(item == before)
  }

  // MARK: Requests

  @Test(
    arguments: [
      ("ack", ["undo": true]), ("done", ["done": false]), ("rename", [:]), ("decision-save", [:]),
      ("review", [:]), ("send-group", ["group": "g1"]), ("send-group", ["confirmed": true, "from": "sab2cd"]),
    ] as [(String, JSON)])
  func aRequestThatResolvesNothingHasNoOutcome(_ op: String, _ args: JSON) {
    #expect(InboxOutcome(op: op, args: args) == nil)
  }

  @Test(
    arguments: [
      ("choose", ["action": "send"], .option), ("choose", ["action": "reply"], .reply),
      ("choose", ["action": "merge"], .merge), ("choose", ["action": "dismiss"], .ack),
      ("choose", ["action": "done"], .done), ("choose", ["action": "pause"], .pause),
      ("choose", ["action": "allow"], .card),
      ("choose", ["action": "answer"], .card), ("merge", [:], .merge), ("merge", ["dismiss": true], .ack),
      ("review", ["reviewers": ["ann"]], .other), ("review", ["dismiss": true], .ack),
      ("followup-start", [:], .other), ("send-group", ["confirmed": true], .reply),
    ] as [(String, JSON, InboxOutcome)])
  func aRequestThatResolvesAnItemHasItsOutcome(_ op: String, _ args: JSON, _ outcome: InboxOutcome) {
    #expect(InboxOutcome(op: op, args: args) == outcome)
  }

  // MARK: Log off

  @Test func stoppingEndsEachItemAsUnknown() {
    var h = Harness()
    h.see(Harness.item(), at: 0)

    let ended = h.tracker.stop(at: minute)

    #expect(ended.map(\.outcome) == [.unknown])
    #expect(h.tracker.stop(at: minute).isEmpty)
  }

  // MARK: Restart

  @Test func aRestartKeepsTheRowOfAnItemThatIsStillThere() throws {
    var before = Harness()
    before.see(Harness.item(), at: second)
    let open = try #require(before.row)

    var after = Harness(open: [open])
    after.see(Harness.item(), at: 5 * minute)

    #expect(after.rows.map(\.id) == [open.id])
    #expect(after.row?.entered == second)
    #expect(after.row?.outcome == nil)
  }

  @Test func anItemFromBeforeARestartStillGetsItsOutcome() throws {
    var before = Harness()
    before.see(Harness.item(), at: second)
    var after = Harness(open: [try #require(before.row)])
    after.see(Harness.item(), at: 5 * minute)

    after.act(.reply, at: 6 * minute)
    after.see(nil, at: 6 * minute + second)

    #expect(after.rows.map(\.outcome) == [.reply])
  }

  @Test func anItemThatLeftDuringARestartIsUnknown() throws {
    var before = Harness()
    before.see(Harness.item(), at: second)

    var after = Harness(open: [try #require(before.row)])
    after.see(nil, at: 5 * minute)

    #expect(after.row?.outcome == .unknown)
  }

  @Test func aPromptTypedDuringARestartIsUnknownAndNotTheTerminal() throws {
    var before = Harness()
    before.see(Harness.item(), at: second, prompts: 1)

    var after = Harness(open: [try #require(before.row)])
    after.see(nil, at: 5 * minute, prompts: 2)

    #expect(after.row?.outcome == .unknown)
  }

  @Test func anotherItemAfterARestartClosesTheOldRowAsUnknown() throws {
    var before = Harness()
    before.see(Harness.item("stop:1"), at: second)

    var after = Harness(open: [try #require(before.row)])
    after.see(Harness.item("stop:2"), at: 5 * minute)

    #expect(after.rows.map(\.outcome) == [.unknown, nil])
  }

  /// A row that ended at 10 s before a restart, the item that the session has 10 s or 10 minutes after it, and
  /// whether the row opens again.
  @Test(
    arguments: [
      ("cleared, same item, soon", InboxOutcome.cleared, "stop:1", 20 * second, true),
      ("cleared, same item, much later", .cleared, "stop:1", 10 * minute, false),
      ("cleared, another item", .cleared, "stop:2", 20 * second, false),
      ("answered, same item, soon", .reply, "stop:1", 20 * second, false),
      ("unknown, same item, soon", .unknown, "stop:1", 20 * second, false),
    ] as [(String, InboxOutcome, String, Int64, Bool)])
  func aRowThatClearedJustBeforeARestartOpensAgain(
    _ name: String, _ outcome: InboxOutcome, _ ref: String, _ back: Int64, _ reopens: Bool
  ) throws {
    var before = Harness()
    before.see(Harness.item("stop:1"), at: second)
    var ended = try #require(before.row)
    (ended.resolved, ended.outcome) = (10 * second, outcome)

    var after = Harness(open: [ended])
    after.see(Harness.item(ref), at: back)

    #expect(after.rows.count == (reopens ? 1 : 2))
    #expect(after.rows.first?.outcome == (reopens ? nil : outcome))
    #expect(after.row?.outcome == nil)
    #expect(after.row?.resolved == nil)
  }

  struct Cleared: Sendable, CustomTestStringConvertible {
    var testDescription: String
    /// How many items of the session cleared, 10 s apart from 5 s on, and which of them returns.
    var cleared: Int
    var returns: Int
    /// How long after its clear the item returns.
    var after: Int64
    var restart: Bool
    var reopens: Bool
  }

  static let clears: [Cleared] = [false, true].flatMap { restart in
    let how = restart ? "after a restart" : "with no restart"
    return [
      Cleared(
        testDescription: "one cleared, it returns, \(how)", cleared: 1, returns: 0, after: 20 * second,
        restart: restart, reopens: true),
      Cleared(
        testDescription: "two cleared, the first returns, \(how)", cleared: 2, returns: 0, after: 20 * second,
        restart: restart, reopens: false),
      Cleared(
        testDescription: "two cleared, the last returns, \(how)", cleared: 2, returns: 1, after: 20 * second,
        restart: restart, reopens: true),
      Cleared(
        testDescription: "three cleared, the first returns, \(how)", cleared: 3, returns: 0, after: 30 * second,
        restart: restart, reopens: false),
      Cleared(
        testDescription: "three cleared, the last returns, \(how)", cleared: 3, returns: 2, after: 20 * second,
        restart: restart, reopens: true),
      Cleared(
        testDescription: "two cleared, the first returns past the window, \(how)", cleared: 2, returns: 0,
        after: InboxTracker.windowMs + second, restart: restart, reopens: false),
    ]
  }

  @Test(arguments: clears)
  func onlyTheNewestRowThatClearedInTheWindowOpensAgain(_ row: Cleared) {
    var h = Harness()
    for i in 0..<row.cleared {
      h.see(Harness.item("stop:\(i)"), at: Int64(i) * 10 * second + second)
      h.see(nil, at: Int64(i) * 10 * second + 5 * second)
    }
    if row.restart { h = Harness(open: h.rows) }

    h.see(Harness.item("stop:\(row.returns)"), at: Int64(row.returns) * 10 * second + 5 * second + row.after)

    #expect(h.rows.count == row.cleared + (row.reopens ? 0 : 1))
    #expect(h.rows[row.returns].outcome == (row.reopens ? nil : .cleared))
    #expect(h.rows.count { $0.resolved == nil } == 1)
  }

  @Test func aRowThatClearedBeforeARestartAndStaysAwayIsNotSavedAgain() throws {
    var before = Harness()
    before.see(Harness.item(), at: second)
    var ended = try #require(before.row)
    (ended.resolved, ended.outcome) = (10 * second, .cleared)
    var tracker = InboxTracker(restoring: [ended])

    #expect(tracker.observe(session, nil, prompts: 1, live: true, at: 20 * second).isEmpty)
    #expect(tracker.removeAll(except: [], at: 30 * second).isEmpty)
  }
}
