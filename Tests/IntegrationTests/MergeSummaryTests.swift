import Foundation
import SwitchboardCore
import Testing

extension Instance {
  /// The arguments of each merge brief call that the stub saw.
  func briefCalls() -> [String] {
    let text = (try? String(contentsOfFile: "\(home.path)/pr-brief-calls.log", encoding: .utf8)) ?? ""
    return text.split(separator: "\0").map(String.init)
  }

  /// The `gh` reads of the PR that a brief makes, oldest first.
  func briefReads() -> [String] { ghCalls("api ").filter(Self.isBriefRead) }

  /// Serves both reads of a brief from the PR that `github` holds now, so its head and body are the poller's. `head`
  /// and `state` replace what the PR read answers.
  func serveBrief(_ github: FakeGitHub, head: String? = nil, state: String = "open") throws {
    let pr = github.pr(MergeTests.number)
    let path = "api/repos/\(MergeTests.charts)/pulls/\(MergeTests.number)"
    try serveGh(
      "\(path)/files",
      [
        ["filename": "Sources/App.swift", "status": "modified", "patch": "@@ -1 +1 @@\n+a changed line"],
        ["filename": "Tests/AppTests.swift", "status": "added", "patch": "@@ -0,0 +1 @@\n+a new test"],
      ])
    try serveGh(
      path,
      [
        "number": .number(Double(MergeTests.number)), "state": .string(state), "title": pr["title"] ?? "",
        "body": pr["body"] ?? .null, "head": ["sha": head.map(JSON.string) ?? pr["headRefOid"] ?? ""],
        "changed_files": 2,
      ])
  }

  /// Tells sbd that the user is looking at the session.
  func userOpens(_ id: String) throws { try sb("brief", id) }

  /// The session's PR brief, as `sb get --json` prints it.
  func prBrief(_ id: String) throws -> JSON? { try getJSON(id)["prBrief"] }

  /// The Summary section of the session's Inbox item, as `sb get --json`
  /// prints it.
  func mergeSummary(_ id: String) throws -> JSON {
    try #require(try getJSON(id)["triage"]?["message"]?["summary"])
  }
}

/// The ready-to-merge card says what the PR does, its size, approvals, and
/// checks. Its review rows say what should give the user pause.
@Suite(.blocking(timeLimit: .seconds(180))) struct MergeSummaryTests {
  static let body = """
    ## Problem

    - When a flag targets a dynamic cohort, the result depends on child order.

    Closes #133410

    ## Changes

    - A sibling now decides the result in either order.

    ## How did you test this code?

    New cases cover both orders. Not run: the database-backed suites.

    - [ ] Tested by hand

    ## 🤖 Agent context

    Written by an agent.
    """

  static let gist =
    "When a flag targets a dynamic cohort, the result depends on child order. A sibling now decides the result in either order."

  func github() throws -> FakeGitHub {
    let github = try FakeGitHub()
    github.change(MergeTests.number) {
      $0["body"] = .string(Self.body)
      $0["additions"] = 315
      $0["deletions"] = 208
      $0["changedFiles"] = 4
    }
    return github
  }

  static let nextHead = "0123456789abcdef0123456789abcdef01234567"

  /// Moves the PR to `nextHead` and polls once its status is due. The brief's reads answer `state` for that head.
  func push(_ github: FakeGitHub, _ sbd: Instance, state: String = "open") throws {
    github.change(MergeTests.number) { $0["headRefOid"] = .string(Self.nextHead) }
    try sbd.serveBrief(github, state: state)
    try sbd.advanceClock(600_000)
    try sbd.poll()
  }

  func detailsReads(_ github: FakeGitHub) -> Int {
    github.requests.filter { $0.kind == FakeGitHub.PRQuery.mergeDetails.rawValue }.count
  }

  func plain(_ markdown: String) -> String {
    MarkdownBlock.parse(markdown).compactMap { block -> String? in
      guard case .paragraph(let text) = block else { return nil }
      return text.plain
    }.joined(separator: "\n")
  }

  @Test func readyCardSummarizesThePRWithItsFactsAndPauses() throws {
    let github = try github()
    github.reviewThreads(MergeTests.number, resolved: [true, false])
    let sbd = try Instance.withMergeStub(github)
    try sbd.restart(setting: "triage", to: ["systemPrompt": "", "enabled": false])
    let s = try MergeTests().readySession(sbd)

    let summary = try sbd.mergeSummary(s.id)
    let text = plain(try #require(summary["text"]?.string))

    #expect(detailsReads(github) == 1)
    #expect(text == "\(Self.gist)\n4 files, +315 -208. Approved by stamphog. Checks passed.\nLast reply:\nDone: hello")
    #expect(!text.contains("is ready to merge"))
    #expect(summary["callouts"] == [])
    let review = try #require(try sbd.getJSON(s.id)["triage"]?["message"]?["review"])
    #expect(review["amber"] == ["threads", "testPlan"])
    #expect(review["threads"]?["open"]?.int == 1)
    #expect(review["testGaps"] == ["Not run: the database-backed suites.", "Tested by hand"])
    #expect(sbd.briefCalls().isEmpty)
  }

  @Test func briefReplacesTheGistOncePerHead() throws {
    let github = try github()
    let sbd = try Instance.withMergeStub(github)
    try sbd.serveBrief(github)
    try """
    {"goal":"It makes cohort results independent of child order.","touches":"Flag evaluation.",
     "breaks":[{"what":"Flags could flip.","source":"Sources/App.swift"},{"what":"Made up.","source":"nope.swift"}],
     "undo":"Revert it.","unchecked":["The database suites."]}
    """.write(toFile: "\(sbd.home.path)/pr-brief-answer.json", atomically: true, encoding: .utf8)
    let s = try MergeTests().readySession(sbd)

    let text = try sbd.waitFor("the brief", fetch: { try sbd.mergeSummary(s.id)["text"]?.string }) {
      $0.contains("independent")
    }

    #expect(plain(text).hasPrefix("It makes cohort results independent of child order.\n4 files"))
    let event = try #require(try sbd.events(s.id).last { $0.kind == PRBrief.event })
    #expect(headlessUsage(event.data["usage"]) == stubUsage)
    #expect(event.data["model"]?.string == "haiku")
    let row = try sbd.waitForHeadlessUsageRow("mergeBrief", calls: 1)
    #expect(headlessUsage(row["usage"]) == stubUsage)
    let input = try String(contentsOfFile: "\(sbd.home.path)/pr-brief-input.txt", encoding: .utf8)
    #expect(input.contains("<pr-body>"))
    #expect(input.contains("depends on child order"))
    #expect(input.contains("Not run: the database-backed suites."))
    #expect(input.contains("a changed line"))
    #expect(!input.contains("Agent context"))
    let brief = try #require(try sbd.prBrief(s.id))
    #expect(brief["breaks"]?.array?.compactMap { $0["what"]?.string } == ["Flags could flip."])
    #expect(brief["diffRead"] == true)
    let listed = JSON.parse(try sbd.sb("ls", "--json"))?.array?.first { $0["id"]?.string == s.id }
    #expect(listed?["prBrief"] == brief)
    let printed = try sbd.sb("get", s.id)
    for line in [
      "goal:    It makes cohort results independent of child order.", "touches: Flag evaluation.",
      "could break: Flags could flip. (Sources/App.swift)", "undo:    Revert it.",
      "not checked: The database suites.",
    ] { #expect(printed.contains("  \(line)\n"), "\(printed)") }
    try sbd.poll()
    try sbd.poll()
    #expect(sbd.briefCalls().count == 1)
    #expect(detailsReads(github) == 1)
  }

  @Test func statusReReadAtTheSameHeadReadsTheThreadsAgain() throws {
    let github = try github()
    let sbd = try Instance.withMergeStub(github)
    try sbd.restart(setting: "triage", to: ["systemPrompt": "", "enabled": false])
    let s = try MergeTests().readySession(sbd)
    #expect(detailsReads(github) == 1)

    github.reviewThreads(MergeTests.number, resolved: [false])
    try sbd.advanceClock(600_000)
    try sbd.poll()

    // The re-read without thread comments finds the open thread, so a third read fetches its comments.
    #expect(detailsReads(github) == 3)
    let review = try #require(try sbd.getJSON(s.id)["triage"]?["message"]?["review"])
    #expect(review["threads"]?["open"]?.int == 1)
    #expect(review["amber"]?.array?.contains("threads") == true)
  }

  @Test func briefThatTheHourlyLimitSkippedKeepsTheLastOneAndRunsOnceTheHourPasses() throws {
    let github = try github()
    let sbd = try Instance.withMergeStub(github)
    try sbd.restart(setting: "triage", to: ["systemPrompt": "", "perHour": 1])
    try sbd.serveBrief(github)
    let s = try MergeTests().readySession(sbd)
    try sbd.waitFor("the first brief") { try sbd.prBrief(s.id) != nil }

    try push(github, sbd)

    try sbd.waitFor("the skip") { try sbd.events(s.id, kind: PRBrief.event).last?.data["skipped"] != nil }
    #expect(sbd.briefCalls().count == 1)
    #expect(try sbd.prBrief(s.id)?["goal"] == "It changes the code.")
    #expect(try sbd.prBrief(s.id)?["outOfDate"] == true)
    #expect(plain(try sbd.mergeSummary(s.id)["text"]?.string ?? "").hasPrefix(Self.gist))

    try sbd.advanceClock(3_600_000)

    try sbd.waitFor("the second brief") { try sbd.prBrief(s.id)?["outOfDate"] == false }
    #expect(sbd.briefCalls().count == 2)
  }

  /// The turn's summary uses the summaries' one call of the hour, so the brief also shows that briefs count separately.
  @Test func sessionThatWroteItsOwnCardGetsABriefAndItsCardKeepsItsOwnText() throws {
    let github = try github()
    let sbd = try Instance.withMergeStub(github)
    try sbd.restart(setting: "triage", to: ["systemPrompt": "", "perHour": 1])
    try sbd.serveBrief(github)
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)
    _ = try sbd.waitForTriageEvents(s.id, count: 1)
    try sbd.setSummary(s.id, #"{"summary":"It is ready.","options":[{"label":"Ship it","action":"merge"}]}"#)

    try sbd.poll()

    try sbd.waitFor("the brief") { try sbd.prBrief(s.id)?["goal"] == "It changes the code." }
    let got = try sbd.get(s.id)
    #expect(got.state == .readyToMerge)
    #expect(got.triage?.source == .session)
    #expect(got.triage?.title == "It is ready.")
    #expect(got.triage?.summary == "It is ready.")
    #expect(try sbd.mergeSummary(s.id)["text"] == "It is ready.")
  }

  /// A brief that the restart or a poll started would run before the new head's brief, because briefs run one at a time.
  @Test func newHeadStartsOneBriefAndAnUnchangedHeadStartsNoneAfterARestart() throws {
    let github = try github()
    let sbd = try Instance.withMergeStub(github)
    try sbd.serveBrief(github)
    let s = try MergeTests().readySession(sbd)
    try sbd.waitFor("the first brief") { try sbd.prBrief(s.id) != nil }

    sbd.stopSbd()
    try sbd.startSbd()
    try sbd.poll()
    try sbd.poll()
    #expect(try sbd.prBrief(s.id)?["outOfDate"] == false)

    github.change(MergeTests.number) { $0["additions"] = 400 }
    try push(github, sbd)

    try sbd.waitFor("the second brief") {
      try sbd.events(s.id, kind: PRBrief.event).last?.data["head"]?.string == Self.nextHead
    }
    try sbd.poll()
    #expect(sbd.briefCalls().count == 2)
    let reads = sbd.briefReads()
    #expect(reads.count == 4)
    // The PR read comes last, so it catches a head that moved during the files read.
    #expect(reads.map { $0.contains("/files") } == [true, false, true, false])
    #expect(try sbd.mergeSummary(s.id)["text"]?.string?.contains("400") == true)
  }

  @Test func prUnderReviewReadsDetailsOncePerHeadForItsNudgeAndGetsABrief() throws {
    let github = try github()
    github.change(MergeTests.number) {
      $0["reviewDecision"] = "REVIEW_REQUIRED"
      $0["latestOpinionatedReviews"] = ["nodes": []]
    }
    let sbd = try Instance.withMergeStub(github)
    try sbd.serveBrief(github)
    let s = try MergeTests().readySession(sbd)
    try sbd.poll()

    try sbd.waitFor("the brief") { try sbd.prBrief(s.id) != nil }
    let pr = try #require(try sbd.get(s.id).pr)
    #expect(try sbd.get(s.id).state != .readyToMerge)
    #expect(pr.gist == Self.gist)
    #expect(pr.additions == 315)
    #expect(pr.deletions == 208)
    #expect(detailsReads(github) == 1)
    #expect(sbd.briefCalls().count == 1)
  }

  /// The poller reads no merge details for a draft, so the brief does not depend on them.
  @Test func draftGetsABrief() throws {
    let github = try github()
    github.change(MergeTests.number) { $0["isDraft"] = true }
    let sbd = try Instance.withMergeStub(github)
    try sbd.serveBrief(github)
    let s = try MergeTests().readySession(sbd)

    try sbd.waitFor("the brief") { try sbd.prBrief(s.id)?["goal"] == "It changes the code." }

    #expect(detailsReads(github) == 0)
  }

  /// The routes answer only after the poll, so a brief that the poll started would add reads.
  @Test func aRunningTurnStartsNoBriefUntilTheUserOpensTheSession() throws {
    let github = try github()
    let sbd = try Instance.withMergeStub(github)
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)
    try sbd.sb("send", s.id, "slow held")
    try sbd.waitFor(s.id, "the turn") { $0.state == .working }
    try sbd.poll()
    #expect(try sbd.get(s.id).pr?.number == MergeTests.number)
    #expect(sbd.briefReads().isEmpty)

    try sbd.serveBrief(github)
    try sbd.userOpens(s.id)

    try sbd.waitFor("the brief") { try sbd.prBrief(s.id) != nil }
    #expect(try sbd.get(s.id).state == .working)
    #expect(sbd.briefReads().count == 2)
  }

  @Test func editedDescriptionMarksTheBriefOutOfDateAndOnlyOpeningStartsAnother() throws {
    let github = try github()
    let sbd = try Instance.withMergeStub(github)
    try sbd.serveBrief(github)
    let s = try MergeTests().readySession(sbd)
    try sbd.waitFor("the first brief") { try sbd.prBrief(s.id) != nil }
    let before = try sbd.get(s.id)

    github.change(MergeTests.number) { $0["body"] = .string(Self.body + "\nAn edit.\n") }
    try sbd.serveBrief(github)
    try sbd.advanceClock(600_000)
    try sbd.poll()

    let after = try sbd.get(s.id)
    #expect(try sbd.prBrief(s.id)?["outOfDate"] == true)
    #expect(try sbd.sb("get", s.id).contains("The PR changed since the brief."))
    #expect(after.state == before.state)
    #expect(after.since == before.since)
    #expect(after.triage?.ref == before.triage?.ref)

    try sbd.userOpens(s.id)
    try sbd.waitFor("the second brief") { try sbd.prBrief(s.id)?["outOfDate"] == false }
    try sbd.userOpens(s.id)
    try sbd.advanceClock(1_000)
    // An edit that started a brief by itself would make this three.
    #expect(sbd.briefCalls().count == 2)
  }

  @Test func lookingAtAStoppedSessionBriefsItsPRAndStartsNoClaude() throws {
    let github = try github()
    let sbd = try Instance.withMergeStub(github)
    let s = try MergeTests().readySession(sbd)
    try sbd.waitFor("the failed reads") { sbd.briefReads().count == 2 }
    try sbd.sb("stop", s.id)
    try sbd.waitFor(s.id, "the stop") { !$0.live }
    let launches = try sbd.count("SessionStart", of: s.id)
    try sbd.serveBrief(github)

    let shown = try sbd.sb("brief", s.id)

    #expect(shown.contains("no brief yet"))
    try sbd.waitFor("the brief") { try sbd.sb("brief", s.id).contains("goal:    It changes the code.") }
    #expect(try !sbd.get(s.id).live)
    #expect(try sbd.count("SessionStart", of: s.id) == launches)
  }

  @Test func openingASessionWritesTheMissingBrief() throws {
    let github = try github()
    let sbd = try Instance.withMergeStub(github)
    let s = try MergeTests().readySession(sbd)
    // The stub logs a read before it answers, and a look during the attempt starts nothing.
    try sbd.waitFor("the failed attempt") {
      try sbd.events(s.id, kind: PRBrief.event).last?.data[PRBrief.unreadKey] != nil
    }
    try sbd.serveBrief(github)

    try sbd.sb("open", s.id)

    try sbd.waitFor("the brief") { try sbd.prBrief(s.id) != nil }
  }

  @Test func failedFilesReadGivesABriefThatSaysSo() throws {
    let github = try github()
    let sbd = try Instance.withMergeStub(github)
    try sbd.serveBrief(github)
    try sbd.serveGhText(
      "api/repos/\(MergeTests.charts)/pulls/\(MergeTests.number)/files.error", "gh: Bad Gateway (HTTP 502)")
    let s = try MergeTests().readySession(sbd)

    let brief = try sbd.waitFor("the brief", fetch: { try sbd.prBrief(s.id) }) { $0["goal"] != nil }

    #expect(brief["goal"] == "It changes the code.")
    #expect(brief["diffRead"] == false)
    #expect(try sbd.sb("get", s.id).contains("The brief did not read the diff."))
    let input = try String(contentsOfFile: "\(sbd.home.path)/pr-brief-input.txt", encoding: .utf8)
    #expect(input.contains("depends on child order"))
    #expect(!input.contains("a changed line"))
  }

  /// Six reads in total show that no tick or poll retried the attempt before the user opened the session.
  @Test(arguments: ["failed", "closed"])
  func pullReadWithoutAnOpenPRMakesNoCallAndKeepsTheLastBriefUntilTheUserOpensTheSession(_ answer: String) throws {
    let github = try github()
    let sbd = try Instance.withMergeStub(github)
    try sbd.serveBrief(github)
    let s = try MergeTests().readySession(sbd)
    try sbd.waitFor("the first brief") { try sbd.prBrief(s.id) != nil }
    let error = "api/repos/\(MergeTests.charts)/pulls/\(MergeTests.number).error"
    if answer == "failed" { try sbd.serveGhText(error, "gh: Bad Gateway (HTTP 502)") }

    try push(github, sbd, state: answer == "closed" ? "closed" : "open")
    try sbd.waitFor("the second brief's reads") { sbd.briefReads().count == 4 }
    try sbd.poll()
    try sbd.advanceClock(1_000)

    #expect(sbd.briefCalls().count == 1)
    #expect(try sbd.prBrief(s.id)?["goal"] == "It changes the code.")
    #expect(try sbd.prBrief(s.id)?["outOfDate"] == true)

    try? FileManager.default.removeItem(atPath: "\(sbd.home.path)/gh-live/\(error)")
    try sbd.serveBrief(github)
    try sbd.userOpens(s.id)
    try sbd.waitFor("the second brief") { try sbd.prBrief(s.id)?["outOfDate"] == false }
    #expect(sbd.briefCalls().count == 2)
    #expect(sbd.briefReads().count == 6)
  }

  @Test func headThatMovedDuringTheReadsGetsItsOwnBriefOnly() throws {
    let github = try github()
    let sbd = try Instance.withMergeStub(github)
    try sbd.serveBrief(github, head: Self.nextHead)
    let s = try MergeTests().readySession(sbd)
    try sbd.waitFor("the first head's reads") { sbd.briefReads().count == 2 }

    try push(github, sbd)

    try sbd.waitFor("the brief") { try sbd.prBrief(s.id)?["outOfDate"] == false }
    #expect(sbd.briefCalls().count == 1)
  }

  @Test func answeredChangeRequestShowsWhoToAskForAReReview() throws {
    let github = try github()
    github.change(MergeTests.number) {
      $0["author"] = ["__typename": "User", "login": "haacked"]
      $0["reviewDecision"] = "CHANGES_REQUESTED"
      let request: JSON = [
        "author": ["__typename": "User", "login": "mariusandra"], "state": "CHANGES_REQUESTED",
        "submittedAt": "2026-11-13T08:53:58Z",
      ]
      $0["latestOpinionatedReviews"] = ["nodes": [request]]
      $0["reviews"] = [
        "nodes": [
          request,
          [
            "author": ["__typename": "User", "login": "haacked"], "state": "COMMENTED",
            "submittedAt": "2026-11-13T18:07:49Z",
          ],
        ]
      ]
    }
    let sbd = try Instance.withMergeStub(github)
    let s = try MergeTests().readySession(sbd)

    let pr = try #require(try sbd.get(s.id).pr)
    #expect(pr.rereview?.reviewers == ["mariusandra"])
    #expect(pr.rereview?.repliedAt == Transcript.milliseconds("2026-11-13T18:07:49Z"))
    #expect(detailsReads(github) == 0)
  }

  @Test func failedBriefKeepsTheGistAndIsRetriedOnlyWhenTheUserOpensTheSession() throws {
    let github = try github()
    // The description drops the agent section, so the marker goes in a kept one.
    let body = Self.body.replacingOccurrences(
      of: "either order.\n", with: "either order.\n\nFAIL-BRIEF\n")
    github.change(MergeTests.number) { $0["body"] = .string(body) }
    let sbd = try Instance.withMergeStub(github)
    try sbd.serveBrief(github)
    let s = try MergeTests().readySession(sbd)

    try sbd.waitFor("the failed brief") { try sbd.events(s.id).contains { $0.kind == PRBrief.event } }
    try sbd.poll()
    try sbd.advanceClock(1_000)

    #expect(sbd.briefCalls().count == 1)
    #expect(plain(try sbd.mergeSummary(s.id)["text"]?.string ?? "").hasPrefix(Self.gist))

    try sbd.userOpens(s.id)
    try sbd.waitFor("the retry") { try sbd.events(s.id, kind: PRBrief.event).count == 2 }
    #expect(sbd.briefCalls().count == 2)
  }

  @Test func failedDetailsReadShowsTheFactsWithoutSizeAndRecovers() throws {
    let github = try github()
    github.fail(MergeTests.number, in: .mergeDetails)
    let sbd = try Instance.withMergeStub(github)
    try sbd.restart(setting: "triage", to: ["systemPrompt": "", "enabled": false])
    let s = try MergeTests().readySession(sbd)

    #expect(
      plain(try sbd.mergeSummary(s.id)["text"]?.string ?? "")
        == "Approved by stamphog. Checks passed.\nLast reply:\nDone: hello")
    #expect(try sbd.poll()["mergeDetailsError"]?.string?.isEmpty == false)

    github.recover(MergeTests.number, in: .mergeDetails)
    #expect(try sbd.poll()["mergeDetailsError"] == nil)

    #expect(plain(try sbd.mergeSummary(s.id)["text"]?.string ?? "").hasPrefix(Self.gist))
  }
}
