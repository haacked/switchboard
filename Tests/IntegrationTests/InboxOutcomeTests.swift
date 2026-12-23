import Foundation
import SwitchboardCore
import Testing

private let day: Int64 = 24 * 3600 * 1000

extension Instance {
  /// The rows of `table`, each as an object by column. A missing table throws.
  fileprivate func table(_ table: String) throws -> [JSON] {
    let r = try sqlite("SELECT * FROM \(table)", "-json")
    guard r.status == 0 else { throw TestError(description: "sqlite3 on \(table): \(r.stderr)") }
    if r.stdout.allSatisfy(\.isWhitespace) { return [] }
    return try #require(JSON.parse(r.stdout)?.array)
  }

  fileprivate func inboxItems(_ session: String) throws -> [JSON] {
    try table("inbox_items").filter { $0["session"]?.string == session }
  }

  /// Runs a tick, so a check that nothing changed can't run too early.
  fileprivate func tickOnce() throws { try advanceClock(1) }

  /// Waits for the session's open row whose item came from one of `sources`. A row that a summary took over may still
  /// name the fallback. An earlier item, such as the one before claude
  /// takes its first prompt, can have a row of its own.
  @discardableResult
  fileprivate func waitForOpenItem(_ session: String, _ sources: [TriageSource] = [.summary, .fallback]) throws
    -> JSON
  {
    let names = sources.map(\.rawValue)
    let rows = try waitFor(
      "an open item of \(session) from \(names)",
      fetch: { try inboxItems(session).filter { !$0.closed && names.contains($0["source"]?.string ?? "") } }
    ) { !$0.isEmpty }
    return rows[0]
  }

  /// The row that `open` was, as it is now.
  fileprivate func current(_ open: JSON) throws -> JSON? {
    try inboxItems(open["session"]?.string ?? "").first { $0["entered"] == open["entered"] }
  }

  /// Waits until the row that `open` was has its final outcome. sbd saves `unknown` for an item that leaves while a
  /// request on it runs, and a later tick replaces it. A caller that expects `unknown` to stay passes `unknown`.
  @discardableResult
  fileprivate func waitForClose(_ open: JSON, unknown: Bool = false) throws -> JSON {
    try waitFor("the item to close", fetch: { try current(open) }) {
      $0.closed && ($0["outcome"]?.string == "unknown") == unknown
    }
  }

  /// A session that asks a question with two options, whose item has an open row.
  fileprivate func askingSession() throws -> (SessionSummary, JSON) {
    try sb("activity", "on")
    let s = try new(prompt: "ask")
    let asked = try waitFor(s.id, "the summary") { $0.triage?.source == .summary }
    return (asked, try waitForOpenItem(s.id))
  }

  fileprivate func choose(_ s: SessionSummary, _ extra: [String: JSON] = [:]) throws {
    let ref = try #require(s.triage).ref
    let args: [String: JSON] = ["session": .string(s.id), "option": "1", "ref": .string(ref)]
    _ = try client.call("choose", args.merging(extra) { $1 })
  }
}

extension JSON {
  fileprivate var closed: Bool { self["outcome"]?.string != nil }
  /// Whether a column holds a time or a true flag.
  fileprivate func isSet(_ column: String) -> Bool { (self[column]?.int ?? 0) != 0 }
}

@Suite(.blocking(timeLimit: .seconds(180))) struct InboxOutcomeTests {
  static let build = "f80770812c4b5d6e7f8091a2b3c4d5e6f7a8b9c0"

  // MARK: One item through each path

  @Test func anOptionResolvesTheItemInTheInbox() throws {
    let sbd = try Instance()
    let (s, open) = try sbd.askingSession()

    try sbd.choose(s, ["place": "inbox"])

    let row = try sbd.waitForClose(open)
    #expect(row["outcome"]?.string == "option")
    #expect(row["place"]?.string == "inbox")
  }

  @Test func aTypedReplyResolvesTheItem() throws {
    let sbd = try Instance()
    let (s, open) = try sbd.askingSession()
    let ref = try #require(s.triage).ref

    _ = try sbd.client.call(
      "send",
      ["session": .string(s.id), "text": "Use MySQL.", "ref": .string(ref), "via": "inbox", "place": "inbox"])

    #expect(try sbd.waitForClose(open)["outcome"]?.string == "reply")
  }

  @Test func aCardAnswerResolvesTheItem() throws {
    let sbd = try Instance()
    try sbd.sb("activity", "on")
    let s = try sbd.newEdit()
    let open = try sbd.waitForOpenItem(s.id, [.card])

    _ = try sbd.client.call(
      "answer",
      [
        "session": .string(s.id), "card": .number(Double(try #require(s.cards.first).id)), "behavior": "allow",
        "place": "inbox",
      ])

    #expect(try sbd.waitForClose(open)["outcome"]?.string == "card")
  }

  @Test func anAcknowledgeResolvesTheItem() throws {
    let sbd = try Instance()
    let (s, open) = try sbd.askingSession()

    try sbd.sb("ack", s.id)

    #expect(try sbd.waitForClose(open)["outcome"]?.string == "ack")
  }

  @Test func aPromptTypedInTheTerminalResolvesTheItem() throws {
    let sbd = try Instance()
    let (s, open) = try sbd.askingSession()

    try sbd.type(s.id, "hello again")

    #expect(try sbd.waitForClose(open)["outcome"]?.string == "terminal")
  }

  @Test func aCardAnsweredInTheTerminalResolvesTheItem() throws {
    let sbd = try Instance()
    try sbd.sb("activity", "on")
    let s = try sbd.new(prompt: "perm touch y")
    try sbd.waitFor(s.id, "the card") { !$0.cards.isEmpty }
    let open = try sbd.waitForOpenItem(s.id, [.card])

    try sbd.type(s.id, "y")

    #expect(try sbd.waitForClose(open)["outcome"]?.string == "terminal")
  }

  @Test func theRowOutlivesARemovedSession() throws {
    let sbd = try Instance()
    let (s, open) = try sbd.askingSession()

    try sbd.sb("rm", s.id)

    #expect(try sbd.waitForClose(open)["outcome"]?.string == "removed")
  }

  @Test func markingTheSessionDoneResolvesTheItem() throws {
    let sbd = try Instance()
    let (s, open) = try sbd.askingSession()

    _ = try sbd.client.call("done", ["session": .string(s.id), "done": true, "place": "session"])

    let row = try sbd.waitForClose(open)
    #expect(row["outcome"]?.string == "done")
    #expect(row["place"]?.string == "session")
  }

  @Test func aSnoozeResolvesTheItem() throws {
    let sbd = try Instance()
    let (s, open) = try sbd.askingSession()
    let tomorrow = ISO8601DateFormatter().string(from: Date().addingTimeInterval(24 * 3600))

    _ = try sbd.client.call("snooze", ["session": .string(s.id), "until": .string(tomorrow)])

    #expect(try sbd.waitForClose(open)["outcome"]?.string == "snooze")
  }

  @Test func aPauseResolvesTheItem() throws {
    let sbd = try Instance()
    let (s, open) = try sbd.askingSession()

    _ = try sbd.client.call("pause", ["session": .string(s.id)])

    #expect(try sbd.waitForClose(open)["outcome"]?.string == "pause")
  }

  @Test func pausingAProjectResolvesEachMembersItem() throws {
    let sbd = try Instance()
    let (a, openA) = try sbd.askingSession()
    let (b, openB) = try sbd.askingSession()
    let group = try addGroup(sbd, "Flags", a.id, b.id).id

    _ = try sbd.client.call("pause", ["group": .string(group)])

    #expect(try sbd.waitForClose(openA)["outcome"]?.string == "pause")
    #expect(try sbd.waitForClose(openB)["outcome"]?.string == "pause")
  }

  @Test func aMessageToAProjectAnswersEachMembersItem() throws {
    let sbd = try Instance()
    let (a, openA) = try sbd.askingSession()
    let (b, openB) = try sbd.askingSession()
    let group = try addGroup(sbd, "Flags", a.id, b.id).id

    _ = try sbd.client.call(
      "send-group",
      [
        "group": .string(group), "text": "go on", "confirmed": true,
        "targets": .array([.string(a.id), .string(b.id)]),
      ])

    #expect(try sbd.waitForClose(openA)["outcome"]?.string == "reply")
    #expect(try sbd.waitForClose(openB)["outcome"]?.string == "reply")
  }

  @Test func aProjectMessageThatExpiresIsCleared() throws {
    let messages = GroupMessageTests()
    let s = try messages.setup(idleStopSeconds: 86_400, sender: "hello")
    try s.sbd.sb("activity", "on")
    _ = try messages.open(s)
    let open = try s.sbd.waitForOpenItem(s.sender.id, [.card])

    try s.sbd.advanceClock(GroupMessageTests.expiryMs)

    #expect(try s.sbd.waitForClose(open)["outcome"]?.string == "cleared")
  }

  /// The card's session is not one of the message's targets, and a cancelled message has no deliveries.
  @Test(arguments: ["allow", "deny"])
  func anAnswerToAProjectMessagesCardResolvesTheItem(_ behavior: String) throws {
    let messages = GroupMessageTests()
    let s = try messages.setup(idleStopSeconds: 86_400, sender: "hello")
    try s.sbd.sb("activity", "on")
    let card = try messages.open(s)
    let open = try s.sbd.waitForOpenItem(s.sender.id, [.card])

    _ = try s.sbd.client.call(
      "answer",
      [
        "session": .string(s.sender.id), "card": .number(Double(card)), "behavior": .string(behavior),
        "place": "inbox",
      ])

    let row = try s.sbd.waitForClose(open)
    #expect(row["outcome"]?.string == "card")
    #expect(row["place"]?.string == "inbox")
  }

  enum WaitClear: CaseIterable {
    case onTheOperator, onTheConversationThatHandedItOff, everyWaitOfTheConversation
  }

  /// The Operator holds the wait, the conversation handed it off, and the item of a third session lists it.
  @Test(arguments: WaitClear.allCases)
  func clearingAWaitThatTheOperatorHoldsResolvesTheItemThatListsIt(_ how: WaitClear) throws {
    let asks = OperatorAskTests()
    let sbd = try Instance()
    let op = try asks.idleOperator(sbd)
    let kid = try sbd.new(name: "kid")
    let c = try asks.conversation(sbd, "Plan the cache fix")
    try sbd.sb("wait", c.id, "--kind", "session", "--target", kid.id, "--state", "done", "--then", "rm")
    let wait = try #require(try asks.handoff.theOperator(sbd).waits.last)
    try #require(wait.handedFrom?.id == c.id)
    try sbd.sb("activity", "on")
    try sbd.advanceClock(25 * WaitTests.hourMs)
    try sbd.waitFor(kid.id, "the held item") { $0.triage?.ref.hasPrefix("held:") == true }
    let open = try sbd.waitForOpenItem(kid.id, [.report])

    var args: [String: JSON] = ["session": .string(how == .onTheOperator ? op.id : c.id), "place": "inbox"]
    if how != .everyWaitOfTheConversation { args["wait"] = .string(wait.id) }
    _ = try sbd.client.call("clear-wait", args)

    let row = try sbd.waitForClose(open)
    #expect(row["outcome"]?.string == "other")
    #expect(row["place"]?.string == "inbox")
  }

  /// The item lists only an overdue wait, so the clear of another wait says nothing about the item. The request
  /// names the Operator, which holds a conversation's wait, or the item's own session, which holds a wait that is
  /// not overdue.
  @Test(arguments: [false, true])
  func clearingAWaitThatTheItemDoesNotListLeavesTheItemToEndOnItsOwn(_ ownSession: Bool) throws {
    let asks = OperatorAskTests()
    let messages = GroupMessageTests()
    let s = try messages.setup(idleStopSeconds: 86_400, sender: "hello")
    let op = try asks.idleOperator(s.sbd)
    let c = try asks.conversation(s.sbd, "Plan the cache fix")
    try s.sbd.sb("wait", c.id, "--kind", "session", "--target", s.sender.id, "--state", "done", "--then", "rm")
    let wait = try #require(try asks.handoff.theOperator(s.sbd).waits.last)
    if ownSession { try s.sbd.sb("wait", s.sender.id, "--kind", "date", "--until", "2090-03-12 02:30") }
    try s.sbd.sb("activity", "on")
    _ = try messages.open(s)
    let open = try s.sbd.waitForOpenItem(s.sender.id, [.card])
    try s.sbd.advanceClock(GroupMessageTests.expiryMs - 60_000)

    let args: [String: JSON] =
      ownSession ? ["session": .string(s.sender.id)] : ["session": .string(op.id), "wait": .string(wait.id)]
    _ = try s.sbd.client.call("clear-wait", args.merging(["place": "inbox"]) { $1 })
    try s.sbd.advanceClock(60_000)

    #expect(try s.sbd.waitForClose(open)["outcome"]?.string == "cleared")
  }

  // MARK: Between ticks

  /// An sbd that ticks only when the clock moves.
  private func untickedSbd() throws -> Instance {
    let sbd = try Instance(idleStopSeconds: 600, config: ["tickSeconds": 3600])
    try sbd.sb("activity", "on")
    return sbd
  }

  @Test func aRequestResolvesAnItemThatNoTickHasSeen() throws {
    let sbd = try untickedSbd()
    let s = try sbd.new(prompt: "ask")
    try sbd.waitFor(s.id, "the summary") { $0.triage?.source == .summary }

    _ = try sbd.client.call("done", ["session": .string(s.id), "done": true, "place": "inbox"])
    try sbd.tickOnce()

    let rows = try sbd.waitFor("the item's row", fetch: { try sbd.inboxItems(s.id) }) { $0.contains(where: \.closed) }
    #expect(rows.map { $0["outcome"]?.string } == ["done"])
    #expect(rows.map { $0["place"]?.string } == ["inbox"])
  }

  @Test func aRequestResolvesTheItemThatReplacedTheOneFromTheLastTick() throws {
    let sbd = try untickedSbd()
    let s = try sbd.new(prompt: "ask")
    let first = try sbd.waitFor(s.id, "the summary") { $0.triage?.source == .summary }
    try sbd.tickOnce()
    try sbd.waitForOpenItem(s.id)
    _ = try sbd.client.call("send", ["session": .string(s.id), "text": "ask", "via": "inbox", "place": "inbox"])
    try sbd.waitFor(s.id, "the second ask") { $0.triage?.source == .summary && $0.triage?.ref != first.triage?.ref }

    _ = try sbd.client.call("done", ["session": .string(s.id), "done": true, "place": "session"])
    try sbd.tickOnce()

    let rows = try sbd.waitFor("both rows", fetch: { try sbd.inboxItems(s.id) }) { $0.count { $0.closed } == 2 }
    #expect(rows.map { $0["outcome"]?.string } == ["reply", "done"])
    #expect(rows.map { $0["place"]?.string } == ["inbox", "session"])
  }

  /// sbd can't save the item that replaced the one from the last tick. The request acted on the new item, so the
  /// earlier one keeps the outcome of its own request.
  @Test func aRequestIsNotCreditedToAnEarlierItemWhenTheCurrentOneCannotBeSaved() throws {
    let sbd = try untickedSbd()
    let s = try sbd.new(prompt: "ask")
    let first = try sbd.waitFor(s.id, "the summary") { $0.triage?.source == .summary }
    try sbd.tickOnce()
    try sbd.waitForOpenItem(s.id)
    _ = try sbd.client.call("send", ["session": .string(s.id), "text": "ask", "via": "inbox", "place": "inbox"])
    try sbd.waitFor(s.id, "the second ask") { $0.triage?.source == .summary && $0.triage?.ref != first.triage?.ref }
    let refuse = "CREATE TRIGGER refuse BEFORE INSERT ON inbox_items BEGIN SELECT RAISE(ABORT, 'refused'); END"
    try #require(try sbd.sqlite(refuse).status == 0)

    _ = try sbd.client.call("done", ["session": .string(s.id), "done": true, "place": "session"])
    try #require(try sbd.sqlite("DROP TRIGGER refuse").status == 0)
    try sbd.tickOnce()

    let rows = try sbd.waitFor("the first row", fetch: { try sbd.inboxItems(s.id) }) { $0.contains(where: \.closed) }
    #expect(rows.first?["outcome"]?.string == "reply")
    #expect(!rows.contains { $0["outcome"]?.string == "done" })
  }

  // MARK: Log off

  enum Off: CaseIterable {
    case byRequest, whileDown
    /// The log goes off while sbd is down, and the request that turns it on comes before the first tick.
    case whileDownWithNoTick
  }

  /// However the log goes off, the open row ends, and the item that still waits when the log turns on again gets a
  /// new row.
  @Test(arguments: Off.allCases)
  func noRowStaysOpenOnceTheLogIsOff(_ how: Off) throws {
    let sbd = try untickedSbd()
    let s = try sbd.new(prompt: "ask")
    try sbd.waitFor(s.id, "the summary") { $0.triage?.source == .summary }
    try sbd.tickOnce()
    let open = try sbd.waitForOpenItem(s.id)

    if how == .byRequest {
      try sbd.sb("activity", "off")
      #expect(try sbd.current(open)?["outcome"]?.string == "unknown")
      sbd.stopSbd()
      try sbd.startSbd()
    } else {
      sbd.stopSbd()
      try "off\n".write(toFile: sbd.home.activityLog, atomically: true, encoding: .utf8)
      try sbd.startSbd()
      if how == .whileDown { try sbd.tickOnce() }
    }
    if how != .whileDownWithNoTick { try sbd.waitForClose(open, unknown: true) }

    try sbd.sb("activity", "on")
    try sbd.tickOnce()
    let rows = try sbd.waitFor("a new row", fetch: { try sbd.inboxItems(s.id) }) { $0.count == 2 }
    #expect(rows.map { $0["outcome"]?.string } == ["unknown", nil])
  }

  /// An sbd whose session has an open row, and which then can't save any row.
  private func sbdThatCannotSaveItems(stopped: Bool) throws -> (Instance, JSON) {
    let sbd = try untickedSbd()
    let s = try sbd.new(prompt: "ask")
    try sbd.waitFor(s.id, "the summary") { $0.triage?.source == .summary }
    try sbd.tickOnce()
    let open = try sbd.waitForOpenItem(s.id)
    if stopped {
      sbd.stopSbd()
      try "off\n".write(toFile: sbd.home.activityLog, atomically: true, encoding: .utf8)
    }
    for change in ["INSERT", "UPDATE"] {
      let refuse =
        "CREATE TRIGGER refuse_\(change) BEFORE \(change) ON inbox_items BEGIN SELECT RAISE(ABORT, 'refused'); END"
      try #require(try sbd.sqlite(refuse).status == 0)
    }
    if stopped { try sbd.startSbd() }
    return (sbd, open)
  }

  private func letItSaveItems(_ sbd: Instance) throws {
    try #require(try sbd.sqlite("DROP TRIGGER refuse_INSERT; DROP TRIGGER refuse_UPDATE").status == 0)
  }

  /// sbd can't save the end of the open row. The log is off all the same, and a tick five minutes later ends the row
  /// at the time that the log turned off.
  @Test func theLogTurnsOffWhenSbdCannotEndTheOpenRow() throws {
    let (sbd, open) = try sbdThatCannotSaveItems(stopped: false)

    try sbd.sb("activity", "off")

    #expect(try !sbd.activityStatus().enabled)
    #expect(try String(contentsOfFile: sbd.home.activityLog, encoding: .utf8) == "off\n")
    #expect(try sbd.recordActivity([navNow()])["stored"]?.int == 0)
    #expect(try sbd.current(open)?.closed == false)
    try letItSaveItems(sbd)
    try sbd.advanceClock(300_000)
    let closed = try sbd.waitForClose(open, unknown: true)
    let lasted = try #require(closed["resolved"]?.int) - (try #require(closed["entered"]?.int))
    #expect(lasted < 150_000)
  }

  /// sbd starts with the log off and a row open from before. It can't end the row, so the log stays off.
  @Test func theLogStaysOffWhenSbdCannotEndTheRowFromBefore() throws {
    let (sbd, open) = try sbdThatCannotSaveItems(stopped: true)

    #expect(try sbd.run("activity", "on").status != 0)

    #expect(try !sbd.activityStatus().enabled)
    #expect(try String(contentsOfFile: sbd.home.activityLog, encoding: .utf8) == "off\n")
    #expect(try sbd.recordActivity([navNow()])["stored"]?.int == 0)
    try letItSaveItems(sbd)
    try sbd.sb("activity", "on")
    #expect(try sbd.activityStatus().enabled)
    try sbd.tickOnce()
    let rows = try sbd.waitFor("a new row", fetch: { try sbd.inboxItems(open["session"]?.string ?? "") }) {
      $0.count == 2
    }
    #expect(rows.map { $0["outcome"]?.string } == ["unknown", nil])
  }

  @Test func submittedDecisionsResolveTheItem() throws {
    let sbd = try Instance()
    try sbd.sb("activity", "on")
    let s = try sbd.decisionSession()
    let open = try sbd.waitForOpenItem(s.id, [.session])

    try sbd.answerThreeDecisions(s.id)
    try sbd.sb("decide", s.id, "--submit")

    #expect(try sbd.waitForClose(open)["outcome"]?.string == "decisions")
  }

  @Test func aMergeResolvesTheItem() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    try sbd.sb("activity", "on")
    let s = try MergeTests().readySession(sbd)
    let open = try sbd.waitForOpenItem(s.id, [.rule])

    try sbd.sb("merge", s.id)

    #expect(try sbd.waitForClose(open)["outcome"]?.string == "merge")
  }

  @Test func anAnswerFromInsideClaudeIsTheAgents() throws {
    let sbd = try Instance()
    let (s, open) = try sbd.askingSession()

    try sbd.choose(s, ["insideClaude": true])

    #expect(try sbd.waitForClose(open)["outcome"]?.string == "agent")
  }

  @Test func aRefusedRequestLeavesTheItemOpen() throws {
    let sbd = try Instance()
    let (s, open) = try sbd.askingSession()

    #expect(throws: APIError.self) { try sbd.choose(s, ["option": "9", "place": "inbox"]) }
    try sbd.tickOnce()

    #expect(try sbd.current(open)?.closed == false)
  }

  @Test func aPlaceThatIsNotListedIsNotStored() throws {
    let sbd = try Instance()
    let (s, _) = try sbd.askingSession()

    _ = try? sbd.client.call("ack", ["session": .string(s.id), "place": "my secret place"])
    try sbd.tickOnce()

    #expect(try !sbd.table("inbox_items").contains { $0.text.contains("secret") })
  }

  // MARK: The same item

  @Test func aSummaryThatReplacesTheFallbackLeavesNoFallbackRow() throws {
    let sbd = try Instance()

    let (s, _) = try sbd.askingSession()
    try sbd.tickOnce()

    let afterTheReply = try #require(try sbd.events(s.id).last { $0.kind == "Stop" }).t
    let rows = try sbd.inboxItems(s.id).filter { Int64($0["entered"]?.int ?? 0) >= afterTheReply }
    #expect(rows.count == 1)
  }

  // MARK: Restart

  @Test func aRestartKeepsTheOpenRow() throws {
    let sbd = try Instance()
    let (_, before) = try sbd.askingSession()

    sbd.stopSbd()
    try sbd.startSbd()
    try sbd.tickOnce()

    #expect(try sbd.current(before)?.closed == false)
    #expect(try sbd.inboxItems(before["session"]?.string ?? "").filter { !$0.closed }.count == 1)
  }

  @Test func anItemFromBeforeARestartStillGetsItsOutcome() throws {
    let sbd = try Instance()
    let (s, open) = try sbd.askingSession()
    sbd.stopSbd()
    try sbd.startSbd()
    try sbd.tickOnce()

    try sbd.sb("ack", s.id)

    #expect(try sbd.waitForClose(open)["outcome"]?.string == "ack")
  }

  // MARK: Opened and shown

  /// Moves the clock until sbd has pruned the nav rows.
  private func passTheRetention(_ sbd: Instance) throws {
    try sbd.advanceClock(ActivityLog.retentionMs + 3 * day)
    try sbd.waitFor("the prune") { try !sbd.activityRows().contains { $0.kind == "nav" } }
  }

  @Test func openingTheSessionIsKeptAfterTheNavRowsArePruned() throws {
    let sbd = try Instance()
    let (s, open) = try sbd.askingSession()
    try sbd.recordActivity([ActivityEvent(t: nowMs(), kind: "nav", session: s.id, data: ["to": "session"])])
    try sbd.sb("ack", s.id)
    try sbd.waitForClose(open)

    try passTheRetention(sbd)

    #expect(try sbd.waitForClose(open).isSet("opened"))
  }

  @Test func aNavThatArrivesAfterTheItemClosedStillCounts() throws {
    let sbd = try Instance()
    let (s, open) = try sbd.askingSession()
    let opened = nowMs()
    usleep(50_000)
    try sbd.sb("ack", s.id)
    try sbd.waitForClose(open)

    try sbd.recordActivity([ActivityEvent(t: opened, kind: "nav", session: s.id, data: ["to": "session"])])
    try passTheRetention(sbd)

    #expect(try sbd.waitForClose(open).isSet("opened"))
  }

  @Test func openingAnotherSessionDoesNotCount() throws {
    let sbd = try Instance()
    let other = try sbd.idleSession(name: "other")
    let (s, open) = try sbd.askingSession()
    try sbd.recordActivity([ActivityEvent(t: nowMs(), kind: "nav", session: other.id, data: ["to": "session"])])
    try sbd.sb("ack", s.id)
    try sbd.waitForClose(open)

    try passTheRetention(sbd)

    #expect(try !sbd.waitForClose(open).isSet("opened"))
  }

  @Test func anItemThatArrivesWhileTheUserIsInItsSessionSaysSo() throws {
    let sbd = try Instance()
    try sbd.sb("activity", "on")
    let s = try sbd.new()
    try sbd.recordActivity([ActivityEvent(t: nowMs(), kind: "nav", session: s.id, data: ["to": "session"])])
    try sbd.sb("send", s.id, "ask")
    try sbd.waitFor(s.id, "the summary") { $0.triage?.title == "Pick a database" }
    let open = try sbd.waitForOpenItem(s.id)
    try sbd.sb("ack", s.id)
    try sbd.waitForClose(open)

    try passTheRetention(sbd)

    #expect(try sbd.waitForClose(open).isSet("already_there"))
  }

  @Test func theTimeOnScreenIsStoredWhenItsEventArrivesLate() throws {
    let sbd = try Instance()
    let (s, open) = try sbd.askingSession()
    let shown = nowMs()
    usleep(50_000)
    try sbd.sb("ack", s.id)
    try sbd.waitForClose(open)

    let result = try sbd.recordActivity([ActivityEvent(t: shown, kind: "inbox.shown", session: s.id)])
    try passTheRetention(sbd)

    #expect(result["stored"]?.int == 1)
    #expect(try sbd.waitForClose(open)["shown"]?.int == Int(shown))
  }

  // MARK: Privacy and the switch

  @Test func noColumnHoldsARuleItemsTitle() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withRequestHold(github)
    try sbd.sb("activity", "on")
    let s = try InboxRequestTests().conflictingSession(github, sbd)
    let title = try #require(s.triage).title
    try sbd.waitForOpenItem(s.id, [.rule])

    let stored = try (sbd.table("inbox_items") + sbd.table("activity") + sbd.table("activity_daily")).map(\.text)

    #expect(!stored.contains { $0.contains(title) || $0.contains("rule:") })
  }

  @Test func nothingIsRecordedWhileTheLogIsOff() throws {
    let sbd = try Instance()
    let s = try sbd.new(prompt: "ask")
    try sbd.waitFor(s.id, "the summary") { $0.triage?.source == .summary }

    try sbd.sb("choose", s.id, "1")
    try sbd.waitFor(s.id, "the reply to the choice") { $0.lastReply == "Done: Use Postgres." }
    try sbd.advanceClock(ActivityLog.retentionMs + 3 * day)

    #expect(try sbd.table("inbox_items").isEmpty)
    #expect(try sbd.table("activity_daily").isEmpty)
  }

  @Test func clearEmptiesTheItemsAndTheDailyCounts() throws {
    let sbd = try Instance()
    let (s, open) = try sbd.askingSession()
    try sbd.sb("ack", s.id)
    try sbd.waitForClose(open)
    try sbd.recordActivity([ActivityEvent(t: nowMs(), kind: "nav", data: ["to": "board"])])
    try sbd.advanceClock(ActivityLog.retentionMs + 3 * day)
    try sbd.waitFor("the daily counts") { try !sbd.table("activity_daily").isEmpty }

    let output = try sbd.sb("activity", "clear")

    #expect(try sbd.table("activity_daily").isEmpty)
    #expect(try sbd.table("inbox_items").filter(\.closed).isEmpty)
    #expect(output.localizedCaseInsensitiveContains("daily"))
    #expect(output.localizedCaseInsensitiveContains("inbox"))
  }

  // MARK: Daily counts

  @Test func aDaysCountsOutliveItsEvents() throws {
    let sbd = try Instance()
    try sbd.sb("activity", "on")
    try sbd.recordActivity([ActivityEvent(t: nowMs(), kind: "nav", data: ["to": "board", "via": "list"])])

    try passTheRetention(sbd)

    #expect(try !sbd.table("activity_daily").isEmpty)
  }

  /// The log holds one event that the count deleted and wrote, and a later one that it keeps.
  @Test func aRestartDoesNotCountADayAgain() throws {
    let sbd = try Instance()
    try sbd.sb("activity", "on")
    let move: JSON = ["to": "board", "via": "list"]
    try sbd.recordActivity([ActivityEvent(t: nowMs(), kind: "nav", data: move)])
    let later = ActivityLog.retentionMs + 3 * day
    try sbd.advanceClock(later)
    try sbd.waitFor("the daily counts") { try !sbd.table("activity_daily").isEmpty }
    try sbd.recordActivity([ActivityEvent(t: nowMs() + later, kind: "nav", data: move)])
    let before = try sbd.table("activity_daily").map(\.text)
    func moves() throws -> Int {
      let live = ActivityDaily.count(try sbd.activityRows()) { _ in "day" }
      let stored = try sbd.table("activity_daily").filter { $0["metric"]?.string == ActivityDaily.moves }
      return (live.filter { $0.metric == ActivityDaily.moves }.map(\.count) + stored.compactMap { $0["count"]?.int })
        .reduce(0, +)
    }
    try #require(try moves() == 2)
    try #require(try sbd.activityRows().count == 1)

    sbd.stopSbd()
    try sbd.startSbd()
    try sbd.advanceClock(4 * day)

    #expect(try sbd.table("activity_daily").map(\.text) == before)
    #expect(try moves() == 2)
    #expect(try sbd.activityRows().count == 1)
  }

  // MARK: Build

  private func navNow() -> ActivityEvent { ActivityEvent(t: nowMs(), kind: "nav", data: ["to": "board"]) }

  @Test func aBatchKeepsTheAppsBuild() throws {
    let sbd = try Instance()
    try sbd.sb("activity", "on")

    try sbd.recordActivity([navNow()], build: Self.build)

    let stored = try #require(try sbd.table("activity").first?["build"]?.string)
    #expect(Self.build.hasPrefix(stored))
  }

  @Test func aBatchWithNoBuildIsStoredWithAnUnknownBuild() throws {
    let sbd = try Instance()
    try sbd.sb("activity", "on")

    try sbd.recordActivity([navNow()])

    let row = try #require(try sbd.table("activity").first)
    #expect(row["build"]?.string == nil)
  }

  @Test func aBuildThatIsNotACommitIsNeverStored() throws {
    let sbd = try Instance()
    try sbd.sb("activity", "on")

    _ = try? sbd.recordActivity([navNow()], build: "/Users/me/secret")

    #expect(try !sbd.table("activity").contains { $0.text.contains("secret") })
  }

  // MARK: An older database

  @Test func anOlderDatabaseGainsTheBuildColumn() throws {
    let sbd = try Instance()
    try sbd.sb("activity", "on")
    sbd.stopSbd()
    let r = try sbd.sqlite(
      """
      DROP TABLE activity;
      DROP TABLE IF EXISTS activity_daily;
      DROP TABLE IF EXISTS inbox_items;
      CREATE TABLE activity (id INTEGER PRIMARY KEY AUTOINCREMENT, t INTEGER NOT NULL, kind TEXT NOT NULL, session TEXT, data TEXT NOT NULL);
      INSERT INTO activity (t, kind, data) VALUES (\(nowMs()), 'nav', '{"to":"board"}');
      """)
    try #require(r.status == 0, Comment(rawValue: r.stderr))
    try sbd.startSbd()

    try sbd.recordActivity([navNow()], build: Self.build)

    let builds = try sbd.table("activity").map { $0["build"]?.string != nil }
    #expect(builds == [false, true])
  }

  // MARK: Command

  @Test(arguments: ["0", "-1", "soon"])
  func metricsRefusesWeeksThatAreNotAPositiveNumber(_ weeks: String) throws {
    let sbd = try Instance()

    #expect(try sbd.run("activity", "metrics", "--weeks", weeks).status != 0)
  }

  @Test func metricsSaysWhenThereAreTooFewItems() throws {
    let sbd = try Instance()
    let (s, open) = try sbd.askingSession()
    try sbd.sb("ack", s.id)
    try sbd.waitForClose(open)

    let lines = try sbd.sb("activity", "metrics", "--weeks", "1").split(separator: "\n")
    func cell(_ metric: String) -> String? {
      lines.first { $0.hasPrefix(metric + " ") }.map { $0.dropFirst(metric.count).trimmingCharacters(in: .whitespaces) }
    }
    #expect(lines.contains { $0.contains("too few (1)") })
    // No item was shown, so the time from shown has no sample.
    #expect(cell("inbox.time-from-shown") == "too few (0)")
    #expect(cell("inbox.cleared") == "0")
    #expect(!lines.contains { $0.hasSuffix(" -") })
  }
}
