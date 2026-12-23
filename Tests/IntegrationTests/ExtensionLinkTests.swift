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

  // MARK: A start that fails

  /// How the first start call fails.
  enum FirstCall: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case toolError, rpcError, dropped, http503, timedOut, unreadable

    /// Whether the server's answer shows that the tool didn't run.
    var isRefusal: Bool { self == .toolError || self == .rpcError }

    func apply(_ b: ExtensionBench) {
      switch self {
      case .toolError: b.refuse("take_ticket", "T-1 is locked")
      case .rpcError: break
      case .dropped: b.fake.answer(tool: "take_ticket", .drop)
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
    b.fake.add("take_ticket") { _ in
      usleep(6_000_000)
      return ["claim": ["id": "C-1"]]
    }
    let start = try b.backgroundStart()
    try b.sbd.waitFor("the start's record", timeout: 30) { try !b.records().isEmpty }
    var update = b.linked(new.merging(end) { $1 })
    if change == "no link" { update["link"] = nil }
    try b.add(update)

    let r = try start.finish(within: 60)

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
    let b = try bench(
      [
        "endWithPullRequest": [
          ["tool": "set_ticket_phase", "args": ["key": "{item.id}", "phase": "REVIEW"]],
          ["tool": "label_ticket", "args": ["key": "{item.id}"]],
        ]
      ], github: true)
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

  /// An update that the user hasn't approved gets no call, and the approved one goes on where it stopped.
  @Test func anUnapprovedUpdateKeepsTheProgressOfTheEnd() throws {
    let b = try bench(["endWithPullRequest": Self.twoEndCalls], github: true)
    b.refuse("label_ticket", "no such label")
    let s = try linked(b)
    try b.givePR(s)
    try b.sbd.sb("rm", s.id)
    try b.waitForFailure()
    try b.add(
      b.linked(["endWithPullRequest": [["tool": "close_ticket", "args": ["key": "{item.id}"]]]]), approve: false)
    try b.sbd.advanceClock(31_000)
    try b.waitForFailure(waiting: 60)
    b.fake.add("label_ticket") { _ in ["ok": true] }
    try b.add(b.linked(["endWithPullRequest": Self.twoEndCalls]))

    try b.sbd.advanceClock(61_000)
    try b.waitForNoRecord()

    #expect(ends(b) == ["set_ticket_phase": 1])
    #expect(b.calls("label_ticket").count == 2)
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

  /// The extension changes after sbd asked how the item reads and before the give-back call.
  @Test(arguments: ["off", "an unapproved update"])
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
    if change == "off" {
      _ = try b.ext(["off", ExtensionBench.id])
    } else {
      try b.add(b.linked(["endMerged": .null]), approve: false)
    }
    armed.withLock { $0 = false }
    go.signal()

    try b.waitForFailure()
    #expect(b.calls("drop_ticket").isEmpty)
    if change == "off" { _ = try b.ext(["on", ExtensionBench.id]) } else { try b.add(b.withLink) }
    try b.sbd.advanceClock(31_000)
    try b.waitForNoRecord()
    #expect(b.calls("drop_ticket").count == 1)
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

  @Test func aReleaseEndsTheLinkAndKeepsTheSessionAndItsItem() throws {
    let b = try bench()
    let s = try linked(b)

    let answer = try b.sbd.client.call("items-release", ["session": .string(s.id)], timeout: 60)

    #expect(answer == ["released": "T-1", "source": .string(ExtensionBench.id), "session": .string(s.id)])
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

  /// The user approved the other server too. The link still belongs to the first one.
  @Test func aLinkNeverMovesToAnotherServer() throws {
    let b = try bench()
    let other = try FakeMCP()
    let s = try linked(b)
    try b.add(
      b.withLink.merging([
        "server": ["transport": "http", "url": .string(other.url.absoluteString), "auth": "none"]
      ]) { $1 })

    try b.sbd.sb("rm", s.id)
    try b.passWaits()

    #expect(try b.records().map { $0["state"] } == ["ending"])
    #expect(ends(b).isEmpty)
    #expect(!other.calls.contains { Self.endTools.contains($0["name"]?.string ?? "") })
  }

  /// The update names another tool for the end, and the user hasn't approved it.
  @Test func anEndRunsNoToolThatTheUserHasNotApproved() throws {
    let b = try bench()
    let s = try linked(b)
    let info = try b.add(
      b.linked(["endWithoutPullRequest": [["tool": "close_ticket", "args": ["key": "{item.id}"]]]]), approve: false)
    #expect(!info.approved)

    try b.sbd.sb("rm", s.id)
    try b.passWaits()

    #expect(try b.records().map { $0["state"] } == ["ending"])
    #expect(ends(b).isEmpty)
  }
}
