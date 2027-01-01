import Foundation
import SwitchboardCore
import Testing
import os

/// What sbd tells an extension's tracker about a session on one of its items, and the record that it keeps until the
/// tracker has it all.
@Suite(.blocking(timeLimit: .seconds(240))) struct ExtensionLinkTests {
  private static let endTools = ["set_ticket_phase", "close_ticket", "drop_ticket"]
  /// The end calls without the claim's id, for a link whose start gives none.
  private static let plainDrop: JSON = [["tool": "drop_ticket", "args": ["key": "{item.id}"]]]
  private static let gitLabPR = "https://gitlab.com/acme/ledger/-/merge_requests/41"

  /// How often each end tool ran.
  private func ends(_ b: ExtensionBench) -> [String: Int] {
    Dictionary(uniqueKeysWithValues: Self.endTools.map { ($0, b.calls($0).count) }).filter { $0.value > 0 }
  }

  /// A bench whose extension has the link.
  private func bench(_ changes: [String: JSON] = [:], github: Bool = false) throws -> ExtensionBench {
    let b = try ExtensionBench(github: github ? try FakeGitHub() : nil)
    try b.add(b.linked(changes))
    return b
  }

  /// The session of a start on T-1 that took the item.
  private func linked(_ b: ExtensionBench) throws -> SessionSummary {
    let s = try b.started()
    try #require(b.calls("take_ticket").count + b.calls("take_over_ticket").count == 1)
    try #require(try b.records().map { $0["state"] } == ["held"])
    return s
  }

  // MARK: A start

  @Test func aStartTellsTheTrackerOnceWithTheSessionsName() throws {
    let b = try bench()

    let s = try b.started()

    #expect(b.calls("take_ticket") == [["key": "T-1", "note": .string("Switchboard: \(s.name)")]])
    #expect(b.calls("take_over_ticket").isEmpty)
    let record = try #require(try b.records().first)
    #expect(record["session"] == .string(s.id))
    #expect(record["state"] == "held")
    #expect(record["token"] == "C-1")
  }

  /// The tool ran, so its prose is no failure.
  @Test func aStartToolThatAnswersProseTookTheItem() throws {
    let b = try bench(["startToken": .null, "endWithoutPullRequest": Self.plainDrop])
    b.fake.add("take_ticket", result: ["content": [["type": "text", "text": "Taken."]]])

    let s = try linked(b)
    try b.sbd.sb("rm", s.id)

    try b.sbd.waitFor("the end call") { b.calls("drop_ticket").count == 1 }
  }

  @Test func aSourceWithoutALinkWritesNoRecord() throws {
    let b = try ExtensionBench()
    try b.add()

    let s = try b.started()

    #expect(try b.records().isEmpty)
    #expect(b.calls("take_ticket").isEmpty)
    #expect(failure(b.sbd, "items-release", ["session": .string(s.id)]).contains("holds no claim on an item"))
  }

  @Test func anItemWithoutAValueThatAnEndCallNamesStartsNothing() throws {
    let b = try ExtensionBench(rows: [ExtensionBench.row("T-1", "Rotate the key", ["link": .null])])
    try b.add(b.linked(["endMerged": [["tool": "close_ticket", "args": ["url": "{item.url}"]]]]))

    let error = try b.sbd.expectNoTrace(in: b.repo) { b.startFailure() }

    #expect(error.contains("url"), "\(error)")
    #expect(b.calls("take_ticket").isEmpty)
    #expect(try b.records().isEmpty)
  }

  /// sbd refuses the project before it takes the item. The control is the same start outside the project, under the
  /// Claude account.
  @Test func aStartInAProjectOnACodexAccountIsRefusedBeforeAnyCall() throws {
    let b = try ExtensionBench(accounts: ["A"], codexAccounts: [".codex-work"])
    try b.add(b.withLink)
    try b.sbd.sb("account", "use", "A")
    let project = try b.sbd.codexProject()

    let error = try b.sbd.expectNoTrace(in: b.repo) { b.startFailure("T-1", ["group": .string(project.id)]) }

    #expect(error.contains("Codex") && error.contains("manual mode"), "\(error)")
    #expect(b.calls("take_ticket").isEmpty)
    #expect(try b.records().isEmpty)
    _ = try linked(b)
  }

  /// The second call changes the item's status, so a mark from before it would make the removal leave the item taken.
  @Test func aStartWithTwoCallsKeepsTheFirstTokenAndGivesTheItemBack() throws {
    let b = try bench([
      "start": [
        ["tool": "take_ticket", "args": ["key": "{item.id}"]],
        ["tool": "set_ticket_phase", "args": ["key": "{item.id}", "phase": "STARTED"]],
      ]
    ])

    let s = try linked(b)

    #expect(b.calls("set_ticket_phase") == [["key": "T-1", "phase": "STARTED"]])
    #expect(try b.records().first?["token"] == "C-1")
    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()
    #expect(b.calls("drop_ticket") == [["key": "T-1", "claim": "C-1"]])
  }

  /// The end call waits, so sbd still has a record of the item when the second start comes.
  @Test func anItemWhoseLastLinkStillWaitsDoesNotStart() throws {
    let b = try bench()
    let s = try linked(b)
    try b.sbd.waitFor(s.id, "the first reply", timeout: 30) { $0.lastReply != nil }
    b.refuse("drop_ticket", "the tracker is read-only")
    try b.sbd.sb("rm", s.id, "--worktree")
    try b.waitForFailure()
    try Repos.git(b.repo, "branch", "-D", try #require(s.branch))
    b.change(["phase": "OPEN", "owner": .null, "takenAt": .null])

    let error = b.startFailure()

    #expect(error != "no error" && error.contains("sbd still"), "\(error)")
    #expect(b.calls("take_ticket").count == 1)
    #expect(try ls(b.sbd).isEmpty)
  }

  /// The update's manifest has no step for the record, and its server can't be asked about the old one, so the record
  /// stays. The tracker still shows the item as taken by the removed session.
  @Test func anItemWhoseLastLinkStillWaitsDoesNotStartAfterAnUpdateWithoutALink() throws {
    let b = try bench()
    let s = try linked(b)
    try b.sbd.waitFor(s.id, "the first reply", timeout: 30) { $0.lastReply != nil }
    let moved = try FakeMCP()
    moved.add("list_tickets") { _ in ["tickets": .array(ExtensionBench.rows)] }
    moved.add("read_ticket") { _ in ExtensionBench.rows[0] }
    try b.add(["server": ["transport": "http", "url": .string(moved.url.absoluteString), "auth": "none"]])
    try b.sbd.sb("rm", s.id, "--worktree")
    try b.waitForBlock()
    try Repos.git(b.repo, "branch", "-D", try #require(s.branch))

    let error = b.startFailure()

    #expect(error.contains("sbd still has to tell"), "\(error)")
    #expect(try ls(b.sbd).isEmpty)
    #expect(try b.records().count == 1)
  }

  // MARK: A start that fails

  /// How the first start call fails.
  enum FirstCall: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case toolError, rpcError, dropped, http401, http503, timedOut, unreadable

    /// Whether the server's answer shows that the tool didn't run.
    var isRefusal: Bool { self == .toolError || self == .rpcError }

    func apply(_ b: ExtensionBench) {
      switch self {
      case .toolError: b.refuse("take_ticket", "T-1 is locked")
      case .rpcError: break
      case .dropped: b.fake.answer(tool: "take_ticket", .drop)
      case .http401: b.fake.answer(tool: "take_ticket", FakeMCP.badToken)
      case .http503: b.fake.answer(tool: "take_ticket", .http(status: 503, body: "busy"))
      case .timedOut: b.fake.answer(tool: "take_ticket", .stall)
      case .unreadable: b.fake.answer(tool: "take_ticket", .http(status: 200, body: "<html>"))
      }
    }
  }

  @Test(arguments: FirstCall.allCases)
  func aFirstStartCallThatFailsStartsNoSessionAndSendsNoEnd(_ call: FirstCall) throws {
    // FakeMCP answers a JSON-RPC error for a tool that it doesn't have.
    let tool = call == .rpcError ? "missing_tool" : "take_ticket"
    let b = try bench(["start": [["tool": .string(tool), "args": ["key": "{item.id}"]]]])
    call.apply(b)

    let error = try b.sbd.expectNoTrace(in: b.repo) { b.startFailure() }

    #expect(b.calls(tool).count == 1)
    #expect(try b.records().isEmpty, "the record goes before the request answers")
    #expect(error != "no error")
    #expect(error.lowercased().contains("check") != call.isRefusal, "\(error)")
    if call == .toolError { #expect(error.contains("T-1 is locked"), "\(error)") }
    try b.passWaits()
    #expect(ends(b).isEmpty)
  }

  @Test func aStartAfterARefusedOneGoesThrough() throws {
    let b = try bench()
    b.refuse("take_ticket", "T-1 is locked")
    #expect(b.startFailure().contains("T-1 is locked"))
    b.fake.add("take_ticket") { _ in ["claim": ["id": "C-9"]] }

    let s = try b.started()

    #expect(try b.records().map { $0["session"] } == [.string(s.id)])
  }

  @Test(arguments: ["the tool refuses", "503"])
  func aSecondStartCallThatFailsGivesTheItemBack(_ reason: String) throws {
    let b = try bench([
      "start": [
        ["tool": "take_ticket", "args": ["key": "{item.id}"]],
        ["tool": "label_ticket", "args": ["key": "{item.id}"]],
      ]
    ])
    b.refuse("label_ticket", "no such label")
    if reason == "503" { b.fake.answer(tool: "label_ticket", .http(status: 503, body: "busy")) }

    let error = try b.sbd.expectNoTrace(in: b.repo) { b.startFailure() }

    #expect(error.contains(reason == "503" ? "503" : "no such label"), "\(error)")
    #expect(b.calls("take_ticket").count == 1)
    #expect(b.calls("drop_ticket") == [["key": "T-1", "claim": "C-1"]])
    #expect(try b.records().isEmpty)
  }

  /// The user updates the extension while its start tool runs. An update without any link has no call that gives the item
  /// back.
  @Test(arguments: ["no token", "other calls", "no calls", "no link"])
  func anUpdateDuringTheStartStartsNoSession(_ change: String) throws {
    let take: JSON = ["tool": "take_ticket", "args": ["key": "{item.id}"]]
    let label: JSON = ["tool": "label_ticket", "args": ["key": "{item.id}"]]
    let old: [String: JSON] =
      change == "no token"
      ? ["start": [take], "startToken": "$.claim.number"] : ["start": [take, label], "startToken": .null]
    let calls: [String: JSON] = ["no token": [take], "other calls": [take, label, label]]
    let new: [String: JSON] = ["start": calls[change] ?? .null, "startToken": .null]
    let end = ["endWithoutPullRequest": Self.plainDrop]
    let b = try bench(old.merging(end) { $1 })
    b.fake.add("label_ticket") { _ in ["ok": true] }
    var update = b.linked(new.merging(end) { $1 })
    if change == "no link" { update["link"] = nil }
    var start: BackgroundSb?
    try during("take_ticket", of: b, answering: ["claim": ["id": "C-1"]]) {
      start = try b.backgroundStart()
    } _: {
      try b.add(update)
    }

    let r = try #require(start).finish(within: 60)

    #expect(r.status != 0 && r.stderr.contains("changed during the start"), "\(text(r))")
    #expect(b.calls("take_ticket").count == 1)
    #expect(b.calls("label_ticket").isEmpty)
    #expect(b.calls("drop_ticket").count == (change == "no link" ? 0 : 1))
    #expect(try ls(b.sbd).isEmpty)
    #expect(try b.records().isEmpty)
  }

  @Test func aStartTokenThatFindsNothingGivesTheItemBack() throws {
    let b = try bench(["startToken": "$.claim.number", "endWithoutPullRequest": Self.plainDrop])

    let error = try b.sbd.expectNoTrace(in: b.repo) { b.startFailure() }

    #expect(error != "no error")
    #expect(b.calls("take_ticket").count == 1)
    #expect(b.calls("drop_ticket") == [["key": "T-1"]])
    #expect(try b.records().isEmpty)
  }

  @Test func aStartTokenThatFindsNothingLeavesAnItemWhoseEndNeedsIt() throws {
    let b = try bench(["startToken": "$.claim.number"])

    let error = try b.sbd.expectNoTrace(in: b.repo) { b.startFailure() }

    #expect(error.contains("as it is"), "\(error)")
    #expect(b.calls("take_ticket").count == 1)
    #expect(b.calls("drop_ticket").isEmpty)
    #expect(try b.records().isEmpty)
  }

  /// A file where the worktree's parent folder goes makes git fail after every check before the start call.
  @Test func aSessionThatCanNotBeMadeGivesTheItemBack() throws {
    let b = try bench()
    let parent = "\(b.sbd.home.path)/worktrees/ledger"
    try write("", to: "\(parent)/robin")

    let error = b.startFailure()

    #expect(error != "no error")
    #expect(try ls(b.sbd).isEmpty)
    #expect(b.calls("take_ticket").count == 1)
    #expect(b.calls("drop_ticket").count == 1)
    #expect(try b.records().isEmpty)
  }

  // MARK: Crashes

  @Test func aCrashBeforeTheSessionGivesTheItemBackOnce() throws {
    let b = try bench()
    b.sbd.hold(ItemsBench.sessionGate)
    let start = try b.backgroundStart()
    try b.sbd.waitFor("the start's success to be saved", timeout: 30) { try b.records().first?["mark"] != nil }
    b.sbd.killSbd()
    _ = try start.finish(within: 30)
    try b.sbd.release(ItemsBench.sessionGate)

    try b.sbd.startSbd()

    try b.waitForNoRecord()
    try b.passWaits()
    #expect(b.calls("drop_ticket") == [["key": "T-1", "claim": "C-1"]])
    #expect(try ls(b.sbd).isEmpty)
  }

  /// The tool ran, and sbd died before it saved that.
  @Test func aCrashDuringTheStartCallSendsNoEnd() throws {
    let b = try bench()
    b.fake.answer(tool: "take_ticket", .stall)
    let start = try b.backgroundStart()
    try b.sbd.waitFor("the start call", timeout: 30) { b.calls("take_ticket").count == 1 }
    #expect(try b.records().map { $0["state"] } == ["starting"])
    b.sbd.killSbd()
    _ = try start.finish(within: 30)
    b.fake.answer(tool: "take_ticket", nil)

    try b.sbd.startSbd()

    try b.waitForNoRecord()
    try b.passWaits()
    #expect(ends(b).isEmpty)
    #expect(b.calls("take_ticket").count == 1)
    #expect(try ls(b.sbd).isEmpty)
  }

  @Test func aCrashAfterTheSessionKeepsTheLink() throws {
    let b = try bench()
    b.sbd.hold(Self.recordGate)
    let start = try b.backgroundStart()
    let s = try heldAtTheRecord(b)
    b.sbd.killSbd()
    _ = try start.finish(within: 30)
    try b.sbd.release(Self.recordGate)
    try b.sbd.startSbd()

    try b.sbd.waitFor("the record to name the session", timeout: 30) {
      let record = try b.records().first
      return record?["state"] == "held" && record?["session"] == .string(s.id)
    }
    try b.passWaits()
    #expect(ends(b).isEmpty)

    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()
    #expect(b.calls("drop_ticket").count == 1)
  }

  @Test func aSessionRemovedBeforeItsStartEndsGivesTheItemBack() throws {
    let b = try bench()
    b.sbd.hold(Self.recordGate)
    let start = try b.backgroundStart()
    let s = try heldAtTheRecord(b)
    try b.sbd.sb("rm", s.id)
    try b.sbd.release(Self.recordGate)

    let r = try start.finish(within: 60)

    #expect(r.status != 0 && r.stderr.contains("was removed before its start finished"), "\(text(r))")
    #expect(b.calls("drop_ticket").count == 1)
    #expect(try b.records().isEmpty)
  }

  /// The gate file that holds a start after it made the session and before its record names the session.
  private static let recordGate = "hold-items-record"

  /// The session of a start that waits at `recordGate`.
  private func heldAtTheRecord(_ b: ExtensionBench) throws -> SessionSummary {
    try b.sbd.waitFor("the session", timeout: 30) { try ls(b.sbd).count == 1 }
    try #require(try b.records().map { $0["state"] } == ["starting"])
    return try #require(try ls(b.sbd).first)
  }

  // MARK: A pull request

  @Test func eachPullRequestOfASessionIsSentOnce() throws {
    let b = try bench(github: true)
    let s = try linked(b)
    func sent() -> [JSON?] { b.calls("add_ticket_link").map { $0["url"] } }

    let first = try b.givePR(s)
    try b.sbd.waitFor("the first PR") { sent().count == 1 }
    try b.passWaits()
    #expect(b.calls("add_ticket_link") == [["key": "T-1", "url": .string(first)]])

    // sbd looks a branch's PR up again only once the last one ended.
    b.github?.change(41) { $0["state"] = "CLOSED" }
    let second = try b.givePR(s, number: 42)
    try b.sbd.waitFor("the second PR") { sent().count == 2 }
    try b.passWaits()
    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()

    #expect(sent() == [.string(first), .string(second)])
    #expect(ends(b) == ["set_ticket_phase": 1])
  }

  @Test func aPullRequestThatFailedWaitsBeforeItIsSentAgain() throws {
    let b = try bench(github: true)
    let s = try linked(b)
    b.fake.answer(tool: "add_ticket_link", .http(status: 503, body: "busy"))

    try b.givePR(s)

    try expectTheBackoff(b, of: "add_ticket_link")
    #expect(ends(b).isEmpty)
  }

  /// The first try reached the tracker, which then says that it has the link.
  @Test func aPullRequestThatIsRefusedAfterALostAnswerCountsAsSent() throws {
    let b = try bench(github: true)
    let s = try linked(b)
    b.fake.answer(tool: "add_ticket_link", .drop)
    let url = try b.givePR(s)
    try b.waitForFailure()
    b.refuse("add_ticket_link", "already linked")
    b.fake.answer(tool: "add_ticket_link", nil)

    try b.sbd.advanceClock(31_000)
    try b.sbd.waitFor("the PR to count as sent") { try b.records().first?["sentPRs"] == [.string(url)] }
    try b.passWaits()
    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()

    #expect(b.calls("add_ticket_link").count == 2)
    #expect(ends(b) == ["set_ticket_phase": 1])
  }

  /// A held link waits and retries a refused PR.
  @Test func aRefusedPullRequestOfAHeldSessionIsSentAgain() throws {
    let b = try bench(github: true)
    let s = try linked(b)
    b.refuse("add_ticket_link", "try later")
    let url = try b.givePR(s)
    try b.waitForFailure()
    b.fake.add("add_ticket_link") { ["linked": $0["url"] ?? .null] }

    try b.sbd.advanceClock(31_000)

    try b.sbd.waitFor("the PR to be sent") { try b.records().first?["sentPRs"] == [.string(url)] }
    #expect(b.calls("add_ticket_link").count == 2)
  }

  @Test func aPullRequestThatIsRefusedAtTheRemovalDoesNotStopTheEnd() throws {
    let b = try bench(github: true)
    let s = try linked(b)
    b.refuse("add_ticket_link", "links are off")
    try b.givePR(s, state: "MERGED")
    try b.waitForFailure()

    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()

    #expect(b.calls("add_ticket_link").count == 2)
    #expect(ends(b) == ["close_ticket": 1])
  }

  /// The removal clears the wait of the failed try, and the PR goes before the end.
  @Test func aPullRequestThatWasNotSentGoesBeforeTheEnd() throws {
    let b = try bench(github: true)
    let s = try linked(b)
    b.fake.answer(tool: "add_ticket_link", .http(status: 503, body: "busy"))
    try b.givePR(s)
    try b.waitForFailure()
    b.fake.answer(tool: "add_ticket_link", nil)

    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()

    let tools = b.fake.calls.compactMap { $0["name"]?.string }
      .filter { (Self.endTools + ["add_ticket_link"]).contains($0) }
    #expect(tools == ["add_ticket_link", "add_ticket_link", "set_ticket_phase"])
    #expect(b.calls("add_ticket_link").count == 2)
  }

  // MARK: The ends

  enum End: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case withoutPullRequest, withPullRequest, merged

    var tool: String {
      switch self {
      case .withoutPullRequest: "drop_ticket"
      case .withPullRequest: "set_ticket_phase"
      case .merged: "close_ticket"
      }
    }

    var args: JSON {
      switch self {
      case .withoutPullRequest: ["key": "T-1", "claim": "C-1"]
      case .withPullRequest: ["key": "T-1", "phase": "REVIEW"]
      case .merged: ["key": "T-1"]
      }
    }
  }

  @Test(arguments: End.allCases) func eachEndRunsItsOwnCallsOnly(_ end: End) throws {
    let b = try bench(github: true)
    let s = try linked(b)
    if end != .withoutPullRequest { try b.givePR(s, state: end == .merged ? "MERGED" : "OPEN") }

    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()

    #expect(ends(b) == [end.tool: 1])
    #expect(b.calls(end.tool) == [end.args])
  }

  @Test func anEndCallNamesTheSessionItsBranchAndItsPullRequest() throws {
    let args: JSON = [
      "key": "{item.id}", "phase": "REVIEW", "session": "{session.id}", "branch": "{session.branch}", "pr": "{pr.url}",
    ]
    let b = try bench(["endWithPullRequest": [["tool": "set_ticket_phase", "args": args]]], github: true)
    let s = try linked(b)
    let url = try b.givePR(s)

    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()

    let branch = try #require(s.branch)
    #expect(
      b.calls("set_ticket_phase") == [
        [
          "key": "T-1", "phase": "REVIEW", "session": .string(s.id), "branch": .string(branch), "pr": .string(url),
        ]
      ])
  }

  @Test func aMergedPullRequestWithoutItsOwnCallsEndsAsAnOpenOne() throws {
    let b = try bench(["endMerged": .null], github: true)
    let s = try linked(b)
    try b.givePR(s, state: "MERGED")

    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()

    #expect(ends(b) == ["set_ticket_phase": 1])
  }

  @Test func anEndCallThatFailsWaitsBeforeItRunsAgain() throws {
    let b = try bench(github: true)
    let s = try linked(b)
    try b.givePR(s)
    b.fake.answer(tool: "set_ticket_phase", .http(status: 503, body: "busy"))

    try b.sbd.sb("rm", s.id)

    try expectTheBackoff(b, of: "set_ticket_phase")
    b.fake.answer(tool: "set_ticket_phase", nil)
    try b.sbd.advanceClock(121_000)
    try b.waitForNoRecord()
    #expect(ends(b) == ["set_ticket_phase": 4])
  }

  /// The tool failed once. It runs again after 30 s and then after 60 s of sbd's clock, and not before. The steps stop
  /// 10 s or more short of each wait, because real time passes too.
  private func expectTheBackoff(_ b: ExtensionBench, of tool: String) throws {
    try b.waitForFailure(waiting: 30)
    #expect(b.calls(tool).count == 1)
    try b.sbd.advanceClock(15_000)
    try tick(b.sbd)
    #expect(b.calls(tool).count == 1)

    try b.sbd.advanceClock(16_000)
    try b.waitForFailure(waiting: 60)
    #expect(b.calls(tool).count == 2)
    try b.sbd.advanceClock(40_000)
    try tick(b.sbd)
    #expect(b.calls(tool).count == 2)

    try b.sbd.advanceClock(21_000)
    try b.waitForFailure(waiting: 120)
    #expect(b.calls(tool).count == 3)
  }

  @Test func aRetryGoesOnAfterTheCallsThatWorked() throws {
    let b = try bench(["endWithPullRequest": Self.twoEndCalls], github: true)
    b.refuse("label_ticket", "no such label")
    let s = try linked(b)
    try b.givePR(s)

    try b.sbd.sb("rm", s.id)
    try b.waitForFailure()
    b.fake.add("label_ticket") { _ in ["ok": true] }
    try b.sbd.advanceClock(31_000)
    try b.waitForNoRecord()

    #expect(b.calls("set_ticket_phase").count == 1)
    #expect(b.calls("label_ticket").count == 2)
  }

  private static let twoEndCalls: JSON = [
    ["tool": "set_ticket_phase", "args": ["key": "{item.id}", "phase": "REVIEW"]],
    ["tool": "label_ticket", "args": ["key": "{item.id}"]],
  ]

  /// A PR that went out again would begin the end calls again too.
  @Test func aRetryOfTheEndDoesNotSendARefusedPullRequestAgain() throws {
    let b = try bench(["endWithPullRequest": Self.twoEndCalls], github: true)
    b.refuse("add_ticket_link", "links are off")
    b.refuse("label_ticket", "no such label")
    let s = try linked(b)
    try b.givePR(s)
    try b.waitForFailure()
    try b.sbd.sb("rm", s.id)
    try b.sbd.waitFor("the second end call") { b.calls("label_ticket").count == 1 }
    try b.sbd.waitFor("its failure") { b.waits(of: 30) == 2 }
    b.fake.add("label_ticket") { _ in ["ok": true] }

    try b.sbd.advanceClock(31_000)
    try b.waitForNoRecord()

    #expect(b.calls("add_ticket_link").count == 2)
    #expect(b.calls("set_ticket_phase").count == 1)
    #expect(b.calls("label_ticket").count == 2)
  }

  /// The first PR's calls stopped after one of two, and the second PR needs both.
  @Test func aSecondPullRequestRunsEveryCall() throws {
    let b = try bench(
      [
        "pullRequest": [
          ["tool": "add_ticket_link", "args": ["key": "{item.id}", "url": "{pr.url}"]],
          ["tool": "label_ticket", "args": ["key": "{item.id}"]],
        ]
      ], github: true)
    b.refuse("label_ticket", "no such label")
    let s = try linked(b)
    let first = try b.givePR(s)
    try b.waitForFailure()
    b.github?.change(41) { $0["state"] = "CLOSED" }
    let second = try b.givePR(s, number: 42)
    b.fake.add("label_ticket") { _ in ["ok": true] }

    try b.sbd.advanceClock(31_000)

    try b.sbd.waitFor("the second PR") { try b.records().first?["sentPRs"] == [.string(second)] }
    #expect(b.calls("add_ticket_link").map { $0["url"] } == [.string(first), .string(second)])
  }

  /// sbd died after the tool ran, and the tracker then says that it has no more to do.
  @Test func anEndCallThatACrashCutOffCountsAsDoneOnceItIsRefused() throws {
    let b = try bench(github: true)
    let s = try linked(b)
    try b.givePR(s)
    try b.sbd.waitFor("the PR") { try b.records().first?["sentPRs"]?.array?.count == 1 }
    b.fake.answer(tool: "set_ticket_phase", .stall)
    try b.sbd.sb("rm", s.id)
    try b.sbd.waitFor("the end call") { b.calls("set_ticket_phase").count == 1 }
    b.sbd.killSbd()
    b.fake.answer(tool: "set_ticket_phase", nil)
    b.refuse("set_ticket_phase", "already in review")

    try b.sbd.startSbd()

    try b.waitForNoRecord()
    #expect(b.calls("set_ticket_phase").count == 2)
  }

  /// An update that the user hasn't approved gets no call and counts as no failure. The approved one goes on at once
  /// where the end stopped.
  @Test func anUnapprovedUpdateKeepsTheProgressOfTheEnd() throws {
    let b = try bench(["endWithPullRequest": Self.twoEndCalls], github: true)
    b.refuse("label_ticket", "no such label")
    let s = try linked(b)
    try b.givePR(s)
    try b.sbd.sb("rm", s.id)
    try b.waitForFailure()
    try b.add(
      b.linked(["endWithPullRequest": [["tool": "close_ticket", "args": ["key": "{item.id}"]]]]), approve: false)
    try b.waitForBlock()
    b.fake.add("label_ticket") { _ in ["ok": true] }
    try b.add(b.linked(["endWithPullRequest": Self.twoEndCalls]))

    try b.waitForNoRecord()

    #expect(ends(b) == ["set_ticket_phase": 1])
    #expect(b.calls("label_ticket").count == 2)
    #expect(b.waits(of: 60) == 0)
  }

  /// sbd can't send a PR that isn't on github.com, and the session had a PR all the same.
  @Test(arguments: [false, true])
  func aGitLabPullRequestIsNeverSentAndNeverGivesTheItemBack(_ endNamesIt: Bool) throws {
    var end: [String: JSON] = ["key": "{item.id}", "phase": "REVIEW"]
    if endNamesIt { end["note"] = "{pr.url}" }
    let b = try bench(
      ["endWithPullRequest": [["tool": "set_ticket_phase", "args": .object(end)]]], github: true)
    let s = try linked(b)
    try b.givePR(s, url: Self.gitLabPR)

    try b.passWaits()
    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()

    #expect(b.calls("add_ticket_link").isEmpty)
    #expect(ends(b) == (endNamesIt ? [:] : ["set_ticket_phase": 1]))
    #expect(!b.fake.requests.contains { $0.body?.text.contains("gitlab.com") == true })
  }

  @Test func aSessionThatIsMarkedDoneKeepsItsLink() throws {
    let b = try bench()
    let s = try linked(b)

    try b.sbd.sb("done", s.id)
    try b.passWaits()

    #expect(try b.records().map { $0["state"] } == ["held"])
    #expect(ends(b).isEmpty)
  }

  /// The item left the cached list, and the setting changed. The link keeps the values of its start.
  @Test func anEndUsesTheValuesOfTheStart() throws {
    let b = try ExtensionBench()
    let args: JSON = ["key": "{item.id}", "url": "{item.url}", "team": "{setting.team}"]
    try b.add(
      b.linked(["endWithoutPullRequest": [["tool": "drop_ticket", "args": args]]])
        .merging(["settings": [["key": "team", "label": "Team", "type": "string"]]]) { $1 })
    _ = try b.ext(["set", ExtensionBench.id, "team=infra"])
    let s = try linked(b)
    b.fake.add("list_tickets") { _ in ["tickets": [ExtensionBench.row("T-2", "Audit the logs")]] }
    #expect(try b.list("--refresh").items.map(\.id) == ["T-2"])
    _ = try b.ext(["set", ExtensionBench.id, "team=ops"])

    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()

    #expect(b.calls("drop_ticket") == [["key": "T-1", "url": "https://tickets.example.com/T-1", "team": "infra"]])
  }

  /// An update adds a setting with a default, so the link's record has no value for it.
  @Test func anEndUsesTheDefaultOfASettingThatTheStartDidNotHave() throws {
    let b = try bench()
    let s = try linked(b)
    let args: JSON = ["key": "{item.id}", "team": "{setting.team}"]
    let team: JSON = ["key": "team", "label": "Team", "type": "string", "default": "infra"]
    try b.add(
      b.linked(["endWithoutPullRequest": [["tool": "drop_ticket", "args": args]]])
        .merging(["settings": [team]]) { $1 })

    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()

    #expect(b.calls("drop_ticket") == [["key": "T-1", "team": "infra"]])
  }

  /// The record of a link from before sbd had `{item.shortId}` doesn't hold it.
  @Test func anEndOfAnOldLinkFillsInTheShortId() throws {
    let b = try bench()
    let s = try linked(b)
    try #require(try b.records().first?["values"]?["item.shortId"] == "t1")
    let update = try b.sbd.sqlite("UPDATE item_links SET json = json_remove(json, '$.values.\"item.shortId\"')")
    try #require(update.status == 0, "\(text(update))")
    try #require(try b.records().first?["values"]?["item.shortId"] == nil)
    let args: JSON = ["key": "{item.id}", "short": "{item.shortId}"]
    try b.add(b.linked(["endWithoutPullRequest": [["tool": "drop_ticket", "args": args]]]))

    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()

    #expect(b.calls("drop_ticket") == [["key": "T-1", "short": "t1"]])
  }

  /// The tracker keeps a claim in the project that the headers name, so a give-back with the settings of now would miss
  /// it. The region had no value at the start.
  @Test func anEndSendsTheHeadersOfTheStartAndReadsInASessionOfItsOwn() throws {
    let b = try ExtensionBench()
    b.fake.takesCommands = true
    let server = b.server([
      "headers": ["X-Team": "{setting.team}", "X-Region": "{setting.region}"], "readHeaders": ["X-Read-Only": "true"],
      "command": ExtensionBench.command,
    ])
    let settings: JSON = [
      ["key": "team", "label": "Team", "type": "string"],
      ["key": "region", "label": "Region", "type": "string", "optional": true],
    ]
    try b.add(b.withLink.merging(["server": server, "settings": settings]) { $1 })
    _ = try b.ext(["set", ExtensionBench.id, "team=infra"])
    let s = try linked(b)
    let readsOfTheStart = b.fake.connections(calling: "read_ticket").count
    _ = try b.ext(["set", ExtensionBench.id, "team=ops"])
    _ = try b.ext(["set", ExtensionBench.id, "region=north"])

    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()
    try #require(try b.list("--refresh").error == nil)

    func values(_ header: String, _ sessions: [[HTTPMessage]]) -> Set<String?> {
      Set(sessions.joined().map { $0.headers[header] })
    }
    let reads = b.fake.connections(calling: "read_ticket")
    let writes = b.fake.connections(calling: "take_ticket") + b.fake.connections(calling: "drop_ticket")
    #expect(b.calls("drop_ticket") == [["key": "T-1", "claim": "C-1"]])
    try #require(readsOfTheStart > 0 && reads.count > readsOfTheStart, "the give-back depends on a read")
    #expect(writes.count == 2)
    #expect(!writes.joined().contains { $0.body?.text.contains("read_ticket") == true })
    for sessions in [reads, writes] {
      #expect(values("x-team", sessions) == ["infra"])
      #expect(values("x-region", sessions) == [nil])
    }
    #expect(values("x-read-only", reads) == ["true"])
    #expect(values("x-read-only", writes) == [nil])
    let now = try #require(b.fake.connections(calling: "list_tickets").last)
    #expect(values("x-team", [now]) == ["ops"])
    #expect(values("x-region", [now]) == ["north"])
  }

  /// An approved update changes a constant header, adds one, and drops the header of reads. The calls of the claim
  /// still go where the start's headers sent them. A record from before sbd saved the headers gets the manifest's.
  /// Only a give-back reads the item, and only a session with a PR tells the tracker about one.
  @Test(arguments: [true, false], [true, false])
  func theCallsAfterAnUpdateSendTheHeadersThatTheStartSaved(_ isSaved: Bool, _ hasPR: Bool) throws {
    let b = try ExtensionBench(github: try FakeGitHub())
    let before = b.server(["headers": ["X-Mode": "cli"], "readHeaders": ["X-Read-Only": "true"]])
    try b.add(b.withLink.merging(["server": before]) { $1 })
    let s = try linked(b)
    #expect(try b.records().first?["headers"] == ["X-Mode": "cli"])
    #expect(try b.records().first?["readHeaders"] == ["X-Read-Only": "true"])
    if !isSaved {
      let update = try b.sbd.sqlite("UPDATE item_links SET json = json_remove(json, '$.headers', '$.readHeaders')")
      try #require(update.status == 0, "\(text(update))")
    }
    let readsOfTheStart = b.fake.connections(calling: "read_ticket").count
    try b.add(b.withLink.merging(["server": b.server(["headers": ["X-Mode": "app", "X-New": "1"]])]) { $1 })

    if hasPR {
      try b.givePR(s)
      try b.sbd.waitFor("the call about the PR") { b.calls("add_ticket_link").count == 1 }
    }
    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()

    func values(_ header: String, _ sessions: [[HTTPMessage]]) -> Set<String?> {
      Set(sessions.joined().map { $0.headers[header] })
    }
    let reads = hasPR ? [] : Array(b.fake.connections(calling: "read_ticket").dropFirst(readsOfTheStart))
    let link = b.fake.connections(calling: "add_ticket_link")
    let end = b.fake.connections(calling: hasPR ? "set_ticket_phase" : "drop_ticket")
    try #require(reads.isEmpty == hasPR && link.count == (hasPR ? 1 : 0) && end.count == 1)
    for (call, sessions) in [("a read", reads), ("the PR", link), ("the end", end)] where !sessions.isEmpty {
      #expect(values("x-mode", sessions) == [isSaved ? "cli" : "app"], "\(call)")
      #expect(values("x-new", sessions) == [isSaved ? nil : "1"], "\(call)")
    }
    if !hasPR { #expect(values("x-read-only", reads) == [isSaved ? "true" : nil]) }
    #expect(values("x-read-only", link + end) == [nil])
  }

  /// An approved update adds a header. The start stored no value for its setting, or one with a letter outside ASCII.
  /// The user has a good value now, but the item can be in the place that the start's value names.
  @Test(arguments: ["no value", "another letter"])
  func anEndWaitsWhenAHeaderHasNoGoodValueFromTheStart(_ stored: String) throws {
    let b = try ExtensionBench()
    let settings: JSON = [["key": "team", "label": "Team", "type": "string"]]
    let isStored = stored == "another letter"
    try b.add(isStored ? b.withLink.merging(["settings": settings]) { $1 } : b.withLink)
    if isStored { _ = try b.ext(["set", ExtensionBench.id, "team=gro\u{DF}"]) }
    let s = try linked(b)
    let server = b.server(["headers": ["X-Team": "{setting.team}"]])
    try b.add(b.withLink.merging(["server": server, "settings": settings]) { $1 })
    _ = try b.ext(["set", ExtensionBench.id, "team=ops"])
    let before = b.linkCalls

    try b.sbd.sb("rm", s.id)
    try b.waitForBlock()

    #expect(b.linkCalls == before)
    #expect(try b.records().map { $0["state"] } == ["ending"])
    #expect(b.waits(of: 30) == 0, "a blocked link is no failed call")
    let log = try String(contentsOfFile: b.sbd.home.log, encoding: .utf8)
    #expect(log.contains("X-Team") && log.contains("{setting.team}"))

    try b.add(b.withLink)
    try b.waitForNoRecord()
    #expect(b.calls("drop_ticket") == [["key": "T-1", "claim": "C-1"]])
  }

  /// The call about a PR has no read before it, and it doesn't send the headers of reads.
  @Test func aCallAboutAPRWaitsWhenOnlyAHeaderOfReadsHasNoValue() throws {
    let b = try bench(github: true)
    let s = try linked(b)
    let server = b.server(["readHeaders": ["X-Team": "{setting.team}"]])
    let settings: JSON = [["key": "team", "label": "Team", "type": "string"]]
    try b.add(b.withLink.merging(["server": server, "settings": settings]) { $1 })
    _ = try b.ext(["set", ExtensionBench.id, "team=ops"])

    try b.givePR(s)
    try b.waitForBlock()

    #expect(b.calls("add_ticket_link").isEmpty)
    try b.add(b.withLink)
    try b.sbd.waitFor("the call about the PR") { b.calls("add_ticket_link").count == 1 }
  }

  /// The headers aren't part of the server that the user signed in to.
  @Test func anUpdateOfOnlyTheHeadersKeepsTheSignIn() throws {
    let b = try signedInBench()
    var update = b.withLink.merging(b.withSignIn()) { $1 }
    var server = try #require(update["server"]?.object)
    server["clientName"] = "Acme Desk"
    server["headers"] = ["X-Mode": "cli"]
    update["server"] = .object(server)

    try b.add(update)

    #expect(try b.list("--refresh").error == nil)
    let last = try #require(b.fake.connections(calling: "list_tickets").last)
    #expect(last[0].headers["x-mode"] == "cli")
    #expect(last[0].headers["authorization"]?.hasPrefix("Bearer ") == true)
  }

  // MARK: Giving an item back

  /// Someone's change of the item after the start.
  enum Change: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case aColleagueTookIt, itWasClosed

    var fields: [String: JSON] {
      switch self {
      case .aColleagueTookIt: ["owner": "Ana", "takenAt": "2026-12-02T09:00:00Z"]
      case .itWasClosed: ["phase": "CLOSED"]
      }
    }
  }

  @Test(arguments: Change.allCases) func anItemThatSomeoneChangedIsNotGivenBack(_ change: Change) throws {
    let b = try bench()
    let s = try linked(b)
    b.change(change.fields)

    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()

    #expect(ends(b).isEmpty)
  }

  @Test(arguments: Change.allCases) func aMergedPullRequestClosesAnItemThatSomeoneChanged(_ change: Change) throws {
    let b = try bench(github: true)
    let s = try linked(b)
    try b.givePR(s, state: "MERGED")
    b.change(change.fields)

    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()

    #expect(ends(b) == ["close_ticket": 1])
  }

  @Test func aGiveBackWaitsUntilItCanReadTheItem() throws {
    let b = try bench()
    let s = try linked(b)
    b.fake.answer(tool: "read_ticket", .http(status: 503, body: "busy"))

    try b.sbd.sb("rm", s.id)
    try b.waitForFailure()
    #expect(ends(b).isEmpty)
    b.fake.answer(tool: "read_ticket", nil)
    try b.sbd.advanceClock(31_000)
    try b.waitForNoRecord()

    #expect(ends(b) == ["drop_ticket": 1])
  }

  /// The extension changes after sbd asked how the item reads and before the give-back call. An extension that is back
  /// before the read answers leaves no wait behind.
  @Test(arguments: ["off", "an unapproved update", "off and on"])
  func anExtensionThatChangesDuringTheReadGetsNoGiveBackCall(_ change: String) throws {
    let b = try bench()
    let (armed, began, go) = (
      OSAllocatedUnfairLock(initialState: false), DispatchSemaphore(value: 0), DispatchSemaphore(value: 0)
    )
    // The fake holds its lock while the tool runs, so the test reads no calls until `go`.
    b.fake.add("read_ticket") { _ in
      if armed.withLock({ $0 }) {
        began.signal()
        _ = go.wait(timeout: .now() + 25)
      }
      return ["key": "T-1", "phase": "OPEN", "repository": "acme/ledger"]
    }
    let s = try linked(b)
    armed.withLock { $0 = true }
    try b.sbd.sb("rm", s.id)
    try #require(began.wait(timeout: .now() + 30) == .success)
    if change == "an unapproved update" {
      try b.add(b.linked(["endMerged": .null]), approve: false)
    } else {
      _ = try b.ext(["off", ExtensionBench.id])
      if change == "off and on" { _ = try b.ext(["on", ExtensionBench.id]) }
    }
    armed.withLock { $0 = false }
    go.signal()

    if change != "off and on" {
      try b.waitForBlock()
      #expect(b.calls("drop_ticket").isEmpty)
      if change == "off" { _ = try b.ext(["on", ExtensionBench.id]) } else { try b.add(b.withLink) }
    }
    try b.waitForNoRecord()
    #expect(b.calls("drop_ticket").count == 1)
    #expect(b.waits(of: 30) == 0)
  }

  /// The first call ran and its answer was lost, so the item reads differently at the retry.
  @Test(arguments: [1, 2]) func aGiveBackThatMayHaveRunStopsOnceTheItemDiffers(_ count: Int) throws {
    let b = try bench(["endWithoutPullRequest": .array(Array(Self.twoGiveBackCalls.prefix(count)))])
    let s = try linked(b)
    b.fake.answer(tool: "drop_ticket", .drop)

    try b.sbd.sb("rm", s.id)
    try b.waitForFailure()
    b.fake.answer(tool: "drop_ticket", nil)
    try b.sbd.advanceClock(31_000)
    try b.waitForNoRecord()

    #expect(ends(b) == ["drop_ticket": 1])
    #expect(b.calls("label_ticket").isEmpty)
  }

  /// The first call never reached the tracker, so the item reads as the start left it.
  @Test func aGiveBackThatChangedNothingRunsAgain() throws {
    let b = try bench(["endWithoutPullRequest": .array(Self.twoGiveBackCalls)])
    b.fake.add("label_ticket") { _ in ["ok": true] }
    b.fake.add("drop_ticket") { _ in ["ok": true] }
    let s = try linked(b)
    b.fake.answer(tool: "drop_ticket", .drop)

    try b.sbd.sb("rm", s.id)
    try b.waitForFailure()
    b.fake.answer(tool: "drop_ticket", nil)
    try b.sbd.advanceClock(31_000)
    try b.waitForNoRecord()

    #expect(b.calls("drop_ticket").count == 2)
    #expect(b.calls("label_ticket").count == 1)
  }

  private static let twoGiveBackCalls: [JSON] = [
    ["tool": "drop_ticket", "args": ["key": "{item.id}"]], ["tool": "label_ticket", "args": ["key": "{item.id}"]],
  ]

  @Test func aLinkThatGivesNothingBackReadsNoItemAfterTheStart() throws {
    let b = try bench(["endWithoutPullRequest": .null])
    let s = try linked(b)
    #expect(b.calls("read_ticket").count == 1)

    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()

    #expect(b.calls("read_ticket").count == 1, "only the start reads the item")
    #expect(ends(b).isEmpty)
  }

  /// The plain start has no call, so sbd took nothing that it could give back.
  @Test func aStartThatTookNothingGivesNothingBack() throws {
    let b = try bench(["start": .null, "startToken": .null, "endWithoutPullRequest": Self.plainDrop])
    let s = try b.started()
    #expect(try b.records().map { $0["state"] } == ["held"])

    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()

    #expect(b.calls("take_over_ticket").isEmpty)
    #expect(ends(b).isEmpty)
  }

  /// sbd can't read the item after the start, so it can't tell later whether someone changed it.
  @Test func anItemThatCanNotBeReadAfterTheStartIsNotGivenBack() throws {
    let b = try bench()
    let reads = OSAllocatedUnfairLock(initialState: 0)
    b.fake.add("read_ticket") { _ in
      let read = reads.withLock { reads in
        reads += 1
        return reads
      }
      // The second read is the one after the start call.
      return read == 2 ? ["key": "T-1"] : ["key": "T-1", "phase": "OPEN", "repository": "acme/ledger"]
    }
    let s = try linked(b)
    #expect(try b.records().first?["mark"] == nil)

    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()

    #expect(ends(b).isEmpty)
  }

  // MARK: A takeover

  private static let since = "2026-12-01T09:00:00Z"
  private static let ana: JSON = ["name": "Ana", "since": .string(since), "isYou": false]

  /// A bench where Ana holds T-1.
  private func benchWithAHolder(_ changes: [String: JSON] = [:], besideApp: Bool = false) throws -> ExtensionBench {
    let row = ExtensionBench.row(
      "T-1", "Rotate the key", ["phase": "TAKEN", "owner": "Ana", "takenAt": .string(Self.since)])
    let b = try ExtensionBench(rows: [row], besideApp: besideApp)
    try b.add(b.linked(changes))
    return b
  }

  private func expectNoStartCall(_ b: ExtensionBench) throws {
    #expect(b.calls("take_ticket").isEmpty)
    #expect(b.calls("take_over_ticket").isEmpty)
    #expect(try ls(b.sbd).isEmpty)
    #expect(try b.records().isEmpty)
  }

  @Test func aHeldItemAnswersItsHolder() throws {
    let b = try benchWithAHolder()

    #expect(try b.start().heldBy == WorkItemHolder(name: "Ana", since: Self.since))

    try expectNoStartCall(b)
  }

  @Test func aTakeoverFromTheHolderRunsItsOwnTool() throws {
    let b = try benchWithAHolder()

    let s = try b.started("T-1", ["takeover": Self.ana])

    #expect(b.calls("take_over_ticket") == [["key": "T-1"]])
    #expect(b.calls("take_ticket").isEmpty)
    let record = try #require(try b.records().first)
    #expect(record["session"] == .string(s.id))
    #expect(record["token"] == "C-1", "startToken reads the takeover's answer")
  }

  @Test func aTakeoverWithoutItsOwnToolRunsTheStartsTool() throws {
    let b = try benchWithAHolder(["takeover": .null])

    _ = try b.started("T-1", ["takeover": Self.ana])

    #expect(b.calls("take_ticket").count == 1)
    #expect(b.calls("take_over_ticket").isEmpty)
  }

  /// The holder changed after the user saw it.
  @Test(
    arguments: [
      ["name": "Bo", "since": "2026-12-01T09:00:00Z", "isYou": false],
      ["name": "Ana", "since": "2026-11-30T09:00:00Z", "isYou": false],
    ] as [JSON])
  func aTakeoverFromAnotherHolderAnswersTheHolder(_ seen: JSON) throws {
    let b = try benchWithAHolder()

    #expect(try b.start("T-1", ["takeover": seen]).heldBy == WorkItemHolder(name: "Ana", since: Self.since))

    try expectNoStartCall(b)
  }

  @Test func aTakeoverOfAnItemThatNoOneHoldsIsRefused() throws {
    let b = try bench()

    let error = b.startFailure("T-1", ["takeover": Self.ana])

    #expect(error.contains("no one holds the item any more"), "\(error)")
    try expectNoStartCall(b)
  }

  @Test(arguments: [true, false, .null, "Ana", ["since": "2026-12-01T09:00:00Z"]] as [JSON])
  func aTakeoverThatNamesNoHolderIsRefused(_ takeover: JSON) throws {
    let b = try benchWithAHolder()

    #expect(b.startFailure("T-1", ["takeover": takeover]) != "no error")

    try expectNoStartCall(b)
  }

  @Test func aSourceThatTakesNothingOverRefusesATakeover() throws {
    let b = try benchWithAHolder([
      "start": .null, "takeover": .null, "startToken": .null, "endWithoutPullRequest": .null,
    ])

    #expect(b.startFailure("T-1", ["takeover": Self.ana]) != "no error")

    try expectNoStartCall(b)
  }

  /// A bench where Ana holds T-1 with the claim C-9, and whose takeover names the claim.
  private func benchWithAClaim(
    takeover: JSON = [["tool": "take_over_ticket", "args": ["key": "{item.id}", "claim": "{holder.claim}"]]]
  ) throws -> ExtensionBench {
    let held = ExtensionBench.row(
      "T-1", "Rotate the key",
      [
        "phase": "TAKEN", "owner": "Ana", "takenAt": .string(Self.since), "claimId": "C-9", "ownerId": "U-ANA",
      ])
    let b = try ExtensionBench(rows: [held, ExtensionBench.row("T-2", "Audit the logs")])
    var changes = b.linked(["takeover": takeover])
    changes["detail"] = [
      "tool": "read_ticket", "args": ["key": "{item.id}"],
      "holder": [
        "name": "$.owner", "since": "$.takenAt", "when": ["path": "$.phase", "equals": "TAKEN"],
        "claim": "$.claimId", "you": ["value": "$.ownerId", "equals": "{setting.myUserId}"],
      ],
    ]
    // A required setting without a value would refuse every start before sbd compares anything.
    changes["settings"] = [["key": "myUserId", "label": "Account", "type": "string", "optional": true]]
    try b.add(changes)
    return b
  }

  private static func seen(_ claim: String, _ name: String = "Ana") -> [String: JSON] {
    ["takeover": ["name": .string(name), "since": .string(since), "claimId": .string(claim)]]
  }

  @Test func aTakeoverNeedsAHolderThatSbdKnowsIsNotYou() throws {
    let b = try benchWithAClaim()

    let unset = b.startFailure("T-1", Self.seen("C-9"))
    #expect(unset.contains("myUserId") || unset.contains("Account"), "\(unset)")
    #expect(try b.start().heldBy?.name == "Ana", "a plain start still answers the unknown holder")

    _ = try b.ext(["set", ExtensionBench.id, "myUserId=U-ROBIN"])
    b.change(["ownerId": .null])
    let unnamed = b.startFailure("T-1", Self.seen("C-9"))
    #expect(unnamed.contains("myUserId") || unnamed.contains("Account"), "\(unnamed)")

    b.change(["ownerId": "u-robin"])
    #expect(
      try b.start("T-1", Self.seen("C-9")).heldBy
        == WorkItemHolder(name: "Ana", since: Self.since, isYou: true, claimId: "C-9"))

    try expectNoStartCall(b)
  }

  @Test func aTakeoverTellsTheTrackerTheClaimThatTheUserSaw() throws {
    let b = try benchWithAClaim()
    _ = try b.ext(["set", ExtensionBench.id, "myUserId=U-ROBIN"])

    #expect(
      try b.start("T-1", Self.seen("C-8")).heldBy == WorkItemHolder(name: "Ana", since: Self.since, claimId: "C-9"))
    try expectNoStartCall(b)

    _ = try b.started("T-1", Self.seen("C-9", "Ana Reed"))
    #expect(b.calls("take_over_ticket") == [["key": "T-1", "claim": "C-9"]])
    #expect(b.calls("take_ticket").isEmpty)

    _ = try b.started("T-2")
    #expect(b.calls("take_ticket").count == 1, "an item without a claim starts too")
  }

  /// Ana's item is TAKEN, so it never meets `start.when`.
  @Test func aStartNeedsTheStateAndATakeoverDoesNot() throws {
    let held = ExtensionBench.row(
      "T-1", "Rotate the key", ["phase": "TAKEN", "owner": "Ana", "takenAt": .string(Self.since)])
    let b = try ExtensionBench(rows: [held, ExtensionBench.row("T-2", "Audit the logs", ["phase": "SNOOZED"])])
    try b.add(b.withLink.merging(["start": ["when": ["path": "$.phase", "equals": "OPEN"]]]) { $1 })

    #expect(try b.start().heldBy?.name == "Ana")
    let refused = b.startFailure("T-2")
    #expect(refused.contains("SNOOZED"), "\(refused)")
    try expectNoStartCall(b)

    _ = try b.started("T-1", ["takeover": Self.ana])

    #expect(b.writes == ["take_over_ticket"])
  }

  /// Only the second call names the claim, so a check at each call would come after the first one.
  @Test func aTakeoverThatNeedsAClaimSendsNothingToAHolderWithoutOne() throws {
    let b = try benchWithAClaim(takeover: [
      ["tool": "take_over_ticket", "args": ["key": "{item.id}"]],
      ["tool": "set_ticket_phase", "args": ["key": "{item.id}", "phase": "{holder.claim}"]],
    ])
    _ = try b.ext(["set", ExtensionBench.id, "myUserId=U-ROBIN"])
    b.change(["claimId": .null])

    let error = b.startFailure("T-1", ["takeover": Self.ana])

    #expect(error.contains("{holder.claim}"), "\(error)")
    try expectNoStartCall(b)
    _ = try b.started("T-2")
  }

  /// `sb` has no flag for a takeover, so the request is raw. The control is the same request from the app.
  @Test func onlyTheAppCanTakeAnItemOver() throws {
    let b = try benchWithAHolder(besideApp: true)
    let args = b.startArgs("T-1", ["takeover": Self.ana])

    let refusal = failure(b.sbd, "items-start", args.merging(["by": "you", "insideClaude": false]) { $1 })

    #expect(refusal.contains(Instance.appOnlyRefusal), "\(refusal)")
    #expect(b.fake.requests.isEmpty)
    #expect(try b.sbd.appCall("items-start", args, as: ItemStart.self).started != nil)
    #expect(b.calls("take_over_ticket").count == 1)
  }

  // MARK: A release

  /// Checks the answer to a release of T-1 that gave the item back. A tick can end the link just before the release
  /// does, and the answer then has a note that says so.
  private func expectReleased(_ answer: JSON?, _ s: SessionSummary) {
    var fields = answer?.object ?? [:]
    let note = fields.removeValue(forKey: "note")?.string
    #expect(fields == ["released": "T-1", "source": .string(ExtensionBench.id), "session": .string(s.id)])
    #expect(note?.contains("already ended") ?? true, "\(note ?? "")")
  }

  @Test func aReleaseEndsTheLinkAndKeepsTheSessionAndItsItem() throws {
    let b = try bench()
    let s = try linked(b)

    let answer = try b.sbd.client.call("items-release", ["session": .string(s.id)], timeout: 60)

    expectReleased(answer, s)
    #expect(ends(b) == ["drop_ticket": 1])
    #expect(try b.records().isEmpty)
    #expect(try b.sbd.get(s.id).item?.value.id == "T-1")

    let second = failure(b.sbd, "items-release", ["session": .string(s.id)])
    #expect(second.contains("holds no claim on an item"), "\(second)")
    try b.sbd.sb("rm", s.id)
    try b.passWaits()
    #expect(ends(b) == ["drop_ticket": 1])
  }

  @Test func aReleaseWithAPullRequestEndsAsARemovalWithOne() throws {
    let b = try bench(github: true)
    let s = try linked(b)
    let url = try b.givePR(s)

    _ = try b.sbd.client.call("items-release", ["session": .string(s.id)], timeout: 60)

    #expect(b.calls("add_ticket_link").map { $0["url"] } == [.string(url)])
    #expect(ends(b) == ["set_ticket_phase": 1])
  }

  @Test func theTextOfAReleaseIsASentenceThatNamesTheItem() throws {
    let b = try bench()
    let s = try linked(b)

    let said = try b.sbd.sb("items", "release", s.id)

    #expect(JSON.parse(said) == nil, "\(said)")
    #expect(said.hasPrefix("Released T-1"), "\(said)")
    #expect(said.contains(ExtensionBench.id), "\(said)")
  }

  @Test func aReleaseWithJSONPrintsTheAnswer() throws {
    let b = try bench()
    let s = try linked(b)

    let said = try b.sbd.sb("items", "release", s.id, "--json")

    expectReleased(JSON.parse(said), s)
  }

  /// sbd ends the link and changes nothing in the tracker, so neither answer may say that it did. A tick can end the
  /// link just before the release does, and the answer then says that instead.
  @Test func aReleaseOfAnItemThatSomeoneChangedSaysThatItStaysAsItIs() throws {
    let b = try bench()
    let (first, second) = (try linked(b), try b.started("T-2"))
    b.fake.add("read_ticket") { ["key": $0["key"] ?? .null, "phase": "TAKEN", "owner": "Bo"] }

    let answer = JSON.parse(try b.sbd.sb("items", "release", first.id, "--json"))
    let said = try b.sbd.sb("items", "release", second.id)

    #expect(answer?["released"] == "T-1")
    let note = try #require(answer?["note"]?.string)
    #expect(
      note.contains("left the item as it is") && note.contains("someone changed it") || note.contains("already ended"),
      "\(note)")
    #expect(said.hasPrefix("Released T-2"), "\(said)")
    #expect(said.contains("left the item as it is") || said.contains("already ended"), "\(said)")
    #expect(ends(b).isEmpty)
    #expect(try b.records().isEmpty)
  }

  // MARK: The record and the server

  /// The session's deletion saves the link's end in the same transaction.
  @Test func aRemovalThatCanNotSaveTheLinkKeepsTheSession() throws {
    let b = try bench()
    let s = try linked(b)
    // Until claude's first hook, the session isn't live.
    try b.sbd.waitFor(s.id, "the first reply", timeout: 30) { $0.lastReply != nil }
    try b.sbd.block("INSERT", on: "item_links")

    let refused = try b.sbd.run(["rm", s.id], timeout: 120)

    #expect(refused.status != 0, "\(text(refused))")
    #expect(try b.sbd.get(s.id).live)
    #expect(ends(b).isEmpty)
    let unblocked = try b.sbd.sqlite("DROP TRIGGER block_insert_item_links;")
    try #require(unblocked.status == 0, "\(text(unblocked))")
    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()
    #expect(ends(b) == ["drop_ticket": 1])
  }

  // MARK: An extension that can't make a call

  /// A state of the extension in which sbd must not call its server.
  enum Block: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case off, unapproved, missingKey, missingSetting, unreadable, otherServer

    /// Whether `items-sources` still has the extension.
    var isListed: Bool { self != .off && self != .unreadable }

    func manifest(_ b: ExtensionBench) -> [String: JSON] {
      switch self {
      case .missingKey: b.withLink.merging(b.withKey) { $1 }
      case .missingSetting:
        b.withLink.merging(["settings": [["key": "team", "label": "Team", "type": "string"]]]) { $1 }
      case .off, .unapproved, .unreadable, .otherServer: b.withLink
      }
    }

    func install(_ b: ExtensionBench) throws {
      try b.add(manifest(b))
      if self == .missingKey { try setKey(b) }
      if self == .missingSetting { _ = try b.ext(["set", ExtensionBench.id, "team=infra"]) }
    }

    func apply(_ b: ExtensionBench, other: FakeMCP) throws {
      switch self {
      case .off: _ = try b.ext(["off", ExtensionBench.id])
      case .unapproved:
        let calls: JSON = [["tool": "close_ticket", "args": ["key": "{item.id}"]]]
        try #require(try !b.add(b.linked(["endWithoutPullRequest": calls]), approve: false).approved)
      case .missingKey: _ = try b.ext(["set", ExtensionBench.id, "token="])
      case .missingSetting: _ = try b.ext(["set", ExtensionBench.id, "team="])
      case .unreadable:
        b.sbd.stopSbd()
        try "{".write(toFile: "\(b.folder)/manifest.json", atomically: true, encoding: .utf8)
        try b.sbd.startSbd()
      case .otherServer:
        // The user approves the other server too. The link still belongs to the first one.
        let server: JSON = ["transport": "http", "url": .string(other.url.absoluteString), "auth": "none"]
        try #require(try b.add(b.withLink.merging(["server": server]) { $1 }).approved)
      }
    }

    func undo(_ b: ExtensionBench) throws {
      switch self {
      case .off: _ = try b.ext(["on", ExtensionBench.id])
      case .missingKey: try setKey(b)
      case .missingSetting: _ = try b.ext(["set", ExtensionBench.id, "team=infra"])
      case .unapproved, .unreadable, .otherServer: try b.add(manifest(b))
      }
    }

    private func setKey(_ b: ExtensionBench) throws {
      let r = try b.setKey()
      try #require(r.status == 0, "\(text(r))")
    }
  }

  @Test(arguments: Block.allCases) func aBlockedLinkEndsOnceTheExtensionIsBack(_ block: Block) throws {
    let b = try ExtensionBench()
    let other = try FakeMCP()
    try block.install(b)
    let s = try linked(b)
    try block.apply(b, other: other)
    let before = b.linkCalls

    try b.sbd.sb("rm", s.id)
    try b.waitForBlock()
    try b.passWaits()

    #expect(b.linkCalls == before)
    #expect(try b.records().map { $0["state"] } == ["ending"])
    #expect(b.waits(of: 30) == 0, "a blocked link is no failed call")
    if block.isListed { #expect(try b.sourceLinks() == ["takesOver": true, "waiting": 1]) }

    try block.undo(b)
    try b.waitForNoRecord()

    #expect(ends(b) == ["drop_ticket": 1])
    #expect(try b.sourceLinks() == ["takesOver": true, "waiting": 0])
    #expect(other.requests.isEmpty)
  }

  /// The extension's line in the text of `sb items`.
  private func sourceLine(_ b: ExtensionBench) throws -> String {
    let said = try b.sbd.sb("items")
    return try #require(
      said.split(separator: "\n").map(String.init).first { $0.hasPrefix("\(ExtensionBench.id) ") }, "\(said)")
  }

  /// A held link waits for nothing, so only the removals count.
  @Test func theTextOfTheSourcesCountsTheItemsThatWait() throws {
    let b = try bench()
    let first = try linked(b)
    let second = try b.started("T-2")
    #expect(try !sourceLine(b).contains("wait"))
    b.fake.answer(tool: "read_ticket", .http(status: 503, body: "busy"))

    try b.sbd.sb("rm", first.id)
    try b.waitForFailure()
    let one = try sourceLine(b)
    #expect(one.contains("1 item waits to be updated"), "\(one)")

    try b.sbd.sb("rm", second.id)
    try b.sbd.waitFor("both links to wait") { try b.sourceLinks()?["waiting"] == 2 }
    let two = try sourceLine(b)
    #expect(two.contains("2 items wait to be updated"), "\(two)")
  }

  /// The approval is what the link waits for, so the line says both.
  @Test func theTextOfASourceThatNeedsApprovalCountsTheItemsThatWait() throws {
    let b = try bench()
    let s = try linked(b)
    try Block.unapproved.apply(b, other: try FakeMCP())
    try b.sbd.sb("rm", s.id)
    try b.waitForBlock()

    let line = try sourceLine(b)

    #expect(line.contains("needs your approval"), "\(line)")
    #expect(line.contains("1 item waits to be updated"), "\(line)")
  }

  @Test func aBlockedLinkWaitsFiveMinutesEachTime() throws {
    let b = try bench()
    let s = try linked(b)
    _ = try b.ext(["off", ExtensionBench.id])
    try b.sbd.sb("rm", s.id)
    try b.waitForBlock()
    // A tick can settle the link just before the removal does, so the first count is 1 or 2.
    try tick(b.sbd)
    let first = b.waits(of: 300)

    for turn in first..<first + 3 {
      #expect(b.waits(of: 300) == turn)
      try b.sbd.advanceClock(240_000)
      try tick(b.sbd)
      #expect(b.waits(of: 300) == turn)
      try b.sbd.advanceClock(61_000)
      try b.sbd.waitFor("turn \(turn + 1)") { b.waits(of: 300) == turn + 1 }
    }
    #expect(b.failures == b.waits(of: 300))
  }

  /// Each read of the key runs the `security` program, and a tick comes every second.
  @Test func aMissingKeyIsNotReadOnEveryTick() throws {
    let b = try ExtensionBench()
    try Block.missingKey.install(b)
    let s = try linked(b)
    _ = try b.ext(["set", ExtensionBench.id, "token="])
    let before = keyReads(b)

    try b.sbd.sb("rm", s.id)
    try b.waitForBlock()
    try tick(b.sbd)
    let blocked = keyReads(b)
    for _ in 0..<60 { try b.sbd.advanceClock(1_000) }

    #expect(blocked - before <= 2)
    #expect(keyReads(b) == blocked, "the link waits 5 minutes")
    #expect(try b.records().map { $0["state"] } == ["ending"])
  }

  @Test func onePassReadsAMissingKeyOnceForAllItsLinks() throws {
    let b = try ExtensionBench()
    try Block.missingKey.install(b)
    let sessions = [try linked(b), try b.started("T-2")]
    _ = try b.ext(["set", ExtensionBench.id, "token="])
    for s in sessions { try b.sbd.sb("rm", s.id) }
    try b.sbd.waitFor("both links to wait") {
      try b.records().allSatisfy { $0["state"] == "ending" } && b.waits(of: 300) >= 2
    }
    try tick(b.sbd)
    let (waits, before) = (b.waits(of: 300), keyReads(b))

    try b.sbd.advanceClock(301_000)
    try b.sbd.waitFor("both links to wait again") { b.waits(of: 300) == waits + 2 }

    #expect(keyReads(b) == before + 1)
  }

  /// The key comes back without a request, as from a Keychain that the user unlocks. The first failed call after that
  /// waits 30 s and not twice the wait of the block.
  @Test func aFailureAfterABlockWaitsAsAFirstOne() throws {
    let b = try ExtensionBench()
    try Block.missingKey.install(b)
    let s = try linked(b)
    let keys = try FileManager.default.contentsOfDirectory(atPath: b.keychain.folder).filter { $0.hasPrefix("item-") }
    let (item, hidden) = ("\(b.keychain.folder)/\(try #require(keys.first))", "\(b.keychain.folder)/hidden")
    b.sbd.stopSbd()
    try FileManager.default.moveItem(atPath: item, toPath: hidden)
    try b.sbd.startSbd()
    b.fake.answer(tool: "read_ticket", .http(status: 503, body: "busy"))
    try b.sbd.sb("rm", s.id)
    try b.waitForBlock()
    try FileManager.default.moveItem(atPath: hidden, toPath: item)

    try b.sbd.advanceClock(301_000)

    try b.waitForFailure(waiting: 30)
    b.fake.answer(tool: "read_ticket", nil)
    try b.sbd.advanceClock(31_000)
    try b.waitForNoRecord()
    #expect(ends(b) == ["drop_ticket": 1])
  }

  @Test func aPullRequestWaitsForAnExtensionThatIsOff() throws {
    let b = try bench(github: true)
    let s = try linked(b)
    _ = try b.ext(["off", ExtensionBench.id])
    let url = try b.givePR(s)
    try b.waitForBlock()
    #expect(b.calls("add_ticket_link").isEmpty)

    _ = try b.ext(["on", ExtensionBench.id])

    try b.sbd.waitFor("the PR to be sent", timeout: 30) { try b.records().first?["sentPRs"] == [.string(url)] }
    #expect(b.calls("add_ticket_link").count == 1)
  }

  private func status(_ b: ExtensionBench) throws -> String? { try b.list().items.first { $0.id == "T-1" }?.status }

  private func keyReads(_ b: ExtensionBench) -> Int {
    b.keychain.calls.filter { $0.hasPrefix("find-generic-password") }.count
  }

  /// Runs `change` while the tool's first call runs. The fake holds its lock during the call, so `change` can't read
  /// its calls.
  private func during(
    _ tool: String, of b: ExtensionBench, answering answer: JSON, _ trigger: () throws -> Void,
    _ change: () throws -> Void
  ) throws {
    let (began, go) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
    b.fake.add(tool) { _ in
      began.signal()
      _ = go.wait(timeout: .now() + 25)
      return answer
    }
    defer { go.signal() }
    try trigger()
    try #require(began.wait(timeout: .now() + 30) == .success)
    try change()
  }

  @Test func theSecondEndCallWaitsForAnExtensionThatWentOffDuringTheFirst() throws {
    let b = try bench(["endWithPullRequest": Self.twoEndCalls], github: true)
    b.fake.add("label_ticket") { _ in ["ok": true] }
    let s = try linked(b)
    try b.givePR(s)

    try during("set_ticket_phase", of: b, answering: ["phase": "REVIEW"]) {
      try b.sbd.sb("rm", s.id)
    } _: {
      _ = try b.ext(["off", ExtensionBench.id])
    }
    try b.waitForBlock()
    #expect(b.calls("label_ticket").isEmpty)
    _ = try b.ext(["on", ExtensionBench.id])
    try b.waitForNoRecord()

    #expect(ends(b) == ["set_ticket_phase": 1])
    #expect(b.calls("label_ticket").count == 1)
  }

  // MARK: Changes of the extension

  /// A change of the extension after which its link steps are the same.
  enum Harmless: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case add, enable, approve, setting

    func apply(_ b: ExtensionBench, _ manifest: [String: JSON]) throws {
      switch self {
      case .add: try b.add(manifest, approve: false)
      case .enable: _ = try b.ext(["on", ExtensionBench.id])
      case .approve:
        // `sb ext approve` sends nothing for an extension that is approved.
        let hash = try #require(try b.infos().first?.permissionsHash)
        _ = try b.sbd.client.call(
          "extension-approve", ["id": .string(ExtensionBench.id), "permissions": .string(hash)])
      case .setting: _ = try b.ext(["set", ExtensionBench.id, "team=ops"])
      }
    }
  }

  @Test(arguments: Harmless.allCases) func everyChangeOfTheExtensionSettlesItsLinksAtOnce(_ change: Harmless) throws {
    let b = try ExtensionBench()
    let manifest = Block.missingSetting.manifest(b)
    try Block.missingSetting.install(b)
    let s = try linked(b)
    b.fake.answer(tool: "read_ticket", .http(status: 503, body: "busy"))
    try b.sbd.sb("rm", s.id)
    try b.failUntilTheWaitIsLong()
    b.fake.answer(tool: "read_ticket", nil)

    try change.apply(b, manifest)

    try b.waitForNoRecord()
    #expect(ends(b) == ["drop_ticket": 1])
  }

  @Test func anApprovedUpdateEndsAnOldLinkWithItsNewSteps() throws {
    let b = try bench()
    let s = try linked(b)
    try b.add(
      b.linked(["endWithoutPullRequest": [["tool": "close_ticket", "args": ["key": "{item.id}"]]]]), approve: false)
    try b.sbd.sb("rm", s.id)
    try b.waitForBlock()
    #expect(ends(b).isEmpty)

    _ = try b.ext(["approve", ExtensionBench.id, "--yes"])

    try b.waitForNoRecord()
    #expect(ends(b) == ["close_ticket": 1])
  }

  /// The first call worked and the second didn't when the user approved another list.
  @Test func anEndBeginsAgainWhenItsCallsChanged() throws {
    let b = try bench(["endWithPullRequest": Self.twoEndCalls], github: true)
    b.refuse("label_ticket", "no such label")
    let s = try linked(b)
    try b.givePR(s)
    try b.sbd.sb("rm", s.id)
    try b.failUntilTheWaitIsLong()
    #expect(ends(b) == ["set_ticket_phase": 1])
    let tried = b.calls("label_ticket").count

    let calls: JSON = [
      ["tool": "set_ticket_phase", "args": ["key": "{item.id}", "phase": "REVIEW"]],
      ["tool": "close_ticket", "args": ["key": "{item.id}"]],
    ]
    try b.add(b.linked(["endWithPullRequest": calls]))

    try b.waitForNoRecord()
    #expect(ends(b) == ["set_ticket_phase": 2, "close_ticket": 1])
    #expect(b.calls("label_ticket").count == tried)
  }

  /// The first give-back call changed the item. The read before the new list's first call then finds sbd's own change.
  @Test func aGiveBackThatBeginsAgainDoesNotBlameSomeoneElse() throws {
    let b = try bench(["endWithoutPullRequest": .array(Self.twoGiveBackCalls)])
    b.refuse("label_ticket", "no such label")
    let s = try linked(b)
    try b.sbd.sb("rm", s.id)
    try b.waitForFailure()

    try b.add(b.linked(["endWithoutPullRequest": Self.plainDrop]))

    try b.waitForNoRecord()
    #expect(ends(b) == ["drop_ticket": 1])
    let log = try String(contentsOfFile: b.sbd.home.log, encoding: .utf8)
    #expect(log.contains("an earlier call of sbd's may have changed it"))
    #expect(!log.contains("someone changed it since the start"))
  }

  /// The save of config.json fails after the key is in the Keychain.
  @Test func aKeyChangeThatCanNotBeSavedLeavesTheExtensionWorking() throws {
    let b = try ExtensionBench()
    try Block.missingKey.install(b)
    let s = try linked(b)

    try b.withUnsavableConfig {
      let r = try b.setKey("tok_FAKE_ticket_other")
      #expect(r.status != 0, "\(text(r))")
    }
    try b.sbd.sb("rm", s.id)

    try b.waitForNoRecord()
    #expect(ends(b) == ["drop_ticket": 1])
    #expect(b.failures == 0)
  }

  // MARK: An extension with a browser sign-in

  private func signedInBench() throws -> ExtensionBench {
    let b = try ExtensionBench(signIn: true)
    try b.add(b.withLink.merging(b.withSignIn()) { $1 })
    try b.signIn()
    return b
  }

  /// The server refuses the token at the tool call, after it took it at `initialize`, so sbd can't tell whether the tool
  /// ran.
  @Test func aStartCallWhoseTokenIsRefusedRunsOnceAndRenewsTheSignIn() throws {
    let b = try signedInBench()
    b.fake.answer(tool: "take_ticket", FakeMCP.badToken)

    let error = b.startFailure()

    #expect(error.contains("can't tell whether take_ticket ran"), "\(error)")
    #expect(b.calls("take_ticket").count == 1)
    #expect(b.oauth.refreshes.count == 1)
    #expect(try b.records().isEmpty)
    #expect(try ls(b.sbd).isEmpty)
    b.fake.answer(tool: "take_ticket", nil)
    b.change(["phase": "OPEN", "owner": .null, "takenAt": .null])
    _ = try b.started()
    #expect(b.calls("take_ticket").count == 2)
    #expect(b.oauth.refreshes.count == 1)
  }

  @Test func aStartCallWhoseTokenCanNotBeRenewedStillCountsAsSent() throws {
    let b = try signedInBench()
    b.fake.answer(tool: "take_ticket", FakeMCP.badToken)
    b.oauth.tokenAnswer = .http(status: 503)

    let error = b.startFailure()

    #expect(error.contains("can't tell whether take_ticket ran"), "\(error)")
    #expect(b.calls("take_ticket").count == 1)
    #expect(b.oauth.refreshes.count == 1)
    #expect(try b.records().isEmpty)
  }

  /// The mark after a start is a read, so sbd repeats it with the new token. Without a mark, sbd would never give the
  /// item back.
  @Test func anItemWhoseReadAfterTheStartGetsA401IsStillGivenBack() throws {
    let b = try signedInBench()
    // The first read is the one before the start.
    b.fake.answerNext(tool: "read_ticket", [nil, FakeMCP.badToken])

    let s = try linked(b)
    #expect(b.oauth.refreshes.count == 1)
    try b.sbd.sb("rm", s.id)

    try b.waitForNoRecord()
    #expect(b.calls("drop_ticket") == [["key": "T-1", "claim": "C-1"]])
  }

  /// A blocked link waits five minutes, so only the retry after the sign-in ends it in time.
  @Test func aLinkThatWaitsForASignInEndsOnceTheUserSignsIn() throws {
    let b = try signedInBench()
    let s = try linked(b)
    _ = try b.ext(["signout", ExtensionBench.id])
    let before = b.linkCalls

    try b.sbd.sb("rm", s.id)
    try b.waitForBlock()
    #expect(b.linkCalls == before)
    #expect(try b.records().map { $0["state"] } == ["ending"])

    try b.signIn()
    try b.waitForNoRecord()
    #expect(ends(b) == ["drop_ticket": 1])
  }

  /// The save of config.json fails after sbd deleted the sign-in and wrote the new manifest. sbd puts the old manifest
  /// back, so the extension keeps its approval and needs only a new sign-in.
  @Test func anUpdateThatCanNotBeSavedKeepsTheOldManifest() throws {
    let b = try signedInBench()
    let manifest = "\(b.folder)/manifest.json"
    let old = try Data(contentsOf: URL(fileURLWithPath: manifest))

    try b.withUnsavableConfig {
      #expect(throws: (any Error).self) {
        try b.add(b.withLink.merging(b.withSignIn(client: ["clientId": "acme-app"])) { $1 }, approve: false)
      }
    }

    #expect(try Data(contentsOf: URL(fileURLWithPath: manifest)) == old)
    #expect(b.accounts.isEmpty)
    #expect(try b.infos().first?.approved == true)
    #expect(try b.state() == .needsSignIn)
  }

  // MARK: A value that an old link lacks

  /// The update asks for a setting that the manifest of the start didn't have.
  @Test func aValueThatTheRecordLacksComesFromTheCurrentSetting() throws {
    let b = try bench()
    let s = try linked(b)
    let drop: JSON = [["tool": "drop_ticket", "args": ["key": "{item.id}", "team": "{setting.team}"]]]
    try b.add(
      b.linked(["endWithoutPullRequest": drop])
        .merging(["settings": [["key": "team", "label": "Team", "type": "string"]]]) { $1 })
    _ = try b.ext(["set", ExtensionBench.id, "team=ops"])

    try b.sbd.sb("rm", s.id)

    try b.waitForNoRecord()
    #expect(b.calls("drop_ticket") == [["key": "T-1", "team": "ops"]])
  }

  /// The approved update has a setting that the user hasn't set yet. The value can still come, so the end waits.
  @Test func anEndWaitsForASettingThatTheUserHasNotSet() throws {
    let b = try bench()
    let s = try linked(b)
    let drop: JSON = [["tool": "drop_ticket", "args": ["key": "{item.id}", "team": "{setting.team}"]]]
    try b.add(
      b.linked(["endWithoutPullRequest": drop])
        .merging(["settings": [["key": "team", "label": "Team", "type": "string"]]]) { $1 })
    try b.sbd.sb("rm", s.id)
    try b.waitForBlock()
    #expect(try b.records().map { $0["state"] } == ["ending"])

    _ = try b.ext(["set", ExtensionBench.id, "team=ops"])

    try b.waitForNoRecord()
    #expect(b.calls("drop_ticket") == [["key": "T-1", "team": "ops"]])
  }

  /// sbd can't ask how the item reads, now or later, so it doesn't give the item back.
  @Test func aReadThatNamesAValueThatNothingHasGivesNoItemBack() throws {
    let (b, s) = try benchWithoutAURL()
    var update = b.withLink
    var detail = try #require(update["detail"]?.object)
    detail["args"] = ["key": "{item.id}", "url": "{item.url}"]
    update["detail"] = .object(detail)
    try b.add(update)

    try b.sbd.sb("rm", s.id)

    try b.waitForNoRecord()
    #expect(ends(b).isEmpty)
    #expect(b.failures == 0)
  }

  /// A bench with a link on an item without a URL.
  private func benchWithoutAURL(github: Bool = false) throws -> (ExtensionBench, SessionSummary) {
    let b = try ExtensionBench(
      rows: [ExtensionBench.row("T-1", "Rotate the key", ["link": .null])], github: github ? try FakeGitHub() : nil)
    try b.add(b.withLink)
    return (b, try linked(b))
  }

  /// No retry finds the value, so sbd drops the end.
  @Test func anEndThatNamesAValueThatNothingHasIsDropped() throws {
    let (b, s) = try benchWithoutAURL()
    try b.add(
      b.linked(["endWithoutPullRequest": [["tool": "drop_ticket", "args": ["key": "{item.id}", "url": "{item.url}"]]]]))

    try b.sbd.sb("rm", s.id)

    try b.waitForNoRecord()
    #expect(ends(b).isEmpty)
    #expect(b.failures == 0)
  }

  @Test func aPullRequestStepThatNamesAValueThatNothingHasIsSkipped() throws {
    let (b, s) = try benchWithoutAURL(github: true)
    try b.add(b.linked(["pullRequest": [["tool": "add_ticket_link", "args": ["url": "{item.url}"]]]]))

    try b.givePR(s)
    try b.passWaits()
    #expect(try b.records().map { $0["state"] } == ["held"])
    try b.sbd.sb("rm", s.id)

    try b.waitForNoRecord()
    #expect(b.calls("add_ticket_link").isEmpty)
    #expect(ends(b) == ["set_ticket_phase": 1])
    #expect(b.failures == 0)
  }

  // MARK: The extension's removal

  @Test func removingTheExtensionDropsItsLinksAndCountsThem() throws {
    let b = try bench()
    let ending = try linked(b)
    let held = try b.started("T-2")
    b.fake.answer(tool: "read_ticket", .http(status: 503, body: "busy"))
    try b.sbd.sb("rm", ending.id)
    try b.waitForFailure()
    try #require(try b.records().map { $0["state"] } == ["ending", "held"])

    #expect(try b.remove() == ["removed": .string(ExtensionBench.id), "links": 2])

    #expect(try b.records().isEmpty)
    #expect(try ls(b.sbd).map(\.id) == [held.id])
    try b.sbd.sb("rm", held.id)
    try b.passWaits()
    #expect(try b.records().isEmpty)
    #expect(ends(b).isEmpty)
  }

  @Test func removingAnExtensionWithoutLinksCountsNone() throws {
    let b = try bench()

    #expect(try b.remove() == ["removed": .string(ExtensionBench.id), "links": 0])
  }

  /// How many linked sessions run, and what the text says of their items, or nil when it says nothing.
  @Test(arguments: [(2, "2 items stay as they are"), (1, "1 item stays as it is"), (0, nil)] as [(Int, String?)])
  func theTextOfARemovalSaysHowManyItemsStayAsTheyAre(_ count: Int, _ note: String?) throws {
    let b = try bench()
    for id in ["T-1", "T-2"].prefix(count) { _ = try b.started(id) }

    let said = try b.sbd.sb("ext", "rm", ExtensionBench.id)

    #expect(said.contains("Removed \(ExtensionBench.id)"), "\(said)")
    if let note { #expect(said.contains(note), "\(said)") } else { #expect(!said.contains("stay"), "\(said)") }
  }

  @Test func aRemovalOfTheExtensionThatFailsKeepsItsLinks() throws {
    let b = try bench()
    let s = try linked(b)

    try b.withUnsavableConfig {
      let r = try b.sbd.run("ext", "rm", ExtensionBench.id)
      #expect(r.status != 0, "\(text(r))")
    }

    #expect(try b.records().map { $0["state"] } == ["held"])
    try b.sbd.sb("rm", s.id)
    try b.waitForNoRecord()
    #expect(ends(b) == ["drop_ticket": 1])
  }

  /// The extension is gone when the delete fails, so the error says how to drop the links after all.
  @Test func aRemovalThatCanNotDeleteTheLinksWorksOnceTheExtensionIsBack() throws {
    let b = try bench()
    _ = try linked(b)
    try b.sbd.block("DELETE", on: "item_links")

    let r = try b.sbd.run("ext", "rm", ExtensionBench.id)

    #expect(r.status != 0 && r.stderr.contains("Add it and remove it again"), "\(text(r))")
    #expect(try b.records().map { $0["state"] } == ["held"])
    let unblocked = try b.sbd.sqlite("DROP TRIGGER block_delete_item_links;")
    try #require(unblocked.status == 0, "\(text(unblocked))")
    try b.add(b.withLink)
    #expect(try b.remove()?["links"] == 1)
    #expect(try b.records().isEmpty)
  }

  /// `begin` saves the record after each of these points.
  @Test(arguments: ["the start call", ItemsBench.sessionGate, recordGate])
  func removingTheExtensionDuringAStartLeavesASessionWithoutALink(_ point: String) throws {
    let b = try bench()
    let start: BackgroundSb
    if point == "the start call" {
      var begun: BackgroundSb?
      try during("take_ticket", of: b, answering: ["claim": ["id": "C-1"]]) {
        begun = try b.backgroundStart()
      } _: {
        let answer = try b.remove()
        #expect(answer?["links"] == 1)
      }
      start = try #require(begun)
    } else {
      b.sbd.hold(point)
      start = try b.backgroundStart()
      if point == Self.recordGate {
        _ = try heldAtTheRecord(b)
      } else {
        try b.sbd.waitFor("the start's success to be saved", timeout: 30) { try b.records().first?["mark"] != nil }
      }
      #expect(try b.remove()?["links"] == 1)
      try b.sbd.release(point)
    }

    let r = try start.finish(within: 60)

    #expect(r.status == 0, "\(text(r))")
    let sessions = try ls(b.sbd)
    #expect(sessions.count == 1)
    #expect(try b.records().isEmpty)
    for s in sessions { try b.sbd.sb("rm", s.id) }
    try b.passWaits()
    #expect(try b.records().isEmpty)
    #expect(ends(b).isEmpty)
  }

  /// The start read the item before the change, and writes its record after the removal dropped every record.
  @Test(arguments: ["rm", "off"]) func anExtensionThatGoesBeforeTheStartCallStartsNothing(_ change: String) throws {
    let b = try bench()
    var begun: BackgroundSb?
    try during("read_ticket", of: b, answering: ExtensionBench.row("T-1", "Rotate the key")) {
      begun = try b.backgroundStart()
    } _: {
      _ = try b.sbd.sb("ext", change, ExtensionBench.id, "--json")
    }

    let r = try #require(begun).finish(within: 60)

    #expect(r.status != 0 && r.stderr.contains("is off or removed"), "\(text(r))")
    #expect(b.calls("take_ticket").isEmpty)
    #expect(try b.records().isEmpty)
    #expect(try ls(b.sbd).isEmpty)
  }

  /// The first of two start calls worked. The start goes no further, also when the same extension is back at once.
  @Test(arguments: [false, true]) func removingTheExtensionBetweenTwoStartCallsStartsNoSession(_ isBack: Bool) throws {
    let b = try bench([
      "start": [
        ["tool": "take_ticket", "args": ["key": "{item.id}"]],
        ["tool": "label_ticket", "args": ["key": "{item.id}"]],
      ]
    ])
    b.fake.add("label_ticket") { _ in ["ok": true] }
    let manifest = try String(contentsOfFile: b.file, encoding: .utf8)
    var begun: BackgroundSb?
    try during("take_ticket", of: b, answering: ["claim": ["id": "C-1"]]) {
      begun = try b.backgroundStart()
    } _: {
      #expect(try b.remove()?["links"] == 1)
      if isBack {
        try manifest.write(toFile: b.file, atomically: true, encoding: .utf8)
        _ = try b.ext(["add", b.file, "--yes"])
      }
    }

    let r = try #require(begun).finish(within: 60)

    #expect(r.status != 0, "\(text(r))")
    #expect(r.stderr.contains("only part of the start ran") && r.stderr.contains("as it is"), "\(text(r))")
    #expect(try b.records().isEmpty)
    #expect(try ls(b.sbd).isEmpty)
    try b.passWaits()
    #expect(b.calls("label_ticket").isEmpty)
    #expect(ends(b).isEmpty)
  }

  /// The failed start would give the item back, but its extension and its record are gone.
  @Test func aStartThatFailsAfterTheExtensionIsRemovedLeavesNoRecord() throws {
    let b = try bench()
    b.sbd.hold(ItemsBench.sessionGate)
    let start = try b.backgroundStart()
    try b.sbd.waitFor("the start's success to be saved", timeout: 30) { try b.records().first?["mark"] != nil }
    _ = try b.remove()
    // A file where the worktree's parent folder goes makes git fail.
    try write("", to: "\(b.sbd.home.path)/worktrees/ledger/robin")
    try b.sbd.release(ItemsBench.sessionGate)

    let r = try start.finish(within: 60)

    #expect(r.status != 0, "\(text(r))")
    #expect(try b.records().isEmpty)
    #expect(try ls(b.sbd).isEmpty)
    #expect(ends(b).isEmpty)
  }

  // MARK: Beside the links

  @Test func theListShowsTheItemsNewStateAfterAnEnd() throws {
    let b = try bench()
    let s = try linked(b)
    _ = try b.list("--refresh")
    try #require(try status(b) == "TAKEN")

    try b.sbd.sb("rm", s.id)

    try b.sbd.waitFor("the list to be read again", timeout: 30) { try status(b) == "OPEN" }
  }

  @Test func theListShowsTheItemsNewStateAfterAStart() throws {
    let b = try bench()
    _ = try b.list("--refresh")
    try #require(try status(b) == "OPEN")

    _ = try linked(b)

    try b.sbd.waitFor("the list to be read again", timeout: 30) { try status(b) == "TAKEN" }
  }

  @Test func theListShowsTheItemsNewStateAfterAPullRequest() throws {
    let calls: JSON = [["tool": "set_ticket_phase", "args": ["key": "{item.id}", "phase": "REVIEW"]]]
    let b = try bench(["pullRequest": calls], github: true)
    let s = try linked(b)
    _ = try b.list("--refresh")
    try #require(try status(b) == "TAKEN")

    try b.givePR(s)

    try b.sbd.waitFor("the list to be read again", timeout: 30) { try status(b) == "REVIEW" }
  }

  /// The release of the PostHog claim ends while the extension's server still holds its call.
  @Test func aStalledServerDoesNotDelayAPostHogRelease() throws {
    let b = try bench()
    let posthog = try FakePostHog()
    let checkout = try b.repos.make("PostHog/posthog")
    try Repos.git(checkout, "update-ref", "refs/remotes/origin/main", "main")
    let security = try FakeSecurity(in: b.sbd.home.path, key: "phx_FAKEKEY_links")
    try b.sbd.restart(
      setting: "selfDriving",
      to: [
        "enabled": true, "projectId": 2, "reviewers": ["01991b99-37a2-0000-f5df-b09b03210908"],
        "url": .string(posthog.url), "appURL": .string(posthog.appURL), "security": .string(security.path),
        "pollSeconds": 0,
      ])
    let ticket = try linked(b)
    let report = try b.sbd.client.call(
      "selfdriving-start", ["id": "0a1b2c3d-0000-4000-8000-000000000001"], as: SelfDrivingStart.self, timeout: 60)
    let claimed = try #require(report.started)
    b.fake.answer(tool: "drop_ticket", .stall)
    try b.sbd.sb("rm", ticket.id)
    try b.sbd.waitFor("the end call") { b.calls("drop_ticket").count == 1 }

    try b.sbd.sb("rm", claimed.id)

    #expect(posthog.claimCalls(.release).count == 1)
    #expect(b.failures == 0, "the extension's call still runs")
    #expect(try b.records().map { $0["state"] } == ["ending"])
  }
}
