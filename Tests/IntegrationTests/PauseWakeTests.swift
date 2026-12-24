import Foundation
import SwitchboardCore
import Testing

extension Instance {
  /// The `paused:` line of `sb get`.
  fileprivate func pausedLine(_ id: String) throws -> String {
    try String(#require(try sb("get", id).split(separator: "\n").first { $0.contains("paused:") }))
  }
}

/// A new prompt, a failed CI run, or the PR's merge shows a paused session's own state again. The session stays paused.
@Suite(.blocking(timeLimit: .seconds(120))) struct PauseWakeTests {
  /// The keys that `sb ls`, `sb get`, and `sb triage` must agree on.
  static let agreeKeys = ["state", "reason", "since", "pauseWake", "triage"]

  /// A session on #18303's branch that is paused, and whose claude has exited.
  func pausedWithPR(_ sbd: Instance) throws -> SessionSummary {
    let s = try MergeTests().readySession(sbd)
    try sbd.pauseJSON(s.id)
    return try sbd.waitForPausedExit(s.id)
  }

  func fields(_ row: JSON) -> [JSON?] { Self.agreeKeys.map { row[$0] } }

  @Test func ciFailureWakesThePause() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    let s = try pausedWithPR(sbd)
    try #require(try sbd.listed(s.id)["state"]?.string == "waiting")
    let mark = try sbd.lastEventId(s.id)

    github.checks(MergeTests.number, "FAILURE")
    try sbd.poll(all: true)

    let row = try sbd.listed(s.id)
    #expect(row["state"]?.string == "needs_you")
    #expect(row["pauseWake"]?.string == "CI failed")
    #expect(try sbd.triageJSON().map { $0["id"]?.string } == [s.id])
    try sbd.expectStillPaused(s.id, after: mark)
  }

  @Test func ciThatWasFailingAtPauseTimeDoesNotWakeIt() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    let ready = try MergeTests().readySession(sbd)
    github.checks(MergeTests.number, "FAILURE")
    try sbd.poll(all: true)
    try #require(try sbd.listed(ready.id)["state"]?.string == "needs_you")
    try sbd.pauseJSON(ready.id)
    try sbd.waitForPausedExit(ready.id)
    let mark = try sbd.lastEventId(ready.id)
    let prEvents = try sbd.count("pr", of: ready.id)

    github.change(MergeTests.number) { $0["title"] = "a new title" }
    try sbd.poll(all: true)

    try #require(try sbd.count("pr", of: ready.id) > prEvents, "the poller recorded no pr event for the new title")
    let row = try sbd.listed(ready.id)
    #expect(row["state"]?.string == "waiting")
    #expect(row["pauseWake"]?.string == nil)
    try sbd.expectStillPaused(ready.id, after: mark)
  }

  @Test func mergeWithDirtyFolderWakesThePause() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    let s = try pausedWithPR(sbd)
    try "draft".write(toFile: "\(s.cwd)/notes.txt", atomically: true, encoding: .utf8)
    let mark = try sbd.lastEventId(s.id)

    github.change(MergeTests.number) { $0["state"] = "MERGED" }
    try sbd.poll(all: true)

    try sbd.waitFor(s.id, "the merged PR's reason") {
      $0.state == .needsYou && $0.reason == "#18303 merged; commit or discard the uncommitted changes"
    }
    #expect(try sbd.listed(s.id)["pauseWake"]?.string == "the PR merged")
    try sbd.expectStillPaused(s.id, after: mark)
  }

  @Test func mergeWithCleanFolderShowsDoneAndStaysPaused() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    let s = try pausedWithPR(sbd)
    let mark = try sbd.lastEventId(s.id)

    github.change(MergeTests.number) { $0["state"] = "MERGED" }
    try sbd.poll(all: true)

    let done = try sbd.waitFor(s.id, "Done") { $0.state == .done }
    #expect(!done.markedDone)
    #expect(try sbd.listed(s.id)["pauseWake"]?.string == "the PR merged")
    try sbd.expectStillPaused(s.id, after: mark)
  }

  /// A session whose claude replied "Slept held s." during the pause and then exited, and the last event before the
  /// reply. sbd can stop a claude that it confirmed soon after its tool call, before the reply. A restarted sbd
  /// confirms it only at a Stop of the main session, so this turn reaches its reply.
  func repliedWhilePaused(_ sbd: Instance) throws -> (s: SessionSummary, mark: Int64) {
    let s = try sbd.inSlowCall()
    sbd.stopSbd()
    try sbd.startSbd()
    try sbd.pauseJSON(s.id)
    let mark = try sbd.lastEventId(s.id)
    sbd.finishSlowCall()
    return (try sbd.waitForPausedExit(s.id), mark)
  }

  @Test func plainReplyDoesNotWakeThePause() throws {
    let sbd = try Instance()

    let (s, mark) = try repliedWhilePaused(sbd)

    let stop = try #require(try sbd.events(s.id, after: mark).first { $0.kind == "Stop" }, "claude did not reply")
    #expect(stop.data["last_assistant_message"]?.string?.hasPrefix("Slept") == true)
    let row = try sbd.listed(s.id)
    #expect(row["state"]?.string == "waiting")
    #expect(row["pauseWake"]?.string == nil)
    #expect(try sbd.triageJSON().isEmpty)
    try sbd.expectStillPaused(s.id, after: mark)
  }

  /// The summary describes the turn for when the item shows, so the model reads the unpaused state.
  @Test func theSummaryOfAReplyDuringThePauseReadsTheUnpausedState() throws {
    let sbd = try Instance()

    _ = try repliedWhilePaused(sbd)

    var input = ""
    try sbd.waitFor("the summary call of the reply") {
      input = (try? String(contentsOfFile: "\(sbd.home.path)/summary-input.txt", encoding: .utf8)) ?? ""
      return input.contains("Slept")
    }
    #expect(input.contains("State: Needs you"))
  }

  @Test func earlyWakeSurvivesAnSbdRestart() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    let s = try pausedWithPR(sbd)
    let paused = try sbd.lastEventId(s.id)
    github.checks(MergeTests.number, "FAILURE")
    try sbd.poll(all: true)
    let failed = try #require(try sbd.events(s.id, after: paused).first { $0.kind == "pr" })
    let before = fields(try sbd.listed(s.id))
    let woken = try sbd.get(s.id)
    try #require(woken.pauseWake == "CI failed")
    #expect(woken.since == failed.t)
    let mark = try sbd.lastEventId(s.id)

    sbd.stopSbd()
    try sbd.startSbd()

    #expect(fields(try sbd.listed(s.id)) == before)
    try sbd.expectStillPaused(s.id, after: mark)
  }

  @Test func lsGetAndTriageAgreeWhilePausedAndAfterAWake() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    let s = try pausedWithPR(sbd)

    #expect(fields(try sbd.listed(s.id)) == fields(try sbd.getJSON(s.id)))
    #expect(try sbd.triageJSON().isEmpty)
    #expect(try !sbd.pausedLine(s.id).contains("woke"))

    github.checks(MergeTests.number, "FAILURE")
    try sbd.poll(all: true)

    let listed = try sbd.listed(s.id)
    try #require(listed["pauseWake"]?.string == "CI failed")
    #expect(fields(listed) == fields(try sbd.getJSON(s.id)))
    let inbox = try #require(try sbd.triageJSON().first)
    #expect(fields(inbox) == fields(listed))
    #expect(try sbd.pausedLine(s.id).hasSuffix("; woke: CI failed"))
    #expect(try sbd.sb("ls").contains("(paused, woke: CI failed)"))
  }
}
