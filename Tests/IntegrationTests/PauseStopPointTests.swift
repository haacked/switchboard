import Foundation
import SwitchboardCore
import Testing

extension Instance {
  /// A session whose `slow held` Bash call runs, once sbd has recorded the call's PreToolUse. The call lasts until
  /// `finishSlowCall`.
  func inSlowCall(_ name: String = "t") throws -> SessionSummary {
    let s = try new(prompt: "slow held", name: name)
    try waitFor("\(name)'s slow call") { try events(s.id).contains { $0.kind == "PreToolUse" } }
    return try waitFor(s.id, "\(name)'s claude") { $0.claudePid != nil }
  }

  /// Ends every `slow held` call. The stub's call waits until the `report` file exists, and `hold` creates it.
  func finishSlowCall() { hold("report") }

  /// The session's `stopped` events after the mark, of any reason.
  fileprivate func stops(_ id: String, after mark: Int64) throws -> [Event] {
    try events(id, after: mark).filter { $0.kind == "stopped" }
  }
}

/// A pause lets the current tool call finish and stops claude at the next stopping point.
@Suite(.blocking(timeLimit: .seconds(120))) struct PauseStopPointTests {
  @Test func aPauseDuringAToolCallStopsClaudeAfterThePostToolUse() throws {
    let sbd = try Instance()
    let s = try sbd.inSlowCall()
    let pid = try #require(s.claudePid)
    let mark = try sbd.lastEventId(s.id)

    try sbd.pauseJSON(s.id)
    try sbd.tickThrice()

    #expect(try sbd.stops(s.id, after: mark).isEmpty)
    #expect(sbd.runs(pid))
    sbd.finishSlowCall()
    try sbd.waitForPausedExit(s.id)
    let stops = try sbd.stops(s.id, after: mark)
    #expect(stops.map { $0.data["reason"]?.string } == ["paused"])
    let post = try #require(try sbd.events(s.id, after: mark).first { $0.kind == "PostToolUse" })
    #expect(stops.allSatisfy { $0.id > post.id })
  }

  @Test func aMessageSentWhileThePauseWaitsIsHeldAndFollowsTheResumeMessage() throws {
    let sbd = try Instance()
    let s = try sbd.inSlowCall()
    try sbd.pauseJSON(s.id)
    let input = sbd.stubInput().count

    let reply = try #require(JSON.parse(try sbd.sb("send", "--json", s.id, "while it pauses")))

    #expect(reply["held"] == "Paused by you")
    sbd.finishSlowCall()
    try sbd.waitForPausedExit(s.id)
    #expect(sbd.stubInput().count == input)
    #expect(try sbd.heldCount(s.id) == 1)
    let mark = try sbd.lastEventId(s.id)
    try sbd.sb("resume", s.id, "--message", "go on")
    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 2) == ["go on", "while it pauses"])
  }

  @Test func sbStopKillsAPausingSessionAndKeepsThePause() throws {
    let sbd = try Instance()
    let s = try sbd.inSlowCall()
    let pid = try #require(s.claudePid)
    try sbd.pauseJSON(s.id)
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("stop", s.id)

    try sbd.waitForPausedExit(s.id)
    #expect(!sbd.runs(pid))
    #expect(try sbd.pauseField(s.id) != nil)
    #expect(try sbd.stops(s.id, after: mark).count == 1)
    #expect(try !sbd.events(s.id, after: mark).contains { $0.kind == "PostToolUse" })
  }

  /// The claude never stopped, so the default "continue where you left off" text would arrive in the middle of its
  /// work.
  @Test func aResumeBeforeTheStopSendsNoDefaultResumeText() throws {
    let sbd = try Instance()
    let s = try sbd.inSlowCall()
    let pid = try #require(s.claudePid)
    try sbd.pauseJSON(s.id)
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("resume", s.id)

    #expect(try sbd.pauseField(s.id) == nil)
    sbd.finishSlowCall()
    try sbd.waitFor(s.id, "the reply", timeout: 30) { $0.lastReply == "Slept held s." && $0.state != .working }
    try sbd.tickThrice()
    #expect(try sbd.promptsSince(s.id, after: mark).isEmpty)
    #expect(!sbd.stubInput().contains { $0.contains(defaultResume) })
    #expect(try sbd.stops(s.id, after: mark).isEmpty)
    #expect(try sbd.launchEvents(s.id, after: mark).isEmpty)
    #expect(sbd.runs(pid))
  }

  @Test func aResumeMessageBeforeTheStopGoesAheadOfTheHeldMessages() throws {
    let sbd = try Instance()
    let s = try sbd.inSlowCall()
    try sbd.pauseJSON(s.id)
    try sbd.sb("send", s.id, "while it pauses")
    #expect(try sbd.sb("get", s.id).contains("; stops after the current tool call"))
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("resume", s.id, "--message", "go on")
    sbd.finishSlowCall()

    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 2) == ["go on", "while it pauses"])
    #expect(try sbd.launchEvents(s.id, after: mark).isEmpty)
  }

  @Test func aPausingSessionKeepsItsLiveSlotUntilClaudeExits() throws {
    let sbd = try Instance(config: ["liveCap": 1])
    let a = try sbd.inSlowCall("a")
    let b = try sbd.new(prompt: "hello", name: "b")
    try sbd.waitFor(b.id, "b's queued start") { $0.reason.hasPrefix("queued") }

    try sbd.pauseJSON(a.id)
    try sbd.tickThrice()

    #expect(try sbd.get(b.id).reason.hasPrefix("queued"))
    #expect(try sbd.launchEvents(b.id, after: 0).isEmpty)
    #expect(try sbd.get(a.id).claudePid != nil)
    sbd.finishSlowCall()
    try sbd.waitFor(b.id, "b's start", timeout: 30) { $0.lastReply == "Done: hello" }
    #expect(try !sbd.get(a.id).live)
  }

  /// The prompt and the call's PreToolUse reach a claude while sbd is down, so sbd's replayed facts read idle. The
  /// restarted sbd waits for a hook from that claude before it trusts them.
  @Test func aPauseAfterAnSbdRestartWaitsForTheClaudesFirstStop() throws {
    let sbd = try Instance()
    let s = try sbd.liveIdle()
    let pid = try #require(s.claudePid)
    let t = try sbd.client.terminals(s.id, launch: false)
    let beforeStop = try sbd.lastEventId(s.id)
    sbd.stopSbd()
    for keys in [["-l", "slow held"], ["Enter"]] {
      let r = try runCommand(t.tmux, ["-S", t.socket, "send-keys", "-t", "=\(t.claude):"] + keys)
      try #require(r.status == 0, "tmux send-keys \(keys): \(r.stderr)")
    }
    try sbd.waitForStubStatus(s, "busy")
    // The stub reports busy before it sends the turn's hooks. A hook to a missing socket exits at once.
    usleep(1_000_000)
    try sbd.startSbd()
    let mark = try sbd.lastEventId(s.id)
    try #require(
      try !sbd.events(s.id, after: beforeStop).contains { ["UserPromptSubmit", "PreToolUse"].contains($0.kind) },
      "the restarted sbd received the turn's hooks, so its facts show the call")

    try sbd.pauseJSON(s.id)
    try sbd.tickThrice()

    #expect(try sbd.stops(s.id, after: mark).isEmpty)
    #expect(sbd.runs(pid))
    sbd.finishSlowCall()
    try sbd.waitForPausedExit(s.id)
    #expect(try sbd.stops(s.id, after: mark).map { $0.data["reason"]?.string } == ["paused"])
  }
}
