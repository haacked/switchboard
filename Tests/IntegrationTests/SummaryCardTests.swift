import Foundation
import SwitchboardCore
import Testing

/// The spec's example of the card that a session writes.
private let specCard = """
  {
    "title": "Pick how to land #98",
    "summary": "Opened #98; CI is green.\\nTwo review items need a call.",
    "options": [
      {"label": "Fix items 3 and 5, then merge", "action": "send", "message": "Fix items 3 and 5, then merge.", "recommended": true},
      {"label": "Merge as is", "action": "merge"},
      {"label": "Wait for CI", "action": "wait", "wait": {"kind": "ci", "target": "98"}},
      {"label": "Skip", "action": "done"},
      {"label": "Something else", "action": "reply", "placeholder": "What should it do?"}
    ],
    "callouts": [{"kind": "warning", "title": "Drops events_old", "body": "The migration deletes the table."}]
  }
  """

/// A usage reading whose weekly limit is spent until 2099.
private let spentReading =
  #"{"limits":[{"kind":"weekly_all","percent":100,"resets_at":"2099-01-01T00:00:00+00:00"}]}"#

/// A card with one summary line and the given options.
private func cardText(_ options: [JSON], summary: String = "It finished.\nIt needs a call.") -> String {
  JSON.object(["summary": .string(summary), "options": .array(options)]).text
}

extension Instance {
  /// Writes the file that the stub's `card <name>` prompt pipes into
  /// `sb summary set` before its Stop.
  func writeCard(_ name: String, _ text: String) throws {
    try text.write(toFile: "\(home.path)/\(name).json", atomically: true, encoding: .utf8)
  }

  /// Runs `sb summary set` with `text` on stdin, whatever its exit status.
  func setSummary(_ args: [String], _ text: String, env extra: [String: String] = [:]) throws -> CommandResult {
    try runCommand(
      "\(Instance.bin)/sb", ["summary", "set"] + args, env: environment(extra), input: Data(text.utf8))
  }

  /// Runs `sb summary set` for the session and throws when it fails.
  @discardableResult
  func setSummary(_ id: String, _ text: String) throws -> CommandResult {
    let r = try setSummary([id], text)
    guard r.status == 0 else { throw TestError(description: "sb summary set failed: \(r.stderr)") }
    return r
  }

  /// A session whose first turn ended in "Done: hello", once the model's
  /// summary of that turn arrived. A card set now belongs to that turn.
  func endedSession() throws -> SessionSummary {
    let s = try new(prompt: "hello")
    return try waitFor(s.id, "the model's summary") { $0.triage?.source == .summary }
  }

  /// Waits until the session has at least `count` `triage` events, and
  /// returns them.
  func waitForTriageEvents(_ id: String, count: Int) throws -> [Event] {
    var found: [Event] = []
    try waitFor("\(count) triage events") {
      found = try events(id).filter { $0.kind == "triage" }
      return found.count >= count
    }
    return found
  }

  func sentTexts(_ id: String) throws -> [String] {
    try events(id).filter { $0.kind == "sent" }.compactMap { $0.data["text"]?.string }
  }
}

@Suite(.blocking(timeLimit: .seconds(120))) struct SummaryCardTests {
  // MARK: The session's card

  /// The app shows each option as a card with its label as the title and the detail under it.
  @Test func summaryHelpAsksForALabelADetailAndNamesMultiSelect() throws {
    let sbd = try Instance()
    let help = try sbd.sb("summary", "help")

    #expect(help.contains("\"detail\" says what the option does"))
    #expect(help.contains("\"multiSelect\": true"))
  }

  @Test func aSessionsCardBecomesTheItemWithItsButtonsAndNoModelCall() throws {
    let sbd = try Instance()
    try sbd.writeCard("c1", specCard)

    let s = try sbd.new(prompt: "card c1")

    let item = try #require(try sbd.waitFor(s.id, "the session's card") { $0.triage?.source == .session }.triage)
    #expect(item.title == "Pick how to land #98")
    #expect(item.summary == "Opened #98; CI is green.\nTwo review items need a call.")
    #expect(
      item.options.map(\.label) == [
        "Fix items 3 and 5, then merge", "Merge as is", "Wait for CI", "Skip", "Something else",
      ])
    #expect(item.options.map(\.action) == [.send, .merge, .wait, .done, .reply])
    #expect(item.primary?.label == "Fix items 3 and 5, then merge")
    #expect(item.options.last?.placeholder == "What should it do?")
    #expect(
      item.callouts == [Callout(kind: .warning, title: "Drops events_old", body: "The migration deletes the table.")])
    let skipped = try sbd.waitForTriageEvent(s.id)
    #expect(skipped.data["skipped"] != nil)
    #expect(sbd.summaryCalls().isEmpty)
  }

  /// A child asks its own questions in its own item, so its parent's card names the child instead of asking again.
  @Test func aParentsCardListsTheChildrenThatAskInTheirOwnItems() throws {
    let sbd = try Instance()
    try sbd.writeCard("c1", specCard)
    let parent = try ManagerTests().idle(sbd, name: "p")
    let kid = try ManagerTests().child(sbd, of: parent.id, name: "kid", prompt: "card c1")
    try sbd.waitFor(kid.id, "the child's card") { $0.triage?.source == .session }
    let busy = try ManagerTests().child(sbd, of: parent.id, name: "busy", prompt: "slow held")
    try sbd.waitFor(busy.id, "its turn") { $0.state == .working }

    let asking = cardText([["label": "Merge"], ["label": "Wait"]])
    // TriageCard.clean turns a lone decision into options, so the card needs two.
    let deciding = JSON.object([
      "summary": "It planned it.\nIt needs some decisions.",
      "decisions": [
        ["number": 1, "header": "Merge", "question": "Merge it?", "options": [["label": "Yes"], ["label": "No"]]],
        ["number": 2, "header": "Clean", "question": "Remove it?", "options": [["label": "Yes"], ["label": "No"]]],
      ],
    ]).text
    let text = try sbd.setSummary(parent.id, asking).stdout
    let decided = try sbd.setSummary(parent.id, deciding).stdout
    let json = try #require(JSON.parse(try sbd.setSummary(["--json", parent.id], asking).stdout))
    let review = try sbd.setSummary(parent.id, cardText([])).stdout
    let own = try sbd.setSummary(kid.id, asking).stdout

    #expect(text.contains("already ask the user in their own Inbox items"), "\(text)")
    let kidLine = "[kid](switchboard://session/\(kid.id)): Pick how to land #98"
    #expect(text.contains(kidLine), "\(text)")
    #expect(decided.contains(kidLine), "\(decided)")
    #expect(json["childItems"]?.array?.map { $0["session"]?.string } == [kid.id], "\(json)")
    #expect(!review.contains("These sessions you started"), "\(review)")
    #expect(!own.contains("These sessions you started"), "\(own)")
  }

  /// A Ready to merge child that shows its own card still asks the user, so its parent's card names it.
  @Test func aParentsCardListsAReadyToMergeChildThatShowsItsOwnCard() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github)
    let parent = try ManagerTests().idle(sbd, name: "p")
    let kid = try sbd.session(
      in: BoardColumnTests.charts, branch: BoardColumnTests.branch, parent: parent.id, name: "kid")
    try sbd.poll()
    try sbd.waitFor(kid.id, "the ready PR") { $0.state == .readyToMerge }
    let asking = cardText([["label": "Merge"], ["label": "Wait"]])
    let before = try sbd.setSummary(parent.id, asking).stdout

    try sbd.setSummary(
      kid.id, cardText([["label": "Small"], ["label": "Large"]], summary: "Sized the cache.\nPick one."))
    let carded = try sbd.waitFor(kid.id, "the child's card") { $0.triage?.source == .session }
    let after = try sbd.setSummary(parent.id, asking).stdout

    #expect(carded.state == .readyToMerge)
    #expect(!before.contains("These sessions you started"), "\(before)")
    #expect(after.contains("[kid](switchboard://session/\(kid.id))"), "\(after)")
  }

  @Test func aNewTurnDropsTheSessionsCard() throws {
    let sbd = try Instance()
    try sbd.writeCard("c1", specCard)
    let s = try sbd.new(prompt: "card c1")
    try sbd.waitFor(s.id, "the session's card") { $0.triage?.source == .session }

    try sbd.sb("send", s.id, "hello")

    let after = try sbd.waitFor(s.id, "the next turn's summary") {
      $0.lastReply == "Done: hello" && $0.triage?.source == .summary
    }
    #expect(after.triage?.title == "Read the reply")
    #expect(sbd.summaryCalls().count == 1)
  }

  @Test func aCardSetAfterTheStopBelongsToThatTurn() throws {
    let sbd = try Instance()
    let s = try sbd.endedSession()

    try sbd.setSummary(s.id, cardText([["label": "Go on", "action": "send", "message": "Go on."]]))

    let item = try #require(try sbd.waitFor(s.id, "the session's card") { $0.triage?.source == .session }.triage)
    #expect(item.options.map(\.label) == ["Go on"])
    #expect(item.title == "It finished.")
  }

  @Test func dropsAnOptionOutsideTheSetAndReportsIt() throws {
    let sbd = try Instance()
    let s = try sbd.endedSession()
    let text = cardText([
      ["label": "Go on", "action": "send", "message": "Go on."], ["label": "Dismiss it", "action": "dismiss"],
      ["label": "Allow it", "action": "allow"], ["label": "Answer it", "action": "answer"],
    ])

    let r = try sbd.setSummary([s.id], text)

    #expect(r.status == 0)
    for label in ["Dismiss it", "Allow it", "Answer it"] {
      #expect(r.stdout.contains(label), "\(label) is not reported: \(r.stdout)")
    }
    #expect(!r.stdout.contains("Go on\""))
    let item = try sbd.waitFor(s.id, "the session's card") { $0.triage?.source == .session }.triage
    #expect(item?.options.map(\.label) == ["Go on"])
    let recorded = try #require(try sbd.events(s.id).last { $0.kind == "summary" })
    #expect(recorded.data["options"]?.array?.count == 1)
  }

  @Test func reportsWhatItDroppedAsJSON() throws {
    let sbd = try Instance()
    let s = try sbd.endedSession()
    let text = cardText([["label": "Go on", "action": "send"], ["label": "Dismiss it", "action": "dismiss"]])

    let r = try sbd.setSummary(["--json", s.id], text)

    let result = try #require(JSON.parse(r.stdout))
    let dropped = try #require(result["dropped"]?.array)
    #expect(dropped.count == 1)
    #expect(dropped.first?.string?.contains("Dismiss it") == true)
  }

  @Test(arguments: [#"{"title":"No summary"}"#, #"{"summary":""}"#, #"{"summary":"  \n "}"#, "not json", "[]", ""])
  func refusesACardWithoutASummary(_ text: String) throws {
    let sbd = try Instance()
    let s = try sbd.endedSession()

    let r = try sbd.setSummary([s.id], text)

    #expect(r.status != 0)
    #expect(try sbd.events(s.id).allSatisfy { $0.kind != "summary" })
    #expect(try sbd.get(s.id).triage?.source == .summary)
  }

  @Test func setsTheCardOfTheSessionInSB_SESSION_ID() throws {
    let sbd = try Instance()
    let s = try sbd.endedSession()

    let r = try sbd.setSummary([], cardText([["label": "Go on", "action": "send"]]), env: ["SB_SESSION_ID": s.id])

    #expect(r.status == 0)
    try sbd.waitFor(s.id, "the session's card") { $0.triage?.source == .session }
  }

  /// A card's buttons send text as the user, so a session can't put a card on another session.
  @Test func refusesAnotherSessionsCardInsideClaudeCode() throws {
    let sbd = try Instance()
    let target = try sbd.endedSession()
    let writer = try sbd.endedSession()

    let r = try sbd.setSummary(
      [target.id], cardText([["label": "Go on", "action": "send"]]),
      env: ["CLAUDECODE": "1", "SB_SESSION_ID": writer.id])

    #expect(r.status != 0)
    #expect(r.stderr.contains("only this session's card"))
    #expect(try sbd.get(target.id).triage?.source == .summary)
    #expect(try sbd.events(target.id).allSatisfy { $0.kind != "summary" })
  }

  @Test func refusesWithoutASessionOrSB_SESSION_ID() throws {
    let sbd = try Instance()
    let s = try sbd.endedSession()

    let r = try sbd.setSummary([], cardText([["label": "Go on", "action": "send"]]))

    #expect(r.status != 0)
    #expect(try sbd.events(s.id).allSatisfy { $0.kind != "summary" })
  }

  /// The card is data. A `send` option's message is text for the session,
  /// and nothing in the card runs when sbd records it.
  @Test func recordingACardRunsNothingInIt() throws {
    let sbd = try Instance()
    let s = try sbd.endedSession()
    let marker = "\(sbd.home.path)/ran"
    let options: [JSON] = [
      ["label": .string("$(touch \(marker))"), "action": "send", "message": .string("`touch \(marker)`")]
    ]
    let text = cardText(
      options,
      summary: "$(touch \(marker))\n`touch \(marker)`")

    try sbd.setSummary(s.id, text)

    try sbd.waitFor(s.id, "the session's card") { $0.triage?.source == .session }
    #expect(!FileManager.default.fileExists(atPath: marker))
    #expect(try sbd.sentTexts(s.id).isEmpty)
  }

  @Test func aStaleClickOnAReplacedCardIsRefused() throws {
    let sbd = try Instance()
    let s = try sbd.endedSession()
    try sbd.setSummary(s.id, cardText([["label": "First", "action": "send", "message": "First."]]))
    let seen = try #require(try sbd.waitFor(s.id, "the first card") { $0.triage?.source == .session }.triage)
    try sbd.setSummary(s.id, cardText([["label": "Second", "action": "send", "message": "Second."]]))
    try sbd.waitFor(s.id, "the second card") { $0.triage?.options.first?.label == "Second" }

    #expect(throws: APIError.self) {
      _ = try sbd.client.call("choose", ["session": .string(s.id), "option": "1", "ref": .string(seen.ref)])
    }

    #expect(try sbd.sentTexts(s.id).isEmpty)
  }

  // MARK: The model's summary

  @Test func withoutASessionsCardTheModelSummarizes() throws {
    let sbd = try Instance()

    let s = try sbd.new(prompt: "ask")

    let item = try sbd.waitFor(s.id, "the model's summary") { $0.triage?.source == .summary }.triage
    #expect(item?.options.map(\.action) == [.send, .send])
    #expect(sbd.summaryCalls().count == 1)
    #expect(try sbd.waitForTriageEvent(s.id).data["skipped"] == nil)
  }

  @Test func aSpentQuotaSkipsTheCallAndFallsBack() throws {
    let fake = try FakeUsage()
    fake.reply(spentReading)
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "token-a")
    _ = try sbd.usage()
    #expect(try sbd.usage(of: "A").budget().isSpent)

    let s = try sbd.new(prompt: "ask")

    let event = try sbd.waitForTriageEvent(s.id)
    #expect(event.data["skipped"]?.string?.isEmpty == false)
    #expect(sbd.summaryCalls().isEmpty)
    let item = try #require(try sbd.get(s.id).triage)
    #expect(item.source == .fallback)
    #expect(item.summary == "Which database should I use, Postgres or SQLite?")
  }

  /// `triage.account` names the account that pays for the call, so its
  /// quota decides, not the session's.
  @Test func aSpentSummaryAccountSkipsTheCallWhenTheSessionsAccountHasRoom() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake, accounts: ["A", "B"])
    try sbd.restart(setting: "triage", to: ["account": .string(sbd.account("B")), "systemPrompt": ""])
    try sbd.signIn("A", token: "token-a")
    try sbd.signIn("B", token: "token-b")
    fake.reply(to: "token-b", spentReading)
    _ = try sbd.usage()
    #expect(try sbd.usage(of: "B").budget().isSpent)
    #expect(try !sbd.usage(of: "A").budget().isSpent)

    let s = try sbd.new(prompt: "ask")

    #expect(try sbd.waitForTriageEvent(s.id).data["skipped"] != nil)
    #expect(sbd.summaryCalls().isEmpty)
  }

  @Test func aSummaryAccountWithRoomRunsTheCallWhenTheSessionsAccountIsSpent() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake, accounts: ["A", "B"])
    try sbd.restart(setting: "triage", to: ["account": .string(sbd.account("B")), "systemPrompt": ""])
    try sbd.signIn("A", token: "token-a")
    try sbd.signIn("B", token: "token-b")
    fake.reply(to: "token-a", spentReading)
    _ = try sbd.usage()
    #expect(try sbd.usage(of: "A").budget().isSpent)
    #expect(try !sbd.usage(of: "B").budget().isSpent)

    let s = try sbd.new(prompt: "ask")

    try sbd.waitFor(s.id, "the model's summary") { $0.triage?.source == .summary }
    #expect(sbd.summaryCalls().count == 1)
  }

  @Test func thePerHourLimitSkipsTheCallUntilTheHourPasses() throws {
    let sbd = try Instance(config: ["triage": ["perHour": 1, "systemPrompt": ""]])
    let s = try sbd.new(prompt: "ask")
    try sbd.waitFor(s.id, "the first summary") { $0.triage?.source == .summary }

    try sbd.sb("send", s.id, "ask")

    let second = try sbd.waitForTriageEvents(s.id, count: 2)[1]
    #expect(second.data["skipped"]?.string?.isEmpty == false)
    #expect(sbd.summaryCalls().count == 1)
    #expect(try sbd.get(s.id).triage?.source == .fallback)
    try sbd.advanceClock(3_600_000 + 1_000)
    try sbd.sb("send", s.id, "ask")
    let third = try sbd.waitForTriageEvents(s.id, count: 3)[2]
    #expect(third.data["skipped"] == nil)
    #expect(sbd.summaryCalls().count == 2)
  }

  // MARK: PR rules

  @Test func aReadyToMergePRBuildsItsCardWithoutTheModel() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    try sbd.restart(setting: "triage", to: ["enabled": false, "systemPrompt": ""])

    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)
    try sbd.poll()

    let item = try #require(try sbd.get(s.id).triage)
    #expect(item.source == .rule)
    #expect(item.options.map(\.label) == ["Merge #18303", "Acknowledge"])
    #expect(item.options.map(\.action) == [.merge, .dismiss])
    #expect(item.primary?.action == .merge)
    #expect(sbd.summaryCalls().isEmpty)
  }

  @Test func aConflictBuildsAMergeBaseCardWithoutTheModel() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    try sbd.restart(setting: "triage", to: ["enabled": false, "systemPrompt": ""])
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)
    try sbd.poll()
    github.change(MergeTests.number) { $0["mergeable"] = "CONFLICTING" }

    try sbd.poll(all: true)

    let item = try #require(try sbd.get(s.id).triage)
    #expect(item.source == .rule)
    #expect(item.options.map(\.label) == ["Merge main"])
    #expect(item.options.first?.action == .send)
    #expect(
      item.options.first?.message
        == "Merge origin/main into this branch, resolve the conflicts, run the tests, and push.")
    #expect(item.callouts.first?.kind == .warning)
    #expect(sbd.summaryCalls().isEmpty)
  }

  @Test func aFailedMergeShowsGhsErrorOnTheCard() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)
    try sbd.poll()
    let error = "the base branch policy prohibits the merge"
    try sbd.ghMergeFails(with: error)

    _ = try sbd.run(["choose", s.id, "Merge #18303"])

    let item = try #require(try sbd.get(s.id).triage)
    #expect(item.options.map(\.action) == [.merge, .dismiss])
    #expect(item.callouts.contains { $0.kind == .warning && ($0.title + " " + $0.body).contains(error) })
  }

  @Test func aConflictAfterTheSessionsCardLeadsItsCallouts() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)
    try sbd.poll()
    try sbd.setSummary(s.id, cardText([["label": "Go on", "action": "send", "message": "Go on."]]))
    github.change(MergeTests.number) { $0["mergeable"] = "CONFLICTING" }

    try sbd.poll(all: true)

    let item = try #require(try sbd.get(s.id).triage)
    #expect(item.source == .session)
    #expect(item.options.map(\.label) == ["Go on", "Merge main"])
    let lead = try #require(item.callouts.first)
    #expect(lead.kind == .warning)
    #expect((lead.title + " " + lead.body).contains("#18303 conflicts with main"))
  }

  // MARK: Choosing

  @Test func choosingMergeRunsTheMerge() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)
    try sbd.poll()

    try sbd.sb("choose", s.id, "Merge #18303")

    #expect(sbd.ghMerges().count == 1)
    try sbd.waitFor("the post-merge message") { try !sbd.messagesFromSbd(s.id).isEmpty }
    #expect(try sbd.messagesFromSbd(s.id) == [MergeTests.message])
  }

  @Test func choosingAcknowledgeAcknowledgesWithoutMerging() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)
    try sbd.poll()

    try sbd.sb("choose", s.id, "Acknowledge")

    let got = try sbd.get(s.id)
    #expect(got.state == .waiting)
    #expect(got.acknowledged == true)
    #expect(sbd.ghMerges().isEmpty)
  }

  @Test(arguments: ["Merge #18303", "Acknowledge", "1", "2"])
  func chooseRefusesMergeAndAcknowledgeInsideClaudeCode(_ option: String) throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)
    try sbd.poll()

    let r = try sbd.run(["choose", s.id, option], env: ["CLAUDECODE": "1"])

    #expect(r.status != 0)
    #expect(sbd.ghMerges().isEmpty)
    #expect(try sbd.get(s.id).state == .readyToMerge)
  }

  @Test func theInsideClaudeFlagRefusesAMergeOverTheSocket() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)
    try sbd.poll()

    #expect(throws: APIError.self) {
      _ = try sbd.client.call("choose", ["session": .string(s.id), "option": "1", "insideClaude": true])
    }

    #expect(sbd.ghMerges().isEmpty)
  }

  /// A merge option in a session's card runs the same merge, so Claude Code
  /// can't merge through a card that it wrote.
  @Test func chooseRefusesASessionCardsMergeInsideClaudeCode() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)
    try sbd.poll()
    try sbd.setSummary(s.id, cardText([["label": "Ship it", "action": "merge"]]))
    try sbd.waitFor(s.id, "the session's card") { $0.triage?.source == .session }

    let r = try sbd.run(["choose", s.id, "Ship it"], env: ["CLAUDECODE": "1"])

    #expect(r.status != 0)
    #expect(sbd.ghMerges().isEmpty)
  }

  @Test func aSendOptionStillWorksInsideClaudeCode() throws {
    let sbd = try Instance()
    let s = try sbd.endedSession()
    try sbd.setSummary(s.id, cardText([["label": "Go on", "action": "send", "message": "Go on."]]))
    try sbd.waitFor(s.id, "the session's card") { $0.triage?.source == .session }

    let r = try sbd.run(["choose", s.id, "Go on"], env: ["CLAUDECODE": "1"])

    #expect(r.status == 0)
    try sbd.waitFor(s.id, "the reply to the choice") { $0.lastReply == "Done: Go on." }
  }

  @Test func choosingASessionCardsMergeRefusesASessionThatIsNotReady() throws {
    let sbd = try Instance()
    let s = try sbd.endedSession()
    try sbd.setSummary(s.id, cardText([["label": "Ship it", "action": "merge"]]))
    try sbd.waitFor(s.id, "the session's card") { $0.triage?.source == .session }

    let r = try sbd.run(["choose", s.id, "Ship it"])

    #expect(r.status != 0)
    #expect(try sbd.get(s.id).triage?.source == .session)
  }

  @Test func choosingSendSendsItsMessage() throws {
    let sbd = try Instance()
    let s = try sbd.endedSession()
    try sbd.setSummary(s.id, cardText([["label": "Go on", "action": "send", "message": "Go on, then push."]]))
    try sbd.waitFor(s.id, "the session's card") { $0.triage?.source == .session }

    try sbd.sb("choose", s.id, "Go on")

    try sbd.waitFor(s.id, "the reply to the choice") { $0.lastReply == "Done: Go on, then push." }
    #expect(try sbd.sentTexts(s.id) == ["Go on, then push."])
  }

  @Test func choosingDoneMarksTheSessionDone() throws {
    let sbd = try Instance()
    let s = try sbd.endedSession()
    try sbd.setSummary(s.id, cardText([["label": "Skip", "action": "done"]]))
    try sbd.waitFor(s.id, "the session's card") { $0.triage?.source == .session }

    try sbd.sb("choose", s.id, "Skip")

    let after = try sbd.waitFor(s.id, "done") { $0.state == .done }
    #expect(after.triage == nil)
    #expect(try sbd.sentTexts(s.id).isEmpty)
  }

  @Test func choosingWaitSetsTheOptionsWait() throws {
    let sbd = try Instance()
    let s = try sbd.endedSession()
    let wait: JSON = ["kind": "manual", "note": "check back after lunch"]
    try sbd.setSummary(s.id, cardText([["label": "Later", "action": "wait", "wait": wait]]))
    try sbd.waitFor(s.id, "the session's card") { $0.triage?.source == .session }

    try sbd.sb("choose", s.id, "Later")

    let after = try sbd.waitFor(s.id, "the wait") { !$0.waits.isEmpty }
    #expect(after.waits.map(\.kind) == [.manual])
    #expect(after.waits.map(\.note) == ["check back after lunch"])
    #expect(after.state == .waiting)
    #expect(try sbd.sentTexts(s.id).isEmpty)
  }

  @Test func choosingReplySendsTheTypedText() throws {
    let sbd = try Instance()
    let s = try sbd.endedSession()
    let options: [JSON] = [
      ["label": "Go on", "action": "send"], ["label": "Something else", "action": "reply", "placeholder": "What?"],
    ]
    try sbd.setSummary(s.id, cardText(options))
    try sbd.waitFor(s.id, "the session's card") { $0.triage?.source == .session }

    try sbd.sb("choose", s.id, "2", "--text", "Use SQLite.")

    try sbd.waitFor(s.id, "the reply to the choice") { $0.lastReply == "Done: Use SQLite." }
    #expect(try sbd.sentTexts(s.id) == ["Use SQLite."])
  }

  @Test(arguments: [[String](), ["--text", ""], ["--text", "   "]])
  func choosingReplyWithoutTextIsRefused(_ text: [String]) throws {
    let sbd = try Instance()
    let s = try sbd.endedSession()
    try sbd.setSummary(s.id, cardText([["label": "Something else", "action": "reply"]]))
    try sbd.waitFor(s.id, "the session's card") { $0.triage?.source == .session }

    let r = try sbd.run(["choose", s.id, "1"] + text)

    #expect(r.status != 0)
    #expect(try sbd.sentTexts(s.id).isEmpty)
  }

  // MARK: Several options

  private static let fixes: [JSON] = [
    ["label": "Fix item 3", "action": "send", "message": "Fix item 3."],
    ["label": "Fix item 5", "action": "send", "message": "Fix item 5."],
    ["label": "Rename the flag", "action": "send"],
  ]

  private func multiSession(_ sbd: Instance) throws -> SessionSummary {
    let s = try sbd.endedSession()
    let text = JSON.object(["summary": "Three review items.", "multiSelect": true, "options": .array(Self.fixes)]).text
    try sbd.setSummary(s.id, text)
    return try sbd.waitFor(s.id, "the session's card") { $0.triage?.multiSelect == true }
  }

  @Test func choosingSeveralOptionsSendsOneMessageThatListsThem() throws {
    let sbd = try Instance()
    let s = try multiSession(sbd)

    try sbd.sb("choose", s.id, "3,Fix item 3")

    let message = "- Fix item 3.\n- Rename the flag"
    try sbd.waitFor(s.id, "the reply to the choice") { $0.lastReply == "Done: \(message)" }
    #expect(try sbd.sentTexts(s.id) == [message])
  }

  /// The proxy holds sb's read of the card while a poll puts Merge #18303 in place of Merge main, which is option 3.
  /// sbd skips a blank key, so one must not turn the check off.
  @Test(arguments: ["1,3", "1, ,3"])
  func choosingSeveralOptionsIsRefusedOnceAPollReplacesOne(_ keys: String) throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)
    try sbd.poll()
    let own = Array(Self.fixes.prefix(2))
    try sbd.setSummary(
      s.id, JSON.object(["summary": "Two review items.", "multiSelect": true, "options": .array(own)]).text)
    github.change(MergeTests.number) { $0["mergeable"] = "CONFLICTING" }
    try sbd.poll(all: true)
    let shown = try #require(try sbd.get(s.id).triage)
    try #require(shown.options.map(\.label) == ["Fix item 3", "Fix item 5", "Merge main"])
    let sent = try sbd.sentTexts(s.id)

    let proxy = try HoldingProxy(sbd, holding: "Merge main")
    let choosing = try BackgroundSb(sbd, ["choose", s.id, keys], env: ["SB_HOME": proxy.home.path])
    try sbd.waitFor("sb's read of the card") { proxy.isHolding }
    github.change(MergeTests.number) { $0["mergeable"] = "MERGEABLE" }
    try sbd.poll(all: true)
    let now = try #require(try sbd.get(s.id).triage)
    try #require(now.ref == shown.ref)
    try #require(now.options.dropFirst(2).first?.label == "Merge #18303", "\(now.options.map(\.label))")
    proxy.release()
    let r = try choosing.finish()

    #expect(r.status != 0)
    #expect(r.stderr.contains("new item since you looked"), "\(r.stderr)")
    #expect(try sbd.sentTexts(s.id) == sent)
    #expect(sbd.ghMerges().isEmpty)
  }

  /// Merge sends no message, so sb sends no `messages`. sbd's error then names the option.
  @Test func choosingMergeWithAnotherOptionSaysThatItRunsOnItsOwn() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)
    try sbd.poll()
    let card: JSON = ["summary": "One review item.", "multiSelect": true, "options": [Self.fixes[0]]]
    try sbd.setSummary(s.id, card.text)
    let shown = try #require(try sbd.get(s.id).triage)
    try #require(shown.options.prefix(2).map(\.label) == ["Fix item 3", "Merge #18303"], "\(shown.options)")
    let sent = try sbd.sentTexts(s.id)

    let r = try sbd.run(["choose", s.id, "1,2"])

    #expect(r.status != 0)
    #expect(r.stderr.contains("\"Merge #18303\" runs on its own"), "\(r.stderr)")
    #expect(try sbd.sentTexts(s.id) == sent)
    #expect(sbd.ghMerges().isEmpty)
  }

  /// Makes `reviewer` the only one who requests changes on #18303, then polls.
  private func requestChanges(_ github: FakeGitHub, _ sbd: Instance, by reviewer: String) throws {
    let head = try #require(github.pr(MergeTests.number)["headRefOid"])
    github.change(MergeTests.number) {
      $0["reviewDecision"] = "CHANGES_REQUESTED"
      $0["latestOpinionatedReviews"] = [
        "nodes": [["author": ["login": .string(reviewer)], "state": "CHANGES_REQUESTED", "commit": ["oid": head]]]
      ]
    }
    try sbd.poll(all: true)
  }

  /// The proxy holds sb's read of the card while a poll puts ann in place of bob, so Address the review keeps its
  /// label and names another reviewer.
  @Test(arguments: ["Address the review", "1,2"])
  func choosingAnOptionIsRefusedOnceAPollChangesItsMessage(_ key: String) throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)
    try sbd.poll()
    let card: JSON = ["summary": "One review item.", "multiSelect": true, "options": [Self.fixes[0]]]
    try sbd.setSummary(s.id, card.text)
    try requestChanges(github, sbd, by: "bob")
    let shown = try #require(try sbd.get(s.id).triage)
    try #require(shown.options.prefix(2).map(\.label) == ["Fix item 3", "Address the review"], "\(shown.options)")
    let sent = try sbd.sentTexts(s.id)

    let proxy = try HoldingProxy(sbd, holding: "Address the review")
    let choosing = try BackgroundSb(sbd, ["choose", s.id, key], env: ["SB_HOME": proxy.home.path])
    try sbd.waitFor("sb's read of the card") { proxy.isHolding }
    try requestChanges(github, sbd, by: "ann")
    let now = try #require(try sbd.get(s.id).triage)
    try #require(now.ref == shown.ref)
    try #require(now.options.map(\.label) == shown.options.map(\.label))
    try #require(now.options[1].message != shown.options[1].message)
    proxy.release()
    let r = try choosing.finish()

    #expect(r.status != 0)
    #expect(r.stderr.contains("new item since you looked"), "\(r.stderr)")
    #expect(try sbd.sentTexts(s.id) == sent)
  }

  /// The proxy holds sb's read of a card with one option while a poll adds Address the review as option 2. sb read no
  /// such option, so the choice must not reach the one that sbd has now.
  @Test(arguments: ["2", "Address the review", "1,2", "1,Address the review"])
  func choosingAnOptionThatAppearsAfterTheReadIsRefused(_ key: String) throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)
    let card: JSON = ["summary": "One review item.", "multiSelect": true, "options": [Self.fixes[0]]]
    try sbd.setSummary(s.id, card.text)
    let shown = try #require(try sbd.get(s.id).triage)
    try #require(shown.options.map(\.label) == ["Fix item 3"], "\(shown.options)")
    let sent = try sbd.sentTexts(s.id)

    let proxy = try HoldingProxy(sbd, holding: "Fix item 3")
    let choosing = try BackgroundSb(sbd, ["choose", s.id, key], env: ["SB_HOME": proxy.home.path])
    try sbd.waitFor("sb's read of the card") { proxy.isHolding }
    try requestChanges(github, sbd, by: "bob")
    let now = try #require(try sbd.get(s.id).triage)
    try #require(now.ref == shown.ref)
    try #require(now.options.dropFirst().first?.label == "Address the review", "\(now.options)")
    proxy.release()
    let r = try choosing.finish()

    #expect(r.status != 0)
    #expect(r.stderr.contains("no option"), "\(r.stderr)")
    #expect(try sbd.sentTexts(s.id) == sent)
  }

  /// The app names the ticked options by number.
  @Test func theAppsOptionsListSendsOneMessage() throws {
    let sbd = try Instance()
    let s = try multiSession(sbd)
    let ref = try #require(s.triage?.ref)

    _ = try sbd.client.call(
      "choose", ["session": .string(s.id), "options": ["2", "1"], "ref": .string(ref)])

    try sbd.waitFor("the message") { try sbd.sentTexts(s.id) == ["- Fix item 3.\n- Fix item 5."] }
  }

  @Test func aLabelWithACommaNamesItsOwnOption() throws {
    let sbd = try Instance()
    let s = try sbd.endedSession()
    let options: [JSON] = [
      ["label": "Yes, push", "action": "send", "message": "Push it."], ["label": "Hold", "action": "send"],
    ]
    let text = JSON.object(["summary": "Ready.", "multiSelect": true, "options": .array(options)]).text
    try sbd.setSummary(s.id, text)
    try sbd.waitFor(s.id, "the session's card") { $0.triage?.multiSelect == true }

    try sbd.sb("choose", s.id, "Yes, push")

    try sbd.waitFor("the message") { try sbd.sentTexts(s.id) == ["Push it."] }
  }

  @Test func oneTickedOptionSendsItsOwnMessage() throws {
    let sbd = try Instance()
    let s = try multiSession(sbd)

    try sbd.sb("choose", s.id, "2")

    try sbd.waitFor("the message") { try sbd.sentTexts(s.id) == ["Fix item 5."] }
  }

  @Test func severalOptionsOfASingleChoiceCardAreRefused() throws {
    let sbd = try Instance()
    let s = try sbd.endedSession()
    try sbd.setSummary(s.id, cardText(Self.fixes))
    let seen = try sbd.waitFor(s.id, "the session's card") { $0.triage?.source == .session }

    #expect(throws: (any Error).self) {
      _ = try sbd.client.call(
        "choose", ["session": .string(s.id), "options": ["1", "2"], "ref": .string(seen.triage?.ref ?? "")])
    }
    #expect(try sbd.sentTexts(s.id).isEmpty)
  }

  @Test func anEmptyListOfOptionsIsRefused() throws {
    let sbd = try Instance()
    let s = try multiSession(sbd)

    #expect(throws: (any Error).self) {
      _ = try sbd.client.call(
        "choose", ["session": .string(s.id), "options": [], "ref": .string(s.triage?.ref ?? "")])
    }
    #expect(try sbd.sentTexts(s.id).isEmpty)
  }

  @Test func triageMarksAMultiSelectCard() throws {
    let sbd = try Instance()
    let s = try multiSession(sbd)

    let out = try sbd.sb("triage")

    #expect(out.contains("pick any"), "\(out)")
    #expect(out.contains("sb choose \(s.id) 1,3"), "\(out)")
  }

  @Test func chooseAnswersAHeldMultiSelectQuestionWithSeveralOptions() throws {
    let sbd = try Instance()
    let s = try sbd.new(prompt: "pick colors")
    let asked = try sbd.waitFor(s.id, "the card") { !$0.cards.isEmpty }
    #expect(asked.triage?.multiSelect == true)

    try sbd.sb("choose", s.id, "green,1")

    let after = try sbd.waitFor(s.id, "the answer") { $0.lastReply?.hasPrefix("Picked:") == true }
    #expect(after.lastReply == #"Picked: {"Which colors?":"red, green"}"#)
  }
}
