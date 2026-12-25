import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let number = 42
private let description = "The cache drops writes."

/// The stdout of `claude -p`, which every kind of call in these tests can parse.
private let envelope: JSON = [
  "is_error": false,
  "structured_output": [
    "goal": "It keeps the writes.", "touches": "The cache.", "breaks": [], "undo": "not stated", "unchecked": [],
    "title": "Asks", "summary": "It asks.",
  ],
]

/// A `Service` whose gh and claude are scripts that log their calls in the home. A script waits while its gate file
/// exists.
private struct BriefBench {
  let service: Service
  let home: Home

  func lines(_ log: String) -> [String] {
    ((try? String(contentsOfFile: "\(home.path)/\(log)", encoding: .utf8)) ?? "").split(separator: "\n").map(
      String.init)
  }

  var reads: [String] { lines("gh.log") }
  var calls: Int { lines("claude.log").count }

  func write(_ name: String, _ text: String) throws {
    try text.write(toFile: "\(home.path)/\(name)", atomically: true, encoding: .utf8)
  }

  func remove(_ name: String) throws { try FileManager.default.removeItem(atPath: "\(home.path)/\(name)") }

  func servePull(head: String = "abc", body: String? = description, state: String = "open") throws {
    try write(
      "pull.json",
      JSON.object([
        "state": .string(state), "title": "Flush the cache", "body": body.map(JSON.string) ?? .null,
        "head": ["sha": .string(head)], "changed_files": 1,
      ]).text)
  }

  func pr(head: String = "abc", body: String? = description, state: PRState = .open, id: String = "PR_42")
    -> PullRequest
  {
    var pr = PullRequest(
      id: id, number: number, url: "https://github.com/acme/widgets/pull/42", repo: "acme/widgets", state: state,
      headSha: head)
    pr.bodyHash = body.map { PullRequest.hash(body: $0) }
    return pr
  }

  func add(_ id: String, host: String? = nil, _ change: (inout Session) -> Void = { _ in }) throws {
    var session = Session(id: id, name: id, cwd: "/tmp", claudeSessionId: "c-\(id)", created: 1)
    session.started = true
    session.host = host
    change(&session)
    try service.store.save(session)
    service.queue.sync { service.entries[id] = Service.Entry(session: session) }
  }

  func record(_ id: String, _ kind: String, _ data: JSON) { _ = service.queue.sync { service.record(id, kind, data) } }

  /// Records the PR as the poller does, which runs `afterTrack`.
  func poll(_ pr: PullRequest, _ id: String = "s1") throws { record(id, "pr", ["pr": try JSON(encoding: pr)]) }

  func look(_ id: String = "s1") { service.queue.sync { service.userLooksAtPR(id) } }

  /// Runs what the tick runs.
  func tick(_ id: String = "s1") {
    service.queue.sync {
      let e = service.entries[id]!
      service.afterTrack(id, service.evaluate(e.session, e.facts, now: nowMs()))
    }
  }

  func setQuota(_ left: Bool) {
    service.queue.sync { service.quota = left ? UnlimitedBudget() : NoBudget(loginWorks: true) }
  }

  /// Replaces the times of the session's brief calls.
  func setCalls(_ calls: [Int64], _ id: String = "s1") {
    service.queue.sync {
      let last = service.entries[id]!.facts.briefAttempts?.value.last ?? PRBriefKey(repo: nil, pr: number, head: "old")
      service.entries[id]!.facts.briefAttempts = Box(PRBriefAttempts(calls: calls, last: last))
    }
  }

  func skips(_ id: String = "s1") throws -> [String] {
    try service.store.events(session: id, limit: 100).compactMap { $0.data["skipped"]?.string }
  }

  /// The id of the session's only brief event. Ids grow in the order that sbd records events.
  func briefEvent(_ id: String) throws -> Int64 {
    let events = try service.store.events(session: id, limit: 100).filter { $0.kind == PRBrief.event }
    try #require(events.count == 1)
    return events[0].id
  }

  /// Waits for every brief's job and the event that it records.
  func settle() {
    service.prBriefJobs.waitUntilAllOperationsAreFinished()
    service.queue.sync {}
  }

  /// Drops what sbd keeps in memory and folds the stored events again.
  func restart(_ id: String = "s1") throws {
    try service.reload(id)
    tick(id)
  }

  func brief(_ id: String = "s1") -> PRBriefSummary? {
    service.queue.sync { PRBriefSummary(service.entries[id]!.facts) }
  }

  func waitFor(_ what: String, _ done: () -> Bool) throws {
    let deadline = Date().addingTimeInterval(30)
    while !done() {
      try #require(Date() < deadline, "no \(what)")
      Thread.sleep(forTimeInterval: 0.02)
    }
  }
}

private func withBench(
  perHour: Int = 6, enabled: Bool = true, hosts: [String: JSON] = [:], _ body: (BriefBench) throws -> Void
) throws {
  let folder = try makeShortTempFolder()
  defer { try? FileManager.default.removeItem(atPath: folder) }
  func script(_ name: String, _ text: String) throws -> JSON {
    let path = "\(folder)/\(name)"
    try writeStub(path, text)
    return .string(path)
  }
  // The scripts live outside the home, whose path they get from the file `home`.
  let gh = try script(
    "gh",
    """
    home=$(cat "\(folder)/home")
    echo "$*" >>"$home/gh.log"
    while [ -e "$home/gh-gate" ]; do sleep 0.02; done
    case "$*" in *"/files"*) cat "$home/files.json" ;; *) cat "$home/pull.json" ;; esac
    """)
  let claude = try script(
    "claude",
    """
    home=$(cat "\(folder)/home")
    cat >"$home/input.txt"
    echo call >>"$home/claude.log"
    while [ -e "$home/claude-gate" ]; do sleep 0.02; done
    [ -e "$home/claude-fails" ] && exit 1
    cat "$home/answer.json"
    """)
  let config: [String: JSON] = [
    "claude": claude, "github": ["gh": gh],
    "triage": ["enabled": .bool(enabled), "perHour": .number(Double(perHour)), "systemPrompt": ""],
  ]
  try withHostService(hosts: hosts, config: config) { service, home in
    let bench = BriefBench(service: service, home: home)
    try home.path.write(toFile: "\(folder)/home", atomically: true, encoding: .utf8)
    try bench.write("files.json", #"[{"filename":"a.swift","patch":"+a line"}]"#)
    try bench.write("answer.json", envelope.text)
    try bench.servePull()
    try bench.add("s1")
    try body(bench)
    for gate in ["gh-gate", "claude-gate"] { try? bench.remove(gate) }
    bench.settle()
  }
}

/// How sbd starts, drops, and records a PR brief, with gh and claude as scripts.
@Suite(.timeLimit(.minutes(2))) struct PRBriefServiceTests {
  @Test func anIdleSessionMakesTwoReadsAndOneCallOncePerHead() throws {
    try withBench { b in
      try b.poll(b.pr())
      b.settle()
      #expect(b.reads == ["api repos/acme/widgets/pulls/42/files?per_page=100", "api repos/acme/widgets/pulls/42"])
      #expect(b.calls == 1)
      #expect(b.brief()?.goal == "It keeps the writes.")

      b.tick()
      try b.poll(b.pr())
      try b.restart()
      b.look()
      b.settle()
      #expect(b.reads.count == 2)
      #expect(b.calls == 1)

      try b.servePull(head: "def")
      try b.poll(b.pr(head: "def"))
      b.settle()
      #expect(b.reads.count == 4)
      #expect(b.calls == 2)
      #expect(b.brief()?.outOfDate == false)
    }
  }

  /// A failed attempt runs again only when the user looks, also after sbd restarts and after a description edit.
  @Test(arguments: ["claude", "pull", "closed"])
  func aFailedAttemptRunsAgainOnlyWhenTheUserLooks(_ failure: String) throws {
    try withBench { b in
      switch failure {
      case "claude": try b.write("claude-fails", "")
      case "pull": try b.remove("pull.json")
      default: try b.servePull(state: "closed")
      }
      try b.poll(b.pr())
      b.settle()
      #expect(b.reads.count == 2)
      let calls = failure == "claude" ? 1 : 0
      #expect(b.calls == calls)
      #expect(b.service.queue.sync { b.service.entries["s1"]!.facts.briefCalls.count } == calls)

      b.tick()
      try b.poll(b.pr(body: "Edited."))
      try b.restart()
      b.settle()
      #expect(b.reads.count == 2)
      #expect(b.brief() == nil)

      try? b.remove("claude-fails")
      try b.servePull(body: "Edited.")
      b.look()
      b.settle()
      #expect(b.reads.count == 4)
      #expect(b.brief()?.outOfDate == false)
    }
  }

  /// The PR of an older sbd's event has no hash, and the first poll after the upgrade adds it while the job runs.
  @Test func aHashThatArrivesAtTheSameHeadStartsNoSecondBrief() throws {
    try withBench { b in
      try b.write("gh-gate", "")
      try b.poll(b.pr(body: nil))
      try b.poll(b.pr())
      try b.remove("gh-gate")
      b.settle()

      #expect(b.reads.count == 2)
      #expect(b.calls == 1)
      #expect(b.brief()?.outOfDate == false)
    }
  }

  @Test func looksWhileABriefRunsStartNoSecondOne() throws {
    try withBench { b in
      try b.write("gh-gate", "")
      try b.poll(b.pr())
      b.look()
      b.look()
      try b.remove("gh-gate")
      b.settle()

      #expect(b.calls == 1)
    }
  }

  /// The first call answers after the user looked again at the edited PR, so its brief must not stay.
  @Test func theBriefOfALaterLookReplacesTheLateBriefOfAnEarlierOne() throws {
    try withBench { b in
      try b.write("claude-gate", "")
      try b.poll(b.pr())
      try b.waitFor("first call") { b.calls == 1 }
      try b.servePull(body: "Edited.")
      try b.poll(b.pr(body: "Edited."))
      b.look()
      try b.remove("claude-gate")
      b.settle()

      #expect(b.calls == 2)
      #expect(b.brief()?.outOfDate == false)
    }
  }

  /// The PR moves on while the job reads it, so the job stops before the model call.
  @Test(arguments: ["merged", "pushed", "removed"])
  func aJobWhoseStateChangedDuringTheReadsMakesNoCall(_ change: String) throws {
    try withBench { b in
      try b.write("gh-gate", "")
      try b.poll(b.pr())
      try b.waitFor("first read") { b.reads.count == 1 }
      if change == "merged" { try b.poll(b.pr(state: .merged)) }
      if change == "pushed" { try b.poll(b.pr(head: "def")) }
      if change == "removed" { b.service.queue.sync { b.service.entries["s1"] = nil } }
      if change == "pushed" { try b.servePull(head: "def") }
      try b.remove("gh-gate")
      b.settle()

      #expect(b.calls == (change == "pushed" ? 1 : 0))
      if change == "pushed" { #expect(b.brief()?.outOfDate == false) }
    }
  }

  @Test func lookingAtAFinishedPRStartsNothing() throws {
    try withBench { b in
      for state in [PRState.merged, .closed] {
        try b.poll(b.pr(state: state))
        b.look()
      }
      b.settle()

      #expect(b.reads.isEmpty)
    }
  }

  @Test func triageTurnedOffReadsNothing() throws {
    try withBench(enabled: false) { b in
      try b.poll(b.pr())
      b.look()
      b.settle()

      #expect(b.reads.isEmpty)
    }
  }

  /// The poller records a PR that any session's transcript links, and the app shows a brief only for a work session.
  @Test func aSessionThatIsNotWorkGetsNoRead() throws {
    try withBench { b in
      try b.add("chat") { $0.chat = "g1" }
      try b.add("manager") { $0.manager = true }
      for id in ["chat", "manager"] {
        try b.poll(b.pr(), id)
        try #require(b.service.queue.sync { b.service.entries[id]!.facts.pr } != nil)
        b.look(id)
      }
      b.settle()

      #expect(b.reads.isEmpty)
    }
  }

  @Test func theEndOfATurnStartsTheBriefThatTheTurnHeldBack() throws {
    try withBench { b in
      b.record("s1", "UserPromptSubmit", ["prompt": "Go on."])
      try b.poll(b.pr())
      b.settle()
      #expect(b.reads.isEmpty)

      b.record("s1", "Stop", ["last_assistant_message": "Done."])
      b.settle()
      #expect(b.brief()?.outOfDate == false)

      // The turn's summary uses the same claude script.
      b.service.triageJobs.waitUntilAllOperationsAreFinished()
    }
  }

  /// s1's job runs and s2's waits. The look at s4 starts its job, and the look at s3 finds its job in the queue.
  @Test func theBriefOfASessionThatTheUserLooksAtRunsBeforeTheWaitingOnes() throws {
    try withBench { b in
      for id in ["s2", "s3", "s4"] { try b.add(id) }
      try b.write("gh-gate", "")
      try b.poll(b.pr())
      try b.waitFor("first read") { b.reads.count == 1 }
      b.record("s4", "UserPromptSubmit", ["prompt": "Go on."])
      for id in ["s2", "s3", "s4"] { try b.poll(b.pr(), id) }
      b.look("s3")
      b.look("s4")
      try b.remove("gh-gate")
      b.settle()

      let waited = try b.briefEvent("s2")
      #expect(try b.briefEvent("s3") < waited)
      #expect(try b.briefEvent("s4") < waited)
    }
  }

  /// gh would read the GitHub repo of the same name.
  @Test func aGitLabMergeRequestGetsNoRead() throws {
    try withBench { b in
      let id = "https://gitlab.com/acme/widgets/-/merge_requests/42"
      try #require(GitLab.isMR(id))
      try b.poll(b.pr(id: id))
      b.look()
      b.settle()

      #expect(b.reads.isEmpty)
    }
  }

  @Test(arguments: [("acme/widgets", 2), ("acme/other", 0)])
  func aHostSessionGetsABriefOnlyOfARepoThatTheHostMayRead(_ listed: String, _ reads: Int) throws {
    try withBench(hosts: miniHosts(listing: listed)) { b in
      try b.add("m1", host: "mini")
      try b.poll(b.pr(), "m1")
      b.look("m1")
      b.settle()

      #expect(b.reads.count == reads)
    }
  }

  @Test func onlyTheUsersLookStartsABrief() throws {
    try withBench { b in
      b.record("s1", "UserPromptSubmit", ["prompt": "Go on."])
      try b.poll(b.pr())
      let args: [String: JSON] = ["session": "s1"]

      let claudes = b.service.handleOnLargeStack(
        Request(op: "brief", args: .object(args.merging(["insideClaude": true]) { $1 })))
      b.settle()
      #expect(claudes.result?["id"] == "s1")
      #expect(b.reads.isEmpty)

      let users = b.service.handleOnLargeStack(Request(op: "brief", args: .object(args)))
      b.settle()
      #expect(users.result?["id"] == "s1")
      #expect(b.calls == 1)
    }
  }

  /// Two sessions wait for briefs, as many as the turn summaries' queue runs at once.
  @Test func heldBriefsDoNotDelayATurnSummary() throws {
    try withBench { b in
      try b.write("gh-gate", "")
      try b.add("s2")
      try b.add("s3")
      try b.poll(b.pr())
      try b.poll(b.pr(), "s2")
      b.record("s3", "UserPromptSubmit", ["prompt": "Fix it."])
      b.record("s3", "Stop", ["last_assistant_message": "I found two ways. Which one do you want?"])
      b.service.queue.sync {}

      b.service.triageJobs.waitUntilAllOperationsAreFinished()
      b.service.queue.sync {}

      #expect(b.service.queue.sync { b.service.entries["s3"]!.facts.triage } != nil)
      #expect(b.calls == 1)
    }
  }

  /// The brief reads the edited description before the poller does, so it looks out of date until the next poll.
  @Test func looksBeforeThePollerSeesAnEditStartNoSecondBrief() throws {
    try withBench { b in
      try b.servePull(body: "Edited.")
      try b.poll(b.pr())
      b.settle()
      try #require(b.brief()?.outOfDate == true)

      for _ in 0..<2 {
        b.look()
        b.settle()
      }
      #expect(b.reads.count == 2)
      #expect(b.calls == 1)

      try b.poll(b.pr(body: "Edited."))
      b.look()
      b.settle()
      #expect(b.brief()?.outOfDate == false)
      #expect(b.calls == 1)
    }
  }

  /// A host's request carries no field that makes it the user's, even one that says so.
  @Test(arguments: ["brief", "open"])
  func aHostsRequestStartsNoBrief(_ op: String) throws {
    try withBench(hosts: miniHosts(listing: "acme/widgets")) { b in
      try b.add("m1", host: "mini")
      b.record("m1", "UserPromptSubmit", ["prompt": "Go on."])
      try b.poll(b.pr(), "m1")
      for args: [String: JSON] in [["session": "m1"], ["session": "m1", "by": "you"]] {
        let answer = b.service.handleOnLargeStack(Request(op: op, args: .object(args)), origin: .remote(.host("mini")))
        if op == "brief", args.count == 1 { #expect(answer.result?["id"] == "m1", "\(answer)") }
      }
      b.settle()

      #expect(b.reads.isEmpty)
      b.look("m1")
      b.settle()
      #expect(b.calls == 1)
    }
  }

  @Test func aBriefThatTheLimitSkippedRunsOnceTheHourPasses() throws {
    try withBench(perHour: 1) { b in
      let old = Event(
        session: "s1", t: nowMs(), kind: PRBrief.event, data: ["pr": 42, "head": "old", "goal": "Old."])
      b.service.queue.sync { b.service.entries["s1"]!.facts.apply(old) }

      try b.poll(b.pr())
      b.tick()
      b.look()
      b.settle()
      #expect(b.reads.isEmpty)
      #expect(try b.skips() == ["1 briefs in the last hour"])

      b.setCalls([nowMs() - AutoContinue.hourMs])
      b.tick()
      b.settle()
      #expect(b.calls == 1)
    }
  }

  @Test(arguments: ["quota", "hour"])
  func aBriefWhoseBudgetRunsOutInTheQueueReadsNothingUntilTheBudgetReturns(_ limit: String) throws {
    try withBench(perHour: 1) { b in
      b.service.prBriefJobs.isSuspended = true
      defer { b.service.prBriefJobs.isSuspended = false }
      try b.poll(b.pr())
      if limit == "quota" { b.setQuota(false) } else { b.setCalls([nowMs()]) }
      b.service.prBriefJobs.isSuspended = false
      b.settle()
      b.tick()
      b.look()
      b.settle()
      #expect(b.reads.isEmpty)
      #expect(try b.skips().count == 1)

      if limit == "quota" { b.setQuota(true) } else { b.setCalls([]) }
      b.tick()
      b.settle()
      #expect(b.reads.count == 2)
      #expect(b.calls == 1)
      #expect(b.brief()?.outOfDate == false)
    }
  }

  /// sbd already briefed this head, so only a look may start the brief that the quota skipped.
  @Test func aSkippedBriefOfAnEditWaitsForAnotherLook() throws {
    try withBench { b in
      try b.poll(b.pr())
      b.settle()
      try #require(b.calls == 1)
      try b.servePull(body: "Edited.")
      try b.poll(b.pr(body: "Edited."))
      b.setQuota(false)
      b.look()
      b.settle()
      #expect(try b.skips().count == 1)

      b.setQuota(true)
      b.tick()
      b.settle()
      #expect(b.calls == 1)

      b.look()
      b.settle()
      #expect(b.calls == 2)
      #expect(b.brief()?.outOfDate == false)
    }
  }

  /// Polls the PR and spends the quota while the job reads it.
  private func skipAfterTheReads(_ b: BriefBench) throws {
    try b.write("gh-gate", "")
    try b.poll(b.pr())
    try b.waitFor("first read") { b.reads.count == 1 }
    b.setQuota(false)
    try b.remove("gh-gate")
    b.settle()
    try #require(b.reads.count == 2)
    try #require(b.calls == 0)
    try #require(try b.skips().count == 1)
  }

  @Test func aBriefWhoseQuotaRunsOutDuringTheReadsReadsNothingAgain() throws {
    try withBench { b in
      try skipAfterTheReads(b)

      // The quota returns and runs out again before the job starts.
      b.service.prBriefJobs.isSuspended = true
      defer { b.service.prBriefJobs.isSuspended = false }
      b.setQuota(true)
      b.tick()
      b.setQuota(false)
      b.service.prBriefJobs.isSuspended = false
      b.settle()
      #expect(b.calls == 0)

      b.setQuota(true)
      b.tick()
      b.settle()
      #expect(b.reads.count == 2)
      #expect(b.calls == 1)
      #expect(b.brief()?.goal == "It keeps the writes.")
      #expect(b.brief()?.outOfDate == false)
      #expect(try String(contentsOfFile: "\(b.home.path)/input.txt", encoding: .utf8).contains("+a line"))
    }
  }

  /// The first attempt's reads end after the look replaced it, so they must not reach the second attempt.
  @Test func anAttemptThatALookReplacedKeepsNoReads() throws {
    try withBench { b in
      try b.write("gh-gate", "")
      try b.poll(b.pr())
      try b.waitFor("first read") { b.reads.count == 1 }
      try b.poll(b.pr(body: "Edited."))
      b.look()
      b.setQuota(false)
      try b.remove("gh-gate")
      b.settle()
      #expect(b.reads.count == 2)

      try b.servePull(body: "Edited.")
      b.setQuota(true)
      b.tick()
      b.settle()
      #expect(b.reads.count == 4)
      #expect(b.calls == 1)
      #expect(b.brief()?.outOfDate == false)
    }
  }

  @Test func aPushAfterASkipDropsTheReadsOfTheOldHead() throws {
    try withBench { b in
      try skipAfterTheReads(b)
      try b.servePull(head: "def")
      try b.poll(b.pr(head: "def"))
      b.setQuota(true)
      b.tick()
      b.settle()

      #expect(b.reads.count == 4)
      #expect(b.calls == 1)
      #expect(b.brief()?.outOfDate == false)
    }
  }

  /// The app sends two looks when it opens a session with a terminal. The kept reads already have the edited
  /// description, so the second look must not start another brief.
  @Test func twoLooksAtAnEditThatTheReadsAlreadyHaveStartOneBrief() throws {
    try withBench { b in
      try b.servePull(body: "Edited.")
      try skipAfterTheReads(b)
      try b.poll(b.pr(body: "Edited."))
      b.setQuota(true)
      try b.write("claude-gate", "")

      b.look()
      try b.waitFor("model call") { b.calls == 1 }
      b.look()
      try b.remove("claude-gate")
      b.settle()

      #expect(b.reads.count == 2)
      #expect(b.calls == 1)
      #expect(b.brief()?.outOfDate == false)
    }
  }

  /// The brief from the kept reads shows as out of date, so a look must be able to replace it. A look while the quota
  /// is out drops the kept reads.
  @Test(arguments: [true, false])
  func aLookAfterAnEditReadsTheEditedDescription(_ briefFirst: Bool) throws {
    try withBench { b in
      try skipAfterTheReads(b)
      try b.servePull(body: "Edited.")
      try b.poll(b.pr(body: "Edited."))
      if briefFirst {
        b.setQuota(true)
        b.tick()
        b.settle()
        #expect(b.reads.count == 2)
        #expect(b.brief()?.outOfDate == true)
        b.look()
      } else {
        b.look()
        b.setQuota(true)
        b.tick()
      }
      b.settle()

      #expect(b.reads.count == 4)
      #expect(b.calls == (briefFirst ? 2 : 1))
      #expect(b.brief()?.outOfDate == false)
    }
  }
}
